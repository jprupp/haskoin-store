-- |
-- Module      : Haskoin.Store.ValidationSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store as a full node (@docs\/validation.md@): what it validates,
-- what it refuses and with which words, and where it ends after a branch
-- that fails. On both chains, at four distances from a real store:
--
-- * __the pieces__, pure: the coins of the rules from the unspent outputs
--   of the database, the outputs that a block makes the rules look up,
--   the script cache, what the database says that it validated, the class
--   of a refusal;
--
-- * __the import__, on a database and no peer ('acceptBlock'): a chain
--   with spends passes and its scripts are counted; a block with one
--   thing wrong is refused with the reject string of its rule and leaves
--   nothing behind; the rule of hybrid validation at 100 and at 101
--   blocks; a block taken out leaves the coins as they were;
--
-- * __a store and a peer that the test scripts__
--   ("Haskoin.Store.Scripted"): a reorganisation onto a branch whose
--   third block is invalid ends on the branch that the store came from,
--   with the coins that it had, key for key, and the block after the bad
--   one is never asked for; and a block that the peer will not send any
--   more, since the chain left it while it was asked for, does not hold
--   the store back from the new branch;
--
-- * __a store, a scripted peer and a real node__ in Podman, the node as
--   the oracle: each block with one thing wrong is given to the node
--   (@submitblock@) and offered to the store, which must refuse it with
--   the string of the node, stay where it was, and never ask for a block
--   that builds on it; a store that syncs the chain of a node validates
--   every block; and what the mempool of the node refuses
--   (@testmempoolaccept@) the store refuses with the same string.
--
-- The groups with a pod are at the top of the module, one for each
-- environment, so that each runs in a process of its own.
module Haskoin.Store.ValidationSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (atomically, readTVarIO)
import Control.Exception (try)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.ByteString qualified as B
import Data.Foldable (toList)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Serialize (decode, encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Database.RocksDB.Query (insertOp, matchingAsListCF, retrieve, writeBatch)
import Haskoin
import Haskoin.Node (chainGetBlock, withConnection)
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Log (LogLevel (..), Logger (..), nodeLogger)
import Haskoin.Node qualified as N
import Haskoin.Store.Integration.Image (podmanReady)
import NQE (withPublisher)
import Haskoin.Store
  ( NodeParts (..),
    Store (..),
    StoreConfig (..),
    defaultClocks,
    defaultXPubConfig,
    noPeering,
    withStore,
  )
import Haskoin.Store.BlockFiles (blockFilesConfig, closeStoreBlocks)
import Haskoin.Store.BlockStore (blockStoreConsensus)
import Haskoin.Store.Consensus (consensusHealth)
import Haskoin.Store.Consensus qualified as Consensus
import Haskoin.Store.Data (BlockData (..), BlockRef (..), ConsensusHealth (..), RefusalHealth (..), Unspent (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, openStoreBlockFiles)
import Haskoin.Store.Database.Version (checkVersion)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), unspentCF, withLayeredReader)
import Haskoin.Store.Database.Types (BlockFileVal (..), UnspentKey (..), UnspentVal)
import Haskoin.Store.Database.Writer (runWriter)
import Haskoin.Store.Fleet.Member (Member (..), deferPremature, memberOfferJudged, memberSettled)
import Haskoin.Store.Ingest qualified as I
import Haskoin.Store.Integration.Node hiding (nodeNetwork, nodeOf)
import Haskoin.Store.Integration.Node qualified as Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.IntegrationSpec (withTestLog)
import Haskoin.Store.Logic (acceptBlock, disconnectBlock, importBlock, initBest)
import Haskoin.Store.MempoolSpec (Bed (..), withMember, withPeerBed)
import Haskoin.Store.Scripted
import Haskoin.Store.Validate
import Haskoin.Store.Validate.Chain
import Haskoin.Store.Validate.Coins (hashStoredCoins)
import Haskoin.Store.Validate.ScriptCache qualified as Cache
import Haskoin.Store.Validate.State
import Haskoin.Validation
  ( ChainContext (..),
    Utxo (..),
    ValidationLevel (..),
    hybridDepth,
    isNodeBlockReason,
  )
import Haskoin.Validation qualified as V
import Haskoin.Validation.BitcoinCashNode.Block qualified as Cash
import Haskoin.Validation.BitcoinCashNode.Transaction qualified as CashTx
import Haskoin.Validation.BitcoinCore.Block qualified as Core
import Haskoin.Validation.BitcoinCore.Transaction qualified as CoreTx
import System.FilePath ((</>))
import Test.Hspec
import Test.Podman (PodSpec (..), pod, withPod)

spec :: Spec
spec = do
  usable <- runIO podmanReady
  forM_ chains $ \(name, kind) -> do
    let net = Node.nodeNetwork kind
        real what test = case usable of
          Left why -> describe (what <> ", on " <> name) (it "is as the node says" (pendingWith why))
          Right () -> describe (what <> ", on " <> name) test
    real "Blocks with one thing wrong, against a node" $
      it "are refused with the words of the node, and nothing that builds on them is asked for" (oracleTest kind)
    real "A store that syncs the chain of a node" $
      it "validates every block, and runs the scripts of those within 100 of the tip" (syncTest kind)
    real "Transactions for the mempool, against a node" $
      it "are refused with the words of the node, or enter the pool" (mempoolTest kind)
    describe ("A reorganisation onto a branch whose third block is invalid, on " <> name) $
      it "ends on the branch that the store came from, with the coins that it had" (reorgTest net)
    describe ("A block that the chain left while it was asked for, on " <> name) $
      it "is given up at once for the new branch, without waiting for the peer to time out" (leftTest net)
    describe ("A block that has the work of a miner and breaks a rule, on " <> name) $ do
      it "fails the health until a block passes every check, and a header without the work does not" $
        consensusTest net
      it "keeps a refusal across a restart, unresolved and then cleared, in the database" $
        consensusRestartTest net
    describe ("The import of a block with validation, on " <> name) $ do
      it "connects a chain with spends, runs their scripts and says what it validated" (connects net)
      forM_ (wrongs net) $ \w ->
        it ("refuses a block with " <> w.what <> " and writes nothing of it") (refuses net w)
      when (net.chain == BitcoinCash) $
        it "connects a block with another height in its coinbase on the regtest, as its node" $
          otherHeightOnRegtest net
      it "refuses a bad script under 100 blocks, and by the hybrid rule accepts it under 101" (hybrid net)
      it "takes a block out with the coins as they were, and the hash of the coin set with them" (disconnects net)
      it "works out the state of a database that kept none from the sizes of its blocks" (recovers net)
      it "does not run again the scripts of a transaction that the mempool validated" (cached net)
      it "stores a block of the node of --node-rpc on its word, with only what storing it needs" (trusted net)
    describe ("The chain that a store follows, on " <> name) $
      it "is the best header of the node, which keeps the marks; the marks of the store are dropped" (follows net)
  describe "The pieces of validation" $ do
    it "an unspent output is a coin with its height, and a coinbase at position 0" coinsOfOutputs
    it "an output that nothing can spend, and one of the genesis block, is no coin" notCoins
    it "a block makes the rules look up what it spends of earlier blocks, and with BIP 30 what it makes" lookedUp
    it "what the database validated goes on with each block, and is lost with a level not reached" validatedFrom
    it "the script cache knows a transaction by its witness on Bitcoin, and forgets by halves" scriptCache
    it "a refusal has the class that the node gives it" classes
    it "a transaction early for a fleet tip below the best header is offered again, and refused at it" earlyRefusals
    it "a transaction with a witness is not of Bitcoin Cash, and is refused before it is keyed" notOfBitcoinCash
  where
    chains = [("Bitcoin", BitcoinCore), ("Bitcoin Cash", BitcoinCashNode)]

quiet :: Logger
quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}

--------------------------------------------------------------------------------
-- The pieces
--------------------------------------------------------------------------------

