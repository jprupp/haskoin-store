-- | The reads of a request below the fold height, held to the reads that
-- they replace, kept here as the oracle of each test:
--
-- * the searches of a block by time, which read the headers of the table
--   of blocks in memory, and read whole blocks from the node's files
--   before ('oldView');
-- * the balances of many addresses, the settled ones looked up several
--   at once and the deltas of the tip layer read together, and before
--   one address after the other ('oldBalances');
-- * the unspent outputs of the database read together, which were read
--   one by one;
-- * the short ids of Blockchain.info, which answered nothing below the
--   fold height: what they answer there for a transaction is what they
--   answered for it above, before a fold.
--
-- The store of the tests is a bootstrap of the regtest chain of the test
-- data with a margin of 125 blocks, which then imports the blocks above
-- its end height into the tip layer, as a store that follows a node.
module Haskoin.Store.SettledReadsSpec (spec) where

import Control.Exception (SomeException, bracket, finally, throwIO, try)
import Control.Monad (foldM_, forM)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Data.ByteString qualified as B
import Data.Containers.ListUtils (nubOrd)
import Data.Maybe (fromMaybe, maybeToList)
import Data.Aeson.Encoding (encodingToLazyByteString)
import Data.IntMap.Strict qualified as IntMap
import Data.Serialize (encode)
import Haskoin
  ( Address (..),
    Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    OutPoint (..),
    Tx (..),
    TxOut (..),
    btcRegTest,
    headerHash,
    ripemd160,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.BlockNode (BlockNode (..), headerWork)
import Haskoin.Store.Bootstrap (Settings (..), bootstrap, describeFailure)
import Haskoin.Store.Bootstrap.Model (chainOf, placesOf, stillFolder)
import Haskoin.Store.ChainView (ChainHeader (..), ChainView (..))
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Data
  ( Balance,
    BinfoTxId (..),
    BlockData (..),
    Spender (..),
    UnixTime,
    encodeBinfoTxId,
    toTransaction,
    zeroBalance,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..), emptyPool)
