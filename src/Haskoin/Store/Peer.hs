{-# LANGUAGE DataKinds #-}
{-# LANGUAGE KindSignatures #-}

-- |
-- Module      : Haskoin.Store.Peer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store as a peer of the network: what it serves to the nodes that
-- connect to it, and how it takes the blocks and transactions they send.
--
-- = The problem
--
-- A full node gives as well as takes. Other nodes connect to it, ask it
-- for headers, blocks and transactions, and send it theirs. haskoin-node
-- 2.9.0 speaks that protocol as Bitcoin Core or Bitcoin Cash Node does,
-- with their protocol machines, but keeps only headers: whatever else a
-- peer asks for, it asks of the program that uses it, through one record
-- of functions, an 'Haskoin.Node.Application'. This module is that record
-- for a store.
--
-- = Where each answer comes from
--
-- * __Blocks__ come from the block files of the store, as the bytes that
--   the store wrote ('Haskoin.Store.Database.BlockIndex.getRawBlock'): one
--   read, nothing serialised again. Compact blocks (BIP 152) are made from
--   the same bytes, with "Haskoin.Network.CompactBlock".
-- * __What the store has of a block__ comes from its block index: a block
--   whose records are in the block files is had.
-- * __A block that a peer sends__ goes to the block store
--   ('Haskoin.Store.BlockStore.blockStoreOffer'), the one import of the
--   store, validated like every other block. What became of it is turned
--   into the verdict of the reference node ('blockVerdict'), which decides
--   what happens to the peer.
-- * __A transaction that a peer sends__ is offered to the shared pool of
--   the fleet as the path into the pool offers one
--   ('Haskoin.Store.Fleet.Member.memberOfferJudged'): validated, and taken
--   if it is good. Its verdict becomes that of the node ('txVerdict').
-- * __Transactions of the mempool__ come from the pool in Redis, by id,
--   and from the transactions that entered the pool since the store
--   started, which it keeps in memory as a t'Recent', to find one by the id of
--   its witness form and to rebuild compact blocks from.
--
-- = What it serves
--
-- 'serves' says what is true and nothing more: @NODE_NETWORK@, and on
-- Bitcoin @NODE_WITNESS@ with it. @NODE_NETWORK_LIMITED@ never: a store
-- keeps every block of its chain in its block files. A store started on a
-- bootstrap too: the bootstrap writes the place of every block of the main
-- chain in those files ('Haskoin.Store.Database.BlockIndex.getBlockFileVal'),
-- and a fold of the tip layer changes the settled files, not the block
-- files, so the blocks below the fold height are served as the others.
-- The node adds @NODE_P2P_V2@ itself when its encrypted transport is on.
--
-- = Why the store's own block download stays
--
-- The block store fetches the blocks of the connections that the store
-- opened itself, one peer at a time ("Haskoin.Store.BlockStore"), with the
-- rules of the tip layer and of a store that waits for headers. The block
-- download of haskoin-node (@Haskoin.Node.Download@) is not run: it would
-- fetch the same blocks a second time. Blocks from the peers that connect
-- come through 'acceptBlock', into the same import; so do, most often, the
-- blocks that the block store asked for, which the protocol machine of the
-- connection offers as it sees them, and which the block store then has.
module Haskoin.Store.Peer
  ( -- * Settings
    Peering (..),
    noPeering,

    -- * The application
    Serving (..),
    Late (..),
    newServing,
    storeApplication,
    servedBits,
    relayPool,

    -- * Verdicts
    blockVerdict,
    txVerdict,

    -- * Transactions kept in memory
    Recent,
    emptyRecent,
    addRecent,
    findRecent,
    recentTxs,
  )
where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Monad (forM_, void, when)
import Data.Bits ((.|.))
import Data.Functor ((<&>))
import Data.ByteString qualified as Bytes
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Sequence (Seq, (|>))
import Data.Sequence qualified as Seq
import Data.Serialize (encode)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    BlockNode (..),
    Network (..),
    Tx (..),
    TxHash (..),
    TxOut (..),
    headerHash,
    nodeNetwork,
    nodeWitness,
    txHash,
    txWitnessHash,
  )
import Haskoin.Network.CompactBlock (compactBlock, fill, rebuild, shortIdKind)
import Haskoin.Network.Protocol qualified as P
import Haskoin.Node
  ( Chain,
    Listener,
    Node,
    chainGetBlock,
    chainIsInvalid,
    decodeBlock,
    nodeTxAccepted,
  )
import Haskoin.Node.Application (Application (..), ApplicationFor (..))
import Haskoin.Store.BlockStore (BlockStore, Offer (..), blockStoreOffer)
import Haskoin.Store.Common (StoreEvent (..), loopForever)
import Haskoin.Store.Data (Prev (..), TxData (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Exception (catchAny, finally)
import Haskoin.Store.Fleet.Member (Member, TipMoved (..), memberOfferJudged, memberPoolBody, memberSettled)
import Haskoin.Store.Ingest qualified as I
import Haskoin.Store.Validate (TxClass (..), TxRefusal (..))
import NQE (Inbox, receive)

-- | What a store does as a peer, beyond the connections that it opens.
-- 'noPeering' is the store of before: it serves nothing and accepts no
-- connection.
data Peering = Peering
  { -- | whether the store serves its blocks and its mempool to its peers,
    -- and takes the blocks and transactions that they send to the node
    -- ('storeApplication'). Without it the node serves nothing, as
    -- 'Haskoin.Node.noApplication', and the store takes blocks and
    -- transactions only through its own paths.
    serve :: !Bool,
    -- | where the store accepts connections from other nodes, each made
    -- with 'Haskoin.Node.listenOn'; none, and it accepts none. Useful only
    -- with 'serve'.
    listen :: ![Listener],
    -- | the most peers that may be connected to the store at a time, next
    -- to the peers that it connects to
    maxInbound :: !Int,
    -- | on Bitcoin, the encrypted transport of BIP 324, both ways
    v2Transport :: !Bool
  }

-- | Serve nothing, accept no connection, no encrypted transport.
noPeering :: Peering
noPeering = Peering {serve = False, listen = [], maxInbound = 0, v2Transport = False}

-- | What exists only once the node runs: the node is made with the
-- application, and the block store and the member of the fleet after it.
data Late = Late
  { chain :: !Chain,
    block :: !BlockStore,
    member :: !(Maybe Member)
  }

-- | What the application of a store reads.
data Serving = Serving
  { net :: !Network,
    db :: !DatabaseReader,
    late :: !(TVar (Maybe Late)),
    recent :: !(TVar Recent),
    -- | whether the store has left its initial block download, which it
    -- never goes back to, as Bitcoin Core latches it
    caughtUp :: !(IORef Bool),
    -- | the transactions of peers offered again to the pool now, at most
    -- @retryMost@
    retrying :: !(TVar Int)
  }

-- | The most transactions of peers offered again at once, until the pool
-- says or a minute passes: the orphans that Bitcoin Core keeps
-- (@DEFAULT_MAX_ORPHAN_TRANSACTIONS@). One past them is left to the
-- path into the pool ("Haskoin.Store.Ingest"), which asks for it again.
retryMost :: Int
retryMost = 100

-- | The transactions that entered the pool since the store started, by
-- id and by the id of the witness form, the oldest dropped past @recentMax@ (50,000).
data Recent = Recent
  { byId :: !(Map TxHash Tx),
    byWitness :: !(Map TxHash TxHash),
    order :: !(Seq TxHash)
  }

-- | No transaction.
emptyRecent :: Recent
emptyRecent = Recent {byId = Map.empty, byWitness = Map.empty, order = Seq.empty}

-- | The most transactions kept: a few blocks' worth, which is what the
-- rebuilding of a compact block needs, in some tens of megabytes.
recentMax :: Int
recentMax = 50000

-- | Keep a transaction, dropping the oldest past @recentMax@.
addRecent :: Tx -> Recent -> Recent
addRecent tx r
  | Map.member h r.byId = r
  | otherwise = trim r {byId = Map.insert h tx r.byId, byWitness = Map.insert w h r.byWitness, order = r.order |> h}
  where
    h = txHash tx
    w = txWitnessHash tx
    trim x
      | Seq.length x.order <= recentMax = x
      | otherwise = case Seq.viewl x.order of
          old Seq.:< rest ->
            let gone = Map.lookup old x.byId
             in trim
                  x
                    { byId = Map.delete old x.byId,
                      byWitness = maybe x.byWitness (\t -> Map.delete (txWitnessHash t) x.byWitness) gone,
                      order = rest
                    }
          Seq.EmptyL -> x

-- | A transaction kept, by its id or by the id of its witness form.
findRecent :: TxHash -> Recent -> Maybe Tx
findRecent h r = case Map.lookup h r.byId of
  Just tx -> Just tx
  Nothing -> Map.lookup h r.byWitness >>= (`Map.lookup` r.byId)

-- | Every transaction kept.
recentTxs :: Recent -> [Tx]
recentTxs r = Map.elems r.byId

-- | The state of the application of a store, before the node runs.
newServing :: Network -> DatabaseReader -> IO Serving
newServing net db = do
  late <- newTVarIO Nothing
  recent <- newTVarIO emptyRecent
  caughtUp <- newIORef False
  retrying <- newTVarIO 0
  return Serving {net, db, late, recent, caughtUp, retrying}

-- | The service bits of a store: every block, and its witness data on a
-- network with SegWit.
servedBits :: Network -> Word64
servedBits net
  | net.segWit = nodeNetwork .|. nodeWitness
  | otherwise = nodeNetwork

-- | The verdict of the reference node on a block, from what the block
-- store did with it. A block that the store does not take now, because
-- it is not the next one of its chain, is as one that the node had: no
-- fault of the peer, and the block download of the store fetches it in
-- its turn if it is on the chain that the store follows.
blockVerdict :: Offer -> P.BlockVerdict n
blockVerdict = \case
  Taken -> P.BlockAccepted
  Had -> P.BlockDuplicate
  NotNow -> P.BlockDuplicate
  NoHeader -> P.BlockMissingParent
  Refused rules reason -> P.BlockInvalid rules reason

-- | The verdict of the reference node on a transaction that a peer sent,
-- from what the pool of the fleet said of it. 'Haskoin.Store.Ingest.Again', the store could
-- not say yet (it is not in sync), is as a transaction that the node has:
-- no fault of the peer, and not asked for again soon.
txVerdict :: Bool -> (I.Verdict TxHash, Maybe TxRefusal) -> P.TxVerdict n
txVerdict known = \case
  _ | known -> P.TxAlreadyKnown
  (I.Settled, _) -> P.TxAcceptedToMempool
  (I.Orphan _, _) -> P.TxOrphan
  (I.Again, _) -> P.TxAlreadyKnown
  (_, Just r) -> case r.kind of
    TxBreaksRules -> P.TxConsensusInvalid r.reason
    TxNotRelayed -> P.TxPolicyReject r.reason
    TxMissingCoins -> P.TxOrphan
    TxNotJudged -> P.TxAlreadyKnown
  (I.Forged, Nothing) -> P.TxConsensusInvalid "mandatory-script-verify-flag-failed"
  (I.Unverified, Nothing) -> P.TxPolicyReject "unverified"

-- | The application of a store ("Haskoin.Store.Peer"): before the block
-- store runs it serves the blocks of the database and takes nothing.
storeApplication :: Serving -> ApplicationFor
storeApplication s = ApplicationFor (const app)
  where
    app :: Application n
    app =
      Application
        { serves = servedBits s.net,
          tip = tipHash,
          initialBlockDownload = ibd,
          blockStatus = status,
          blockBytes = getRawBlock s.db,
          acceptBlock = \b ->
            readTVarIO s.late >>= \case
              Nothing -> return P.BlockDuplicate
              Just l -> blockVerdict <$> blockStoreOffer b l.block,
          acceptTx = acceptTx,
          transaction = transaction,
          knownTx = knownTx,
          mempool = recentTxs <$> readTVarIO s.recent,
          feeRate = feeRate,
          -- the least fee rate that the mempool takes now, as a full
          -- mempool raises it (@GetMinFee@): 0 while it has room. The node
          -- raises it to the relay minimum of the reference node for its
          -- @feefilter@. At 1000 the node rounded it up to 1071 one time in
          -- three on Bitcoin Cash, and Bitcoin Cash Node then announced the
          -- transactions that pay the minimum to the store neither as they
          -- came nor in its answer to @mempool@. A full pool of the keeper
          -- is not told: the filter is lower than it could be, and the
          -- store is told of transactions that it refuses, never kept from
          -- one that it takes
          minFeeRate = return 0,
          compactBlock = \h ->
            getRawBlock s.db h >>= \case
              Nothing -> return Nothing
              Just bytes -> return $ do
                blk <- decodeBlock s.net bytes
                -- the nonce only has to differ from block to block
                Just (compactBlock kind (fromIntegral blk.header.nonce) blk),
          reconstruct = \cb -> do
            pool <- recentTxs <$> readTVarIO s.recent
            return (rebuild kind pool cb),
          complete = \cb sent -> do
            pool <- recentTxs <$> readTVarIO s.recent
            return (fill kind pool cb sent)
        }
    kind = shortIdKind s.net
    genesis = headerHash s.net.genesisHeader
    -- the best block of the database, if the node has its header: after
    -- a purge of the headers of the node it may not yet
    tipHash =
      readTVarIO s.late >>= \case
        Nothing -> return genesis
        Just l ->
          Q.getBestBlock s.db >>= \case
            Nothing -> return genesis
            Just h -> maybe genesis (const h) <$> chainGetBlock l.chain h
    -- Bitcoin Core: in its initial download while its tip is more than a
    -- day old (@DEFAULT_MAX_TIP_AGE@), and never again once out of it
    ibd = do
      done <- readIORef s.caughtUp
      if done
        then return False
        else do
          h <- tipHash
          now <- round <$> getPOSIXTime :: IO Word64
          readTVarIO s.late >>= \case
            Nothing -> return True
            Just l ->
              chainGetBlock l.chain h >>= \case
                Just n | fromIntegral n.header.timestamp + 24 * 3600 >= now -> do
                  atomicModifyIORef' s.caughtUp (const (True, ()))
                  return False
                _ -> return True
    status h =
      getBlockFileVal s.db h >>= \case
        Just _ -> return P.HaveData
        _ ->
          readTVarIO s.late >>= \case
            Nothing -> return P.HeaderOnly
            Just l -> do
              bad <- chainIsInvalid l.chain h
              return (if bad then P.Invalid else P.HeaderOnly)
    acceptTx :: Tx -> IO (P.TxVerdict m)
    acceptTx tx =
      readTVarIO s.late >>= \case
        Just Late {member = Just m} -> do
          known <- (== Just [True]) <$> memberSettled m [txHash tx]
          if known
            then return P.TxAlreadyKnown
            else do
              now <- round <$> getPOSIXTime
              (verdict, _, refusal) <- memberOfferJudged m False now tx
              case verdict of
                I.Settled -> atomically (modifyTVar' s.recent (addRecent tx))
                -- the pool cannot say now (the keeper follows a block,
                -- or none keeps the pool for a moment), or a parent is
                -- missing: the transaction is offered again until the
                -- pool says, for a minute at most. The machine of the
                -- connection gives an orphan once and asks for its
                -- parents; it does not give the orphan again when they
                -- come, which the orphanage of the nodes does
                I.Again -> retry m tx
                I.Orphan _ -> retry m tx
                _ -> return ()
              return (txVerdict False (verdict, refusal))
        -- with no fleet the store has no mempool to put it in
        _ -> return P.TxAlreadyKnown
    retry m tx = do
      room <- atomically $ do
        n <- readTVar s.retrying
        if n < retryMost then True <$ writeTVar s.retrying (n + 1) else return False
      when room . void . forkIO $
        offerAgain m tx (120 :: Int) `finally` atomically (modifyTVar' s.retrying (subtract 1))
    offerAgain m tx tries = when (tries > 0) $ do
      threadDelay 500000
      now <- round <$> getPOSIXTime
      (verdict, _, _) <- memberOfferJudged m False now tx `catchAny` \_ -> return (I.Again, mempty, Nothing)
      case verdict of
        I.Settled -> atomically (modifyTVar' s.recent (addRecent tx))
        I.Again -> offerAgain m tx (tries - 1)
        I.Orphan _ -> offerAgain m tx (tries - 1)
        _ -> return ()
    transaction h =
      findRecent h <$> readTVarIO s.recent >>= \case
        Just tx -> return (Just tx)
        Nothing -> fmap (.tx) <$> poolBody h
    knownTx h =
      isJust . findRecent h <$> readTVarIO s.recent >>= \case
        True -> return True
        False ->
          readTVarIO s.late >>= \case
            Just Late {member = Just m} ->
              memberSettled m [h] >>= \case
                Just [True] -> return True
                _ -> isJust <$> Q.getTxData s.db h
            _ -> isJust <$> Q.getTxData s.db h
    poolBody h =
      readTVarIO s.late >>= \case
        Just Late {member = Just m} ->
          memberPoolBody m h <&> \case
            Right td -> td
            -- the tip kept moving under the read: the peer is told that
            -- the store does not have the transaction now, and may ask
            -- again
            Left TipMoved -> Nothing
        _ -> return Nothing
    feeRate h = fmap rate <$> poolBody h
    -- satoshi per 1000 virtual bytes, as the nodes count the fee rate
    rate td =
      let paid = sum (map (.value) (IntMap.elems td.prevs))
          out = sum (map (.value) td.tx.outputs)
          fee = if paid > out then paid - out else 0
          size = max 1 (fromIntegral (txVirtualSize td.tx)) :: Word64
       in fee * 1000 `div` size

-- | The size of a transaction as the fee rate counts it: its weight over
-- four, rounded up, where the witness counts a quarter.
txVirtualSize :: Tx -> Int
txVirtualSize tx =
  let whole = Bytes.length (encode tx)
      bare = Bytes.length (encode tx {witness = []})
   in (3 * bare + whole + 3) `div` 4

-- | Tell the node of every transaction that enters the pool of the fleet,
-- so that it announces them to its peers, and keep each in t'Recent'. Runs
-- for as long as the store, on the events that the store tells its
-- clients ('Haskoin.Store.Manager.withStore').
relayPool :: Serving -> Node -> Inbox StoreEvent -> IO ()
relayPool s node events =
  loopForever $
    receive events >>= \case
        StoreMempoolNew h ->
          readTVarIO s.late >>= \case
            Just Late {member = Just m} ->
              memberPoolBody m h >>= \case
                Right found ->
                  forM_ found $ \td -> do
                    atomically (modifyTVar' s.recent (addRecent td.tx))
                    nodeTxAccepted node td.tx
                -- the tip kept moving under the read, as in a
                -- reorganisation: the transaction is not announced; the
                -- thread goes on, for it runs as long as the store
                Left TipMoved -> return ()
            _ -> return ()
        _ -> return ()