unspentAt :: BlockRef -> B.ByteString -> Unspent
unspentAt block script' =
  Unspent {block, outpoint, value = 5000, script = script', address = Nothing}
  where
    outpoint = OutPoint (TxHash (sha256 ("coin" :: B.ByteString))) 0

coinsOfOutputs :: IO ()
coinsOfOutputs = do
  let lock = payScript testKey
  unspentCoin (unspentAt (BlockRef 7 0) lock) `shouldBe` Just (Utxo (TxOut 5000 lock) 7 True)
  unspentCoin (unspentAt (BlockRef 7 3) lock) `shouldBe` Just (Utxo (TxOut 5000 lock) 7 False)
  unspentCoin (unspentAt (MemRef 1) lock) `shouldBe` Nothing

notCoins :: IO ()
notCoins = forM_ [btcRegTest, bchRegTest] $ \net -> do
  let lock = payScript testKey
      u = unspentAt (BlockRef 7 1) lock
      view = coinsView net . HashMap.fromList . map (\x -> (x.outpoint, x))
  isJust (view [u] u.outpoint) `shouldBe` True
  -- a data output
  view [unspentAt (BlockRef 7 1) (B.pack [0x6a, 0x01, 0x00])] u.outpoint `shouldBe` Nothing
  -- a script too large to run
  view [unspentAt (BlockRef 7 1) (B.replicate 10001 0x51)] u.outpoint `shouldBe` Nothing
  -- the coinbase of the genesis block
  view [unspentAt (BlockRef 0 0) lock] u.outpoint `shouldBe` Nothing
  -- an output that was not read
  view [] u.outpoint `shouldBe` Nothing

lookedUp :: IO ()
lookedUp = do
  let net = btcRegTest
      base = grow net 3 []
      cb n = firstTx (base !! (n - 1))
      a = spend net (cb 1)
      b = spend net a
      block = mineOn net base [a, b]
      ids = [(txHash t, t) | t <- block.txs]
      h = headerHash block.header
      spentOutside = [OutPoint (txHash (cb 1)) 0]
      made = [OutPoint i n | (i, t) <- ids, (n, _) <- zip [0 ..] t.outputs]
  -- a regtest of Bitcoin checks BIP 30 at every block
  neededCoins net 4 h ids `shouldBe` spentOutside <> made
  -- with the block of BIP 34 in the chain, as on the main network, it
  -- does not, and neither does Bitcoin Cash
  neededCoins net {bip34Hash = Just h} 4 h ids `shouldBe` spentOutside
  neededCoins bchRegTest 4 h ids `shouldBe` spentOutside

validatedFrom :: IO ()
validatedFrom = do
  let step v (level, height) = noteConnected level height v
      having = foldl step nothingValidated
  having [(CoinsOnly, 1), (CoinsOnly, 2)] `shouldBe` Validated (Just 1) Nothing Nothing
  having [(CoinsOnly, 1), (AllButScripts, 2), (AllRules, 3)] `shouldBe` Validated (Just 1) (Just 2) (Just 3)
  -- a block that is under more than 100 blocks breaks the run of scripts
  having [(AllRules, 5), (AllButScripts, 6), (AllRules, 7)] `shouldBe` Validated (Just 5) (Just 5) (Just 7)
  -- a database that an older store wrote starts where the store validates
  noteConnected AllRules 900 nothingValidated `shouldBe` Validated (Just 900) (Just 900) (Just 900)
  -- a reorganisation below where it started brings it down
  noteConnected AllRules 890 (Validated (Just 900) (Just 900) (Just 900))
    `shouldBe` Validated (Just 890) (Just 890) (Just 890)
  noteReverted 7 (Validated (Just 1) (Just 2) (Just 7)) `shouldBe` Validated (Just 1) (Just 2) Nothing
  noteReverted 9 (Validated (Just 1) (Just 2) (Just 7)) `shouldBe` Validated (Just 1) (Just 2) (Just 7)

scriptCache :: IO ()
scriptCache = do
  let base = grow btcRegTest 2 []
      tx = spend btcRegTest (firstTx (base !! 0))
      mutated = tx {witness = [[B.singleton 1]]} :: Tx
      key = Cache.scriptKey btcRegTest
  -- the id is the same, the witness another: only the first was run
  txHash mutated `shouldBe` txHash tx
  let c = Cache.insert (key tx) 3 (Cache.emptyCache 4)
  Cache.known (key tx) c `shouldBe` Just 3
  Cache.known (key mutated) c `shouldBe` Nothing
  Cache.scriptKey bchRegTest tx `shouldBe` (txHash tx).get
  -- a limit of four is two halves of two
  let hashes = [(sha256 (B.singleton n)) | n <- [1 .. 6]]
      filled n = foldl (\x h -> Cache.insert h 0 x) (Cache.emptyCache 4) (take n hashes)
      knows n = [isJust (Cache.known h (filled n)) | h <- hashes]
  knows 2 `shouldBe` [True, True, False, False, False, False]
  -- the third starts a new half, and the first two are the old one
  knows 4 `shouldBe` [True, True, True, True, False, False]
  -- the fifth drops the old half
  knows 5 `shouldBe` [False, False, True, True, True, False]
  Cache.size (filled 5) `shouldBe` 3
  -- a block that confirms a transaction takes it out
  Cache.known (hashes !! 2) (Cache.confirmed [hashes !! 2] (filled 5)) `shouldBe` Nothing
  -- a cache with no room holds nothing
  Cache.size (Cache.insert (key tx) 0 (Cache.emptyCache 0)) `shouldBe` 0

classes :: IO ()
classes = do
  let kindOf = (.kind) . blockRefusal
  kindOf (V.InvalidBitcoinBlock Core.BadTxnMrklRoot) `shouldBe` Mutated
  kindOf (V.InvalidBitcoinBlock Core.BadWitnessMerkleMatch) `shouldBe` Mutated
  kindOf (V.InvalidBitcoinBlock (Core.BadCbAmount 2 1)) `shouldBe` BreaksRules
  kindOf (V.InvalidBitcoinCashBlock Cash.BlockBadMerkleRoot) `shouldBe` Mutated
  kindOf (V.InvalidBitcoinCashBlock (Cash.BlockTxOrdering 2)) `shouldBe` BreaksRules
  (blockRefusal (V.InvalidBitcoinCashBlock (Cash.BlockTxOrdering 2))).reason `shouldBe` "tx-ordering"
  let pinned = V.PinnedBlockMismatch 5 (headerHash btcRegTest.genesisHeader) (headerHash bchRegTest.genesisHeader)
  kindOf pinned `shouldBe` NotTheNodes
  isNodeBlockReason pinned `shouldBe` False

-- | A transaction that comes too early for the next block of the fleet
-- tip, for its lock time, a relative lock time or a young coinbase, is
-- offered again while the fleet tip is below the best header, and refused
-- with the words of the node once it is the best header. Any other
-- refusal stands at once. A store refused as forged a payment whose lock
-- time was the height of its node's newest block, which it was still
-- connecting, and lacked it for ten minutes (the end-to-end test of
-- Bitcoin Cash).
earlyRefusals :: IO ()
earlyRefusals = do
  let refusal = txRefusal . V.InvalidBitcoinTx
      cash = txRefusal . V.InvalidBitcoinCashTx
      young = OutPoint (TxHash (sha256 ("coinbase" :: B.ByteString))) 0
      early =
        [ refusal CoreTx.NonFinal,
          refusal CoreTx.NonBip68Final,
          refusal (CoreTx.PrematureSpendOfCoinbase 99),
          cash CashTx.TxRelayNonFinal,
          cash CashTx.TxNonFinal,
          cash CashTx.TxNotBip68Final,
          cash (CashTx.TxPrematureCoinbaseSpend young 99)
        ]
      other = [refusal CoreTx.Dust, cash (CashTx.TxUndersize 64)]
  map prematureRefusal early `shouldBe` map (const True) early
  map prematureRefusal other `shouldBe` map (const False) other
  forM_ early $ \r -> do
    deferPremature True (I.Forged :: I.Verdict TxHash, Just r) `shouldBe` (I.Again, Nothing)
    deferPremature False (I.Forged :: I.Verdict TxHash, Just r) `shouldBe` (I.Forged, Just r)
  forM_ other $ \r ->
    deferPremature True (I.Forged :: I.Verdict TxHash, Just r) `shouldBe` (I.Forged, Just r)

-- | The store reads a transaction with a witness on any network, and its
-- id by 'txHash' is that of the same transaction without the witness: on
-- Bitcoin Cash such bytes are no transaction that a node takes, and they
-- must not be known by the id of one that it does.
notOfBitcoinCash :: IO ()
notOfBitcoinCash = withRig bchRegTest defaultValidationConfig $ \rig -> do
  let net = bchRegTest
      base = grow net 105 []
      cb = firstTx (base !! 0)
      good = spend net cb
      alien = Tx good.version good.inputs good.outputs [[B.singleton 1]] good.locktime
  -- the id of Bitcoin is the same for both, and Bitcoin Cash tells them
  -- apart
  (txHash alien == txHash good, CashTx.txId alien == CashTx.txId good) `shouldBe` (True, False)
  (notOfTheNetwork net alien, notOfTheNetwork net good) `shouldBe` (True, False)
  -- on Bitcoin a witness is of the network
  notOfTheNetwork btcRegTest alien `shouldBe` False
  -- validation for the mempool refuses it with the words of the node,
  -- and it does not enter the script cache, where it would stand for the
  -- good one in a block
  let coin = Utxo {output = firstOut cb, height = 1, coinbase = True}
      view op = if op == OutPoint (txHash cb) 0 then Just coin else Nothing
      ctx = ChainContext {height = 106, medianTimePast = (last base).header.timestamp, medianTimeAt = const Nothing}
  checkTransaction rig.v ctx view alien >>= \case
    TxAccepted _ -> expectationFailure "a transaction with a witness was accepted on Bitcoin Cash"
    TxRefused r -> (r.reason, r.kind) `shouldBe` ("bad-txns-vin-empty", TxBreaksRules)
  Cache.entries rig.v.cache `shouldReturn` 0
  -- the good one is taken, and a block with the other in its place still
  -- fails: the entry of the cache is not found under the bytes of the
  -- other
  checkTransaction rig.v ctx view good >>= \case
    TxAccepted _ -> return ()
    TxRefused r -> expectationFailure ("refused: " <> T.unpack r.reason)
  connectAll rig [] base
  let txs = [coinbase net 106, alien]
      root h = h {merkle = either error id (buildMerkleRoot (map CashTx.txId txs))} :: BlockHeader
      bad = mineWith net base txs root
  connectAt rig 106 (base <> [bad]) `shouldReturn` Left "bad-txns-vin-empty"
  bestOf rig.db `shouldReturn` Just (headerHash (last base).header)
  Q.getTxData rig.db (txHash good) `shouldReturn` Nothing

--------------------------------------------------------------------------------
-- The import, on a database
--------------------------------------------------------------------------------

-- | A database with the genesis block, a validation whose headers are the
-- blocks that the test names, and a tip that the test sets.
data Rig = Rig
  { net :: !Network,
    db :: !DatabaseReader,
    v :: !Validation,
    tip :: !(IORef BlockHeight),
    headers :: !(IORef (Map.Map BlockHash (BlockHeight, Word32)))
  }

withRig :: Network -> ValidationConfig -> (Rig -> IO a) -> IO a
withRig net config go = withRamDir $ \dir ->
  withLayeredReader net 20 32 (dir </> "db") True Nothing Nothing Nothing Nothing Nothing Nothing $ \db0 -> do
    checkVersion (\_ -> return ()) db0
    db <- openStoreBlockFiles (\_ -> return ()) (blockFilesConfig net (dir </> "blocks")) db0
    runWriter net db quiet initBest
    tip <- newIORef 0
    headers <- newIORef (Map.singleton (headerHash net.genesisHeader) (0, net.genesisHeader.timestamp))
    let contextAfter prev _ =
          Map.lookup prev <$> readIORef headers >>= \case
            Nothing -> return (Left "not a block of the test")
            Just (height, time) ->
              return (Right ChainContext {height = height + 1, medianTimePast = time, medianTimeAt = const Nothing})
    -- the tip at the height of the test, with the work that lets the
    -- hybrid rule skip scripts
    let tipNode = do
          h <- readIORef tip
          let g = net.genesisHeader
          return BlockNode {header = g, height = h, work = net.minimumChainWork, skip = headerHash g}
    v <- newValidation net config ChainFacts {contextAfter, tipNode}
    r <- go Rig {net, db, v, tip, headers}
    mapM_ closeStoreBlocks db.blockFiles
    return r

-- | Connect the last block of a chain, whose blocks before it are
-- connected, with the tip of the headers at a height: the reject string
-- if it is refused.
connectAt :: Rig -> BlockHeight -> Chain -> IO (Either Text ())
connectAt rig = connectFrom rig FromNetwork

-- | 'connectAt' of a block that came from where it is said.
connectFrom :: Rig -> Source -> BlockHeight -> Chain -> IO (Either Text ())
connectFrom rig source tip chain = do
  let block = last chain
      node = nodeOf chain block
  modifyIORef' rig.headers (Map.insert (headerHash block.header) (node.height, block.header.timestamp))
  writeIORef rig.tip tip
  r <- try (runWriter rig.net rig.db quiet (\w -> void (acceptBlock rig.v source w block node)))
  return (either (\(e :: BlockRefused) -> Left (blockRefusal e.why).reason) Right r)

-- | Connect every block of a chain after those of another, with the tip
-- at the end of the chain.
connectAll :: Rig -> Chain -> Chain -> IO ()
connectAll rig have chain =
  forM_ [length have + 1 .. length chain] $ \n ->
    connectAt rig (fromIntegral (length chain)) (take n chain) >>= (`shouldBe` Right ())

firstTx :: Block -> Tx
firstTx b = case b.txs of
  t : _ -> t
  [] -> error "a block with no transaction"

firstOut :: Tx -> TxOut
firstOut t = case t.outputs of
  o : _ -> o
  [] -> error "a transaction with no output"

bestOf :: DatabaseReader -> IO (Maybe BlockHash)
bestOf = Q.getBestBlock

-- | Every unspent output of a database, key and value.
utxoSet :: DatabaseReader -> IO [(UnspentKey, UnspentVal)]
utxoSet db = matchingAsListCF db.db (unspentCF db.db) UnspentKeyB

connects :: Network -> IO ()
connects net = withRig net defaultValidationConfig $ \rig -> do
  let base = grow net 105 []
      cb n = firstTx (base !! (n - 1))
      a = spend net (cb 1)
      full = base <> [mineOn net base [a, spend net (cb 2), spend net a]]
  connectAll rig [] full
  bestOf rig.db `shouldReturn` Just (headerHash (last full).header)
  totals <- readTotals rig.v
  -- the tip was at 106 throughout: the blocks up to 5 were under more
  -- than 100 blocks, and ran no script
  (totals.blocksBuried, totals.blocksFull, totals.blocksRefused) `shouldBe` (5, 101, 0)
  (totals.scriptsRun, totals.scriptsCached) `shouldBe` (3, 0)
  getValidated rig.db `shouldReturn` Validated (Just 1) (Just 1) (Just 6)
  -- the state of the rules is kept with each block
  states <- forM full $ \b -> isJust <$> getChainStateVal rig.db (headerHash b.header)
  and states `shouldBe` True
  -- and the undo record of the last block is in the block files
  placed <- getBlockFileVal rig.db (headerHash (last full).header)
  (placed >>= (.undo)) `shouldSatisfy` isJust

-- | A block with one thing wrong, and the reject string of its rule: the
-- whole string, or what it starts with where the node says more.
data Wrong = Wrong
  { what :: !String,
    -- | the block, on a chain of 110 blocks with a coinbase alone
    block :: !(Chain -> Block),
    reason :: !Text,
    -- | whether the node says more after the reason
    more :: !Bool,
    -- | whether the node of the store, and not the block store, turns it
    -- away: haskoin-node checks the Merkle root and the witness
    -- commitment of a block before it passes the block on
    -- ("Haskoin.Node.Block"), and disconnects the peer that sent it
    early :: !Bool,
    -- | whether the node of the chain refuses it on a regtest. Bitcoin
    -- Cash Node does not ask for the height in a coinbase there
    -- (@BIP34Height@ of its regtest is 100,000,000), and haskoin-core
    -- does the same ('lateRules' of 'bchRegTest').
    oracle :: !Bool,
    -- | the network that the import is tested on, made of the network of
    -- the chain: a rule that the regtest of the chain turns on late is
    -- tested on the same network with every rule on from the start
    on :: !(Network -> Network)
  }

wrongs :: Network -> [Wrong]
wrongs net =
  [ wrong "a bad script" (\c -> mineOn net c [spendWith net otherKey (cb c 1)]) badScript,
    wrong "a coin that is not there" (\c -> mineOn net c [spend net phantom]) missing,
    wrong "a coin spent twice" (\c -> mineOn net c [spend net (cb c 1), again (cb c 1)]) missing,
    wrong "a coinbase that pays too much" (\c -> mineWith net c [tooMuch c] id) "bad-cb-amount",
    wrong "a coinbase spent too early" (\c -> mineOn net c [spend net (cb c 110)]) premature,
    (wrong "another height in its coinbase" (otherHeight net) "bad-cb-height")
      { oracle = net.chain == Bitcoin,
        on = \n -> n {lateRules = Nothing}
      }
  ]
    <> case net.chain of
      Bitcoin -> [wrong "more than a megabyte" (\c -> mineWith net c [large c] id) "bad-blk-length"]
      BitcoinCash ->
        [ wrong
            "transactions out of order"
            (\c -> mineWith net c (coinbase net (next c) : unordered c) id)
            "tx-ordering",
          wrong "tokens from nowhere" (\c -> mineOn net c [forged c]) "bad-txns-token-invalid-category",
          -- Bytes that the reader of haskoin-core takes for a transaction
          -- of Bitcoin with a witness, and that Bitcoin Cash Node reads
          -- as a transaction with no input. The Merkle root is of the ids
          -- that Bitcoin Cash gives the bytes, so that the transaction
          -- is what fails. The node is not asked: it cannot read these
          -- particular bytes at all.
          (wrong "a transaction with a witness" witnessed "bad-txns-vin-empty") {oracle = False}
        ]
    -- last, as these are not marked invalid, and the store asks for them
    -- again for as long as nothing has more work
    <> [ (wrong "a bad witness commitment" (\c -> mineWith net c [committed c] id) "bad-witness-merkle-match")
           { early = True
           }
       | net.chain == Bitcoin
       ]
    <> [ (wrong "a bad Merkle root" (\c -> mineWith net c [coinbase net (next c)] badRoot) "bad-txnmrklroot")
           { early = True
           }
       ]
  where
    wrong what block reason =
      Wrong
        { what,
          block,
          reason,
          more = reason == "block-script-verify-flag-failed",
          early = False,
          oracle = True,
          on = id
        }
    witnessed c = mineWith net c (withWitness c) (cashRoot (withWitness c))
    withWitness c =
      let good = spend net (cb c 1)
       in [coinbase net (next c), Tx good.version good.inputs good.outputs [[B.singleton 1]] good.locktime]
    cashRoot txs h = h {merkle = either error id (buildMerkleRoot (map CashTx.txId txs))} :: BlockHeader
    badScript = if net.chain == Bitcoin then "block-script-verify-flag-failed" else "blk-bad-inputs"
    missing = "bad-txns-inputs-missingorspent"
    premature = "bad-txns-premature-spend-of-coinbase"
    next c = fromIntegral (length c) + 1
    cb c n = firstTx (c !! (n - 1))
    -- a transaction that pays the key of the tests, and is in no block
    phantom = Tx 1 [TxIn (OutPoint (TxHash (sha256 ("none" :: B.ByteString))) 0) "" maxBound] [paid 100000] [] 0
    paid value = TxOut value (payScript testKey)
    -- the same coin, to another amount
    again from =
      let coin = OutPoint (txHash from) 0
          unsigned = Tx 1 [TxIn coin "" maxBound] [paid 12345] [] 0
          lock = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True testKey)))
          value = (firstOut from).value
       in either error id (signTx net unsigned [SigInput lock value coin sigHashAll Nothing] [testKey])
    badRoot h = h {merkle = sha256 ("no root" :: B.ByteString)} :: BlockHeader
    tooMuch c = coinbasePaying net (next c) (computeSubsidy net (next c) + 1)
    committed c =
      let cb' = coinbase net (next c)
          commitment' = TxOut 0 (B.pack [0x6a, 0x24, 0xaa, 0x21, 0xa9, 0xed] <> B.replicate 32 7)
       in Tx cb'.version cb'.inputs [paid 1000, commitment'] [[B.replicate 32 0]] cb'.locktime
    large c =
      let cb' = coinbase net (next c)
       in Tx cb'.version cb'.inputs [paid 1000, TxOut 0 (B.cons 0x6a (B.replicate 1000100 0))] [] cb'.locktime
    unordered c =
      let pair = [spend net (cb c 1), spend net (cb c 2)]
          key t = B.reverse (encode (txHash t))
       in if key (pair !! 0) > key (pair !! 1) then pair else reverse pair
    forged c =
      let from = cb c 1
          coin = OutPoint (txHash from) 0
          value = (firstOut from).value
          tokens = TokenData {category = TxHash (sha256 ("forged" :: B.ByteString)), amount = 1000, nft = Nothing}
          prefix = fromMaybe (error "no token prefix") (encodeTokenPrefix tokens)
          unsigned = Tx 2 [TxIn coin "" maxBound] [TxOut (value - 10000) (prefix <> payScript testKey)] [] 0
          lock = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True testKey)))
       in either error id (signTx net unsigned [SigInput lock value coin sigHashAll Nothing] [testKey])

