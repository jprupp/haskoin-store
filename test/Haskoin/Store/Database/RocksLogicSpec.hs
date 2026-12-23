-- |
-- Module      : Haskoin.Store.Database.RocksLogicSpec
--
-- Tests of "Haskoin.Store.Database.Rocks.Logic": what the import of a block
-- puts in RocksDB, a revert takes out. "Haskoin.Store.LogicSpec" has the
-- same of the sediment folder.
module Haskoin.Store.Database.RocksLogicSpec (spec) where

import Control.Monad (foldM, forM, forM_, replicateM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode, encode)
import Data.List (nub)
import Data.Maybe (fromJust)
import Data.Word (Word64)
import Database.RocksDB (columnFamilies)
import Database.RocksDB.Query (retrieveCF)
import Haskoin
  ( KnownNetwork,
    LockTime (..),
    NFToken (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    SomeNetwork (..),
    TokenAmount (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    eitherToMaybe,
    encodeTokenPrefix,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockHead qualified as Head
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Rocks.Logic (revertBlock)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), catOutCF, catTxCF, holderCF, tokBalCF)
import Haskoin.Store.Database.Types
  ( BlockFileKey (..),
    BlockKey (..),
    HeightVal (..),
    HolderKey (..),
    NumberVal (..),
    PoolTokens (..),
    TokBalVal (..),
  )
import Haskoin.Store.Fleet.Pool.Layout (Posting (..), tokenTotals)
import Haskoin.Store.Fleet.Pool.Types (PoolEntry (..), PoolTokenOut (..))
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Prepared (ImportException (..))
import Haskoin.Store.RocksHistories
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Test.Hspec
import Test.QuickCheck
  ( Gen,
    Property,
    choose,
    counterexample,
    forAll,
    ioProperty,
    property,
    vectorOf,
    (.&&.),
    (===),
  )

spec :: Spec
spec = describe "the rules of the chain in RocksDB" $ do
  it "take out with a revert exactly what the import of a block put in" $
    withSystemTempDirectory "haskoin-store-logic-" $ \dir ->
      openLayered btcRegTest dir $ \db -> do
        startChain db
        first <- mine db []
        coinbase <-
          Q.getBlock db first >>= \case
            Just bd | h : _ <- bd.txs -> return h
            _ -> fail "no coinbase"
        kept <- chainFamilies db
        let spend =
              Tx
                1
                [TxIn (OutPoint coinbase 0) "" (Sequence maxBound)]
                [TxOut (Satoshi 1000) script, TxOut (Satoshi 2000) ("\x00\x14" <> B.replicate 20 0x22)]
                []
                (LockTime 0)
        second <- mine db [spend]
        Q.getTxRef db (txHash spend) >>= (`shouldSatisfy` maybe False (const True))
        Q.getUnspent db (OutPoint coinbase 0) >>= (`shouldBe` Nothing) . fmap (const ())
        revert db
        Q.getBestBlock db `shouldReturn` Just first
        fmap (.main) <$> Q.getBlock db second `shouldReturn` Just False
        Q.getTxRef db (txHash spend) >>= (`shouldBe` Nothing) . fmap (const ())
        chainFamilies db `shouldReturn` kept

  it "refuse a revert of a block that the node's files no longer hold, and change nothing" $
    withSystemTempDirectory "haskoin-store-logic-" $ \dir ->
      openLayered btcRegTest dir $ \db -> do
        startChain db
        first <- mine db []
        coinbase <-
          Q.getBlock db first >>= \case
            Just bd | h : _ <- bd.txs -> return h
            _ -> fail "no coinbase"
        replicateM_ 8 (mine db [])
        let spend =
              Tx 1 [TxIn (OutPoint coinbase 0) "" (Sequence maxBound)] [TxOut (Satoshi 1000) script] [] (LockTime 0)
        top <- mine db [spend]
        kept <- allFamilies db
        -- the node forgot the newest block: no files hold it, and the
        -- database keeps no copy of it
        run db {blockFiles = Nothing} (`revertBlock` top) >>= (`shouldBe` Left BlockNotInFiles)
        allFamilies db `shouldReturn` kept

  describe "a revert of any depth" $
    forM_ [SomeNetwork btcRegTest, SomeNetwork bchRegTest] $ \(SomeNetwork net) ->
      it ("takes back every key that the blocks put in, from the node's files alone, on " <> net.name) $
        property . forAll ((,) <$> history <*> others) $
          \((plans, k), extra) -> ioProperty (revertedProperty net plans k extra)

  it "index the tokens of Bitcoin Cash, and take out with a revert exactly what they put in" $
    withSystemTempDirectory "haskoin-store-tokens-" $ \dir ->
      openLayered bchRegTest dir $ \db -> do
        startChain db
        first <- mine db []
        coinbase <-
          Q.getBlock db first >>= \case
            Just bd | h : _ <- bd.txs -> return h
            _ -> fail "no coinbase"
        kept <- tokenFamilies db
        familiesBefore <- chainFamilies db
        -- the first input spends output 0 of the coinbase, so the category
        -- is the coinbase's id: 1000 tokens and a minting token to one
        -- address, the coins to another
        let category = coinbase
            minted = TokenData category (TokenAmount 1000) (Just (NFToken MintingCapability "\x01"))
            alice = "\x76\xa9\x14" <> B.replicate 20 0x11 <> "\x88\xac"
            bob = "\x76\xa9\x14" <> B.replicate 20 0x22 <> "\x88\xac"
            holding t lock = fromJust (encodeTokenPrefix t) <> lock
            genesis =
              Tx
                1
                [TxIn (OutPoint coinbase 0) "" (Sequence maxBound)]
                [TxOut (Satoshi 1000) (holding minted alice), TxOut (Satoshi 2000) bob]
                []
                (LockTime 0)
            -- 400 tokens go to bob, the rest and the minting token stay
            move =
              Tx
                1
                [TxIn (OutPoint (txHash genesis) 0) "" (Sequence maxBound)]
                [ TxOut (Satoshi 600) (holding (TokenData category (TokenAmount 400) Nothing) bob),
                  TxOut (Satoshi 400) (holding (TokenData category (TokenAmount 600) minted.nft) alice)
                ]
                []
                (LockTime 0)
            addressOf = eitherToMaybe . scriptToAddressBS @'BchRegTest
        (a, b) <- maybe (fail "no address") return ((,) <$> addressOf alice <*> addressOf bob)
        second <- mine db [genesis]
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal 1000 1 1 1 1000)
        _ <- mine db [move]
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal 600 1 1 2 1600)
        Q.getTokBal db b category `shouldReturn` Just (TokBalVal 400 0 1 1 400)
        -- under the category too, the two holders, two transactions and two
        -- unspent outputs
        [holders, txs, outs] <- mapM (fmap length . dump db) [holderCF db.db, catTxCF db.db, catOutCF db.db]
        (holders, txs, outs) `shouldBe` (2, 2, 2)
        revert db
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal 1000 1 1 1 1000)
        Q.getTokBal db b category `shouldReturn` Nothing
        revert db
        Q.getBestBlock db `shouldReturn` Just first
        fmap (.main) <$> Q.getBlock db second `shouldReturn` Just False
        tokenFamilies db `shouldReturn` kept
        chainFamilies db `shouldReturn` familiesBefore

  it "stop the amount of tokens received at 2^64 - 1, with the pool on top, and take it back without failing" $
    withSystemTempDirectory "haskoin-store-tokens-" $ \dir ->
      openLayered bchRegTest dir $ \db -> do
        startChain db
        first <- mine db []
        coinbase <-
          Q.getBlock db first >>= \case
            Just bd | h : _ <- bd.txs -> return h
            _ -> fail "no coinbase"
        kept <- tokenFamilies db
        -- the whole supply of a category, 2^63 - 1 tokens, goes from alice
        -- to bob and back, and comes to alice three times in all
        let category = coinbase
            supply = 2 ^ (63 :: Int) - 1 :: Word64
            alice = "\x76\xa9\x14" <> B.replicate 20 0x11 <> "\x88\xac"
            bob = "\x76\xa9\x14" <> B.replicate 20 0x22 <> "\x88\xac"
            holding lock = fromJust (encodeTokenPrefix (TokenData category (TokenAmount supply) Nothing)) <> lock
            pay p lock = Tx 1 [TxIn p "" (Sequence maxBound)] [TxOut (Satoshi 1000) (holding lock)] [] (LockTime 0)
            genesis = pay (OutPoint coinbase 0) alice
            moves = scanl (\prev lock -> pay (OutPoint (txHash prev) 0) lock) genesis [bob, alice, bob, alice]
            addressOf = eitherToMaybe . scriptToAddressBS @'BchRegTest
            receivedBy x = fmap (.received) <$> Q.getTokBal db x category
        (a, b) <- maybe (fail "no address") return ((,) <$> addressOf alice <*> addressOf bob)
        forM_ (take 3 moves) $ \tx -> mine db [tx]
        -- twice: still exact
        receivedBy a `shouldReturn` Just (2 * supply)
        -- a third time in the pool, on top of the chain: at the ceiling
        let made = PoolTokenOut (Just (encode a)) "output" (encode category) supply False Nothing
            pooled = tokenTotals (Just . (.category)) [Posting (encode a) 0 "tx" [PoolMakes made]]
        map (.received) (map snd pooled) `shouldBe` [supply]
        -- three receipts of the supply in the pool alone: at the ceiling
        let thrice = [Posting (encode a) 0 o [PoolMakes made {output = o}] | o <- ["1", "2", "3"]]
        map ((.received) . snd) (tokenTotals (Just . (.category)) thrice) `shouldBe` [maxBound]
        -- a third time in the chain: at the ceiling, under both keys
        forM_ (drop 3 moves) $ \tx -> mine db [tx]
        Q.getTokBal db a category `shouldReturn` Just (TokBalVal supply 0 1 5 maxBound)
        retrieveCF db.db (holderCF db.db) (HolderKey category a) `shouldReturn` Just (TokBalVal supply 0 1 5 maxBound)
        receivedBy b `shouldReturn` Just (2 * supply)
        -- taken back: below the true sum, a lower bound, and never a failure
        -- for going below zero, down to nothing
        revert db
        receivedBy a `shouldReturn` Just (maxBound - supply)
        revert db
        receivedBy b `shouldReturn` Just supply
        revert db
        receivedBy a `shouldReturn` Just 1
        revert db
        receivedBy b `shouldReturn` Nothing
        revert db
        receivedBy a `shouldReturn` Nothing
        tokenFamilies db `shouldReturn` kept
  where
    -- the column families of the chain whose keys a block adds and a revert
    -- takes out: addresses, outputs, transactions, unspent outputs,
    -- spenders and balances
    chainFamilies db = forM [0, 1, 2, 3, 4, 7] $ \i -> dump db (columnFamilies db.db !! i)
    -- the column families of the tokens: balances by address and by
    -- category, transactions and unspent outputs of the categories
    tokenFamilies db = mapM (dump db . ($ db.db)) [tokBalCF, holderCF, catTxCF, catOutCF]

