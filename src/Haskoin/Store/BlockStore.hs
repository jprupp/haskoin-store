{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE RecordWildCards #-}
{-# OPTIONS_GHC -Wno-ambiguous-fields #-}

-- |
-- Module      : Haskoin.Store.BlockStore
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The block store process downloads blocks and transactions from peers and
-- imports them into the database.
--
-- = Blocks
--
-- When the best header of the node is ahead of the best block in the database,
-- the block store picks one online peer as its syncing peer and asks it for
-- blocks in batches of @blockWindow@. Only a peer that has announced the next
-- block is picked (@Known@): the peers that have are pinged, and the first to
-- answer is the one, or a late one if none answers within 'blockPing'. Each
-- block is imported as soon as it arrives. If the best block of the database is no longer in the main chain of
-- headers, blocks are reverted until it is. A syncing peer that delivers
-- nothing for a few of its recent gaps between blocks, at least two seconds
-- and at most 'blockStall', is passed over: another is found the same way and
-- asked for the same blocks, and whichever delivers first is taken. A peer that sends a
-- block that it was not asked for, cannot find a block, or still owes blocks
-- after 'peerTimeout' is disconnected. The state of the download, and every rule
-- about it, is the pure state machine of "Haskoin.Store.BlockStore.Sync";
-- this module carries out what its transitions decide.
--
-- = Validation
--
-- A store is a full node: each block is validated before it changes the
-- database ('Haskoin.Store.Logic.acceptBlock', @docs\/validation.md@),
-- and the chain that the block store follows is the best chain of headers
-- with no block that failed: the best header of the node, which keeps the
-- marks of the blocks that the store refused
-- ("Haskoin.Store.Validate.Chain", 'Haskoin.Node.chainMarkInvalid'). A
-- block that fails writes nothing. What happens next depends on its class
-- ('Haskoin.Store.Validate.blockRefusal'), as in the nodes:
--
-- * it breaks a rule: it is marked invalid for good, the peer that sent
--   it is disconnected, and the store goes to the best tip that is left,
--   back to the branch that it came from if that has the most work;
-- * what came is not what its header commits to: the peer is
--   disconnected, and the block is asked for again from another;
-- * the refusal is the store's own, about its coin set: the block store
--   stops, since no block can fix that.
--
-- A block that the store has in its own block files, one of a branch that
-- it left and goes back to, is read from there and not asked of a peer
-- (@connectStored@). It is validated again like any other.
--
-- = Transactions
--
-- The block store has nothing to do with the transactions that peers
-- announce and send: their way into the pool that the fleet shares is a
-- machine of its own, "Haskoin.Store.Ingest", run by
-- "Haskoin.Store.Ingest.Run". It was here once, as a queue, a set of
-- requests and a question to the peers at the start, each of which lost
-- transactions in its own way. The database holds the chain alone.
--
-- = Feeding the block store
--
-- The block store does not listen to the node by itself.
-- "Haskoin.Store.Manager" forwards node events to it with the
-- @blockStore*@ functions of this module.
--
-- = Why it works this way
--
-- * __Blocks come from one peer at a time.__ Blocks must be imported in order,
--   so downloading from several peers at once would only buffer blocks that cannot
--   be imported yet. One syncing peer, kept busy with a sliding window of
--   requests, uses the network well without unbounded buffering.
--
-- * __The window refills early.__ The next batch is requested when fewer than a
--   quarter of the window are still outstanding, so the peer never sits idle
--   while the store imports, and the backlog never grows much beyond one window.
--
-- * __Mempool sync waits for the tip.__ Unconfirmed transactions only make sense
--   against the current chain, so they are requested once the database is in
--   sync.
module Haskoin.Store.BlockStore
  ( -- * Block Store
    BlockStore,
    BlockStoreConfig (..),
    withBlockStore,
    blockStorePeerConnect,
    blockStorePeerConnectSTM,
    blockStorePeerDisconnect,
    blockStorePeerDisconnectSTM,
    blockStoreHead,
    blockStoreHeadSTM,
    blockStoreBlock,
    blockStoreBlockSTM,
    blockStoreNotFound,
    blockStoreNotFoundSTM,
    blockStoreAnnounced,
    blockStoreAnnouncedSTM,
    Offer (..),
    blockStoreOffer,
    blockStorePong,
    blockStorePongSTM,
    needsMoreBlocks,
    blockStoreConsensus,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (Async, async, cancel, link, poll, withAsync)
import Control.Concurrent.STM
  ( STM,
    TVar,
    atomically,
    swapTVar,
    writeTVar,
    modifyTVar',
    newTVarIO,
    readTVar,
    readTVarIO,
    stateTVar,
  )
import Control.Exception (Exception, SomeException, finally, throwIO, try)
import Data.Serialize (decode)
import Control.Monad
  ( filterM,
    forM,
    forM_,
    unless,
    void,
    when,
    (>=>),
  )
import Data.ByteString qualified as B
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.Maybe
  ( catMaybes,
    fromMaybe,
    isJust,
    isNothing,
  )
import Data.Serialize (encode)
import Haskoin.Store.Consensus (Consensus (..))
import Haskoin.Store.Consensus qualified as Consensus
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Validate
  ( BlockClass (..),
    BlockRefused (..),
    Refusal (..),
    Source (..),
    Totals (..),
    Validation,
    Work (..),
    blockRefusal,
    readTotals,
  )
import Haskoin.Store.Validate.Chain
  ( ValidChain,
    markInvalid,
    onValidChain,
    validBest,
  )
import Haskoin.Validation (InvalidBlock (..), ValidationLevel (..))
import Data.String (fromString)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock
  ( NominalDiffTime,
    UTCTime,
    getCurrentTime,
  )
import Data.Time.Clock.POSIX
  ( getPOSIXTime,
    posixSecondsToUTCTime,
  )
import Data.Time.Format
  ( defaultTimeLocale,
    formatTime,
  )
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin
  ( Block (..),
    BlockHash (..),
    BlockHeader (..),
    BlockHeight,
    BlockNode (..),
    GetData (..),
    InvType (..),
    InvVector (..),
    Message (..),
    Network (..),
    Ping (..),
    Version (..),
    blockHashToHex,
    headerHash,
  )
import Haskoin.Node
  ( Chain,
    OnlinePeer (..),
    Owner,
    Peer (..),
    PeerMgr,
    chainGetAncestor,
    chainGetAncestorEither,
    chainGetBest,
    chainGetBlock,
    chainGetParents,
    getOnlinePeer,
    getPeers,
    killPeer,
    newOwner,
    releasePeer,
    reservePeer,
    sendMessage,
  )
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.BlockStore.Sync
  ( Accept (..),
    Sync,
    needsMoreBlocks,
  )
import Haskoin.Store.BlockStore.Sync qualified as Sync
import Haskoin.Store.Common (StoreEvent (..), loopForever)
import Haskoin.Store.Data
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.Database.Writer
  ( BatchReport (..),
    BlockTimes (..),
    Writer,
    runWriterReport,
  )
import Haskoin.Store.Database.Writer qualified as W
import Haskoin.Store.Settled.Fold (generationsOnDrive, manifestOf, removeGeneration, settleStart)
import Haskoin.Store.TipLayer.Fold
  ( FoldFailed (..),
    FoldPlan (..),
    finishFold,
    finishJoin,
    joinDue,
    prepareJoin,
    SettledConfig (..),
    foldDue,
    prepareFold,
  )
import Haskoin.Store.Settled.Build.Drive (readDecoded)
import Haskoin.Store.Settled.Files.Manifest (decodeManifest)
import Haskoin.Store.Settled.Generations (forgetGeneration, generationAt)
import Haskoin.Store.Settled.Read (Generation (..))
import Haskoin.Store.TipLayer.Start (takeOver)
import Haskoin.Store.Logic
  ( ImportException (..),
    acceptBlock,
    disconnectBlock,
    importBlock,
    initBest,
    revertBlock,
  )
import NQE
  ( InChan,
    Listen,
    Mailbox,
    Publisher,
    inboxToMailbox,
    newInbox,
    publish,
    query,
    receive,
    send,
    sendSTM,
  )
import System.Metrics.StatsD
import System.Random (randomIO, randomRIO)

-- | Messages handled by the block store process.
data BlockStoreMessage
  = -- | the node has a new best header
    BlockNewBest !BlockNode
  | -- | a peer connected
    BlockPeerConnect !Peer
  | -- | a peer disconnected
    BlockPeerDisconnect !Peer
  | -- | a peer sent a block
    BlockReceived !Peer !Block
  | -- | a peer could not find blocks
    BlockNotFound !Peer ![BlockHash]
  | -- | a peer announced blocks: the last header of those it sent, or the
    -- blocks of an inventory
    BlockAnnounced !Peer ![BlockHash]
  | -- | a peer answered a ping with a nonce
    BlockPong !Peer !Word64
  | -- | clock tick for housekeeping; reply when done
    BlockPing !(Listen ())
  | -- | the node offers a block that a peer sent to its protocol machine
    -- ('blockStoreOffer'); reply with what became of it
    BlockOffered !Block !(Listen Offer)

-- | What the block store did with a block that the node offered
-- ('blockStoreOffer'): what the node turns into the verdict of the
-- reference node ("Haskoin.Store.Peer").
data Offer
  = -- | it was the next block of the chain that the store follows: it
    -- passed validation and is the new best block
    Taken
  | -- | the store has it in its block files already
    Had
  | -- | the node has no header for it
    NoHeader
  | -- | it is not the next block of the chain that the store follows, or
    -- the store waits for headers (@awaitsHeaders@): the block download of
    -- the store fetches it in its order, if it is on that chain
    NotNow
  | -- | it failed validation, with the reject string of the node: 'True'
    -- when it breaks a rule, and was marked invalid; 'False' when it is
    -- not what its header commits to, which may be the fault of the relay
    Refused !Bool !Text
  deriving (Eq, Show)

-- | Fatal errors of the block store.
data BlockException
  = -- | the header of a block in the database is not known to the node
    BlockNotInChain !BlockHash
  | -- | the database has no best block
    Uninitialized
  | -- | the database is inconsistent
    CorruptDatabase
  | -- | the node has no header at this height below this block
    AncestorNotInChain !BlockHeight !BlockHash
  deriving (Show, Eq, Ord, Exception)

-- | Block store process state.
data BlockStore = BlockStore
  { -- | mailbox of the process
    mailbox :: !(Mailbox BlockStoreMessage),
    -- | configuration
    config :: !BlockStoreConfig,
    -- | state of the block download ("Haskoin.Store.BlockStore.Sync")
    sync :: !(TVar (Sync Peer)),
    -- | StatsD metrics, if enabled
    metrics :: !(Maybe StoreMetrics),
    -- | what each peer said that it has, by its label: a peer is asked
    -- only for blocks that it announced
    knows :: !(TVar (HashMap Text Known)),
    -- | who reserves the syncing peer, so that no one else releases it
    owner :: !Owner,
    -- | tip layer: whether the chain that is followed left the block of
    -- the fold height, a reorganisation that the store refuses
    -- ('awaitsHeaders'), so that it is told once
    belowFold :: !(TVar Bool),
    -- | tip layer: the part of a fold or of a join that runs beside the
    -- block store, if one runs ('foldIfDue')
    folding :: !(TVar (Maybe Pending)),
    -- | whether the store refused a block for breaking a rule of the
    -- chain, and connected no block since that got every check: the
    -- @consensus@ section of @\/health@ ("Haskoin.Store.Consensus"), as
    -- the database keeps it, which is written first on each change
    consensus :: !(TVar Consensus)
  }

-- | Tip layer: what runs beside the block store and makes the next
-- generation of the settled files: the files and the plan of a fold, or
-- the new base of a join. One at a time: both make the next generation.
data Pending
  = Folding !(Async FoldPlan)
  | Joining !(Async (SettledVal, SettledVal))

-- | The thread of what runs beside the block store.
pendingThread :: Pending -> Async ()
pendingThread = \case
  Folding a -> void a
  Joining a -> void a

-- | The blocks that a peer said it has. A peer is asked for a block only
-- if it has announced it, or a block that comes after it: one that is
-- asked for a block that it does not have yet answers nothing, or that it
-- cannot find it, and the block arrives a stall later from another.
data Known = Known
  { -- | the height that it gave when it connected: it is taken to have
    -- the blocks of the main chain up to there
    height :: !BlockHeight,
    -- | the block with the most work of those it announced since, with
    -- the headers that it sent or in an inventory: it has that block and
    -- those before it
    tip :: !(Maybe BlockNode)
  }

-- | StatsD metrics of the block store.
data StoreMetrics = StoreMetrics
  { -- | height of the best block (@store.blocks@)
    blocks :: !StatGauge,
    -- | height of the best header (@store.headers@)
    headers :: !StatGauge,
    -- | online peers (@store.peers@)
    peers :: !StatGauge,
    -- | milliseconds to import a block (@store.block@)
    block :: !StatTiming,
    -- | milliseconds of each stage of the import of a block
    -- ('Haskoin.Store.Logic.importBlock'): working out what it
    -- needs of the block (@store.block_prepare@)
    blockPrepare :: !StatTiming,
    -- | reading ahead what the rules will read (@store.block_prefetch@)
    blockPrefetch :: !StatTiming,
    -- | of the read ahead, each kind of key
    -- ('Haskoin.Store.Database.Writer.ReadTimes'): the unspent outputs
    -- that the block spends (@store.block_read_unspents@)
    blockReadUnspents :: !StatTiming,
    -- | the groups of spenders of those outputs
    -- (@store.block_read_spenders@): zero, as a block reads none
    blockReadSpenders :: !StatTiming,
    -- | the balances of the addresses of the block
    -- (@store.block_read_balances@): zero, as a block reads none
    blockReadBalances :: !StatTiming,
    -- | the rules, in memory (@store.block_apply@)
    blockApply :: !StatTiming,
    -- | writing the batch to RocksDB (@store.block_write@)
    blockWrite :: !StatTiming,
    -- | validating the block, its scripts too (@store.block_validate@),
    -- and of that the scripts alone (@store.block_scripts@)
    blockValidate :: !StatTiming,
    blockScripts :: !StatTiming,
    -- | scripts of inputs run for blocks (@store.scripts_run@), and inputs
    -- whose scripts the script cache spared (@store.scripts_cached@)
    scriptsRun :: !StatCounter,
    scriptsCached :: !StatCounter,
    -- | blocks refused by validation (@store.blocks_refused@)
    blocksRefused :: !StatCounter,
    -- | the same times of the latest block, as gauges that keep their value
    -- until the next block (@store.last_block_ms@, @store.last_block_prepare_ms@,
    -- @store.last_block_prefetch_ms@, @store.last_block_apply_ms@ and
    -- @store.last_block_write_ms@): a timing has a value only in the second of
    -- its block, so a chart that averages seconds shows it smaller the more it
    -- is zoomed out; a gauge shows the time of the latest block at any zoom
    lastBlock :: !StatGauge,
    lastPrepare :: !StatGauge,
    lastPrefetch :: !StatGauge,
    lastApply :: !StatGauge,
    lastWrite :: !StatGauge
  }

-- | Register the block store metrics, if StatsD is configured, with their current values.
newStoreMetrics :: BlockStoreConfig -> IO (Maybe StoreMetrics)
newStoreMetrics cfg =
  forM cfg.stats $ \s -> do
    b <-
      Q.getBestBlock cfg.db >>= \case
        Nothing -> return 0
        Just h -> maybe 0 (.height) <$> Q.getBlock cfg.db h
    h <- chainGetBest cfg.chain
    p <- getPeers cfg.peerMgr
    blocks <- g s "blocks" (fromIntegral b)
    headers <- g s "headers" (fromIntegral h.height)
    peers <- g s "peers" (length p)
    block <- t s "block"
    blockPrepare <- t s "block_prepare"
    blockPrefetch <- t s "block_prefetch"
    blockReadUnspents <- t s "block_read_unspents"
    blockReadSpenders <- t s "block_read_spenders"
    blockReadBalances <- t s "block_read_balances"
    blockApply <- t s "block_apply"
    blockWrite <- t s "block_write"
    blockValidate <- t s "block_validate"
    blockScripts <- t s "block_scripts"
    scriptsRun <- newStatCounter s "store.scripts_run" 1
    scriptsCached <- newStatCounter s "store.scripts_cached" 1
    blocksRefused <- newStatCounter s "store.blocks_refused" 1
    lastBlock <- g s "last_block_ms" 0
    lastPrepare <- g s "last_block_prepare_ms" 0
    lastPrefetch <- g s "last_block_prefetch_ms" 0
    lastApply <- g s "last_block_apply_ms" 0
    lastWrite <- g s "last_block_write_ms" 0
    return StoreMetrics {..}
  where
    g s x = newStatGauge s ("store." <> x)
    -- every sample is sent: there is one a block. The timing of a block
    -- was made with a rate of 0 until version 1.15.1, which sends none,
    -- so it never reached the StatsD server
    t s x = newStatTiming s ("store." <> x) 1

-- | Update the gauge of the best block height.
setStoreHeight :: BlockStore -> IO ()
setStoreHeight self =
  forM_ self.metrics $ \m ->
    getBestBlock self >>= mapM_ (getBlock self >=> mapM_ (setGauge m.blocks . fromIntegral . (.height)))

-- | Update the gauge of the best header height.
setHeadersHeight :: BlockStore -> IO ()
setHeadersHeight self =
  forM_ self.metrics $ \m -> do
    n <- chainGetBest self.config.chain
    setGauge m.headers (fromIntegral n.height)

-- | Update the gauge of online peers.
setPeersConnected :: BlockStore -> IO ()
setPeersConnected self =
  forM_ self.metrics $ \m -> do
    p <- getPeers self.config.peerMgr
    setGauge m.peers (length p)

-- | Record how long a successful block import took.
withBlockTiming :: BlockStore -> IO (Either l r) -> IO (Either l r)
withBlockTiming self go = do
  case self.metrics of
    Just m -> do
      start <- round . (* 1000) <$> getPOSIXTime
      go >>= \case
        Right x -> do
          end <- round . (* 1000) <$> getPOSIXTime
          addTiming m.block (end - start)
          setGauge m.lastBlock (end - start)
          return (Right x)
        Left y -> return (Left y)
    Nothing -> go

-- | Configuration for a block store.
data BlockStoreConfig = BlockStoreConfig
  { -- | peer manager from running node
    peerMgr :: !PeerMgr,
    -- | chain from a running node
    chain :: !Chain,
    -- | listener for store events
    pub :: !(Publisher StoreEvent),
    -- | RocksDB database handle
    db :: !DatabaseReader,
    -- | network constants
    net :: !Network,
    -- | what to do with the best block right after it changes, and when the
    -- store starts, before anything else is written to the database: a
    -- member of a fleet takes a view of the database for the block here
    -- ('Haskoin.Store.Fleet.Member.noteBest')
    onBest :: !(BlockHash -> IO ()),
    -- | blocks to request from the syncing peer in one batch
    blockWindow :: !Int,
    -- | disconnect syncing peer if inactive for this long
    peerTimeout :: !NominalDiffTime,
    -- | the longest that the syncing peer may deliver nothing before another
    -- peer is asked for its blocks; a quick peer is given less, a few of its
    -- recent gaps between blocks ("Haskoin.Store.BlockStore.Sync")
    blockStall :: !NominalDiffTime,
    -- | a peer is asked for blocks if it answers a ping within this long,
    -- or if none does ("Haskoin.Store.BlockStore.Sync")
    blockPing :: !NominalDiffTime,
    -- | StatsD client, if metrics are enabled
    stats :: !(Maybe Stats),
    -- | the validation of blocks, and the chain of the blocks that passed
    -- it ("Haskoin.Store.Validate", "Haskoin.Store.Validate.Chain").
    -- 'Nothing' imports whatever a peer sends, without a check: for a
    -- benchmark or a test on a chain of made-up blocks, never for a store
    validation :: !(Maybe (Validation, ValidChain)),
    -- | whether a peer is the node of the operator through its RPC, whose
    -- blocks are stored on its word, with only what storing them needs
    -- ('Haskoin.Store.Validate.FromOwnNode'); every other block is
    -- validated
    trusted :: !(Peer -> Bool),
    -- | the settled files, for a store that has them: a database that a
    -- bootstrap filled is taken over from its hand-over in their folder
    -- ("Haskoin.Store.TipLayer.Start"), and the tip layer is folded into
    -- them by the depth and the interval of the configuration
    settled :: !(Maybe SettledConfig),
    -- | the height of the tip of the fleet, if the store is a member of
    -- one that has a tip: a fold moves no block that a view of the fleet
    -- can be of ("Haskoin.Store.TipLayer.Fold")
    fleetHeight :: !(IO (Maybe BlockHeight)),
    -- | of the generations of the settled files that have files, given
    -- the current one, those that no view names any more
    -- ('Haskoin.Store.Database.Views.retiredGenerations'): their files
    -- are deleted
    retired :: !(Word64 -> Set.Set Word64 -> IO (Set.Set Word64)),
    -- | log messages here
    logger :: !Logger
  }

-- | Log a message with the logger of the block store.
logDebug, logInfo, logWarn, logError :: BlockStore -> Text -> IO ()
logDebug self = logAt LevelDebug self.config.logger
logInfo self = logAt LevelInfo self.config.logger
logWarn self = logAt LevelWarn self.config.logger
logError self = logAt LevelError self.config.logger

-- | Run an import against the database, returning the import error if it fails.
runImport :: BlockStore -> Network -> (Writer -> IO a) -> IO (Either ImportException a)
runImport self net f = do
  r <- try $ runWriterReport net self.config.db self.config.logger f
  forM_ r $ \(_, report) ->
    forM_
      self.metrics
      ( \m ->
          -- only a batch that imported a block has these
          forM_ report.block $ \t -> do
            addTiming m.blockPrepare (milliseconds t.prepare)
            addTiming m.blockPrefetch (milliseconds t.prefetch)
            addTiming m.blockReadUnspents (milliseconds t.reads.unspentReads)
            addTiming m.blockReadSpenders (milliseconds t.reads.spenderReads)
            addTiming m.blockReadBalances (milliseconds t.reads.balanceReads)
            addTiming m.blockApply (milliseconds t.apply)
            addTiming m.blockWrite (milliseconds t.write)
            setGauge m.lastPrepare (milliseconds t.prepare)
            setGauge m.lastPrefetch (milliseconds t.prefetch)
            setGauge m.lastApply (milliseconds t.apply)
            setGauge m.lastWrite (milliseconds t.write)
      )
  return (fst <$> r)
  where
    milliseconds :: Double -> Int
    milliseconds = round . (* 1000)

-- | Run an import, then publish the new best block if there is one.
runImportNotify ::
  BlockStore -> Maybe BlockHash -> (Writer -> IO a) -> IO (Either ImportException a)
runImportNotify self block f = do
  net <- getNetwork self
  runImport self net f >>= \case
    Left e -> return (Left e)
    Right x -> do
      let l = self.config.pub
      forM_ block $ \h -> do
        -- before the event, so that whoever hears of the block finds what
        -- was done for it
        self.config.onBest h
        publish (StoreBestBlock h) l
      return (Right x)

-- | Run a database query from the block store.
-- | Best block in the database.
getBestBlock :: BlockStore -> IO (Maybe BlockHash)
getBestBlock self = Q.getBestBlock self.config.db

-- | Data of a block in the database.
getBlock :: BlockStore -> BlockHash -> IO (Maybe BlockData)
getBlock self = Q.getBlock self.config.db

-- | Network of the block store.
getNetwork :: BlockStore -> IO Network
getNetwork self = return self.config.net

-- | Run block store process.
withBlockStore ::
  BlockStoreConfig ->
  (BlockStore -> IO a) ->
  IO a
withBlockStore cfg action = do
  pb <- newTVarIO . Sync.idle =<< getCurrentTime
  inbox <- newInbox
  metrics <- newStoreMetrics cfg
  owner <- (newOwner "block store")
  knows <- newTVarIO HashMap.empty
  belowFold <- newTVarIO False
  folding <- newTVarIO Nothing
  -- a refusal that was not cleared fails the health from the start, as
  -- it did before the store stopped ("Haskoin.Store.Consensus")
  consensus <- newTVarIO =<< Consensus.loadConsensus cfg.db.db
  let r =
        BlockStore
          { mailbox = inboxToMailbox inbox,
            config = cfg,
            sync = pb,
            metrics = metrics,
            knows = knows,
            owner = owner,
            belowFold = belowFold,
            folding = folding,
            consensus
          }
  withAsync ((go r inbox)) $ \a -> do
    link a
    -- a fold that runs beside the block store stops with it: the next
    -- start undoes what its files got
    action r `finally` (readTVarIO folding >>= mapM_ (cancel . pendingThread))
  where
    go self inbox = do
      ini
      run
      where
        ini = do
          net <- getNetwork self
          -- tip layer: a database that a bootstrap filled is taken over at
          -- its end height, in place of the import of the genesis block
          runImport self net (\wr -> forM_ cfg.settled (takeOver wr . (.folder)) >> initBest wr) >>= \case
            Left e -> do
              logError self $
                "Could not initialize: " <> cs (show e)
              throwIO e
            Right () -> do
              settleFiles self
              getBestBlock self >>= mapM_ cfg.onBest
        run =
          withAsync (pingMe (inboxToMailbox inbox)) $ \a ->
            link a >> runBlockStoreLoop self inbox

-- | Handle messages forever.
runBlockStoreLoop :: (InChan mbox) => BlockStore -> mbox BlockStoreMessage -> IO b
runBlockStoreLoop self inbox =
  loopForever $ do
    logDebug self "Waiting for new event..."
    msg <- receive inbox
    processBlockStoreMessage self msg

-- | Whether the best block in the database is the best header of the node. If
-- so, release the syncing peer.
isInSync :: BlockStore -> IO Bool
isInSync self =
  getBestBlock self >>= \case
    Nothing -> do
      logError self "Block database uninitialized"
      throwIO Uninitialized
    Just bb -> do
      cb <- followed self
      if headerHash cb.header == bb
        then clearSyncingState self >> return True
        else return False

-- | The tip that the block store syncs to: the best chain of headers with
-- no block that failed validation
-- ('Haskoin.Store.Validate.Chain.validBest'), or the best header of the
-- node for a store that does not validate.
followed :: BlockStore -> IO BlockNode
followed self = case self.config.validation of
  Just (_, vc) -> validBest vc
  Nothing -> chainGetBest self.config.chain

-- | Whether a block is on the chain of the tip that is 'followed'.
onTarget :: BlockStore -> BlockHash -> IO Bool
onTarget self h = case self.config.validation of
  Just (_, vc) -> onValidChain vc h
  Nothing -> do
    top <- chainGetBest self.config.chain
    chainGetBlock self.config.chain h >>= \case
      Nothing -> return False
      Just bn -> (== Just bn) <$> chainGetAncestor self.config.chain bn.height top

-- | Import a block, validated if the store validates, and tell of it. A
-- block that fails validation gives v'BlockRefused', and wrote nothing. A
-- block of the node of the operator ('FromOwnNode') is stored on its
-- word.
connect :: BlockStore -> Source -> Block -> BlockNode -> IO (Either BlockRefused (Either ImportException ()))
connect self source block node = do
  ret <-
    try . withBlockTiming self . runImportNotify self (Just (headerHash node.header)) $ \wr ->
      case self.config.validation of
        Just (v, _) -> void (acceptBlock v source wr block node)
        Nothing -> void (importBlock wr block node)
  case ret of
    Right (Right ()) -> noteValidation self >> foldIfDue self
    _ -> return ()
  return ret

-- | Tip layer: the settled files of a start, for a store that has them:
-- a fold that stopped before the database named its generation is
-- undone, and the files of every other generation are deleted
-- ('settleStart'). No view is taken yet.
settleFiles :: BlockStore -> IO ()
settleFiles self =
  forM_ ((.folder) <$> self.config.settled) $ \folder ->
    Q.getSettled self.config.db >>= mapM_ (\now ->
      settleStart folder now.generation >>= \case
        Right _ -> return ()
        Left why -> do
          logError self $ "The settled files cannot be used: " <> cs why
          throwIO (FilesFailed why))

-- | Tip layer: fold the oldest blocks of the tip layer into the settled
-- files when a fold is due ('foldDue'), checked after each block that the
-- block store connects. Then delete the files of the generations that no
-- view names any more.
--
-- A fold takes minutes on a main network, so the block store does not
-- wait for it. The files of the next generation and the plan of the
-- batch are made in a thread of their own ('prepareFold'): they read only
-- blocks a fold depth below the tip, which no import or revert changes.
-- The block store goes on importing and answering. After a later block,
-- when that thread is done, the block store writes the batch, which reads
-- the balances as they are then ('finishFold'): it is the one that writes
-- to the database. A fold that fails is logged, and tried again after the
-- next block: the database is on the generation of before.
foldIfDue :: BlockStore -> IO ()
foldIfDue self =
  forM_ self.config.settled $ \settled -> do
    let folder = settled.folder
        cfg = self.config
    Q.getSettled cfg.db >>= mapM_ (\now -> do
      current <-
        readTVarIO self.folding >>= \case
          Just (Folding running) ->
            poll running >>= \case
              Nothing -> return now
              Just done -> do
                atomically (writeTVar self.folding Nothing)
                finished now done $ \plan -> do
                  new <- finishFold cfg.net cfg.db cfg.logger folder plan
                  logInfo self $ "Folded the blocks up to height " <> cs (show new.height)
                  return new
          Just (Joining running) ->
            poll running >>= \case
              Nothing -> return now
              Just done -> do
                atomically (writeTVar self.folding Nothing)
                finished now done $ \names -> do
                  new <- finishJoin cfg.net cfg.db cfg.logger names
                  logInfo self $
                    "Joined the recent settled files into a new base, generation " <> cs (show new.generation)
                  return new
          Nothing -> do
            manifest <- readDecoded decodeManifest (manifestOf folder now.generation)
            own <- getBestBlock self >>= maybe (return Nothing) (getBlock self)
            fleet <- cfg.fleetHeight
            let ownHeight = maybe 0 (.height) own
            case (manifest, cfg.db.settled) of
              -- the join first: it makes the next fold small
              (Just m, Just gens) | joinDue settled m -> do
                logInfo self "Joining the recent settled files into a new base"
                running <- async (generationAt gens now.generation >>= prepareJoin folder now . (.index))
                atomically (writeTVar self.folding (Just (Joining running)))
              _ -> do
                let due = foldDue settled.depth settled.every now.height ownHeight (fromMaybe ownHeight fleet)
                forM_ due $ \newFold -> do
                  logInfo self $ "Folding the blocks up to height " <> cs (show newFold) <> " into the settled files"
                  running <- async (prepareFold cfg.net cfg.db cfg.logger folder newFold (\_ -> return ()))
                  atomically (writeTVar self.folding (Just (Folding running)))
            return now
      -- a generation above the current one is that of a fold or a join
      -- whose files are being made: it is not retired, it is not named yet
      onDrive <- Set.fromList . filter (<= current.generation) <$> generationsOnDrive folder
      gone <- cfg.retired current.generation onDrive
      -- the generations that requests opened are closed first: no view
      -- names them, so no request reads them
      forM_ (Set.toList gone) $ \g -> do
        forM_ cfg.db.settled (`forgetGeneration` g)
        removeGeneration folder g)
  where
    -- the end of what ran beside the block store, in its batch
    finished :: SettledVal -> Either SomeException x -> (x -> IO SettledVal) -> IO SettledVal
    finished now done finish = case done of
      Left e -> failed e >> return now
      Right x -> try (finish x) >>= either (\e -> failed e >> return now) return
    failed (e :: SomeException) = logError self $ "The fold or the join failed: " <> cs (show e)

-- | The metrics of the validation of the block that was just connected.
noteValidation :: BlockStore -> IO ()
noteValidation self =
  forM_ self.config.validation $ \(v, _) ->
    forM_ self.metrics $ \m -> do
      totals <- readTotals v
      forM_ totals.lastBlock $ \w -> do
        addTiming m.blockValidate (round ((w.rulesTime + w.scriptsTime) * 1000))
        addTiming m.blockScripts (round (w.scriptsTime * 1000))
        incrementCounter m.scriptsRun w.scripts
        incrementCounter m.scriptsCached w.cached

-- | A block failed validation: nothing of it was written. Log the reject
-- string of the node, and do what the class of the refusal asks
-- ('Haskoin.Store.Validate.blockRefusal') to the block and to the peer
-- that sent it, if a peer did. Then sync again, to the best tip that is
-- left.
blockRefused :: BlockStore -> Maybe Peer -> BlockNode -> BlockRefused -> IO ()
blockRefused self peer node refused = do
  let r = blockRefusal refused.why
      hexhash = blockHashToHex refused.hash
      from = maybe "the block files" (\p -> "peer " <> p.label) peer
  logError self $
    "Block "
      <> hexhash
      <> " at height "
      <> cs (show refused.height)
      <> " from "
      <> from
      <> " refused: "
      <> r.reason
  forM_ self.metrics $ \m -> incrementCounter m.blocksRefused 1
  let mark = forM_ self.config.validation $ \(_, vc) -> do
        markInvalid vc node
        logWarn self $ "Block " <> hexhash <> " is marked invalid: neither it nor what builds on it is followed"
      punish = forM_ peer $ \p -> do
        logWarn self $ "Disconnecting peer " <> p.label <> ": it sent a block that the store refuses"
        killPeer p
      -- a block with the work of a miner breaks a rule: the health fails
      -- until a block that gets every check is connected
      ruled = do
        now <- getCurrentTime
        let c = Consensus.Refusal {hash = refused.hash, height = refused.height, reason = r.reason, time = now}
        -- in the database first: the health that a restart reads is the
        -- one that the store last said
        Consensus.recordConsensus self.config.db.db (Consensus.refuse c Consensus.noRefusal)
        atomically (modifyTVar' self.consensus (Consensus.refuse c))
        logError self $
          "Block " <> hexhash <> " has the work of a miner and breaks a rule: the health check fails \
          \until a block that passes every check is connected"
  case (r.kind, refused.why) of
    (BreaksRules, _) -> ruled >> mark >> punish
    (Mutated, _) -> punish
    -- the chain left a block that the network pins: no fault of the peer
    (NotTheNodes, PinnedBlockMismatch {}) -> ruled >> mark
    -- the coins of the store are not those of the chain, or the store
    -- lacks a fact about its own chain: no block will pass
    (NotTheNodes, _) -> throwIO refused
  transition self $ \st -> ((), Sync.forgetRequests st)
  syncMe self


-- | Whether the store refused a block for breaking a rule and connected
-- no block since that got every check ("Haskoin.Store.Consensus").
blockStoreConsensus :: BlockStore -> STM Consensus
blockStoreConsensus self = readTVar self.consensus

-- | A block that came from the network was connected: if it got every
-- check, the scripts too, and was not taken on the word of the node of
-- @--node-rpc@, the store and the network agree on the rules again, and a
-- refusal is resolved ("Haskoin.Store.Consensus"). A block of the block
-- files does not count: it did not arrive, and passed before.
noteConnected :: BlockStore -> IO ()
noteConnected self =
  forM_ self.config.validation $ \(v, _) -> do
    totals <- readTotals v
    forM_ totals.lastBlock $ \w ->
      when (w.level == AllRules && w.source == FromNetwork) $ do
        was <- readTVarIO self.consensus
        -- written only when it clears a refusal, not for every block
        unless (Consensus.sound was) $ do
          Consensus.recordConsensus self.config.db.db (Consensus.validated was)
          atomically (modifyTVar' self.consensus Consensus.validated)
          logInfo self "A block passed every check: the health check no longer fails for a refused block"

-- | Import a block from the syncing peer, then ask for more blocks or, if now in
-- sync, sync the mempool. Disconnects the peer if it is not the syncing peer, if
-- the block is unknown to the node, or if the block cannot be imported.
processBlock :: BlockStore -> Peer -> Block -> IO ()
processBlock self peer block =
  transition self (Sync.accept peer blockhash) >>= \case
    NotSyncingPeer -> refuse "Non-syncing peer"
    NotRequested -> refuse "Syncing peer"
    -- a peer that was passed over for being slow, and another was faster
    Late -> logDebug self $ "Block " <> hexhash <> " from peer " <> peer.label <> " came after another's"
    Requested ->
      getBlockNode self blockhash >>= \case
        Nothing -> do
          logWarn self $
            "Peer "
              <> peer.label
              <> " sent unknown block "
              <> blockHashToHex blockhash
          killPeer peer
        Just node ->
          onTarget self blockhash >>= \case
            -- the node moved to another chain since the block was asked
            -- for: it is no fault of the peer's, and importing it would
            -- move the store, and the fleet with it, to a block that is
            -- reverted at once. The requests go, and the sync starts
            -- again from the chain of the node.
            False -> do
              logDebug self $ "Block " <> hexhash <> " is no longer on the chain of the node"
              transition self $ \st -> ((), Sync.forgetRequests st)
              syncMe self
            True -> do
              logDebug self $
                "Processing block "
                  <> blockText node Nothing
                  <> " from peer "
                  <> peer.label
              -- the node may have offered it first, from a peer that
              -- connected ('processOffer')
              had <- maybe False (.main) <$> getBlock self blockhash
              let source = if self.config.trusted peer then FromOwnNode else FromNetwork
              if had then success node else connect self source block node >>= \case
                Left refused -> blockRefused self (Just peer) node refused
                Right (Left e) -> failure e
                Right (Right ()) -> noteConnected self >> success node
  where
    header = block.header
    blockhash = headerHash header
    hexhash = blockHashToHex blockhash
    -- A block that the block store did not ask of this peer is offered
    -- as a block that the node passes on ('processOffer'): imported if it
    -- is the next block of the chain followed, left to the sync otherwise.
    -- The peer is kept, and noted as having the block. The downloader of
    -- haskoin-node asks for the blocks that a peer announces, in a compact
    -- block too, which the block store never hears of: a store that left
    -- such a block to the sync found no peer that had it, and stayed a
    -- block behind while the downloader fetched it again and again. And
    -- the nodes do not disconnect a peer for a block that they did not
    -- ask for; disconnecting it cost every transaction that the peer had
    -- named and not yet sent.
    refuse who = do
      getBlockNode self blockhash >>= mapM_ (\n -> processAnnounced self peer [headerHash n.header])
      offer <- processOffer self block
      logDebug self $
        who
          <> " "
          <> peer.label
          <> " sent a block that the block store did not ask of it ("
          <> cs (show offer)
          <> "): "
          <> hexhash
    success node = do
      logInfo self $
        "Best block: " <> blockText node (Just block)
      now <- getCurrentTime
      transition self $ \st -> ((), Sync.imported now blockhash st)
      isInSync self >>= \case
        False -> syncMe self
        True -> return ()
    failure e = do
      logError self $
        "Error importing block "
          <> hexhash
          <> " from peer: "
          <> peer.label
          <> ": "
          <> cs (show e)
      killPeer peer

-- | A block that the node offers ('blockStoreOffer'): imported if it is
-- the next block of the chain that the store follows. No peer is
-- disconnected here: the protocol machine of the connection judges the
-- peer by the verdict that the 'Offer' becomes.
processOffer :: BlockStore -> Block -> IO Offer
processOffer self block =
  getBlockNode self h >>= \case
    Nothing -> return NoHeader
    Just node ->
      getBlockFileVal self.config.db h >>= \case
        Just _ -> return Had
        Nothing -> do
          waits <- awaitsHeaders self
          best <- getBestBlock self
          target <- onTarget self h
          if waits || best /= Just node.header.prev || not target
            then return NotNow
            else
              -- the node does not say which peer the block came from
              connect self FromNetwork block node >>= \case
                Left refused -> do
                  let r = blockRefusal refused.why
                  blockRefused self Nothing node refused
                  return (Refused (r.kind /= Mutated) r.reason)
                Right (Left e) -> do
                  logError self $
                    "Error importing block " <> blockHashToHex h <> " offered by the node: " <> cs (show e)
                  return NotNow
                Right (Right ()) -> do
                  noteConnected self
                  logInfo self $ "Best block: " <> blockText node (Just block) <> " offered by the node"
                  isInSync self >>= \case
                    False -> syncMe self
                    True -> return ()
                  return Taken
  where
    h = headerHash block.header

-- | Change the state of the block download with a transition of
-- "Haskoin.Store.BlockStore.Sync", atomically, and give its result.
transition :: BlockStore -> (Sync Peer -> (a, Sync Peer)) -> IO a
transition self = atomically . stateTVar self.sync

-- | Header of a block from the node.
getBlockNode :: BlockStore -> BlockHash -> IO (Maybe BlockNode)
getBlockNode self blockhash = do
  let ch = self.config.chain
  chainGetBlock ch blockhash

-- | Disconnect a peer that could not find requested blocks.
processNoBlocks :: BlockStore -> Peer -> [BlockHash] -> IO ()
processNoBlocks self p hs = do
  forM_ (zip [(1 :: Int) ..] hs) $ \(i, h) ->
    logError self $
      "Block "
        <> cs (show i)
        <> "/"
        <> cs (show (length hs))
        <> " "
        <> blockHashToHex h
        <> " not found by peer: "
        <> p.label
  killPeer p

-- | Deal with peers that do not deliver: disconnect the syncing peer if it
-- has been silent for the timeout, else look for another peer to ask for its
-- blocks if it has been silent for the stall; and disconnect the peers passed
-- over before that still owe their blocks after the timeout. If peers were
-- pinged and none answered in time, ask one of them all the same.
checkTime :: BlockStore -> IO ()
checkTime self = do
  now <- getCurrentTime
  st <- readTVarIO self.sync
  let timeout = self.config.peerTimeout
  case Sync.timedOut timeout now st of
    Just p -> do
      logWarn self $ "Syncing peer timeout: " <> p.label
      killPeer p
    Nothing -> forM_ (Sync.stalled self.config.blockStall timeout now st) $ \slow ->
      search self (slow : Sync.passedPeers st)
  forM_ (Sync.expired timeout now st) $ \p -> do
    logWarn self $ "Peer did not deliver its blocks: " <> p.label
    killPeer p
  late <- Sync.overdue self.config.blockPing now <$> readTVarIO self.sync
  unless (null late) $ do
    logWarn self $
      "No peer answered a ping within "
        <> cs (show self.config.blockPing)
        <> ": asking one all the same"
    void (firstM (choose self now) late)
    transition self $ \s -> ((), Sync.settle s)
  where
    firstM _ [] = return Nothing
    firstM f (x : xs) = f x >>= \ok -> if ok then return (Just x) else firstM f xs

-- | Look for a peer to ask for blocks: ping those that have the block that
-- is needed, leaving out the ones given, fastest first. The first to
-- answer is asked ('processPong'). Peers that were pinged already in this
-- search are not pinged again, so this may be called at every tick, and
-- reaches the peers that announce the block while the search goes on.
search :: BlockStore -> [Peer] -> IO ()
search self asked =
  needed self >>= \case
    Nothing -> return ()
    Just node -> do
      -- the peers that still owe blocks from before come last
      slow <- Sync.passedPeers <$> readTVarIO self.sync
      peers <- filter (`notElem` asked) . map (.mailbox) <$> getPeers self.config.peerMgr
      able <- filterM (peerHas self node) (filter (`notElem` slow) peers <> filter (`elem` slow) peers)
      now <- getCurrentTime
      fresh <- randomIO
      transition self (Sync.ping now fresh able) >>= \case
        Nothing -> return ()
        Just (nonce, ps) -> forM_ ps $ \p -> do
          logDebug self $ "Pinging peer before asking it for blocks: " <> p.label
          MPing (Ping nonce) `sendMessage` p

-- | The block that a peer must have to be asked: the last one that the
-- syncing peer was asked for and has not delivered, since its blocks are
-- what the next peer is asked for; or, with nothing asked, the block after
-- the best one. A peer that has a block has those before it. Nothing if
-- there is no block to ask for.
needed :: BlockStore -> IO (Maybe BlockNode)
needed self =
  Sync.lastRequested <$> readTVarIO self.sync >>= \case
    Just h -> getBlockNode self h
    Nothing ->
      awaitsHeaders self >>= \case
        True -> return Nothing
        False -> do
          bb <- getBest self
          bh <- followed self
          if bb.height < bh.height
            then Just <$> findAncestor self (bb.height + 1) bh
            else return Nothing

-- | Whether a peer said that it has a block: it gave a height at least
-- that of the block when it connected, or it announced the block or one
-- that comes after it.
peerHas :: BlockStore -> BlockNode -> Peer -> IO Bool
peerHas self node p =
  HashMap.lookup p.label <$> readTVarIO self.knows >>= \case
    Nothing -> return False
    Just k
      | node.height <= k.height -> return True
      | Just t <- k.tip,
        node.height <= t.height ->
          (== Just node) <$> chainGetAncestor self.config.chain node.height t
      | otherwise -> return False

-- | Note the blocks that a peer announced, and look for a peer to ask if
-- blocks are needed: this one can now be asked for them. Blocks whose
-- headers the node does not have are ignored: a peer that announces one in
-- an inventory is asked for its header by the node, and announces it again
-- with that.
processAnnounced :: BlockStore -> Peer -> [BlockHash] -> IO ()
processAnnounced self p hs = do
  nodes <- catMaybes <$> mapM (getBlockNode self) hs
  forM_ nodes $ \n ->
    atomically . modifyTVar' self.knows $
      HashMap.insertWith (\_ k -> raise n k) p.label (Known 0 (Just n))
  unless (null nodes) (trySyncing self)
  where
    raise n k
      | maybe True ((< n.work) . (.work)) k.tip = Known k.height (Just n)
      | otherwise = k

-- | A peer answered a ping: if it was pinged to be asked for blocks and
-- answered in time, ask it.
processPong :: BlockStore -> Peer -> Word64 -> IO ()
processPong self p nonce = do
  now <- getCurrentTime
  chosen <- transition self (Sync.pong self.config.blockPing now p nonce)
  when chosen (void (choose self now p))

-- | Ask a peer that the search found for blocks: make it the syncing peer
-- if there is none, or pass the syncing peer over for it if that one is
-- still not delivering. Says whether the search is over; it is not if the
-- peer is busy with something else and cannot be locked.
choose :: BlockStore -> UTCTime -> Peer -> IO Bool
choose self now p = do
  st <- readTVarIO self.sync
  case Sync.syncingPeer st of
    Nothing ->
      trySetPeer self p >>= \case
        False -> return False
        True -> syncMe self >> return True
    Just _
      | isJust (Sync.stalled self.config.blockStall self.config.peerTimeout now st) -> passOver self now p
      -- the syncing peer delivered in the meantime
      | otherwise -> True <$ transition self (\s -> ((), Sync.settle s))

-- | Ask a peer for the blocks that the syncing peer is not delivering, and
-- make it the syncing peer. The one passed over stays connected, and its
-- blocks are still taken if they come first. Says whether it was done.
passOver :: BlockStore -> UTCTime -> Peer -> IO Bool
passOver self now p =
  reservePeer self.owner p >>= \case
    False -> return False
    True ->
      transition self (Sync.pass now p) >>= \case
        Nothing -> False <$ releasePeer self.owner p
        Just (old, blocks) -> do
          logWarn self $
            "Peer "
              <> old.label
              <> " is not delivering: asking "
              <> p.label
              <> " for "
              <> cs (show (length blocks))
              <> " blocks"
          void (releasePeer self.owner old)
          unless (null blocks) $ MGetData (GetData (map inv blocks)) `sendMessage` p
          return True
  where
    inv = InvVector kind . (.get)
    kind = if self.config.net.segWit then InvWitnessBlock else InvBlock

-- | Revert blocks until the best block in the database is in the main chain of headers.
revertToMainChain :: BlockStore -> IO ()
revertToMainChain self = do
  h <- headerHash . (.header) <$> getBest self
  net <- getNetwork self
  onTarget self h >>= \x -> unless x $ do
    logWarn self $
      "Reverting best block: "
        <> blockHashToHex h
    let revert wr = case self.config.validation of
          Just (v, _) -> disconnectBlock v wr h
          Nothing -> revertBlock wr h
    runImport self net revert >>= \case
      Left e -> do
        logError self $
          "Could not revert block "
            <> blockHashToHex h
            <> ": "
            <> cs (show e)
        throwIO e
      Right () -> do
        -- as after an import: the member first, then whoever listens
        getBestBlock self >>= mapM_ (\b -> self.config.onBest b >> publish (StoreBestBlock b) self.config.pub)
        transition self $ \st -> ((), Sync.forgetRequests st)
    revertToMainChain self

-- | The chain followed moved: drop the blocks that are asked for and that
-- it left, and ask the syncing peer for the new chain at once
-- ("Haskoin.Store.BlockStore.Sync", "A block that the chain left"). A node
-- serves no block of a branch that it marked invalid, and says nothing;
-- without this, the store waited for such a block until the syncing peer
-- timed out, two minutes, before it asked for the new chain.
--
-- The blocks wanted are a chain, so that one look at the last of them
-- tells whether the chain followed still has them all, and each new
-- header costs one look.
dropLeft :: BlockStore -> IO ()
dropLeft self =
  Sync.outstanding <$> readTVarIO self.sync >>= \case
    [] -> return ()
    wanted ->
      onTarget self (last wanted) >>= \case
        True -> return ()
        False -> do
          left <- filterM (fmap not . onTarget self) wanted
          logInfo self $
            "The chain followed left "
              <> cs (show (length left))
              <> " of the blocks asked for: asking for those of the new chain"
          transition self $ \st -> ((), Sync.abandon left st)
          syncMe self

-- | Header of the best block in the database.
getBest :: BlockStore -> IO BlockNode
getBest self = do
  bb <-
    getBestBlock self >>= \case
      Just b -> return b
      Nothing -> do
        logError self "No best block set"
        throwIO Uninitialized
  let ch = self.config.chain
  (chainGetBlock ch bb) >>= \case
    Just x -> return x
    Nothing -> do
      logError self $
        "Header not found for best block: "
          <> blockHashToHex bb
      throwIO (BlockNotInChain bb)

-- | Header of the last block requested from the syncing peer, or of the best block if none.
getSyncBest :: BlockStore -> IO BlockNode
getSyncBest self = do
  bb <-
    Sync.lastRequested <$> readTVarIO self.sync >>= \case
      Just h -> return h
      Nothing ->
        getBestBlock self >>= \case
          Just b -> return b
          Nothing -> do
            logError self "No best block set"
            throwIO Uninitialized
  chainGetBlock self.config.chain bb >>= \case
    Just x -> return x
    Nothing -> do
      logError self $
        "Header not found for block: "
          <> blockHashToHex bb
      throwIO (BlockNotInChain bb)

-- | The syncing peer, when it is time to ask it for the next batch of blocks.
shouldSync :: BlockStore -> IO (Maybe Peer)
shouldSync self =
  isInSync self >>= \case
    True -> return Nothing
    False -> Sync.wantsMore (blockWindow self) <$> readTVarIO self.sync

-- | Blocks to request from the syncing peer in one batch. Never below one,
-- or the store would never ask for any block.
blockWindow :: BlockStore -> Int
blockWindow self = max 1 self.config.blockWindow

-- | Ask the syncing peer for the next batch of blocks, if the window has room.
syncMe :: BlockStore -> IO ()
syncMe self = awaitsHeaders self >>= \waits -> unless waits $ do
  revertToMainChain self
  connectStored self
  shouldSync self >>= \case
    Nothing -> return ()
    Just p -> do
      bb <- getSyncBest self
      bh <- followed self
      when (bb /= bh) $ do
        bns <- sel bb bh >>= reach p
        idle <- null . Sync.outstanding <$> readTVarIO self.sync
        if null bns
          then when idle $ do
            -- it has delivered what it had, and has not announced what
            -- comes next: let it go, for a peer that has to be found
            logDebug self $ "Syncing peer has not announced the next block: " <> p.label
            finishPeer self p
          else request p bns
  where
    request p bns = do
      logDebug self $
        "Requesting "
          <> fromString (show (length bns))
          <> " blocks from peer: "
          <> p.label
      transition self $ \st -> ((), Sync.request (map (headerHash . (.header)) bns) st)
      MGetData (GetData (map inv bns)) `sendMessage` p
    -- the blocks that the peer has announced: all of them if it has the
    -- last, since they are a chain, or else those up to the first that
    -- it has not
    reach _ [] = return []
    reach p bns =
      peerHas self (last bns) p >>= \case
        True -> return bns
        False -> takeWhileM (\n -> peerHas self n p) bns
    takeWhileM _ [] = return []
    takeWhileM f (x : xs) =
      f x >>= \case
        True -> (x :) <$> takeWhileM f xs
        False -> return []
    inv = InvVector kind . (.get) . headerHash . (.header)
    kind = if self.config.net.segWit then InvWitnessBlock else InvBlock
    -- The blocks right after the last requested one, up to one window or
    -- the chain tip, whichever comes first.
    sel bb bh = do
      top <- findAncestor self (min (bb.height + fromIntegral (blockWindow self)) bh.height) bh
      ps <- chainGetParents self.config.chain (bb.height + 1) top
      return $ ps <> [top]

-- | Connect the next blocks of the chain that the store has in its own
-- block files, for as long as it has them: the blocks of a branch that it
-- left and now goes back to, since the branch that it left it for failed,
-- or the node moved back. They are validated like any other block, and no
-- peer is asked for them. Nothing is done while blocks are asked of a
-- peer, which then delivers them in their order.
connectStored :: BlockStore -> IO ()
connectStored self = forM_ self.config.validation $ \_ -> go
  where
    go = do
      idle <- null . Sync.outstanding <$> readTVarIO self.sync
      bb <- getBest self
      bh <- followed self
      when (idle && bb.height < bh.height) $ do
        next <- findAncestor self (bb.height + 1) bh
        let h = headerHash next.header
        raw <- getRawBlock self.config.db h
        case decode <$> raw of
          Just (Right block) | next.header.prev == headerHash bb.header -> do
            logDebug self $ "Connecting block " <> blockText next Nothing <> " from the block files"
            connect self FromNetwork block next >>= \case
              Left refused -> blockRefused self Nothing next refused
              Right (Left e) -> do
                logError self $
                  "Error importing block " <> blockHashToHex h <> " from the block files: " <> cs (show e)
                throwIO e
              Right (Right ()) -> do
                logInfo self $ "Best block: " <> blockText next (Just block)
                go
          _ -> return ()

-- | Ancestor of a header at a height. Throws 'AncestorNotInChain' if missing:
-- the height is above that of the header, or the database of headers lacks
-- a block on the way down, which it does only when corrupt; the log names
-- the missing block.
findAncestor :: BlockStore -> BlockHeight -> BlockNode -> IO BlockNode
findAncestor self height target = do
  let ch = self.config.chain
      h = headerHash target.header
      missing why = do
        logError self $
          "Could not find header for ancestor of block "
            <> blockHashToHex h
            <> " at height "
            <> cs (show target.height)
            <> why
        throwIO $ AncestorNotInChain height h
  chainGetAncestorEither ch height target >>= \case
    Right (Just ancestor) -> return ancestor
    Right Nothing -> missing ""
    Left e -> missing (": " <> cs e)

-- | Forget a peer that disconnected ('Sync.forget'): release it if it was
-- the syncing peer.
forgetPeer :: BlockStore -> Peer -> IO ()
forgetPeer self p = do
  released <- transition self (Sync.forget p)
  when released $ do
    logDebug self $ "Releasing peer: " <> p.label
    void (releasePeer self.owner p)

-- | Stop syncing from a peer that is still connected ('Sync.finish'):
-- release it if it was the syncing peer. It stays owed what it was asked
-- for, so that a block it sends late is dropped, not taken for a fault.
finishPeer :: BlockStore -> Peer -> IO ()
finishPeer self p = do
  now <- getCurrentTime
  released <- transition self (Sync.finish now p)
  when released $ do
    logDebug self $ "Releasing peer: " <> p.label
    void (releasePeer self.owner p)

-- | Make a peer the syncing peer if there is none and the peer is not busy.
trySetPeer :: BlockStore -> Peer -> IO Bool
trySetPeer self p =
  isJust . Sync.syncingPeer <$> readTVarIO self.sync >>= \case
    True -> return False
    False ->
      reservePeer self.owner p >>= \case
        False -> return False
        True -> do
          now <- getCurrentTime
          started <- transition self $ \st -> case Sync.start now p st of
            Just st' -> (True, st')
            Nothing -> (False, st)
          if started
            then logDebug self ("Locked peer: " <> p.label)
            else void (releasePeer self.owner p)
          return started

-- | If not in sync and there is no syncing peer, look for one ('search').
trySyncing :: BlockStore -> IO ()
trySyncing self =
  isInSync self >>= \case
    True -> return ()
    False ->
      isJust . Sync.syncingPeer <$> readTVarIO self.sync >>= \case
        True -> return ()
        False -> awaitsHeaders self >>= \waits -> unless waits (revertToMainChain self >> search self [])

-- | Whether the store must neither ask for blocks nor revert any. A store
-- with no settled files waits while the header chain of the node does not
-- have its best block: the node purges a header database of an older
-- version when it starts (haskoin-node 2.9.0 keeps version 2) and syncs
-- the headers again from its peers, and until they reach the best block of
-- the store, the store would find it on no chain and revert it.
--
-- Tip layer: a store with settled files waits too when the block of its
-- fold height, the last settled block, is not on the chain that it
-- follows. Two cases:
--
-- * The header chain does not have that block yet. A store that took over
--   from a bootstrap ("Haskoin.Store.TipLayer.Start") has the block of the
--   end height as its best block before the node has synced its headers
--   that far. A look at whether its best block is on the chain that is
--   followed would find that it is not, and revert a settled block.
-- * The header chain has it, on a branch that the chain followed has left:
--   a reorganisation below the fold height. The settled files cannot be
--   reverted, so the store refuses it (@docs\/tip-layer.md@,
--   "Reorganisations"): it says so once, with what an operator must do,
--   follows no block, and goes on answering from the chain that it has.
--   Should the followed chain come back to the settled block, the store
--   follows it again.
--
-- The fold keeps the fold depth of blocks above the fold height
-- ('foldDue'), so every reorganisation up to that depth is a revert of
-- the tip layer, and this does not stop it.
awaitsHeaders :: BlockStore -> IO Bool
awaitsHeaders self =
  Q.getSettled self.config.db >>= \case
    Nothing ->
      getBestBlock self >>= \case
        Nothing -> return False
        Just best -> isNothing <$> chainGetBlock self.config.chain best
    Just settled ->
      chainGetBlock self.config.chain settled.hash >>= \case
        Nothing -> return True
        Just _ ->
          onTarget self settled.hash >>= \case
            True -> do
              was <- atomically (swapTVar self.belowFold False)
              when was . logWarn self $
                "The chain followed is back on the settled block " <> blockHashToHex settled.hash <> ": following it"
              return False
            False -> do
              was <- atomically (swapTVar self.belowFold True)
              unless was $ do
                top <- followed self
                logError self . cs $
                  unwords
                    [ "The best chain, at block",
                      T.unpack (blockHashToHex (headerHash top.header)),
                      "of height",
                      show top.height <> ",",
                      "leaves the chain of this store below its fold height",
                      show settled.height,
                      "(block " <> T.unpack (blockHashToHex settled.hash) <> "):",
                      "the settled files cannot follow a reorganisation that deep.",
                      "The store follows no block and goes on answering from its own chain.",
                      "To follow the new chain, make a new bootstrap (haskoin-store-bootstrap)",
                      "from a node on that chain and start the store on it."
                    ]
              return True

-- | Note the height that a newly connected peer gave, then start syncing if
-- needed.
trySyncingPeer :: BlockStore -> Peer -> IO ()
trySyncingPeer self p = do
  online <- getOnlinePeer self.config.peerMgr p
  let height = maybe 0 (fromIntegral . max 0 . (.startHeight)) (online >>= (.version))
  atomically . modifyTVar' self.knows $
    HashMap.insertWith (\_ k -> Known (max height k.height) k.tip) p.label (Known height Nothing)
  isInSync self >>= \case
    True -> return ()
    False -> trySyncing self

-- | Release the syncing peer, if any.
clearSyncingState :: BlockStore -> IO ()
clearSyncingState self = do
  transition self $ \s -> ((), Sync.settle s)
  Sync.syncingPeer <$> readTVarIO self.sync >>= mapM_ (finishPeer self)

-- | Handle a message sent to the block store.
processBlockStoreMessage :: BlockStore -> BlockStoreMessage -> IO ()
processBlockStoreMessage self (BlockNewBest node) = do
  logDebug self $
    "New best block mined at height "
      <> cs (show node.height)
      <> ": "
      <> blockHashToHex (headerHash node.header)
  dropLeft self
  trySyncing self
processBlockStoreMessage self (BlockPeerConnect p) = do
  logDebug self $
    "New peer connected: " <> p.label
  trySyncingPeer self p
processBlockStoreMessage self (BlockPeerDisconnect p) = do
  logDebug self $
    "Peer disconnected: " <> p.label
  atomically $ modifyTVar' self.knows $ HashMap.delete p.label
  forgetPeer self p
processBlockStoreMessage self (BlockReceived p b) = do
  logDebug self $
    "Received block: "
      <> blockHashToHex (headerHash b.header)
  processBlock self p b
processBlockStoreMessage self (BlockNotFound p bs) = do
  logDebug self $
    "Blocks not found by peer "
      <> p.label
      <> ": "
      <> T.unwords (map blockHashToHex bs)
  processNoBlocks self p bs
processBlockStoreMessage self (BlockAnnounced p bs) = processAnnounced self p bs
processBlockStoreMessage self (BlockPong p n) = processPong self p n
processBlockStoreMessage self (BlockOffered b r) = processOffer self b >>= atomically . r
processBlockStoreMessage self (BlockPing r) = do
  logDebug self "Internal clock event"
  setStoreHeight self
  setHeadersHeight self
  setPeersConnected self
  trySyncing self
  checkTime self
  -- tip layer: the batch of a fold whose files are made, without waiting
  -- for the next block
  readTVarIO self.folding >>= mapM_ (\_ -> foldIfDue self)
  atomically (r ())

-- | Send a clock tick to the block store every 0.1 to 1 second, waiting for each to be handled.
pingMe :: Mailbox BlockStoreMessage -> IO ()
pingMe mbox =
  loopForever $ do
    BlockPing `query` mbox
    delay <- randomRIO (100 * 1000, 1000 * 1000)
    threadDelay delay

-- | Offer the block store a block that a peer sent to the protocol machine
-- of its connection, and wait for what became of it. The block goes
-- through the one import of the store, validated, in the thread of the
-- block store, as the blocks that the store fetches itself.
blockStoreOffer :: Block -> BlockStore -> IO Offer
blockStoreOffer block store = BlockOffered block `query` store.mailbox

-- | Tell the block store that a peer connected.
blockStorePeerConnect :: Peer -> BlockStore -> IO ()
blockStorePeerConnect peer store =
  BlockPeerConnect peer `send` store.mailbox

-- | Tell the block store that a peer disconnected.
blockStorePeerDisconnect ::
  Peer -> BlockStore -> IO ()
blockStorePeerDisconnect peer store =
  BlockPeerDisconnect peer `send` store.mailbox

-- | Tell the block store that the node has a new best header.
blockStoreHead ::
  BlockNode -> BlockStore -> IO ()
blockStoreHead node store =
  BlockNewBest node `send` store.mailbox

-- | Give the block store a block received from a peer.
blockStoreBlock ::
  Peer -> Block -> BlockStore -> IO ()
blockStoreBlock peer block store =
  BlockReceived peer block `send` store.mailbox

-- | Tell the block store that a peer could not find blocks.
blockStoreNotFound ::
  Peer -> [BlockHash] -> BlockStore -> IO ()
blockStoreNotFound peer blocks store =
  BlockNotFound peer blocks `send` store.mailbox

-- | Tell the block store that a peer announced blocks.
blockStoreAnnounced :: Peer -> [BlockHash] -> BlockStore -> IO ()
blockStoreAnnounced peer blocks store = BlockAnnounced peer blocks `send` store.mailbox

-- | Tell the block store that a peer answered a ping.
blockStorePong :: Peer -> Word64 -> BlockStore -> IO ()
blockStorePong peer nonce store = BlockPong peer nonce `send` store.mailbox

-- | 'blockStoreAnnounced' in 'STM'.
blockStoreAnnouncedSTM :: Peer -> [BlockHash] -> BlockStore -> STM ()
blockStoreAnnouncedSTM peer blocks store = BlockAnnounced peer blocks `sendSTM` store.mailbox

-- | 'blockStorePong' in 'STM'.
blockStorePongSTM :: Peer -> Word64 -> BlockStore -> STM ()
blockStorePongSTM peer nonce store = BlockPong peer nonce `sendSTM` store.mailbox

-- | 'STM' version of 'blockStorePeerConnect'.
blockStorePeerConnectSTM ::
  Peer -> BlockStore -> STM ()
blockStorePeerConnectSTM peer store =
  BlockPeerConnect peer `sendSTM` store.mailbox

-- | 'STM' version of 'blockStorePeerDisconnect'.
blockStorePeerDisconnectSTM ::
  Peer -> BlockStore -> STM ()
blockStorePeerDisconnectSTM peer store =
  BlockPeerDisconnect peer `sendSTM` store.mailbox

-- | 'STM' version of 'blockStoreHead'.
blockStoreHeadSTM ::
  BlockNode -> BlockStore -> STM ()
blockStoreHeadSTM node store =
  BlockNewBest node `sendSTM` store.mailbox

-- | 'STM' version of 'blockStoreBlock'.
blockStoreBlockSTM ::
  Peer -> Block -> BlockStore -> STM ()
blockStoreBlockSTM peer block store =
  BlockReceived peer block `sendSTM` store.mailbox

-- | 'STM' version of 'blockStoreNotFound'.
blockStoreNotFoundSTM ::
  Peer -> [BlockHash] -> BlockStore -> STM ()
blockStoreNotFoundSTM peer blocks store =
  BlockNotFound peer blocks `sendSTM` store.mailbox

-- | Describe a block for logs: height, time, hash and, if the block is given, size.
blockText :: BlockNode -> Maybe Block -> Text
blockText bn mblock = case mblock of
  Nothing ->
    height <> sep <> t <> sep <> hash
  Just block ->
    height <> sep <> t <> sep <> hash <> sep <> size block
  where
    height = cs $ show bn.height
    b = posixSecondsToUTCTime $ fromIntegral bn.header.timestamp
    t = cs $ formatTime defaultTimeLocale "%FT%T" b
    hash = blockHashToHex (headerHash bn.header)
    sep = " | "
    size = (<> " bytes") . cs . show . B.length . encode