-- | Whether a reject string is the one expected.
agrees :: Wrong -> Text -> Bool
agrees w got = if w.more then w.reason `T.isPrefixOf` got else got == w.reason

-- | A block whose coinbase gives the height after its own.
otherHeight :: Network -> Chain -> Block
otherHeight net c = mineWith net c [coinbase net (fromIntegral (length c) + 2)] id

-- | The block of 'otherHeight' is connected on the regtest of Bitcoin Cash,
-- whose node asks for no height in a coinbase (@BIP34Height@ is
-- 100,000,000), as on the regtest of Bitcoin it is refused ('refuses').
otherHeightOnRegtest :: Network -> IO ()
otherHeightOnRegtest net = withRig net defaultValidationConfig $ \rig -> do
  let base = grow net 110 []
      block = otherHeight net base
  connectAll rig [] base
  connectAt rig 111 (base <> [block]) `shouldReturn` Right ()
  bestOf rig.db `shouldReturn` Just (headerHash block.header)

refuses :: Network -> Wrong -> IO ()
refuses chainNet w = withRig net defaultValidationConfig $ \rig -> do
  let base = grow net 110 []
      bad = w.block base
      h = headerHash bad.header
  connectAll rig [] base
  coins <- length <$> utxoSet rig.db
  got <- connectAt rig 111 (base <> [bad])
  either id (const "connected") got `shouldSatisfy` agrees w
  -- nothing of it is written: no block, no place in the block files, no
  -- state, no coin, and the best block is the one before
  bestOf rig.db `shouldReturn` Just (headerHash (last base).header)
  isNothing <$> Q.getBlock rig.db h `shouldReturn` True
  isNothing <$> getBlockFileVal rig.db h `shouldReturn` True
  isNothing <$> getChainStateVal rig.db h `shouldReturn` True
  length <$> utxoSet rig.db `shouldReturn` coins
  totals <- readTotals rig.v
  totals.blocksRefused `shouldBe` 1
  map fst totals.refusals `shouldBe` [h]
  where
    net = w.on chainNet

