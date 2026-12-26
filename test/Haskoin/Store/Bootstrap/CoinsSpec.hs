{-# LANGUAGE TupleSections #-}

-- | The coins of a chain, and the answer of a node about its coins.
module Haskoin.Store.Bootstrap.CoinsSpec (spec) where

import Data.Bifunctor (first)
import Data.Bits (complement, setBit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Bytewise (putBE, putByteString, runPut)
import Data.Bytewise.Json (Value (..), object, (.=))
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Monoid (Sum (..))
import Data.Text (Text)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Ptr (castPtr)
import Haskoin
  ( Address,
    BlockHash,
    Net (..),
    bchRegTest,
    btcRegTest,
    hexToBlockHash,
    scriptToAddressBS,
  )
import Haskoin.Bitcoind.Rpc (CoinSetHash (..), RpcError (..), readCoinSetInfo)
import Haskoin.Store.Bootstrap.Coins
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.KeyBuckets (keyBucketParts, newKeyBuckets, withKeyWriter)
import Haskoin.Store.Bootstrap.Node (coinsAnswer)
import Haskoin.Store.Bootstrap.PartRecords (partRecords)
import Haskoin.Store.Bootstrap.Tokens (Tables (..))
import Haskoin.Store.Database.Records qualified as R
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Sediment.Seeded (Seed, keyed128, seedFromBytes)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Test.Hspec

-- | An output to an address: the number of its transaction, its position
-- among the outputs of its block, the last 20 bytes of its address, and its
-- amount.
type Paid = (Word32, Word32, ByteString, Word64)

-- | An output that the scan kept: the height, the position of the
-- transaction, that of the output, the amount, and its script when it has a
-- token prefix.
type Kept = (Word32, Word32, Word32, Word64, ByteString)

-- | The chain of these tests: blocks of 1, 2 and 1 transactions, whose
-- outputs are 1; 1 and 3; and 2. For each transaction, its id and the
-- position of its first output in its block.
chainTxs :: [(ByteString, Word32)]
chainTxs = [(idOf 0, 0), (idOf 1, 0), (idOf 2, 1), (idOf 3, 0)]

-- | No two bytes alike, so that an id written backwards shows.
idOf :: Int -> ByteString
idOf n = B.pack [fromIntegral (32 * n) .. fromIntegral (32 * n + 31)]

-- | The outputs of that chain, spent by these transactions.
outputsOf :: [Maybe Word32] -> ChainOutputs
outputsOf spenders =
  ChainOutputs
    { unspent = B.pack [foldl' setBit 0 [bit | (bit, Nothing) <- zip [0 ..] byte] | byte <- eights spenders],
      firstOutputs = VS.fromList [0, 1, 5, 7],
      firstTxs = VS.fromList [0, 1, 3, 4]
    }
  where
    eights some = case splitAt 8 some of
      ([], _) -> []
      (byte, rest) -> byte : eights rest

-- | The coins of that chain with no address and those with one, in the order
-- of the bootstrap: the kept outputs, the address records of these outputs
-- and of an input, and the ranges of the transactions. Gives the coins, how
-- many scripts were of one with an address, how many scripts there were, and
-- the records of the run.
coinsOf ::
  (Word32 -> BlockHash) -> [Maybe Word32] -> [Paid] -> [Kept] -> IO (Coins, Int, Int, [(ByteString, ByteString)])
coinsOf hashAt spenders paid keptOutputs =
  withSystemTempDirectory "haskoin-store-coins" $ \dir -> do
    let outputs = outputsOf spenders
        files = KeptFiles {kept = dir </> "kept", scripts = dir </> "scripts"}
        txs = dir </> "txs"
        tables = Tables {txs, spenders = dir </> "spenders"}
        -- an input has the largest number in the place of its position
        records = runPut (mapM_ putRecord (concat [[p, (3, maxBound, to, amount)] | p@(_, _, to, amount) <- paid]))
    B.writeFile txs (B.concat [i <> runPut (putBE @Word64 7 >> putBE o) | (i, o) <- chainTxs])
    B.writeFile tables.spenders (runPut (mapM_ (\s -> putBE (fromMaybe maxBound s) >> putBE @Word32 0) spenders))
    B.writeFile files.kept . runPut $ mapM_ putKept keptOutputs
    B.writeFile files.scripts (B.concat [s | (_, _, _, _, s) <- keptOutputs])
    kept <- keptCoins bchRegTest outputs tables hashAt files
    buckets <- newKeyBuckets dir "coins" (20, plainCoinSize) 3
    (with, Sum used) <- withStage dir 10 (length chainTxs) $ \stage -> do
      unsafeUseAsCString records $ \bytes -> stageCoins outputs stage $ \put -> put (castPtr bytes) (2 * length paid)
      withKeyWriter buckets $ \put -> mconcat <$> mapM (rangeCoins txs kept.scripts put) (stagedRanges stage)
    -- its files are not needed again
    listDirectory dir >>= (`shouldNotContain` ["kept"])
    listDirectory dir >>= (`shouldNotContain` ["staged-00000.dat"])
    (kept.coins <> with,used,length kept.scripts,) <$> (keyBucketParts buckets >>= partRecords 20)
  where
    putRecord (tx, position, address, amount) = do
      putByteString (B.take R.addressKeySize (hashed (B.cons 0 address)))
      putBE (complement tx)
      putBE amount
      putBE position
    putKept (height, position, output, amount, script) = do
      mapM_ (putBE @Word32) [height, position]
      putBE amount
      -- where the script is in the block is of no use here
      mapM_ (putBE @Word32) [output, 0, fromIntegral (B.length script)]

-- | The keyed hash of the addresses of these tests.
hashed :: ByteString -> ByteString
hashed = keyed128 coinSeed

coinSeed :: Seed
coinSeed = fromMaybe (error "a seed of 16 bytes") (seedFromBytes "0123456789abcdef")

spec :: Spec
spec = do
  describe "the coins of a chain" $ do
    let to n = B.replicate 20 n
        paying n = "\x76\xa9\x14" <> to n <> "\x88\xac"
        address n = either error id (scriptToAddressBS (paying n)) :: Address 'BchRegTest
        coin n number index tx amount script =
          ( R.coinKey (R.addressKey hashed (address n)) number index,
            R.encodeCoin (address n) (either error id (R.decodeTxId (idOf tx))) amount script
          )
        noHash = either error id (maybe (Left "a hash") Right (hexToBlockHash (mconcat (replicate 32 "00"))))
        unspent = replicate 7 Nothing
        spentBy n s = take n unspent <> [Just s] <> drop (n + 1) unspent
        refusal why (FileError _ given) = given == why
    it "are the outputs that nothing spends, each with its address, its tx number, its index, its amount and its id" $
      coinsOf
        (const noHash)
        (spentBy 2 3)
        [(1, 0, to 9, 70), (2, 1, to 3, 5), (2, 3, to 3, 6), (3, 1, to 3, 8)]
        []
        `shouldReturn` ( Coins {count = 3, amount = 84},
                         0,
                         0,
                         sortOn fst [coin 3 3 1 3 8 (paying 3), coin 3 2 2 2 6 (paying 3), coin 9 1 0 1 70 (paying 9)]
                       )
    it "count those with no address too, and nothing of the first block" $
      coinsOf
        (const noHash)
        (spentBy 5 3)
        []
        [(0, 0, 0, 50, ""), (1, 1, 2, 11, ""), (2, 0, 0, 12, "")]
        `shouldReturn` (Coins {count = 1, amount = 11}, 0, 0, [])
    it "have the script that the scan kept, and a script of an output that the addresses do not have is not used" $ do
      let script = "\xef" <> B.replicate 32 7 <> "\x10\x01" <> paying 3
          long = "\xef" <> B.replicate 32 7 <> "\x60\xfd\x2c\x01" <> B.replicate 300 5 <> paying 4
          paid = [(1, 0, to 3, 1), (2, 1, to 3, 2), (2, 2, to 4, 3), (3, 0, to 4, 4)]
          keptOutputs = [(1, 0, 0, 1, script), (1, 1, 1, 2, script), (1, 1, 2, 3, long)]
      coinsOf (const noHash) (spentBy 1 2) paid keptOutputs
        `shouldReturn` ( Coins {count = 3, amount = 9},
                         2,
                         2,
                         sortOn fst [coin 3 2 0 2 2 script, coin 4 3 0 3 4 (paying 4), coin 4 2 1 2 3 long]
                       )
      -- the caller sees that one more was kept than used
      (_, used, scripts, _) <- coinsOf (const noHash) unspent paid (keptOutputs <> [(2, 0, 1, 9, script)])
      (used, scripts) `shouldBe` (3, 4)
    it "count one with tokens and no address, unless it can never be spent" $ do
      let tokens = "\xef" <> B.replicate 32 7 <> "\x10\x01"
          keptOutputs = [(1, 0, 0, 1, tokens <> "\x51"), (1, 1, 1, 2, tokens <> "\x6a"), (1, 1, 2, 4, tokens)]
      coinsOf (const noHash) (spentBy 3 3) [] keptOutputs `shouldReturn` (Coins {count = 1, amount = 1}, 0, 0, [])
    it "are refused when the chain has no such output, or no such transaction" $ do
      coinsOf (const noHash) unspent [(3, 3, to 9, 70)] []
        `shouldThrow` refusal "an output is past those of the chain"
      coinsOf (const noHash) unspent [(4, 0, to 9, 70)] []
        `shouldThrow` refusal "an output is of a transaction past those of the chain"
    it "are filed by their range of 2,097,152 transactions, in fewer ranges when fewer files may be open" $ do
      -- a block of 2,097,151 transactions with one output, and one of two
      -- transactions with an output each: the last transaction of a range
      -- and the first of the next one
      let outputs =
            ChainOutputs
              { unspent = "\x07",
                firstOutputs = VS.fromList [0, 1, 3],
                firstTxs = VS.fromList [0, 2097151, 2097153]
              }
          staged n (tx, position) =
            runPut (mapM_ (putBE @Word32) [tx, position] >> putBE @Word64 5 >> putByteString (B.replicate 12 n))
          filed most = withSystemTempDirectory "haskoin-store-coins" $ \dir ->
            withStage dir most 2097153 $ \stage -> do
              unsafeUseAsCString (foldMap record [(1, 2097152, 1), (2, 2097151, 0), (3, 7, 0)]) $ \bytes ->
                stageCoins outputs stage $ \put -> put (castPtr bytes) 3
              mapM (\range -> (range.first,range.after,) <$> B.readFile range.path) (stagedRanges stage)
          record (n, tx, position) =
            B.replicate 12 n <> runPut (putBE @Word32 (complement tx) >> putBE @Word64 5 >> putBE @Word32 position)
          first' = staged 2 (2097151, 0) <> staged 3 (7, 0)
      filed 2 `shouldReturn` [(0, 2097152, first'), (2097152, 2097153, staged 1 (2097152, 1))]
      filed 1 `shouldReturn` [(0, 2097153, staged 1 (2097152, 1) <> first')]
    it "leave out the coinbases that later ones replaced, in those two blocks alone" $ do
      let replaced = "00000000000271a2dc26e7667f8419f2e15416dc6955e5a6c6cdf3f2574dd08e"
          other = "00000000000af0aed4792b1acee3d966af36cf5def14935db8de83d6f9306f2f"
          is height text = maybe (error "a hash") (isBip30Unspendable height) (hexToBlockHash text)
      [is 91722 replaced, is 91812 other, is 91722 other, is 91812 replaced, is 91842 replaced]
        `shouldBe` [True, True, False, False, False]
  describe "isCoin" $ do
    it "leaves out what can never be spent, as the nodes do" $ do
      isCoin btcRegTest "\x6a\x04test" `shouldBe` False
      isCoin btcRegTest (B.replicate 10001 0x51) `shouldBe` False
      isCoin btcRegTest (B.replicate 10000 0x51) `shouldBe` True
      isCoin btcRegTest "" `shouldBe` True
    it "looks at the script after a valid token prefix on Bitcoin Cash, and nowhere else" $ do
      -- ef, a category of 32 bytes, flags 0x10 (an amount), the amount 1
      let prefix = B.singleton 0xef <> B.replicate 32 7 <> B.pack [0x10, 1]
      isCoin bchRegTest (prefix <> "\x6a") `shouldBe` False
      isCoin bchRegTest (prefix <> "\x51") `shouldBe` True
      isCoin btcRegTest (prefix <> "\x6a") `shouldBe` True
      -- no valid prefix: the bytes are the script, which starts with ef
      isCoin bchRegTest (B.singleton 0xef <> "\x6a") `shouldBe` True
  describe "the answer of a node about its coins" $ do
    let hash = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
        block = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206" :: Text
        -- the answer as the node writes it, read by the reader of
        -- haskoin-core, as the bootstrap reads it
        answer fields =
          first RpcMalformed (readCoinSetInfo NoCoinSetHash (object (("height" .= (140 :: Int)) : fields)))
    it "gives the count of the coins and their amount in satoshis, exactly" $ do
      coinsAnswer hash (answer ["bestblock" .= block, "txouts" .= (236 :: Int), "total_amount" .= Number 12.3456789])
        `shouldBe` Right (236, 1234567890)
      coinsAnswer hash (answer ["bestblock" .= block, "txouts" .= (0 :: Int), "total_amount" .= Number 0])
        `shouldBe` Right (0, 0)
      -- the largest amount there can be, 21 million coins
      coinsAnswer hash (answer ["bestblock" .= block, "txouts" .= (1 :: Int), "total_amount" .= Number 21000000])
        `shouldBe` Right (1, 2100000000000000)
    it "refuses the answer for another block, one without the count, a part of a satoshi, and an error" $ do
      let other = "000000000000000000f64dbed68370486f945097ba90b17e30d7bf5c43df7a60" :: Text
          isLeft = either (const True) (const False)
          counted b n a = answer ["bestblock" .= (b :: Text), "txouts" .= (n :: Int), "total_amount" .= Number a]
      coinsAnswer hash (counted other 1 1) `shouldSatisfy` isLeft
      coinsAnswer hash (answer ["bestblock" .= block, "total_amount" .= Number 1]) `shouldSatisfy` isLeft
      coinsAnswer hash (counted block 1 0.000000001) `shouldSatisfy` isLeft
      coinsAnswer hash (counted block (-1) 1) `shouldSatisfy` isLeft
      coinsAnswer hash (Left (RpcNodeError (-8) "no index")) `shouldSatisfy` isLeft
      coinsAnswer hash (first RpcMalformed (readCoinSetInfo NoCoinSetHash Null)) `shouldSatisfy` isLeft
