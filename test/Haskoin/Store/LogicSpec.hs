-- |
-- Module      : Haskoin.Store.LogicSpec
--
-- Tests of "Haskoin.Store.Database.Rocks.Logic": the import and the revert of blocks,
-- the tokens of Bitcoin Cash and their holders, and the preparation of a
-- block.
module Haskoin.Store.LogicSpec (spec) where

import Conduit (runConduit, runConduitPure, sinkList, yieldMany, (.|))
import Control.Monad (foldM, forM, forM_, replicateM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode, encode, putBE, runPut)
import Data.List (nub, sortOn)
import Data.Maybe (fromJust, fromMaybe, isJust, isNothing)
import Data.Word (Word32, Word64, Word8)
import Database.RocksDB (columnFamilies)
import Database.RocksDB.Query (retrieveCF)
import Haskoin
  ( Address,
    Block (..),
    KnownNetwork,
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
    TxHash (..),
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    eitherToMaybe,
    encodeTokenPrefix,
    scriptToAddressBS,
    sha256,
    txHash,
  )
import Haskoin.Store.BlockHead qualified as Head
import Haskoin.Store.Common (Limits (..), StoreRead (..), defaultLimits, sortTxs)
import Haskoin.Store.Data (BlockData (..), TokenBalance (..))
import Haskoin.Store.Database.Query.Pooled
  ( PoolReads (..),
    emptyPool,
    holdersPage,
    holdsTokens,
    pooledRead,
    tokenBalance,
  )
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
    defaultTokBalVal,
  )
import Haskoin.Store.Fleet.Pool.Layout (Posting (..), tokenTotals)
import Haskoin.Store.Fleet.Pool.Types (PoolEntry (..), PoolTokenOut (..))
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Prepared (ImportException (..), PreparedBlock (..), PreparedTx (..), prepareBlock)
import Haskoin.Store.TestBlocks (coinbaseTx, script)
import Test.Hspec
import Test.QuickCheck
  ( Gen,
    Property,
    choose,
    counterexample,
    cover,
    elements,
    forAll,
    ioProperty,
    property,
    shuffle,
    vectorOf,
    (.&&.),
    (===),
  )