hybrid :: Network -> IO ()
hybrid net = withRig net defaultValidationConfig $ \rig -> do
  let base = grow net 110 []
      bad = mineOn net base [spendWith net otherKey (firstTx (base !! 0))]
      with = base <> [bad]
  hybridDepth `shouldBe` 100
  connectAll rig [] base
  -- with 100 blocks on top of it the block gets every rule
  refused <- connectAt rig 211 with
  refused `shouldSatisfy` either (const True) (const False)
  bestOf rig.db `shouldReturn` Just (headerHash (last base).header)
  -- with 101 its scripts are not run: this is what the hybrid rule
  -- trades, and a node would still refuse the block
  connectAt rig 212 with `shouldReturn` Right ()
  bestOf rig.db `shouldReturn` Just (headerHash bad.header)
  totals <- readTotals rig.v
  (.level) <$> totals.lastBlock `shouldBe` Just AllButScripts
  (.scripts) <$> totals.lastBlock `shouldBe` Just 0
  -- and the database says that the scripts of its best block were not run
  getValidated rig.db `shouldReturn` Validated (Just 1) (Just 1) Nothing
  -- a rule that runs no script holds at any depth
  let over = mineWith net with [coinbasePaying net 112 (computeSubsidy net 112 + 1)] id
  connectAt rig 1000 (with <> [over]) `shouldReturn` Left "bad-cb-amount"