-- | What the transactions of a block do, before the coins that they spend
-- are known: for each, the picks of the coins that it spends and the
-- scripts that it pays to, by their positions in lists that the run
-- knows.
type Plan = [([Int], [Int])]

-- | Up to 40 blocks of up to three payments each, and how many of them to
-- take back: from one to all.
history :: Gen ([Plan], Int)
history = do
  n <- choose (1, 40)
  plans <- vectorOf n plan
  k <- choose (1, n)
  return (plans, k)

-- | Up to 8 blocks to import after a revert.
others :: Gen [Plan]
others = choose (0, 8) >>= (`vectorOf` plan)

-- | The payments of a block: up to three.
plan :: Gen Plan
plan = choose (0, 3) >>= \m -> vectorOf m payment
  where
    payment = (,) <$> few <*> few
    few = choose (1, 3) >>= (`vectorOf` choose (0, 1000))

-- | Import the blocks of the plans, each paying the coins that the blocks
-- before it and the payments before it in the block left, then take the
-- last so many back, reading each in the files of the made-up node: every
-- column family is as it was before those blocks, but for what the import
-- of a block keeps of a block taken back, as any reorganisation keeps it:
-- its data, marked off the main chain, its places in the files, and its
-- name in the list of the blocks at its height. Then import other blocks:
-- the database is the one that imported them in place of those taken
-- back, and never saw those, but for the slots of the blocks
-- ("Haskoin.Store.Database.Rocks.TxSlots"), which are never given twice: those
-- of the blocks taken back stay theirs, and their ids read back as
-- before, and the blocks after them have others, with the same ids.
--
-- The histories of addresses are in spans of 8 numbers, so that the blocks
-- cross many spans, and the revert cuts rows inside a span.
revertedProperty :: forall n. (KnownNetwork n) => Network n -> [Plan] -> Int -> [Plan] -> IO Property
revertedProperty net plans k extra =
  withSystemTempDirectory "haskoin-store-revert-" $ \dir ->
    openLayered net dir $ \db0 -> do
      let db = db0 {spanBits = 3}
      startChain db
      first <- allFamilies db
      (coins, snapshots, hashes) <- foldM (block db) ([[]], [first], []) (zip [1 :: Int ..] plans)
      let n = length plans
          gone = drop (n - k) hashes
      let idsOf d = mapM (fmap (fmap (.txs)) . Q.getBlock d)
      goneIds <- idsOf db gone
      replicateM_ k (revert db)
      -- the blocks taken back are off the main chain
      mains <- forM gone $ \h -> fmap (.main) <$> Q.getBlock db h
      reverted <- without gone <$> allFamilies db
      let expected = snapshots !! (n - k)
      (_, _, again) <- foldM (block db) ([coins !! (n - k)], [], []) (zip [n - k + 1 ..] extra)
      later <- allFamilies db
      goneLater <- idsOf db gone
      ours <- idsOf db (take (n - k) hashes <> again)
      (fresh, theirs) <- withSystemTempDirectory "haskoin-store-revert-" $ \dir' ->
        openLayered net dir' $ \other0 -> do
          let other = other0 {spanBits = 3}
          startChain other
          (_, _, made) <- foldM (block other) ([[]], [], []) (zip [1 :: Int ..] (take (n - k) plans <> extra))
          (,) <$> allFamilies other <*> idsOf other made
      -- where the blocks are in the files of the node differs: those of
      -- the first database hold the blocks taken back too
      let seen = placeless (without [h | h <- gone, h `notElem` again] later)
          wanted = placeless fresh
          placeless = map (\(name, rows) -> (name, [unslotted name row | row@(key, _) <- rows, B.take 1 key /= "\x17"]))
      return $
        mains
          === map (const (Just False)) gone
          .&&. counterexample (firstDifference expected reverted) (reverted == expected)
          .&&. counterexample ("after the others: " <> firstDifference wanted seen) (seen == wanted)
          .&&. counterexample "the ids of the blocks taken back" (goneLater === goneIds)
          .&&. counterexample "the ids of the chain" (ours === theirs)
  where
    scripts = case net.bech32Prefix of
      Just _ ->
        [script, p2sh 0x33, "\x00\x14" <> B.replicate 20 0x44, "\x51\x20" <> B.replicate 32 0x55, "\x6a\x01\x01"]
      Nothing -> [script, p2sh 0x33, "\x76\xa9\x14" <> B.replicate 20 0x66 <> "\x88\xac", "\x6a\x01\x01"]
    p2sh b = "\xa9\x14" <> B.replicate 20 b <> "\x87"
    -- the coins left after each block, the families after each, and the
    -- hashes of the blocks
    block db (coins, snapshots, hashes) (height, pays) = do
      let (txs, left) = paying (last coins) pays
      h <- mine db txs
      snapshot <- allFamilies db
      let coinbase = coinbaseTx (fromIntegral height) :: Tx n
          made = [(OutPoint (txHash coinbase) 0, 5000000000)]
      return (coins <> [left <> made], snapshots <> [snapshot], hashes <> [h])
    -- the payments of a plan, from the coins that are left, and the coins
    -- that are left after them
    paying coins [] = ([], coins)
    paying coins ((picks, paid) : rest)
      | null usable = paying coins rest
      | otherwise =
          let spent = nub [usable !! (i `mod` length usable) | i <- picks]
              total = sum (map snd spent)
              each = (total - 1000) `div` fromIntegral (length paid)
              outs = [TxOut (Satoshi each) (scripts !! (i `mod` length scripts)) | i <- paid]
              tx = Tx 2 [TxIn p "" (Sequence maxBound) | (p, _) <- spent] outs [] (LockTime 0)
              made = [(OutPoint (txHash tx) i, o.value.get) | (i, o) <- zip [0 ..] outs, B.take 1 o.script /= "\x6a"]
              (more, left) = paying ([c | c <- coins, c `notElem` spent] <> made) rest
           in (tx : more, left)
      where
        usable = filter ((> 10000) . snd) coins :: [(OutPoint, Word64)]
    -- the families after the revert, without what the import keeps of the
    -- blocks taken back
    without gone = map $ \(name, rows) -> (name,) $ case name of
      "block" -> [(key, v) | (key, v) <- rows, key `notElem` concatMap blockKeys gone]
      "height" ->
        [ (key, encode (HeightVal rest))
        | (key, v) <- rows,
          Right (HeightVal hs) <- [decode v],
          let rest = filter (`notElem` gone) hs,
          not (null rest)
        ]
      _ -> rows
    blockKeys h = [encode (BlockKey h), encode (BlockFileKey h)]
    -- a head of a block or the value of a number, with no slot
    unslotted name (key, v) = case name of
      "block" | Right (BlockKey _) <- decode key, Right (b :: Head.BlockHead) <- decode v -> (key, encode b {Head.slot = 0})
      "number" | Right (nv :: NumberVal) <- decode v -> (key, encode nv {slot = 0})
      _ -> (key, v)

-- | What differs first between the families of two databases.
firstDifference :: [(a, [(ByteString, ByteString)])] -> [(a, [(ByteString, ByteString)])] -> String
firstDifference a b = case [(xs, ys) | ((_, xs), (_, ys)) <- zip a b, xs /= ys] of
  [] -> "no difference"
  (xs, ys) : _ -> case dropWhile (uncurry (==)) (zip xs ys) of
    (x, y) : _ -> unlines ["expected: " <> show x, "found:    " <> show y]
    [] -> unlines ["expected: " <> show (drop (length ys) xs), "found:    " <> show (drop (length xs) ys)]