import Haskoin.Store.Database.Query.Settled (layeredHeader, layeredRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withGenerations, withLayeredReader)
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.Database.Writer (runWriter)
import Haskoin.Store.Follower (headerChainView, storeChainView)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Logic (importBlockAt)
import Haskoin.Store.Settled.Generations (closeGenerations, newGenerations)
import Haskoin.Store.Settled.RegtestData (regtestFiles, withFolderOf)
import Haskoin.Store.TestBlocks (coinbaseTx)
import Haskoin.Store.TipLayer.Fold (foldStore)
import Haskoin.Store.TipLayer.Start (takeOver)
import Haskoin.Util.Marshal (MarshalJSON (..))
import System.Directory (renameDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck
  ( Gen,
    chooseInt,
    elements,
    forAll,
    ioProperty,
    listOf1,
    property,
    shuffle,
    sublistOf,
    (===),
  )

-- | A store of the tests: see the head of the module.
data Store = Store
  { -- | the database, with its settled files
    db :: DatabaseReader,
    -- | the folder of the node's block files, which the store reads
    node :: FilePath,
    -- | the fold height
    fold :: BlockHeight,
    -- | the height of the best block
    best :: BlockHeight,
    -- | the blocks of the chain, by height
    chain :: [(BlockHeight, Block)],
    -- | the folder of the settled files
    settledDir :: FilePath
  }

spec :: Spec
spec = do
  describe "the searches of a block by time" $ do
    modifyMaxSuccess (const 300) . it "are those that read whole blocks, on chains of any times" $
      property . forAll madeChain $ \chain -> forAll (asked chain) $ \questions -> ioProperty $ do
        let (new, old) = views chain
        (===) <$> answers old questions <*> answers new questions
  aroundAll withStore $ do
    describe "a header at a height" $
      it "is that of the block read whole, below the fold height, at it and above" $ \s -> do
        q <- layeredRead s.db emptyPool
        wrong <- forM [0 .. s.best + 2] $ \height -> do
          new <- layeredHeader s.db height
          old <- fmap headerOf <$> oldMainAt q height
          pure [height | new /= old]
        (s.fold > 100, s.best > s.fold, concat wrong) `shouldBe` (True, True, [])
    describe "the searches of a block by time of a store" $ do
      it "are those that read whole blocks, for every time of the chain and around it" $ \s -> do
        times <- chainTimes s
        let questions = [Question t h | (t, h) <- zip (nearTimes times) (cycle [0 .. s.best + 1])]
        old <- answers (oldStoreView s.db) questions
        new <- answers (storeChainView s.db (pure Nothing)) questions
        (length questions > 500, new == old) `shouldBe` (True, True)
      it "read nothing of the node's files" $ \s -> do
        times <- chainTimes s
        let questions = [Question t (s.fold `div` 2) | t <- take 40 (nearTimes times)]
        expected <- answers (storeChainView s.db (pure Nothing)) questions
        (new, old) <- withoutFolder s.node $ do
          new <- answers (storeChainView s.db (pure Nothing)) questions
          old <- try (answers (oldStoreView s.db) questions)
          pure (new, old :: Either SomeException [Answer])
        (new == expected, either (const True) (const False) old) `shouldBe` (True, True)

    describe "the balances of many addresses" $
      modifyMaxSuccess (const 30) . it "are those of each address alone" $ \s ->
        property . forAll (someAddresses s) $ \as -> ioProperty $ do
          q <- layeredRead s.db emptyPool
          new <- q.getBalances as
          old <- oldBalances q as
          pure (new === old)
    describe "the unspent outputs of the database, read together" $
      modifyMaxSuccess (const 30) . it "are those read one by one" $ \s ->
        property . forAll (someOutpoints s) $ \ps -> ioProperty $ do
          new <- Q.getUnspents s.db ps
          old <- mapM (Q.getUnspent s.db) ps
          pure (new === old)

  describe "the short ids of Blockchain.info" $
    it "answer for a transaction below the fold height what they answered above it" $
      withStore $ \s -> do
        let target = s.fold + 60
            folded = [tx | (h, b) <- s.chain, h > s.fold, h <= target, tx <- b.txs]
            older = [tx | (h, b) <- s.chain, h <= s.fold, tx <- b.txs]
            json = map (map (encodingToLazyByteString . marshalEncoding btcRegTest . toTransaction btcRegTest))
        atTip <- layeredRead s.db spendingPool
        above <- mapM (atTip.getNumTxData . shortId) folded
        settledNow <- mapM (atTip.getNumTxData . shortId) older
        byId <- mapM (atTip.getTxData . txHash) older
        _ <- foldStore btcRegTest s.db quiet s.settledDir target (\_ -> pure ())
        settledNowQ <- layeredRead s.db spendingPool
        below <- mapM (settledNowQ.getNumTxData . shortId) folded
        (length folded > 100, map length above == map (const 1) folded) `shouldBe` (True, True)
        (below == above, json below == json above) `shouldBe` (True, True)
        (settledNow == map maybeToList byId, json settledNow == json (map maybeToList byId)) `shouldBe` (True, True)

-- | The short id of Blockchain.info of a transaction.
shortId :: Tx -> Word64
shortId tx = case encodeBinfoTxId True (txHash tx) of
  BinfoTxIdIndex i -> i
  BinfoTxIdHash _ -> error "a short id is a number"

-- | A pool that spends the first output of some transactions.
spendingPool :: PoolReads
spendingPool =
  emptyPool
    { bodies = \hs -> pure [(Nothing, spends h) | h <- hs]
    }
  where
    spends h
      | B.head (encode h) `mod` 3 == 0 = IntMap.singleton 0 (Spender (txHash (coinbaseTx 100003)) 0)
      | otherwise = IntMap.empty

-------------------------------------------------------------------------------
-- Balances and unspent outputs
-------------------------------------------------------------------------------

-- | The balances of addresses as they were read: the settled balance and
-- the delta of the tip layer of each in turn, then the pool, which is
-- what the balance of one address is ('getBalance'), unchanged. The
-- oracle of the tests.
oldBalances :: StoreRead -> [Address] -> IO [Balance]
oldBalances q = mapM (\a -> fromMaybe (zeroBalance a) <$> q.getBalance a)

-- | Addresses of the chain, paid in settled blocks, in the tip layer or
-- both, in any order and some twice, with addresses of no block.
someAddresses :: Store -> Gen [Address]
someAddresses s = do
  let paid =
        nubOrd
          [a | (_, b) <- s.chain, tx <- b.txs, o <- tx.outputs, Right a <- [scriptToAddressBS btcRegTest o.script]]
      never = [PubKeyAddress (ripemd160 (B.singleton n)) | n <- [1 .. 20]]
  some <- sublistOf paid
  again <- sublistOf some
  others <- sublistOf never
  shuffle (take 300 some <> take 20 again <> others)

-- | Outputs of the chain, settled, made in the tip layer, spent there or
-- not, and outputs of no transaction, in any order.
someOutpoints :: Store -> Gen [OutPoint]
someOutpoints s = do
  let outs =
        [ OutPoint (txHash tx) (fromIntegral i)
        | (_, b) <- s.chain,
          tx <- b.txs,
          (i, _) <- zip [0 :: Int ..] tx.outputs
        ]
      none = [OutPoint (txHash tx) 999 | (_, b) <- take 5 s.chain, tx <- b.txs]
  some <- sublistOf outs
  others <- sublistOf none
  shuffle (take 400 some <> others)

-------------------------------------------------------------------------------
-- The searches of a block by time
-------------------------------------------------------------------------------

-- | A question to the four searches of a chain view: a time, and a height
-- for 'ancestor'.
data Question = Question !UnixTime !BlockHeight
  deriving (Show)

-- | What the four searches answer to a question.
data Answer = Answer
  { first :: !(Maybe BlockHash),
    lastOne :: !(Maybe BlockHash),
    mtp :: !(Either String (Maybe BlockHash)),
    ancestor :: !(Either String (Maybe ChainHeader))
  }
  deriving (Eq, Show)

answers :: ChainView -> [Question] -> IO [Answer]
answers view = mapM $ \(Question t height) -> do
  best <- view.best
  Answer
    <$> view.firstAtOrAfter t
    <*> view.lastAtOrBefore t
    <*> view.firstMtpAtOrAfter t
    <*> view.ancestor height best

-- | A made-up chain: the times of its blocks, from the genesis block, in
-- no order, and heights below the best one that it has no block at, as a
-- corrupt chain, where a search by median time past fails.
data Chain = Chain
  { times :: ![Word32],
    holes :: !(Set.Set BlockHeight)
  }
  deriving (Show)

madeChain :: Gen Chain
madeChain = do
  n <- chooseInt (1, 120)
  spread <- elements [0, 600, 7200, 100000]
  times <- forM [0 .. n - 1] $ \i -> do
    noise <- chooseInt (-spread, spread)
    pure (fromIntegral (1500000000 + 600 * i + noise))
  holes <- elements [[], [], [], [1 .. n - 2]] >>= sublistOf >>= \hs -> pure (take 2 hs)
  pure Chain {times, holes = Set.fromList (map fromIntegral holes)}

-- | Questions about a chain: times around those of its blocks, and any
-- height, above its best one too.
asked :: Chain -> Gen [Question]
asked chain = listOf1 $ do
  t <- elements (nearTimes chain.times)
  height <- chooseInt (0, length chain.times + 1)
  pure (Question t (fromIntegral height))

-- | Each time, the second before and the second after it.
nearTimes :: [Word32] -> [UnixTime]
nearTimes ts = concat [[t - 1, t, t + 1] | t <- map fromIntegral ts]

-- | The chain view of the store of a made-up chain, and the one of before.
views :: Chain -> (ChainView, ChainView)
views chain = (headerChainView top top headerAt, oldView (blockOf <$> top) (pure . fmap blockOf . found))
  where
    headers = chainHeaders chain.times
    byHeight = Map.fromList [(h.height, h) | h <- headers, Set.notMember h.height chain.holes]
    found height = Map.lookup height byHeight
    headerAt = pure . found
    top = maybe (throwIO (userError "a made-up chain with no block")) pure (listToMaybe (reverse headers))

-- | The headers of a made-up chain, each on the one before.
chainHeaders :: [Word32] -> [ChainHeader]
chainHeaders = go 0 "0000000000000000000000000000000000000000000000000000000000000000"
  where
    go _ _ [] = []
    go height prev (t : ts) =
      let header = blockHeader height prev t
       in ChainHeader {header, height} : go (height + 1) (headerHash header) ts

blockHeader :: Word32 -> BlockHash -> Word32 -> BlockHeader
blockHeader nonce prev timestamp =
  BlockHeader
    { version = 1,
      prev,
      merkle = "0000000000000000000000000000000000000000000000000000000000000000",
      timestamp,
      bits = 0x207fffff,
      nonce
    }

-- | A block of a header, as the old searches had it: only its header and
-- its height matter to them.
blockOf :: ChainHeader -> BlockData
blockOf found =
  BlockData
    { height = found.height,
      main = True,
      work = 0,
      header = found.header,
      size = 0,
      weight = 0,
      txs = [],
      outputs = 0,
      fee = 0,
      subsidy = 0
    }

headerOf :: BlockData -> ChainHeader
headerOf bd = ChainHeader {header = bd.header, height = bd.height}

-- | The block of the main chain at a height, as the old searches read it:
-- through the queries of a request, whole.
oldMainAt :: StoreRead -> BlockHeight -> IO (Maybe BlockData)
oldMainAt q height = do
  hs <- q.getBlocksAtHeight height
  bds <- mapM q.getBlock hs
  pure (listToMaybe [bd | Just bd <- bds, bd.main])

-- | The chain view of a store as it was, with each probe of a search a
-- block read whole through the queries of a request.
oldStoreView :: DatabaseReader -> ChainView
oldStoreView db = oldView ownBest (\height -> layeredRead db emptyPool >>= (`oldMainAt` height))
  where
    ownBest =
      Q.getBestBlock db >>= \case
        Just h -> Q.getBlock db h >>= maybe (throwIO (userError "The store lacks its best block")) pure
        Nothing -> throwIO (userError "The database of the store has no best block")

-- | The searches as they were, on the store's best block and a block at a
-- height ('Haskoin.Store.Follower.storeChainView' before it read headers):
-- the oracle of the tests.
oldView :: IO BlockData -> (BlockHeight -> IO (Maybe BlockData)) -> ChainView
oldView ownBest mainAt =
  ChainView
    { best = headerOf <$> ownBest,
      ancestor = \height tip ->
        if height > tip.height
          then pure (Right Nothing)
          else
            mainAt height >>= \case
              Just bd -> pure (Right (Just (headerOf bd)))
              Nothing -> pure (Left ("the store does not have a block at height " <> show height <> " yet")),
      firstAtOrAfter = \q -> fmap hashOf <$> search False (byTime q),
      lastAtOrBefore = \q -> fmap hashOf <$> search True (byTime q),
      firstMtpAtOrAfter = \q -> fmap (fmap hashOf) <$> searchEither False (byMtp q)
    }
  where
    hashOf bd = headerHash bd.header
    byTime :: UnixTime -> BlockData -> IO (Either () Ordering)
    byTime q bd = pure (Right (fromIntegral bd.header.timestamp `compare` q))
    byMtp :: UnixTime -> BlockData -> IO (Either String Ordering)
    byMtp q bd = do
      parents <- mapM mainAt [bd.height - min bd.height 10 .. bd.height]
      case sequence parents of
        Just (p : ps) -> pure (Right (fromIntegral (medianOf (fmap (.header.timestamp) (p :| ps))) `compare` q))
        _ -> pure (Left ("the store lacks a block of the eleven up to height " <> show bd.height))
    medianOf :: NonEmpty Word32 -> Word32
    medianOf ts = NE.sort ts NE.!! (length ts `div` 2)
    search top f = either (\() -> Nothing) id <$> searchEither top f
    searchEither :: Bool -> (BlockData -> IO (Either e Ordering)) -> IO (Either e (Maybe BlockData))
    searchEither top f = do
      a <- mainAt 0
      b <- ownBest
      case a of
        Nothing -> pure (Right Nothing)
        Just a' -> go a' b
      where
        go a b = do
          m <- mainAt (a.height + (b.height - a.height) `div` 2)
          case m of
            Nothing -> pure (Right Nothing)
            Just m' ->
              f a >>= either (pure . Left) (\a' ->
                f b >>= either (pure . Left) (\b' ->
                  f m' >>= either (pure . Left) (\mo -> r (a, a') (b, b') (m', mo))))
        r (a, a') (b, b') (m, m')
          | if top then a' == GT else b' == LT = pure (Right Nothing)
          | not top && a' /= LT = pure (Right (Just a))
          | top && b' /= GT = pure (Right (Just b))
          | b.height - a.height <= 1 = pure (Right (Just (if top then a else b)))
          | a' /= GT && m' /= LT = go a m
          | m' /= GT && b' /= LT = go m b
          | otherwise = pure (Right Nothing)

-- | The times of the blocks of the store's chain.
chainTimes :: Store -> IO [Word32]
chainTimes s = forM [0 .. s.best] $ \height ->
  layeredHeader s.db height >>= maybe (fail ("no block at height " <> show height)) (pure . (.header.timestamp))

-- | An action with the folder of the node's files moved away.
withoutFolder :: FilePath -> IO a -> IO a
withoutFolder folder action = do
  renameDirectory folder gone
  action `finally` renameDirectory gone folder
  where
    gone = folder <> "-gone"

-------------------------------------------------------------------------------
-- The store
-------------------------------------------------------------------------------

quiet :: Logger
quiet = Logger {level = LevelError, source = "", push = \_ -> pure ()}

-- | The store of the tests: see the head of the module.
withStore :: (Store -> IO ()) -> IO ()
withStore go = withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
  chain <- chainOf btcRegTest node
  let settings =
        Settings
          { net = btcRegTest,
            source = stillFolder node,
            indexDir = out </> "settled",
            buildDir = out </> "build",
            dbDir = out </> "db",
            processors = Just 2,
            memory = Nothing,
            margin = 125,
            bestBlock = Nothing,
            nodeCoins = Nothing,
            keepTemporary = False
          }
  _ <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
  withLayeredReader btcRegTest 20 20 settings.dbDir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader ->
    bracket (openNodeReader btcRegTest node >>= either throwIO pure) closeBlockReader $ \files -> do
      let db0 = reader {blockFiles = Just files}
      taken <- follow db0 settings.indexDir node chain
      gens <- newGenerations btcRegTest settings.indexDir node
      let db = withGenerations gens db0
      best <- maybe (fail "no best block") pure =<< Q.getBestBlock db
      top <- maybe (fail "no best block data") pure =<< Q.getBlock db best
      let store = Store {db, node, fold = taken.height, best = top.height, chain, settledDir = settings.indexDir}
      go store `finally` closeGenerations gens

-- | The store takes over from the bootstrap, and imports the blocks of the
-- chain above its end height, without validation, with the places of
-- their records in the node's files, as the follower of a store does.
follow :: DatabaseReader -> FilePath -> FilePath -> [(BlockHeight, Block)] -> IO SettledVal
follow db settled node blocks = do
  places <- placesOf db.net node
  taken <- runWriter db.net db quiet (`takeOver` settled) >>= maybe (fail "nothing to take over") pure
  top <- Q.getBlock db taken.hash >>= maybe (fail "no block of the end height") pure
  let above = drop 1 (dropWhile ((/= taken.hash) . headerHash . (.header)) (map snd blocks))
      step (height, work) block = do
        let work' = work + headerWork block.header
            n = BlockNode {header = block.header, height = height + 1, work = work'}
        at <- maybe (fail "a block of the chain has no place in the files") pure $
          Map.lookup (headerHash block.header) places
        _ <- runWriter db.net db quiet (\w -> importBlockAt w block n at)
        pure (height + 1, work')
  foldM_ step (top.height, top.work) above
  pure taken