-- | A block of the node of the operator through its RPC is trusted
-- ('FromOwnNode'): near the tip, where a block of a peer gets every rule,
-- one with a bad script and a coinbase that pays too much is stored, and
-- no script is run. What storing it needs still holds: a block that
-- spends a coin that is not there, or whose transactions are not those
-- of its header, writes nothing. The same block from a peer is refused.
trusted :: Network -> IO ()
trusted net = withRig net defaultValidationConfig $ \rig -> do
  let base = grow net 110 []
      cb n = firstTx (base !! (n - 1))
      next = fromIntegral (length base) + 1
      bad = mineWith net base [greedy next, spendWith net otherKey (cb 1)] id
      with = base <> [bad]
      greedy n = coinbasePaying net n (computeSubsidy net n + 1)
  connectAll rig [] base
  -- from a peer, at the tip, it is refused
  fromPeer <- connectAt rig next with
  fromPeer `shouldSatisfy` either (const True) (const False)
  bestOf rig.db `shouldReturn` Just (headerHash (last base).header)
  -- from the node, it is stored
  connectFrom rig FromOwnNode next with `shouldReturn` Right ()
  bestOf rig.db `shouldReturn` Just (headerHash bad.header)
  totals <- readTotals rig.v
  (.level) <$> totals.lastBlock `shouldBe` Just CoinsOnly
  (.source) <$> totals.lastBlock `shouldBe` Just FromOwnNode
  (.scripts) <$> totals.lastBlock `shouldBe` Just 0
  -- the blocks of the base, from a peer, are counted apart
  (totals.blocksTrusted, totals.blocksFull + totals.blocksBuried) `shouldBe` (1, 110)
  -- the database says that only the coins of its best block were checked
  getValidated rig.db `shouldReturn` Validated (Just 1) Nothing Nothing
  -- its coins are those that it made, and the coin it spent is gone
  isNothing <$> Q.getUnspent rig.db (OutPoint (txHash (cb 1)) 0) `shouldReturn` True
  let paid = bad.txs !! 1
  isJust <$> Q.getUnspent rig.db (OutPoint (txHash paid) 0) `shouldReturn` True
  -- a coin that is not there, and a Merkle root that is not of its
  -- transactions, are refused from the node too, and write nothing
  let nowhere = OutPoint (TxHash (sha256 ("none" :: B.ByteString))) 0
      phantom = Tx 1 [TxIn nowhere "" maxBound] [TxOut 100000 (payScript testKey)] [] 0
      ghost = mineOn net with [spend net phantom]
      rootless = mineWith net with [coinbase net (next + 1)] (\h -> h {merkle = sha256 ("no root" :: B.ByteString)})
  coins <- length <$> utxoSet rig.db
  missing <- connectFrom rig FromOwnNode (next + 1) (with <> [ghost])
  missing `shouldSatisfy` either (const True) (const False)
  connectFrom rig FromOwnNode (next + 1) (with <> [rootless]) `shouldReturn` Left "bad-txnmrklroot"
  bestOf rig.db `shouldReturn` Just (headerHash bad.header)
  length <$> utxoSet rig.db `shouldReturn` coins
  (.blocksTrusted) <$> readTotals rig.v `shouldReturn` 1

disconnects :: Network -> IO ()
disconnects net = withRig net (ValidationConfig True Cache.defaultLimit BoundThreads) $ \rig -> do
  let base = grow net 105 []
      cb n = firstTx (base !! (n - 1))
      one = base <> [mineOn net base [spend net (cb 1)]]
      two = one <> [mineOn net one [spend net (cb 2), spend net (spend net (cb 1))]]
      -- the 32 bytes of the commitment: two states of the hash of one
      -- set need not be the same bytes
      commit h = V.commitmentToHex (V.utxoCommitment h)
      hashOfCoins = commit . fst <$> hashStoredCoins rig.db
      carried = fmap (either (const "") commit . decode . snd) <$> getCoinHash rig.db
  connectAll rig [] one
  coins <- utxoSet rig.db
  hashBefore <- carried
  -- the hash that the store carries is that of the coins of its database
  (Just <$> hashOfCoins) `shouldReturn` hashBefore
  connectAt rig 107 two `shouldReturn` Right ()
  between <- carried
  (Just <$> hashOfCoins) `shouldReturn` between
  (between == hashBefore) `shouldBe` False
  runWriter net rig.db quiet (\w -> disconnectBlock rig.v w (headerHash (last two).header))
  left <- utxoSet rig.db
  (length left, left == coins) `shouldBe` (length coins, True)
  carried `shouldReturn` hashBefore
  fmap fst <$> getCoinHash rig.db `shouldReturn` Just (headerHash (last one).header)
  bestOf rig.db `shouldReturn` Just (headerHash (last one).header)
  getValidated rig.db `shouldReturn` Validated (Just 1) (Just 1) (Just 6)
  -- and the block goes in again
  connectAt rig 107 two `shouldReturn` Right ()
  carried `shouldReturn` between

recovers :: Network -> IO ()
recovers net = do
  let base = grow net 12 []
  kept <- withRig net defaultValidationConfig $ \rig -> do
    connectAll rig [] base
    getChainStateVal rig.db (headerHash (last base).header)
  withRig net defaultValidationConfig $ \rig -> do
    -- as an older store imported them: no state is kept
    forM_ base $ \b -> do
      let node = nodeOf base b
      modifyIORef' rig.headers (Map.insert (headerHash b.header) (node.height, b.header.timestamp))
      runWriter net rig.db quiet (\w -> void (importBlock w b node))
    getChainStateVal rig.db (headerHash (last base).header) `shouldReturn` Nothing
    Just bd <- Q.getBlock rig.db (headerHash (last base).header)
    recovered <- recoverChainState rig.db bd
    (either (const Nothing) Just recovered == kept, isJust kept) `shouldBe` (True, True)
    -- and the next block is validated from it
    connectAt rig 13 (grow net 1 base) `shouldReturn` Right ()
    getValidated rig.db `shouldReturn` Validated (Just 13) (Just 13) (Just 13)

cached :: Network -> IO ()
cached net = withRig net defaultValidationConfig $ \rig -> do
  let base = grow net 105 []
      cb n = firstTx (base !! (n - 1))
      seen = spend net (cb 1)
      unseen = spend net (cb 2)
      full = base <> [mineOn net base [seen, unseen]]
  connectAll rig [] base
  -- the mempool validates one of the two, with the coins and the context
  -- of the next block
  let coin = Utxo {output = firstOut (cb 1), height = 1, coinbase = True}
      view op = if op == OutPoint (txHash (cb 1)) 0 then Just coin else Nothing
      ctx = ChainContext {height = 106, medianTimePast = (last base).header.timestamp, medianTimeAt = const Nothing}
  verdict <- checkTransaction rig.v ctx view seen
  case verdict of
    TxAccepted _ -> return ()
    TxRefused r -> expectationFailure ("refused: " <> T.unpack r.reason)
  Cache.entries rig.v.cache `shouldReturn` 1
  connectAt rig 106 full `shouldReturn` Right ()
  totals <- readTotals rig.v
  (totals.scriptsRun, totals.scriptsCached) `shouldBe` (1, 1)
  -- the block used the entry
  Cache.entries rig.v.cache `shouldReturn` 0
  -- a transaction that fails is refused with the reason of the node, and
  -- does not enter the cache
  let bad = spendWith net otherKey (cb 3)
      coin3 = Utxo {output = firstOut (cb 3), height = 3, coinbase = True}
      view3 op = if op == OutPoint (txHash (cb 3)) 0 then Just coin3 else Nothing
  checkTransaction rig.v (ChainContext 107 ctx.medianTimePast (const Nothing)) view3 bad >>= \case
    TxAccepted _ -> expectationFailure "a bad signature was accepted"
    -- Bitcoin Core 32.1 classes a script that fails in its mempool with
    -- what it does not relay; Bitcoin Cash Node runs it again with the
    -- flags of a block, and says that it breaks the rules
    TxRefused r -> r.kind `shouldBe` (if net.chain == Bitcoin then TxNotRelayed else TxBreaksRules)
  Cache.entries rig.v.cache `shouldReturn` 0

--------------------------------------------------------------------------------
-- The chain that a store follows
--------------------------------------------------------------------------------

follows :: Network -> IO ()
follows net = withRig net defaultValidationConfig $ \rig -> do
  -- a tree of headers: a trunk of 5, a branch A of 3 on it and a branch B
  -- of 4, the second of B with a coinbase of its own so that it is
  -- another block than the first of A
  let trunk = grow net 5 []
      a = grow net 3 trunk
      b = grow net 3 (trunk <> [mineWith net trunk [coinbasePaying net 6 1] id])
      hashAt chain n = headerHash (chain !! (n - 1)).header
      headerAt ch chain n = chainGetBlock ch (hashAt chain n) >>= maybe (fail "no such header") return
      followed vc = headerHash . (.header) <$> validBest vc
  -- marks that the store kept itself, before the node kept them
  now <- round <$> getPOSIXTime
  writeBatch
    rig.db.db
    [ insertOp (InvalidKey (hashAt b 8)) InvalidVal {height = 8, reason = "bad-cb-amount", time = now},
      insertOp FormerTipsKey [hashAt a 8]
    ]
  withPublisher $ \pub ->
    N.withChain (N.ChainConfig {db = rig.db.db, cf = Nothing, net, pub, timeout = 60, logger = nodeLogger quiet}) $
      \ch -> do
      vc <- newValidChain ch rig.db
      -- they are gone: the node keeps the marks now
      listInvalid rig.db `shouldReturn` []
      retrieve rig.db.db FormerTipsKey `shouldReturn` (Nothing :: Maybe [BlockHash])
      forM_ [map (.header) a, map (.header) (drop 5 b)] $ \hs -> do
        chk <- N.chainCheckHeaders ch hs
        N.chainCommitHeaders ch chk
      -- no block failed: the best header of the node
      followed vc `shouldReturn` hashAt b 9
      invalidBlocks vc `shouldReturn` 0
      -- the third block of B fails: the node goes to the best tip that no
      -- mark covers, A, which has more work than what is left of B
      headerAt ch b 8 >>= markInvalid vc
      followed vc `shouldReturn` hashAt a 8
      onValidChain vc (hashAt b 9) `shouldReturn` False
      onValidChain vc (hashAt a 7) `shouldReturn` True
      -- a block on a marked block is invalid too
      isInvalid vc (hashAt b 9) `shouldReturn` True
      isInvalid vc (hashAt b 7) `shouldReturn` False
      invalidBlocks vc `shouldReturn` 1
      -- the genesis block is never marked
      markInvalid vc (genesisNode net)
      invalidBlocks vc `shouldReturn` 1

