-- | A peer that the tests script, and the chains that it serves: for the
-- tests of validation ("Haskoin.Store.ValidationSpec"), which hand a store
-- blocks that no honest node would send.
--
-- The peer lives in memory. A store is given 'connectTo' as its way to
-- open a connection, and finds behind any address a peer that speaks the
-- protocol: it shakes hands, answers a request for headers from the chain
-- that the test says is its best, and gives any block that it was told
-- of, whatever branch it is on. It notes every block that it was asked
-- for, so that a test can say that a block was never asked for.
--
-- The chains are made here too, on a regtest: blocks with valid work,
-- whose coinbases pay one key of the tests, so that a test can spend them
-- with signatures that verify, or that do not.
module Haskoin.Store.Scripted
  ( -- * The peer
    Scripted (..),
    newScripted,
    connectTo,
    serve,
    announce,
    announceOnly,
    askedFor,

    -- * Blocks
    Chain,
    testKey,
    otherKey,
    payScript,
    coinbase,
    coinbasePaying,
    mineOn,
    mineWith,
    grow,
    spend,
    spendWith,
    nodeOf,
  )
where

import Conduit
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Monad (forM_, forever)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.List (find, sortOn)
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Serialize (decode, encode, runGet, runPut)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import Haskoin
import Haskoin.Node (Conduits (..), WithConnection, buildVersion)
import Haskoin.Validation.BitcoinCashNode.Transaction (txIdKey)
import Haskoin.Validation.BitcoinCore.Block (coinbaseHeightPrefix)
import NQE (Inbox, Mailbox, conduitMailbox, inboxToMailbox, newInbox, receive, send)
import Network.Socket (SockAddr)
import System.Random (randomIO)

-- | What the test tells its peer, and what the peer notes.
data Scripted = Scripted
  { net :: !Network,
    -- | every block that it gives when asked
    known :: !(TVar (HashMap BlockHash Block)),
    -- | its best chain, after the genesis block, oldest first: what it
    -- answers a request for headers from
    best :: !(TVar [Block]),
    -- | the blocks that it was asked for, newest first
    asked :: !(TVar [BlockHash]),
    -- | its connections, to announce on
    links :: !(TVar [Mailbox ByteString])
  }

-- | A peer with no block but the genesis block.
newScripted :: Network -> IO Scripted
newScripted net = Scripted net <$> newTVarIO HashMap.empty <*> newTVarIO [] <*> newTVarIO [] <*> newTVarIO []

