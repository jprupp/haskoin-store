-- | The heads of the addresses of an extended public key
-- ("Haskoin.Store.XPub.Heads"): that they are read right from the index,
-- that those made from the heads of an earlier block are those of a full
-- read, and that the pages of transactions and unspent outputs read with
-- them are the pages read without, for every limit, offset and start, with
-- and without transactions in the pool.
--
-- The world is a database with block files, in which a history of payments
-- among a few addresses is mined: each payment spends a coin of a block
-- before it and pays some of the addresses.
module Haskoin.Store.XPub.HeadsSpec (spec) where

import Control.Exception (finally, throwIO)
import Control.Monad (forM, forM_)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub, sortOn)
import Data.Ord (Down (..))
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import Haskoin
  ( Address (..),
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    btcRegTest,
    deriveXPubKey,
    makeXPrvKey,
    ripemd160,
    txHash,
  )
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Common (Limits (..), Start (..), StoreRead (..))
import Haskoin.Store.Data
  ( Balance (..),
    BlockData (..),
    BlockRef (..),
    DeriveType (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    applySummary,
    emptyPool,
    pooledRead,
    xPubKnownTxs,
    xPubKnownUnspents,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (MemSummary (..))
import Haskoin.Store.Histories (mineIn, openLayered, startChainIn)
import Haskoin.Store.Integration.BlockWriter (ChainWriter, maxBlockFileSize, newChainWriter)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.TestBlocks (coinbaseTx)
import Haskoin.Store.XPub.Heads
import Haskoin.Store.XPub.Layer (Layer (..))
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = do
  describe "the heads of an xpub, read from the index" $ do
    it "are the newest two transactions of each address, for none, one, two and more" $
      withMined $ \db w -> do
        forM_ (build fixed) (mineIn w db . map fst)
        l <- layerAtTip db
        h <- readHeads (Q.getTxHeads db headSize) l
        refs <- forM [0 .. 4] $ \i -> map (.block) <$> (pooledRead db emptyPool).getAddressTxs (addrOf i) everything
        (h.external <> h.change) `shouldBe` map (take headSize) refs
        map length refs `shouldBe` [0, 2, 1, 4, 2]
        decodeHeads (encodeHeads h) `shouldBe` Right h
        headsFit l h `shouldBe` True
    it "do not fit a layer of another block, nor one whose counts they do not have" $
      withMined $ \db w -> do
        forM_ (build fixed) (mineIn w db . map fst)
        l <- layerAtTip db
        h <- readHeads (Q.getTxHeads db headSize) l
        headsFit l (Heads (B.replicate 32 8) h.external h.change) `shouldBe` False
        headsFit l (Heads h.block (drop 1 h.external) h.change) `shouldBe` False
        headsFit l (Heads h.block (map (take 1) h.external) h.change) `shouldBe` False
        headsFit l (Heads h.block h.external (map reverse h.change)) `shouldBe` False
  describe "the heads of an xpub made from those of an earlier block" $ do
    it "are the heads of a full read, and read only the addresses that blocks touched" $
      withMaxSuccess 10 $
        forAll history $ \h ->
          forAll (choose (0, length h)) $ \k ->
            forAll (listOf (choose (0, nAddrs - 1))) $ \extra ->
              ioProperty $ withMined $ \db w -> do
                let (earlier, later) = splitAt k (build h)
                    index = Q.getTxHeads db headSize
                forM_ earlier (mineIn w db . map fst)
                old <- layerAtTip db
                oldHeads <- readHeads index old
                forM_ later (mineIn w db . map fst)
                new <- layerAtTip db
                let touched = HashSet.fromList (map addrOf (extra <> concatMap snd (concat later)))
                asked <- newIORef []
                full <- readHeads index new
                delta <-
                  advancedHeads
                    (`HashSet.member` touched)
                    (\as -> modifyIORef' asked (as <>) >> index as)
                    oldHeads
                    new
                readAgain <- readIORef asked
                return $
                  (delta === full)
                    .&&. counterexample
                      "an address that no block touched was read again"
                      (all (`HashSet.member` touched) readAgain)
  describe "a page read with heads" $ do
    it "is the page read without, for every limit, offset and start, with and without the pool" $
      withMaxSuccess 10 $
        forAll history $ \h -> forAll poolModel $ \model ->
          ioProperty $ withMined $ \db w -> do
            forM_ (build h) (mineIn w db . map fst)
            failures <- pagesDiffer db model
            return (counterexample (unlines failures) (null failures))

-- | A database with block files, with the genesis block, and the writer of
-- the files.
withMined :: (DatabaseReader -> ChainWriter -> IO a) -> IO a
withMined action =
  withSystemTempDirectory "haskoin-store-heads" $ \dir ->
    openLayered btcRegTest (dir </> "db") $ \db0 -> do
      writer <- newChainWriter btcRegTest (dir </> "blocks") maxBlockFileSize
      files <- openNodeReader btcRegTest (dir </> "blocks") >>= either throwIO pure
      let db = db0 {blockFiles = Just files}
      startChainIn writer db
      action db writer `finally` closeBlockReader files

-------------------------------------------------------------------------------
-- A history
-------------------------------------------------------------------------------

-- | How many addresses the world has: the layer has the first five, the
-- last one is a stranger that a request may meet (an address that is not in
-- the cache entry).
nAddrs :: Int
nAddrs = 6

-- | The address of an index.
addrOf :: Int -> Address
addrOf i = PubKeyAddress (ripemd160 (C8.pack ("heads" <> show i)))

-- | The output script of the address of an index.
scriptOf :: Int -> B.ByteString
scriptOf i = case addrOf i of
  PubKeyAddress h -> "\x76\xa9\x14" <> encode h <> "\x88\xac"
  _ -> error "No script"

-- | A payment: it spends the coin that an index picks among those that the
-- blocks before have made, and pays its value in equal parts to the
-- addresses of some indices.
data Spend = Spend Int [Int]
  deriving (Show)

-- | A coin of the chain that a payment can spend.
data Coin = Coin
  { point :: OutPoint,
    amount :: Word64,
    -- | the index of the address that has it, none for a coinbase
    owner :: Maybe Int
  }

-- | The transactions of each block of a history, from height 1, each with
-- the indices of the addresses that it touches: those that it pays and the
-- owner of the coin it spends.
build :: [[Spend]] -> [[(Tx, [Int])]]
build = go 1 []
  where
    go _ _ [] = []
    go height avail (spends : more) =
      let (txs, left, fresh) = foldl' step ([], avail, []) spends
          coinbase = Coin (OutPoint (txHash (coinbaseTx height)) 0) 5000000000 Nothing
       in reverse txs : go (height + 1) (fresh <> [coinbase] <> left) more
    step (txs, avail, fresh) (Spend p os)
      | null avail || null os || coin.amount < 20 = (txs, avail, fresh)
      | otherwise =
          ( (tx, maybe id (:) coin.owner targets) : txs,
            take i avail <> drop (i + 1) avail,
            reverse made <> fresh
          )
      where
        i = p `mod` length avail
        coin = avail !! i
        targets = map (`mod` nAddrs) os
        each = coin.amount `div` fromIntegral (length targets)
        tx = Tx 1 [TxIn coin.point "" maxBound] [TxOut each (scriptOf t) | t <- targets] [] 0
        made = [Coin (OutPoint (txHash tx) j) each (Just t) | (j, t) <- zip [0 ..] targets]

-- | A history with addresses of no transaction, of one, of two, and of
-- more than two, among the five of the layer.
fixed :: [[Spend]]
fixed =
  [ [],
    [Spend 0 [1, 2, 3, 3]],
    [Spend 0 [3], Spend 2 [4]],
    [Spend 0 [4]],
    [Spend 1 [3]],
    [Spend 0 [3]]
  ]

history :: Gen [[Spend]]
history = do
  n <- choose (3, 9)
  vectorOf n . resize 4 . listOf $ Spend <$> choose (0, 20) <*> resize 3 (listOf1 (choose (0, nAddrs - 1)))

-- | All the transactions, newest first.
everything :: Limits
everything = Limits {limit = 0, offset = 0, start = Nothing}

-- | The layer of the best block of a database: its balances in the chain
-- for the addresses of the first three indices as external and the next two
-- as change.
layerAtTip :: DatabaseReader -> IO Layer
layerAtTip db = do
  bs <- (pooledRead db emptyPool).getBalances (map addrOf [0 .. 4])
  let (e, c) = splitAt 3 bs
  return Layer {block = B.replicate 32 7, initGap = 20, gap = 20, external = e, change = c}

-------------------------------------------------------------------------------
-- A pool
-------------------------------------------------------------------------------

-- | What the pool does at each address: the payments it makes to it, each
-- with whether the pool also spends it, and the outputs of the chain that
-- it spends, picked by an index among those that the address has.
type PoolModel = [([Bool], [Int])]

poolModel :: Gen PoolModel
poolModel =
  vectorOf nAddrs $
    frequency
      [ (3, return ([], [])),
        (2, (,) <$> resize 2 (listOf arbitrary) <*> resize 2 (listOf (choose (0, 5))))
      ]

-- | A pool with what a model says, over the outputs of a database, as a
-- pool answers: for each address the transactions, the outputs it makes
-- and the outputs that it spends.
data FakePool = FakePool
  { poolReads :: PoolReads,
    summaryOf :: [Maybe MemSummary],
    txsOf :: [[TxHash]]
  }

fakePool :: DatabaseReader -> PoolModel -> IO FakePool
fakePool db model = do
  let q = pooledRead db emptyPool
  chainOuts <- forM [0 .. nAddrs - 1] $ \i -> q.getAddressUnspents (addrOf i) everything
  let chosen i picks = case chainOuts !! i of
        [] -> []
        us -> [us !! j | j <- nub (map (`mod` length us) picks)]
      -- every transaction of the pool gets a time and a hash of its own
      stamp :: Int -> (Word64, TxHash)
      stamp n = (1000000 + fromIntegral n, txHash (coinbaseTx (fromIntegral (50000 + n))))
      perAddress = zip [0 :: Int ..] model
      -- the number of stamps before each address: a payment and its
      -- spender take two, a spender of the chain one
      sizes = [2 * length ps + length (chosen i cs) | (i, (ps, cs)) <- perAddress]
      starts = scanl (+) 0 sizes
      info =
        [ ( [(stamp (s + 2 * j), flag, stamp (s + 2 * j + 1)) | (j, flag) <- zip [0 ..] ps],
            [(u, stamp (s + 2 * length ps + j)) | (j, u) <- zip [0 ..] (chosen i cs)]
          )
        | ((i, (ps, cs)), s) <- zip perAddress starts
        ]
      payUnspent i ((t, h), _, _) =
        Unspent
          { block = MemRef t,
            outpoint = OutPoint h 0,
            value = 1000,
            script = scriptOf i,
            address = Just (addrOf i)
          }
      txsFor (pays, takes) =
        sortOn (Down . fst) $
          [p | (p, _, _) <- pays] <> [sp | (_, True, sp) <- pays] <> map snd takes
      summary (pays, takes) =
        let ps = fromIntegral (length pays)
            bs = fromIntegral (length [() | (_, True, _) <- pays])
            ss = fromIntegral (length takes)
            chainSpent = sum [u.value | (u, _) <- takes]
            n = fromIntegral (length pays + length [() | (_, True, _) <- pays] + length takes)
         in if n == 0
              then Nothing
              else
                Just
                  MemSummary
                    { txs = n,
                      paid = 1000 * ps,
                      paidCount = ps,
                      spent = chainSpent + 1000 * bs,
                      spentCount = ss + bs,
                      both = 1000 * bs,
                      bothCount = bs
                    }
      txsByIndex = map (map snd . txsFor) info
      byAddress f a =
        maybe
          (error "An address of no index")
          (\i -> f (info !! i))
          (lookup a [(addrOf i, i) | i <- [0 .. nAddrs - 1]])
      indexOf a = maybe (error "An address of no index") id (lookup a [(addrOf i, i) | i <- [0 .. nAddrs - 1]])
      bodies' =
        [ ( h,
            TxData
              { block = MemRef t,
                tx = coinbaseTx 1,
                prevs = IntMap.empty,
                deleted = False,
                rbf = False,
                timestamp = t,
                spenders = IntMap.empty
              }
          )
        | (pays, takes) <- info,
          (t, h) <- concat [[p, sp] | (p, _, sp) <- pays] <> map snd takes
        ]
      from start xs = [x | x <- xs, maybe True (\t -> fst x <= t) start]
      poolReads =
        emptyPool
          { summaries = \as -> return [summary (info !! indexOf a) | a <- as],
            addressTxs = \a start n -> return (take n (from (fmap fst start) (byAddress txsFor a))),
            addressOuts = \a start n ->
              return . take n $
                [ (payUnspent (indexOf a) p, flag)
                | p@((t, _), flag, _) <- sortOn (\((t', _), _, _) -> Down t') (fst (info !! indexOf a)),
                  maybe True (\(t0, _) -> t <= t0) start
                ],
            spentOutputs = \a ops -> return [o `elem` [u.outpoint | (u, _) <- snd (info !! indexOf a)] | o <- ops],
            bodies = \hs -> return [(lookup h bodies', IntMap.empty) | h <- hs]
          }
  return FakePool {poolReads, summaryOf = map summary info, txsOf = txsByIndex}

-------------------------------------------------------------------------------
-- Pages
-------------------------------------------------------------------------------

-- | The key that the pages are asked for: it is read by no one, the queries
-- take the balances that they are given.
theKey :: XPubSpec
theKey = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 5))), deriv = DeriveNormal}

-- | Where the addresses are on the key: the first three are external, the
-- next two change, and the last is a stranger (past the layer).
pathOf :: Int -> [Word32]
pathOf i
  | i < 3 = [0, fromIntegral i]
  | otherwise = [1, fromIntegral (i - 3)]

-- | The pages of every kind that a world gives with heads that it does not
-- give without, described, or none.
pagesDiffer :: DatabaseReader -> PoolModel -> IO [String]
pagesDiffer db model = do
  fake <- fakePool db model
  let pool = fake.poolReads
      plain = pooledRead db pool
  l <- layerAtTip db
  heads <- readHeads (Q.getTxHeads db headSize) l
  chain <- (pooledRead db emptyPool).getBalances (map addrOf [0 .. nAddrs - 1])
  let applied = [maybe b (applySummary b) s | (b, s) <- zip chain fake.summaryOf]
      xbals = [XPubBal {path = pathOf i, balance = b} | (i, b) <- zip [0 ..] applied]
      known = knownOf l heads (take 5 fake.summaryOf)
      parts = [(xb, HashMap.lookup xb.balance.address known) | xb <- xbals]
  best <- maybe (fail "No best block") return =<< Q.getBestBlock db
  tip <- maybe (fail "No tip") (return . (.height)) =<< Q.getBlock db best
  allTxs <- plain.xPubTxs theKey xbals everything
  let chainTxs = [t.txid | t <- allTxs, isChain t.block]
      poolTxs = take 3 (concat fake.txsOf)
      middle xs = take 1 (drop (length xs `div` 2) xs)
      unknownTx = txHash (coinbaseTx 777777)
      starts =
        [ Nothing,
          Just (AtBlock 0),
          Just (AtBlock 1),
          Just (AtBlock (tip `div` 2)),
          Just (AtBlock tip),
          Just (AtBlock (tip + 3))
        ]
          <> [ Just (AtTx h)
             | h <- take 1 chainTxs <> middle chainTxs <> take 1 (reverse chainTxs) <> poolTxs <> [unknownTx]
             ]
      limitsList = [Limits {limit = l', offset = o, start = s} | l' <- [0, 1, 2, 5], o <- [0, 1, 4], s <- starts]
  outcomes <- forM limitsList $ \ls -> do
    wantTxs <- plain.xPubTxs theKey xbals ls
    gotTxs <- xPubKnownTxs db pool parts ls
    wantOuts <- plain.xPubUnspents theKey xbals ls
    gotOuts <- xPubKnownUnspents db pool parts ls
    return $
      [ "transactions differ at " <> show ls <> ": without " <> show wantTxs <> ", with " <> show gotTxs
      | wantTxs /= gotTxs
      ]
        <> [ "unspent outputs differ at " <> show ls <> ": without " <> show wantOuts <> ", with " <> show gotOuts
           | wantOuts /= gotOuts
           ]
  return (take 3 (concat outcomes))
  where
    isChain = \case
      BlockRef {} -> True
      MemRef {} -> False