--------------------------------------------------------------------------------
-- A store and a scripted peer
--------------------------------------------------------------------------------

-- | A store whose two peers are the scripted one, with no Redis: it syncs
-- its blocks, which is all these tests look at.
withScriptedStore :: Network -> Scripted -> (Store -> IO a) -> IO a
withScriptedStore net s go = withRamDir $ \dir -> withScriptedStoreIn dir net s go

-- | A store with its database in this folder, which outlives it: what a
-- restart of the store finds.
withScriptedStoreIn :: FilePath -> Network -> Scripted -> (Store -> IO a) -> IO a
withScriptedStoreIn dir net s go =
  withTestLog $ \logger _ ->
    withStore
      StoreConfig
        { maxPeers = 2,
          initPeers = ["unix:scripted-a", "unix:scripted-b"],
          peerPermissions = mempty,
          foreignPeers = False,
          validation = Just defaultValidationConfig,
          discover = False,
          db = dir,
          blocks = dir </> "blocks",
          settled = Nothing,
          net = net,
          redis = Nothing,
          gap = 32,
          initGap = 20,
          redisMaxXPubs = 10000,
          xpubs = defaultXPubConfig,
          blockWindow = 64,
          mempoolTimeout = 14,
          maxMempool = 0,
          mirrorRoom = Mirror.defaultRoom,
          peerTimeout = 60,
          blockStall = 10,
          blockPing = 5,
          mempoolWait = 20,
          maxPeerLife = 48 * 3600,
          connect = connectTo s,
          followRpc = Nothing,
          followRpcSocket = Nothing,
          followZmq = Nothing,
          followBlocks = Nothing,
          ownBlocks = False,
          peering = noPeering,
          clocks = defaultClocks,
          stats = Nothing,
          bloom = True,
          maxOpenFiles = Just 256,
          writeBufferSize = Just (16 * 1024 * 1024),
          maxWalSize = Just (64 * 1024 * 1024),
          backgroundJobs = Nothing,
          blockCache = Just (16 * 1024 * 1024),
          logger = logger
        }
      go

waitUntil :: Int -> String -> IO Bool -> IO ()
waitUntil secs what check = go (secs * 4)
  where
    go n = do
      ok <- check
      unless ok $ do
        when (n <= (0 :: Int)) $ expectationFailure ("Gave up waiting for " <> what)
        threadDelay 250000
        go (n - 1)

waitBest :: Store -> Block -> IO ()
waitBest store b =
  waitUntil 120 "the store to have a block as its best" $
    (== Just (headerHash b.header)) <$> Q.getBestBlock store.db

-- | The validation of a store that has one.
validationOf :: Store -> IO (Validation, ValidChain)
validationOf store = peersOf store >>= maybe (fail "the store does not validate") return . (.validation)

-- | The parts of the peer-to-peer node of a store of peers, which every
-- store of this module is.
peersOf :: Store -> IO NodeParts
peersOf store = maybe (fail "the store follows a node, and has no peer-to-peer node") return store.node

-- | The consensus of the block store of a store of peers.
consensusOf :: Store -> IO Consensus.Consensus
consensusOf store = case store.block of
  Just b -> atomically (blockStoreConsensus b)
  Nothing -> fail "the store follows a node, and has no block store of peers"

-- | Wait until a store has refused a block, and give the reject string.
waitRefused :: String -> Store -> Block -> IO Text
waitRefused what store b = do
  (v, _) <- validationOf store
  let found = lookup (headerHash b.header) . (.refusals) <$> readTotals v
  waitUntil 60 ("the store to refuse a block with " <> what) (isJust <$> found)
  fromMaybe "" <$> found

-- | The @consensus@ section of the health ("Haskoin.Store.Consensus"): a
-- header without the work changes nothing, a block with the work that
-- breaks a rule makes the store unsound, and the next block that passes
-- every check makes it sound again, with the refusal kept.
consensusTest :: Network -> IO ()
consensusTest net = do
  let base = grow net 110 []
      good = mineOn net base []
      bad = mineOn net base [spendWith net otherKey (firstTx (base !! 1))]
      -- the good block with a nonce that fails the proof of work
      weak :: Block
      weak = case good.header of
        BlockHeader v p m t b _ ->
          case [h | n <- [0 ..], let h = BlockHeader v p m t b n, not (isValidPOW net h)] of
            h : _ -> Block h good.txs
            [] -> error "every nonce passes"
      state :: Store -> IO Consensus.Consensus
      state = consensusOf
  s <- newScripted net
  announce s base
  withScriptedStore net s $ \store -> do
    waitBest store (last base)
    c0 <- state store
    (Consensus.sound c0, isJust c0.refused) `shouldBe` (True, False)
    -- a header without the work: the node turns it away
    announce s (base <> [weak])
    threadDelay 3000000
    peersOf store >>= \n -> chainGetBlock n.chain (headerHash weak.header) `shouldReturn` Nothing
    c1 <- state store
    (Consensus.sound c1, isJust c1.refused) `shouldBe` (True, False)
    -- a block with the work that breaks a rule
    announce s (base <> [bad])
    _ <- waitRefused "a bad script" store bad
    c2 <- state store
    Consensus.sound c2 `shouldBe` False
    fmap (\r -> (r.hash, r.height)) c2.refused `shouldBe` Just (headerHash bad.header, 111)
    (consensusHealth c2).sound `shouldBe` False
    -- the next block that passes every check clears it, and the refusal
    -- stays for the operator to read
    announce s (base <> [good])
    waitBest store good
    c3 <- state store
    Consensus.sound c3 `shouldBe` True
    fmap (.hash) c3.refused `shouldBe` Just (headerHash bad.header)

-- | The consensus section after a restart ("Haskoin.Store.Consensus"): a
-- refusal that no block cleared fails the health from the first moment
-- of the next start, with the same refusal; once a block cleared it, the
-- next start is sound, and still shows the refusal.
consensusRestartTest :: Network -> IO ()
consensusRestartTest net = do
  let base = grow net 110 []
      good = mineOn net base []
      bad = mineOn net base [spendWith net otherKey (firstTx (base !! 1))]
      state :: Store -> IO Consensus.Consensus
      state = consensusOf
      shown c = fmap (\r -> (r.hash, r.height, r.reason, r.time)) c.refused
  s <- newScripted net
  announce s base
  withRamDir $ \dir -> do
    refused <- withScriptedStoreIn dir net s $ \store -> do
      waitBest store (last base)
      announce s (base <> [bad])
      _ <- waitRefused "a bad script" store bad
      c <- state store
      Consensus.sound c `shouldBe` False
      return c
    fmap (\(h, n, _, _) -> (h, n)) (shown refused) `shouldBe` Just (headerHash bad.header, 111)
    -- the restart: unsound before the store does anything, with the same
    -- refusal
    withScriptedStoreIn dir net s $ \store -> do
      c <- state store
      (Consensus.sound c, shown c == shown refused) `shouldBe` (False, True)
      (consensusHealth c).sound `shouldBe` False
      -- the next block that passes every check clears it
      announce s (base <> [good])
      waitBest store good
      c' <- state store
      Consensus.sound c' `shouldBe` True
    -- cleared before the restart, and still cleared after it, with the
    -- refusal shown
    withScriptedStoreIn dir net s $ \store -> do
      c <- state store
      (Consensus.sound c, shown c == shown refused) `shouldBe` (True, True)
      let h = consensusHealth c
      (h.sound, fmap (.hash) h.lastRefusal) `shouldBe` (True, Just (headerHash bad.header))