-- | Tell the peer of blocks, which it then gives when asked.
serve :: Scripted -> [Block] -> IO ()
serve s bs = atomically (modifyTVar' s.known (\m -> foldr (\b -> HashMap.insert (headerHash b.header) b) m bs))

-- | Make a chain the best chain of the peer, given whole, after the
-- genesis block, and announce its tip on every connection, as a node
-- announces a block.
announce :: Scripted -> [Block] -> IO ()
announce s chain = do
  serve s chain
  atomically (writeTVar s.best chain)
  ps <- readTVarIO s.links
  forM_ (listToMaybe (reverse chain)) $ \tip ->
    forM_ ps $ \p ->
      runPut (putMessage s.net (MInv (Inv [InvVector InvBlock (headerHash tip.header).get]))) `send` p

-- | Make a chain the best chain of the peer and announce its tip, as
-- 'announce', without giving the blocks that it was not told of
-- ('serve'): the peer then says nothing when asked for one, as a node
-- says nothing when asked for a block of a branch that it marked invalid.
announceOnly :: Scripted -> [Block] -> IO ()
announceOnly s chain = do
  atomically (writeTVar s.best chain)
  ps <- readTVarIO s.links
  forM_ (listToMaybe (reverse chain)) $ \tip ->
    forM_ ps $ \p ->
      runPut (putMessage s.net (MInv (Inv [InvVector InvBlock (headerHash tip.header).get]))) `send` p

-- | Whether the peer was ever asked for a block.
askedFor :: Scripted -> BlockHash -> IO Bool
askedFor s h = elem h <$> readTVarIO s.asked

-- | The way to open a connection, for a store whose peers are all this
-- one, whatever their addresses.
connectTo :: Scripted -> SockAddr -> WithConnection
connectTo s _ f = do
  r <- newInbox
  out <- newInbox
  let mailbox = inboxToMailbox out
  atomically (modifyTVar' s.links (mailbox :))
  withAsync (talk r mailbox) $ \_ ->
    f (Conduits (repeatMC (receive out)) (conduitMailbox r)) :: IO ()
  atomically (modifyTVar' s.links (filter (/= mailbox)))
  where
    net = s.net
    talk :: Inbox ByteString -> Mailbox ByteString -> IO ()
    talk r out = do
      nonce <- randomIO
      now <- round <$> getPOSIXTime
      let ad = NetworkAddress 9 (inetHostAddress 0 0)
          -- a height above any of the tests: the store takes the peer to
          -- have every block that it hears of
          ver = buildVersion net nonce 1000000 ad (NetworkAddress 0 (inetHostAddress 0 0)) now
      runPut (putMessage net (MVersion ver)) `send` out
      runConduit $
        repeatMC (receive r)
          .| messages
          .| concatMapMC (liftIO . react)
          .| mapC (runPut . putMessage net)
          .| conduitMailbox out
    messages = forever $ do
      x <- takeCE 24 .| foldC
      case decode x of
        Left _ -> error "scripted peer: bad message header"
        Right (MessageHeader _ _ len _) -> do
          y <- takeCE (fromIntegral len) .| foldC
          case runGet (getMessage net) (x <> y) of
            Right m -> yield m
            Left e -> error ("scripted peer: " <> e)
    react :: Message -> IO [Message]
    react (MPing (Ping n)) = return [MPong (Pong n)]
    react (MVersion _) = return [MVerAck]
    react (MGetHeaders (GetHeaders _ locator _)) = do
      chain <- readTVarIO s.best
      let heights = HashMap.fromList (zip (map (headerHash . (.header)) chain) [1 :: Int ..])
          start = fromMaybe 0 (listToMaybe (mapMaybe (`HashMap.lookup` heights) locator))
          hdr b = (b.header, VarInt (fromIntegral (length b.txs)))
      return [MHeaders (Headers (map hdr (take 2000 (drop start chain))))]
    react (MGetData (GetData ivs)) = do
      let wanted = [BlockHash h | InvVector t h <- ivs, t == InvBlock || t == InvWitnessBlock]
      blocks <- atomically $ do
        modifyTVar' s.asked (reverse wanted <>)
        m <- readTVar s.known
        return (mapMaybe (`HashMap.lookup` m) wanted)
      return (map MBlock blocks)
    react _ = return []

-- | A chain after the genesis block, oldest first.
type Chain = [Block]

-- | The key that the coinbases of the tests pay.
testKey :: SecKey
testKey = fromMaybe (error "no key") (decodeSecKey (B.replicate 32 3))

-- | A key that owns nothing.
otherKey :: SecKey
otherKey = fromMaybe (error "no key") (decodeSecKey (B.replicate 32 4))

-- | The script that pays a key, to the hash of its public key.
payScript :: SecKey -> ByteString
payScript k = "\x76\xa9\x14" <> encode (pubKeyHash (derivePublicKey (wrapSecKey True k))) <> "\x88\xac"

-- | The coinbase of a block at a height: it starts with the height, as
-- BIP 34 asks, and pays the subsidy of that height to the key of the
-- tests.
coinbase :: Network -> BlockHeight -> Tx
coinbase net height = coinbasePaying net height (computeSubsidy net height)

-- | The same, paying this much.
coinbasePaying :: Network -> BlockHeight -> Word64 -> Tx
coinbasePaying _ height value =
  Tx 1 [TxIn nullOutPoint (coinbaseHeightPrefix height <> "haskoin") maxBound] [TxOut value (payScript testKey)] [] 0

-- | The header of a block of a chain as the header chain has it: its
-- height, and no work, which the import does not read of it.
nodeOf :: Chain -> Block -> BlockNode
nodeOf chain b = BlockNode b.header height 0 b.header.prev
  where
    height = fromIntegral (length (takeWhile ((/= headerHash b.header) . headerHash . (.header)) chain)) + 1

-- | A block on a chain with a coinbase in front of these transactions,
-- which on Bitcoin Cash are put in the order of their ids. The fees are
-- left to nobody.
mineOn :: Network -> Chain -> [Tx] -> Block
mineOn net chain txs = mineWith net chain (coinbase net height : ordered) id
  where
    height = fromIntegral (length chain) + 1
    ordered
      | net.chain == BitcoinCash = sortOn (txIdKey . txHash) txs
      | otherwise = txs

-- | A block on a chain with exactly these transactions, the coinbase
-- among them, in this order, and a change to its header before the work
-- is done: for a block with one thing wrong.
mineWith :: Network -> Chain -> [Tx] -> (BlockHeader -> BlockHeader) -> Block
mineWith net chain txs change = Block header txs
  where
    parent = maybe net.genesisHeader (.header) (listToMaybe (reverse chain))
    merkle = either error id (buildMerkleRoot (map txHash txs))
    candidate n = change (BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits n)
    header = fromMaybe (error "no nonce") (find (isValidPOW net) (map candidate [0 ..]))

-- | A chain with this many more blocks of a coinbase alone.
grow :: Network -> Int -> Chain -> Chain
grow net n chain
  | n <= 0 = chain
  | otherwise = grow net (n - 1) (chain <> [mineOn net chain []])

-- | A transaction that spends the first output of a transaction, which
-- pays the key of the tests this much, to the same key, less a fee of
-- 10,000, with a signature that verifies.
spend :: Network -> Tx -> Tx
spend net from = spendWith net testKey from

-- | The same, signed with a key: with another key than that of the tests,
-- the signature is of the wrong key, and the script of the input fails.
spendWith :: Network -> SecKey -> Tx -> Tx
spendWith net key from = either error id (signTx net unsigned [SigInput paid value coin sigHashAll Nothing] [key])
  where
    coin = OutPoint (txHash from) 0
    value = case from.outputs of
      o : _ -> o.value
      [] -> error "no output to spend"
    paid = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True key)))
    unsigned = Tx 1 [TxIn coin "" maxBound] [TxOut (value - 10000) (payScript testKey)] [] 0