spec :: Spec
spec = describe "the rules of the chain" $ do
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
            pool = emptyPool {addressTokens = \_ -> return [(category, t) | (_, t) <- pooled]}
        map (.received) (map snd pooled) `shouldBe` [supply]
        map (.receivedTokens) <$> (pooledRead db pool).getAddressTokens a `shouldReturn` [TokenAmount maxBound]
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

  describe "the holders of a category" $ do
    it "are the addresses that hold some of it now, in the chain or with the pool" $
      withSystemTempDirectory "haskoin-store-tokens-" $ \dir ->
        openLayered bchRegTest dir $ \db -> do
          startChain db
          category <- firstCoinbase db
          let (alice, bob, carol) = (p2pkhOf 0x11, p2pkhOf 0x22, p2pkhOf 0x33)
              (dave, erin, frank) = (p2pkhOf 0x44, p2pkhOf 0x55, p2pkhOf 0x66)
              holding amount nft l = fromJust (encodeTokenPrefix (TokenData category (TokenAmount amount) nft)) <> l
              -- 1000 tokens to alice, and a non-fungible token alone to dave
              genesis =
                payTx
                  [OutPoint category 0]
                  [holding 1000 Nothing alice, holding 0 (Just (NFToken NoCapability "\x01")) dave]
              -- all of alice's to bob
              away = payTx [OutPoint (txHash genesis) 0] [holding 1000 Nothing bob]
              -- 400 of bob's to carol, the rest back to bob
              part = payTx [OutPoint (txHash away) 0] [holding 400 Nothing carol, holding 600 Nothing bob]
              -- carol burns hers: an output without tokens
              burn = payTx [OutPoint (txHash part) 0] [carol]
              holders pool = fmap (map (.address)) <$> (pooledRead db pool).getTokenHolders category 100 defaultLimits
          forM_ [genesis, away, part, burn] $ \tx -> mine db [tx]
          -- the chain alone: bob, after a partial transfer, and dave, with a
          -- non-fungible token alone; not alice, who gave all away, nor
          -- carol, who burned all. Their records stay, with nothing in them.
          holders emptyPool `shouldReturn` Just (byBytes (map cashAddress [bob, dave]))
          fmap (.amount) <$> Q.getTokBal db (cashAddress alice) category `shouldReturn` Just 0
          fmap (.amount) <$> Q.getTokBal db (cashAddress carol) category `shouldReturn` Just 0
          -- the pool moves all of bob's to frank, then frank gives 100 of
          -- them to erin: bob, whose every token the pool moves away, is no
          -- longer listed; frank and erin, who hold tokens only in the pool,
          -- are
          let out l o amount = PoolTokenOut (Just (encode (cashAddress l))) o (encode category) amount False Nothing
              postings =
                [ Posting (encode category) 0 "t1" [PoolUses (out bob "part:1" 600), PoolMakes (out frank "t1:0" 600)],
                  Posting
                    (encode category)
                    0
                    "t2"
                    [ PoolUses (out frank "t1:0" 600),
                      PoolMakes (out frank "t2:0" 500),
                      PoolMakes (out erin "t2:1" 100)
                    ]
                ]
              pool = emptyPool {categoryHolders = \_ -> return (poolHolders postings)}
          holders pool `shouldReturn` Just (byBytes (map cashAddress [dave, erin, frank]))

    it "are paged by the holders listed, past the records of past holders, within a bound of records" $
      withSystemTempDirectory "haskoin-store-tokens-" $ \dir ->
        openLayered bchRegTest dir $ \db -> do
          startChain db
          category <- firstCoinbase db
          let holding l = fromJust (encodeTokenPrefix (TokenData category (TokenAmount 100) Nothing)) <> l
              hs = [p2pkhOf (0x10 + i) | i <- [0 .. 9]]
              genesis = payTx [OutPoint category 0] [holding (p2pkhOf 0x01)]
              -- to ten addresses, then those of even place give theirs up
              split = payTx [OutPoint (txHash genesis) 0] (map holding hs)
              gone = payTx [OutPoint (txHash split) i | i <- [0, 2 .. 8]] [p2pkhOf 0x01]
              holders most limits = (pooledRead db emptyPool).getTokenHolders category most limits
          forM_ [genesis, split, gone] $ \tx -> mine db [tx]
          records <- Q.withCategoryHolders db category (\chain -> runConduit (chain .| sinkList))
          length records `shouldBe` 11
          Just present <- holders 1000 defaultLimits
          map (.address) present `shouldBe` byBytes [cashAddress h | (i, h) <- zip [0 :: Int ..] hs, odd i]
          -- pages of two: full until the list ends, in order, the offset
          -- counting holders and not records
          forM_ [0, 2, 4, 6] $ \o ->
            holders 1000 defaultLimits {offset = o, limit = 2}
              `shouldReturn` Just (take 2 (drop (fromIntegral o) present))
          -- the whole list needs every record: 11 are enough, 10 are not
          holders 11 defaultLimits `shouldReturn` Just present
          holders 10 defaultLimits `shouldReturn` Nothing
          -- the first holder is the third record: a page of one needs three
          -- records, whatever follows them
          map fst (take 3 records) `shouldBe` map cashAddress [p2pkhOf 0x01, p2pkhOf 0x10, p2pkhOf 0x11]
          holders 3 defaultLimits {limit = 1} `shouldReturn` Just (take 1 present)
          holders 2 defaultLimits {limit = 1} `shouldReturn` Nothing

    it "are listed and paged as a model of the chain and the pool says, for every small category" $
      [ c
      | c@(most, chain, pooled, limits) <- smallHolders,
        runConduitPure (yieldMany chain .| holdersPage modelCategory most pooled limits)
          /= holdersModel most chain pooled limits
      ]
        `shouldSatisfy` null
    it "are listed and paged as a model of the chain and the pool says" $
      property . forAll holdersCase $ \(most, chain, pooled, limits) ->
        let walked = runConduitPure (yieldMany chain .| holdersPage modelCategory most pooled limits)
            entries = length (nub (map fst chain <> map fst pooled))
         in cover 10 (isNothing walked) "past the bound"
              . cover
                20
                (maybe False (\page -> length page < min entries (fromIntegral limits.limit)) walked)
                "a page shorter than the entries"
              . counterexample (show (most, chain, pooled, limits))
              $ walked === holdersModel most chain pooled limits

  describe "prepareBlock" $ do
    -- every block of up to three payments of the four kinds: a child before
    -- its parent, with and without a witness
    it "gives the hash of each transaction, the order of sortTxs, and the size and weight of every small block" $
      forM_ (concatMap (\n -> mapM (const [0 .. 3]) [1 .. n]) [0 .. 3 :: Int]) (prepared . paymentsOf)
    it "gives the hash of each transaction, the order of sortTxs, and the size and weight of the block" $
      property . forAll payments $
        \txs -> ioProperty (prepared txs)
  where
    -- the column families of the chain whose keys a block adds and a revert
    -- takes out: addresses, outputs, transactions, unspent outputs,
    -- spenders and balances
    chainFamilies db = forM [0, 1, 2, 3, 4, 7] $ \i -> dump db (columnFamilies db.db !! i)
    -- the column families of the tokens: balances by address and by
    -- category, transactions and unspent outputs of the categories
    tokenFamilies db = mapM (dump db . ($ db.db)) [tokBalCF, holderCF, catTxCF, catOutCF]