reorgTest :: Network -> IO ()
reorgTest net = do
  let base = grow net 110 []
      cb n = firstTx (base !! (n - 1))
      branch = scanl (\c tx -> c <> [mineOn net c tx]) base
      -- the branch that the store is on: three blocks, each with a spend
      old = last (branch [[spend net (cb 1)], [spend net (cb 2)], [spend net (cb 3)]])
      -- a branch with more work, whose third block has a bad script
      new = last (branch [[spend net (cb 4)], [spend net (cb 5)], [spendWith net otherKey (cb 6)], []])
      bad = new !! 112
      onBad = new !! 113
  s <- newScripted net
  announce s old
  withScriptedStore net s $ \store -> do
    waitBest store (last old)
    had <- utxoSet store.db
    (v, vc) <- validationOf store
    announce s new
    reason <- waitRefused "a bad script" store bad
    let expected = if net.chain == Bitcoin then "block-script-verify-flag-failed" else "blk-bad-inputs"
    reason `shouldSatisfy` T.isPrefixOf expected
    -- back on the branch that it came from, as the nodes do
    waitBest store (last old)
    coins <- utxoSet store.db
    (length coins, coins == had) `shouldBe` (length had, True)
    -- it went through the two good blocks of the new branch, which are
    -- no longer of its chain
    askedFor s (headerHash (new !! 111).header) `shouldReturn` True
    fmap (.main) <$> Q.getBlock store.db (headerHash (new !! 111).header) `shouldReturn` Just False
    -- nothing of the bad block is there, nor of the block on top of it,
    -- which was asked for with the others of the branch before any of
    -- them was judged
    Q.getBlock store.db (headerHash bad.header) `shouldReturn` Nothing
    Q.getBlock store.db (headerHash onBad.header) `shouldReturn` Nothing
    -- a block that is offered on that branch once the bad one is known
    -- is never asked for
    -- (its header is refused by the node, as the reference node refuses a
    -- header on a block marked invalid)
    let further = grow net 1 new
    announce s further
    threadDelay 3000000
    peersOf store >>= \n -> chainGetBlock n.chain (headerHash (last further).header) `shouldReturn` Nothing
    askedFor s (headerHash (last further).header) `shouldReturn` False
    bestOf store.db `shouldReturn` Just (headerHash (last old).header)
    invalidBlocks vc `shouldReturn` 1
    -- marked in the header chain of the node, with the block on it
    isInvalid vc (headerHash bad.header) `shouldReturn` True
    -- the blocks of the old branch came back from the block files, and
    -- were validated again
    totals <- readTotals v
    totals.blocksRefused `shouldBe` 1
    (totals.blocksFull + totals.blocksBuried) `shouldBe` 113 + 2 + 3
    -- the state of the rules after the tip is the one of the first time
    isJust <$> getChainStateVal store.db (headerHash (last old).header) `shouldReturn` True
    -- and the store goes on from there, once its branch has the most
    -- work again
    let longer = grow net 3 old
    announce s longer
    waitBest store (last longer)

-- | The stall of the end-to-end test on Bitcoin Cash Node, made certain.
-- The peer announces a block and does not give it, as a node that marked
-- it invalid after its header went out: Bitcoin Cash Node and Bitcoin
-- Core say nothing when asked for a block of a branch that is not valid.
-- Then it announces a branch with more work, which it gives. The store
-- must ask for that branch at once: it once went on waiting for the block
-- that would never come, and asked for the new branch only once the
-- syncing peer timed out, two minutes later ('peerTimeout').
--
-- The wait is shorter than the stall of the store ('blockStall', ten
-- seconds), after which it asks its other peer, which is no fix: with one
-- peer, as a store with only its own node, it waits for the timeout.
leftTest :: Network -> IO ()
leftTest net = do
  let base = grow net 5 []
      -- the block that the peer will not give, a second later than the
      -- first block of the branch that it gives, which has more work
      gone = base <> [mineWith net base [coinbase net 6] later]
      later h = BlockHeader h.version h.prev h.merkle (h.timestamp + 1) h.bits h.nonce
      new = grow net 2 base
  s <- newScripted net
  announce s base
  withScriptedStore net s $ \store -> do
    waitBest store (last base)
    announceOnly s gone
    waitUntil 30 "the peer to be asked for the block that it will not give" $
      askedFor s (headerHash (last gone).header)
    announce s new
    waitUntil 5 "the store to have the tip of the new branch" $
      (== Just (headerHash (last new).header)) <$> Q.getBestBlock store.db

--------------------------------------------------------------------------------
-- A store, a scripted peer and a node
--------------------------------------------------------------------------------

-- | Give a block to a node: nothing if the node takes it, or its reject
-- string.
submitTo :: Node -> Block -> IO (Maybe Text)
submitTo n b =
  rpc n "submitblock" [String (encodeHex (encode b))] >>= \case
    Null -> return Nothing
    String why -> return (Just why)
    other -> fail ("Unexpected answer to submitblock: " <> show other)

withOracle :: NodeKind -> (Node -> IO a) -> IO a
withOracle kind go =
  withPod (pod "validation" [nodeContainer kind]) {readyWithin = 120} $ \p -> do
    n <- Node.nodeOf kind p
    waitRpc n
    go n

oracleTest :: NodeKind -> IO ()
oracleTest kind = withOracle kind $ \n -> do
  let net = Node.nodeNetwork kind
      base = grow net 110 []
  forM_ base $ \b -> submitTo n b >>= (`shouldBe` Nothing)
  s <- newScripted net
  announce s base
  withScriptedStore net s $ \store -> do
    waitBest store (last base)
    (_, vc) <- validationOf store
    forM_ (filter (.oracle) (wrongs net)) $ \w -> do
      let bad = w.block base
          child = mineOn net (base <> [bad]) []
          mutated = w.reason `elem` ["bad-txnmrklroot", "bad-witness-merkle-match"]
      -- what the node says of it
      said <- submitTo n bad
      (w.what, maybe False (agrees w) said) `shouldBe` (w.what, True)
      announce s (base <> [bad])
      if w.early
        then do
          -- the node of the store drops the block and its peer: the
          -- block store never sees it
          heard store bad
          threadDelay 3000000
        else do
          reason <- waitRefused w.what store bad
          -- the words of the node, to the letter
          (w.what, Just reason) `shouldBe` (w.what, said)
      -- the store is where it was, and has nothing of the block
      bestOf store.db `shouldReturn` Just (headerHash (last base).header)
      Q.getBlock store.db (headerHash bad.header) `shouldReturn` Nothing
      -- a block that breaks a rule is marked; one that is not what its
      -- header commits to is not, as it may come whole from another peer
      isInvalid vc (headerHash bad.header) `shouldReturn` not mutated
      -- a block that builds on it is offered, and never asked for: the
      -- node refuses its header, as the reference node refuses a header
      -- on a block marked invalid
      unless mutated $ do
        announce s (base <> [bad, child])
        threadDelay 3000000
        peersOf store >>= \parts -> chainGetBlock parts.chain (headerHash child.header) `shouldReturn` Nothing
        askedFor s (headerHash child.header) `shouldReturn` False
        bestOf store.db `shouldReturn` Just (headerHash (last base).header)
    -- the rule of hybrid validation, against the node. A bad script
    -- under 100 blocks is refused, with the words of the node
    let near = mineOn net base [spendWith net otherKey (firstTx (base !! 6))]
        nearChain = grow net 100 (base <> [near])
    saidNear <- submitTo n near
    announce s nearChain
    reason <- waitRefused "a bad script under 100 blocks" store near
    Just reason `shouldBe` saidNear
    bestOf store.db `shouldReturn` Just (headerHash (last base).header)
    -- A bad script under 101 blocks is ACCEPTED by the store: that is
    -- the rule, and what it trades. The node refuses the same block.
    let deep = mineOn net base [spendWith net otherKey (firstTx (base !! 7))]
        deepChain = grow net 101 (base <> [deep])
    saidDeep <- submitTo n deep
    saidDeep `shouldSatisfy` isJust
    announce s deepChain
    waitBest store (last deepChain)
    fmap (.main) <$> Q.getBlock store.db (headerHash deep.header) `shouldReturn` Just True
    done <- getValidated store.db
    -- and the store says that it did not run the scripts of that block
    done.scripts `shouldSatisfy` maybe True (> 111)
    done.rules `shouldBe` Just 1
  where
    -- wait until the header chain of the store has the header of a block
    heard store b =
      waitUntil 60 "the store to hear of a block" $
        peersOf store >>= \n -> isJust <$> chainGetBlock n.chain (headerHash b.header)