-- | What 'prepareBlock' gives of a block of these payments after a
-- coinbase: the hash of each transaction, the order of 'sortTxs', and the
-- size and weight of the block.
prepared :: [Tx 'BtcRegTest] -> IO ()
prepared txs = do
  let block = Block btcRegTest.genesisHeader (coinbaseTx 1 : txs)
      stripped :: Block 'BtcRegTest
      stripped = Block block.header (map (\tx -> Tx tx.version tx.inputs tx.outputs [] tx.locktime) block.txs)
  pb <- prepareBlock btcRegTest block
  map (.txid) pb.txs `shouldBe` map txHash block.txs
  map (.tx) pb.txs `shouldBe` block.txs
  [(i, p.tx) | (i, p) <- pb.ordered] `shouldBe` sortTxs block.txs
  pb.size `shouldBe` B.length (encode block)
  pb.weight `shouldBe` 3 * B.length (encode stripped) + B.length (encode block)

-- | Transactions that spend one another and some coins, some with a
-- witness, in a random order.
payments :: Gen [Tx 'BtcRegTest]
payments = do
  n <- choose (0, 20)
  paymentsOf <$> vectorOf n (choose (0, 3 :: Int))

-- | Payments of these kinds, the last first: one of kind 0 spends the one
-- before it, so that the block names a child before its parent, and one
-- of kind 2 has a witness.
paymentsOf :: [Int] -> [Tx 'BtcRegTest]
paymentsOf seeds =
  let coin i = OutPoint (TxHash (sha256 (runPut (putBE i)))) 0
      spent prev (i, kind) = maybe (coin i) (\p -> if kind == 0 then OutPoint (txHash p) 0 else coin i) prev
      tx prev (i, kind) =
        Tx
          1
          [TxIn (spent prev (i, kind)) "" (Sequence maxBound)]
          [TxOut (Satoshi (fromIntegral (1000 + i))) script]
          (if kind == 2 then [["\x01\x02"]] else [])
          (LockTime 0)
      chained _ [] = []
      chained prev (x : xs) = let t = tx prev x in t : chained (Just t) xs
   in reverse (chained Nothing (zip [0 :: Int ..] seeds))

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

-- | A locking script of an address, with each byte of its hash this one.
p2pkhOf :: Word8 -> ByteString
p2pkhOf n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"

-- | The address of a locking script on Bitcoin Cash.
cashAddress :: ByteString -> Address 'BchRegTest
cashAddress = either error id . scriptToAddressBS

-- | Addresses in the order of their bytes, as the holders are listed.
byBytes :: [Address 'BchRegTest] -> [Address 'BchRegTest]
byBytes = sortOn encode

-- | A transaction that spends some outputs and pays 1000 to each script.
payTx :: [OutPoint] -> [ByteString] -> Tx n
payTx ins outs =
  Tx 1 [TxIn p "" (Sequence maxBound) | p <- ins] [TxOut (Satoshi 1000) l | l <- outs] [] (LockTime 0)

-- | Mine a first block on a new chain and give its coinbase, whose output 0
-- a first transaction of tokens spends: the id of their category.
firstCoinbase :: (KnownNetwork n) => DatabaseReader n -> IO TxHash
firstCoinbase db = do
  first <- mine db []
  Q.getBlock db first >>= \case
    Just bd | h : _ <- bd.txs -> return h
    _ -> fail "no coinbase"

-- | What the pool does at each address of a category, from its postings, as
-- a pool of the fleet answers it.
poolHolders :: [Posting] -> [(Address 'BchRegTest, PoolTokens)]
poolHolders ps = [(a, t) | (m, t) <- tokenTotals (.address) ps, Right a <- [decode m]]

-- | The category of the model of the holders: any will do.
modelCategory :: TxHash
modelCategory = TxHash (sha256 ("category" :: ByteString))

-- | What 'holdersPage' answers, said another way. Every address of the
-- chain or the pool is an entry, in the order of the addresses' bytes,
-- with the number of records of the chain before it; the page is the
-- entries that hold something, after the offset, up to the limit. The
-- walk decides each entry with the next record of the chain read, so the
-- last record that it reads is the one after those before the entry that
-- fills the page, or the last of the chain when the page is not filled.
holdersModel ::
  Word32 ->
  [(Address 'BchRegTest, TokBalVal)] ->
  [(Address 'BchRegTest, PoolTokens)] ->
  Limits ->
  Maybe [TokenBalance 'BchRegTest]
holdersModel most chain pooled limits
  | highest > fromIntegral most = Nothing
  | otherwise = Just (map snd page)
  where
    keys = sortOn encode (nub (map fst chain <> map fst pooled))
    entries =
      [ (isJust v, tokenBalance a modelCategory (fromMaybe defaultTokBalVal v) (lookup a pooled))
      | a <- keys,
        let v = lookup a chain
      ]
    recordsBefore = scanl (+) 0 [if inChain then 1 else 0 | (inChain, _) <- entries]
    present = [(n, b) | (n, (_, b)) <- zip recordsBefore entries, holdsTokens b]
    page = (if limits.limit == 0 then id else take (fromIntegral limits.limit)) afterOffset
    afterOffset = drop (fromIntegral limits.offset) present
    full = limits.limit > 0 && length page == fromIntegral limits.limit
    highest = case (full, reverse page) of
      (True, (n, _) : _) -> min (n + 1) (length chain)
      _ -> length chain

-- | A bound of records, the records of a category in the chain, in the
-- order of their addresses' bytes, what the pool does at some of their
-- addresses and at others, in no order, and a page. Many records are of
-- past holders, and the pool often moves away all that an address holds,
-- so that many entries hold nothing.
holdersCase :: Gen (Word32, [(Address 'BchRegTest, TokBalVal)], [(Address 'BchRegTest, PoolTokens)], Limits)
holdersCase = do
  n <- choose (0, 30)
  addrs <- take n <$> shuffle [cashAddress (p2pkhOf b) | b <- [0 .. 60]]
  kinds <- vectorOf n (elements [InChain, InBoth, InPool])
  rows <- forM (zip addrs kinds) $ \(a, kind) -> do
    v <- record
    t <- case kind of
      InChain -> return Nothing
      InBoth -> Just <$> pooledOver v
      InPool -> Just <$> pooledOver defaultTokBalVal
    return ([(a, v) | kind /= InPool], [(a, x) | Just x <- [t]])
  pooled <- shuffle (concatMap snd rows)
  most <- choose (0, 35)
  offset <- choose (0, 8)
  limit <- choose (0, 8)
  return (most, sortOn (encode . fst) (concatMap fst rows), pooled, Limits {limit, offset, start = Nothing})
  where
    record :: Gen TokBalVal
    record = do
      amount <- elements [0, 0, 1, 500]
      nfts <- elements [0, 0, 1, 2]
      count <- choose (1, 3)
      return TokBalVal {amount, nfts, outputs = signum amount + nfts, count, received = amount}
    -- what the pool does at an address that holds this in the chain: it
    -- uses up some of it, all of it often, and makes some outputs there
    pooledOver :: TokBalVal -> Gen PoolTokens
    pooledOver v = do
      spent <- elements [0, v.amount, v.amount]
      spentNfts <- elements [0, v.nfts, v.nfts]
      free <- elements [0, 0, 7]
      freeNfts <- elements [0, 0, 1]
      return
        PoolTokens
          { txs = 1,
            free,
            freeNfts,
            freeOutputs = signum free + freeNfts,
            spent,
            spentNfts,
            spentOutputs = signum spent + spentNfts,
            received = free
          }

-- | Every category of three addresses, each with nothing, a holder in the
-- chain, a past holder in the chain that holds nothing, a holder in the
-- chain whose all the pool spends, or a holder in the pool alone; with
-- every bound of records from none to all three, and every page of an
-- offset of up to two and a limit of up to three, or none.
smallHolders :: [(Word32, [(Address 'BchRegTest, TokBalVal)], [(Address 'BchRegTest, PoolTokens)], Limits)]
smallHolders =
  [ ( most,
      [(a, v) | (a, Just v, _) <- rows],
      [(a, t) | (a, _, Just t) <- rows],
      Limits {limit, offset, start = Nothing}
    )
  | kinds <- mapM (const [0 .. 4 :: Int]) [1 .. 3 :: Int],
    let rows = [row a k | (a, k) <- zip addresses kinds],
    most <- [0 .. 3],
    offset <- [0 .. 2],
    limit <- [0 .. 3]
  ]
  where
    addresses = sortOn encode [cashAddress (p2pkhOf b) | b <- [0 .. 2]]
    holder = TokBalVal {amount = 500, nfts = 1, outputs = 2, count = 1, received = 500}
    past = TokBalVal {amount = 0, nfts = 0, outputs = 0, count = 2, received = 500}
    pool spent free =
      PoolTokens
        { txs = 1,
          free,
          freeNfts = 0,
          freeOutputs = signum free,
          spent,
          spentNfts = if spent > 0 then 1 else 0,
          spentOutputs = if spent > 0 then 2 else 0,
          received = free
        }
    row a = \case
      0 -> (a, Nothing, Nothing)
      1 -> (a, Just holder, Nothing)
      2 -> (a, Just past, Nothing)
      3 -> (a, Just holder, Just (pool 500 0))
      _ -> (a, Nothing, Just (pool 0 7))

-- | Where an address of 'holdersCase' has something of the category.
data HolderKind = InChain | InBoth | InPool
  deriving (Eq)