syncTest :: NodeKind -> IO ()
syncTest kind = withOracle kind $ \n -> do
  let net = Node.nodeNetwork kind
  ensureWallet n
  miner <- getNewAddress n
  _ <- generateTo n 110 miner
  paid <- forM [1 .. 5 :: Int] $ \_ -> getNewAddress n >>= \a -> sendTo n a 100000000
  tip <- generateTo n 1 miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
  -- the inputs of the transactions of the last block, but the coinbase
  inputs <- fmap sum . forM paid $ \h -> do
    tx <- getRawTx n h
    return (length [() | Just (Array vin) <- [field "vin" tx], _ <- toList vin])
  withRamDir $ \dir ->
    withStore (realStore net dir n.peer) $ \store -> do
      waitUntil 120 "the store to have the chain of the node" ((== Just tip) <$> Q.getBestBlock store.db)
      (v, vc) <- validationOf store
      totals <- readTotals v
      totals.blocksRefused `shouldBe` 0
      (totals.blocksFull + totals.blocksBuried) `shouldBe` 111
      -- the headers came before the blocks: the first ten blocks were
      -- under more than 100, and the others got every rule
      totals.blocksFull `shouldSatisfy` (>= 101)
      -- every script of the last block was run by the store
      inputs `shouldSatisfy` (>= 5)
      totals.scriptsRun `shouldBe` inputs
      invalidBlocks vc `shouldReturn` 0
      done <- getValidated store.db
      (done.coins, done.rules) `shouldBe` (Just 1, Just 1)
      done.scripts `shouldSatisfy` maybe False (<= 11)
  where
    realStore net dir peer =
      StoreConfig
        { maxPeers = 1,
          initPeers = [peer],
          peerPermissions = mempty,
          foreignPeers = False,
          validation = Just defaultValidationConfig,
          discover = False,
          db = dir,
          blocks = dir </> "blocks",
          settled = Nothing,
          net = net,
          redis = Nothing,
          gap = 32,
          initGap = 20,
          redisMaxXPubs = 10000,
          xpubs = defaultXPubConfig,
          blockWindow = 64,
          mempoolTimeout = 14,
          maxMempool = 0,
          mirrorRoom = Mirror.defaultRoom,
          peerTimeout = 60,
          blockStall = 10,
          blockPing = 5,
          mempoolWait = 20,
          maxPeerLife = 48 * 3600,
          connect = withConnection,
          followRpc = Nothing,
          followRpcSocket = Nothing,
          followZmq = Nothing,
          followBlocks = Nothing,
          ownBlocks = False,
          peering = noPeering,
          clocks = defaultClocks,
          stats = Nothing,
          bloom = True,
          maxOpenFiles = Just 256,
          writeBufferSize = Just (16 * 1024 * 1024),
          maxWalSize = Just (64 * 1024 * 1024),
          backgroundJobs = Nothing,
          blockCache = Just (16 * 1024 * 1024),
          logger = quiet
        }

-- | Transactions that spend coins of the key of the tests, which the
-- wallet of the node paid: each is asked of the mempool of the node
-- (@testmempoolaccept@) and offered to the store as the path into the
-- pool offers it ('memberOfferJudged').
mempoolTest :: NodeKind -> IO ()
mempoolTest kind = withPeerBed kind $ \bed -> do
  let net = bed.net
      lock = payScript testKey
      address = fromMaybe (error "no address") (eitherToMaybe (scriptToAddressBS net lock) >>= addrToText net)
  funded <- forM [1 .. 6 :: Int] $ \_ -> do
    h <- sendTo bed.node address 100000000
    tx <- getRawTx bed.node h
    let outs = maybe [] values (field "vout" tx)
        index = [round i :: Word32 | o <- outs, isLock lock o, Just (Number i) <- [field "n" o]]
    hash <- maybe (fail "not a transaction id") return (hexToTxHash h)
    case index of
      [i] -> return (OutPoint hash i)
      _ -> fail "the wallet did not pay the key once"
  -- the block that confirms the coins: the store judges a transaction
  -- at the fleet tip, and a coin of a block above it is not there yet
  confirming <- generateTo bed.node 1 bed.miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
  let sign key coin outs v' =
        let paid = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True key)))
            unsigned = Tx v' [TxIn coin "" maxBound] outs [] 0
         in either error id (signTx net unsigned [SigInput paid 100000000 coin sigHashAll Nothing] [key])
      out value = TxOut value lock
      good = sign testKey (funded !! 0) [out 99990000] 2
      nowhere = TxHash (sha256 ("none" :: B.ByteString))
      cases :: [(String, Tx)]
      cases =
        [ ("a signature of another key", sign otherKey (funded !! 1) [out 99990000] 2),
          ("an output of dust", sign testKey (funded !! 2) [out 99989000, out 100] 2),
          ("no fee", sign testKey (funded !! 3) [out 100000000] 2),
          ("outputs worth more than its input", sign testKey (funded !! 4) [out 100000001] 2),
          ("a coin that is not there", sign testKey (OutPoint nowhere 0) [out 1000] 2)
        ]
  withMember bed $ \store _ -> do
    member <- maybe (fail "the store is no member of a fleet") return store.fleet
    -- the coins are in the block just mined: a store that offers before
    -- it has the block, and before its node has the header, takes itself
    -- for in sync and finds no coin
    waitUntil 120 "the store to have the block of the coins" ((== Just confirming) <$> Q.getBestBlock store.db)
    -- offered while the fleet tip was below that block, the good
    -- transaction was an orphan, now and then on Bitcoin Cash: the path
    -- into the pool would offer it again once the tip moved, but this
    -- test offers it once
    waitUntil 120 "the fleet tip to reach the block of the coins" ((== Just confirming) <$> readTVarIO member.tip)
    now <- round <$> getPOSIXTime
    let offer tx = go (120 :: Int)
          where
            go tries =
              memberOfferJudged member False now tx >>= \case
                (I.Again, _, Nothing) | tries > 0 -> threadDelay 500000 >> go (tries - 1)
                (verdict, _, refusal) -> return (verdict, refusal)
    -- a transaction that the node takes enters the pool
    accepted bed.node good `shouldReturn` Nothing
    offer good >>= \(verdict, refusal) -> (verdict, (.reason) <$> refusal) `shouldBe` (I.Settled, Nothing)
    memberSettled member [txHash good] `shouldReturn` Just [True]
    forM_ cases $ \(what, tx) -> do
      said <- accepted bed.node tx
      (what, isJust said) `shouldBe` (what, True)
      (verdict, refusal) <- offer tx
      if said == Just "missing-inputs" || said == Just "bad-txns-inputs-missingorspent"
        then -- the store looks for the coins first: the transaction waits
        -- for the one that makes them, as an orphan does in a node
          (what, verdict, refusal) `shouldBe` (what, I.Orphan [nowhere], Nothing)
        else do
          -- refused, with the words of the node
          (what, (.reason) <$> refusal) `shouldBe` (what, said)
          -- a refusal for the fee alone is settled, so that a child that
          -- pays for it can bring it in as a package (the reconsiderable
          -- refusals of Bitcoin Core); any other refusal is forged
          let expected
                | maybe False (`elem` ["min relay fee not met", "mempool min fee not met"]) said = I.Settled
                | otherwise = I.Forged
          (what, verdict) `shouldBe` (what, expected)
          memberSettled member [txHash tx] `shouldReturn` Just [False]
    (v, _) <- validationOf store
    totals <- readTotals v
    totals.txsRefused `shouldBe` 4
  where
    values = \case
      Array a -> toList a
      _ -> []
    isLock lock o = (field "scriptPubKey" o >>= textField "hex") == Just (encodeHex lock)
    -- what the mempool of the node says of a transaction: nothing if it
    -- would take it, or its reject string
    accepted n tx =
      rpc n "testmempoolaccept" [Array (pure (String (encodeHex (encode tx))))] >>= \case
        Array rs | [r] <- toList rs -> case field "allowed" r of
          Just (Bool True) -> return Nothing
          _ -> return (bare <$> textField "reject-reason" r)
        other -> fail ("Unexpected answer to testmempoolaccept: " <> show other)
    -- Bitcoin Cash Node writes the number of the class of a refusal in
    -- front of its reject string, as in "16: bad-txns-in-belowout"
    bare why = case T.breakOn ": " why of
      (code, rest) | not (T.null rest), T.all (`elem` ['0' .. '9']) code -> T.drop 2 rest
      _ -> why
