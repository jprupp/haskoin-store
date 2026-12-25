-- | The coins of a block file, and the answer of a node about its coins.
module Haskoin.Store.Bootstrap.CoinsSpec (spec) where

import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Bytewise (putBE, putByteString, runPut)
import Data.Bytewise.Json (Value (..), object, (.=))
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Marshal.Alloc (allocaBytes)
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
import Haskoin.Store.Bootstrap.Spread (Spread (..), addressRecordSize, addressRecords)
import Haskoin.Store.Database.Records qualified as R
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Haskoin.Store.Settled.Scan.BuildRecord (compactAddressSize)
import Sediment.Seeded (Seed, keyed128, seedFromBytes)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Test.Hspec

-- | An output to an address: the height of its block, the position of its
-- transaction there, its own among the outputs of the block, the last 20
-- bytes of its address, and its amount.
type Paid = (Word32, Word32, Word32, ByteString, Word64)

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

-- | What 'fileCoins' gives of a chain whose outputs are spent by these
-- transactions: the coins that it counts, and its records.
coinsOf ::
  (Word32 -> BlockHash) -> [Maybe Word32] -> [Paid] -> [Kept] -> IO (Coins, [(ByteString, ByteString)])
coinsOf hashAt spenders paid keptOutputs =
  withSystemTempDirectory "haskoin-store-coins" $ \dir -> do
    let files =
          CoinFiles
            { txs = dir </> "txs",
              kept = dir </> "kept",
              scripts = dir </> "scripts",
              largestBlock = 2,
              hashOf = hashAt
            }
        part = runPut (mapM_ (\s -> putBE @Word32 (maybe maxBound id s) >> putBE @Word32 0) spenders)
        count = length paid
    B.writeFile files.txs (B.concat [i <> runPut (putBE @Word64 7 >> putBE o) | (i, o) <- chainTxs])
    B.writeFile files.kept . runPut $ mapM_ putKept keptOutputs
    B.writeFile files.scripts (B.concat [s | (_, _, _, _, s) <- keptOutputs])
    buckets <- newKeyBuckets dir "coins" (20, plainCoinSize) 3
    found <- unsafeUseAsCString (runPut (mapM_ putFunding paid)) $ \fundings ->
      unsafeUseAsCString part $ \pp -> allocaBytes (addressRecordSize * count + 1) $ \records -> do
        let sp =
              Spread
                { partFirst = 0,
                  part = castPtr pp,
                  partOutputs = fromIntegral (length spenders),
                  firstOutputs = VS.fromList [0, 1, 5],
                  firstTxs = VS.fromList [0, 1, 3, 4],
                  seed = coinSeed
                }
        addressRecords sp (castPtr fundings) count records
        withKeyWriter buckets $ \put -> fileCoins sp files put (castPtr fundings) records count
    -- its files are not needed again
    mapM doesFileExist [files.kept, files.scripts] `shouldReturn` [False, False]
    (,) found <$> (keyBucketParts buckets >>= partRecords 20)
  where
    putFunding (height, position, output, address, amount) = do
      putBE @Word32 7
      putByteString (B.take compactAddressSize (B.cons 0 address <> B.replicate compactAddressSize 0))
      mapM_ (putBE @Word32) [maxBound - height, maxBound - position]
      putBE amount
      putBE output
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
  describe "the coins of a block file" $ do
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
        [(1, 0, 0, to 9, 70), (1, 1, 1, to 3, 5), (1, 1, 3, to 3, 6), (2, 0, 1, to 3, 8)]
        []
        `shouldReturn` ( Coins {count = 3, amount = 84},
                         sortOn fst [coin 3 3 1 3 8 (paying 3), coin 3 2 2 2 6 (paying 3), coin 9 1 0 1 70 (paying 9)]
                       )
    it "count those with no address too, and nothing of the first block" $
      coinsOf
        (const noHash)
        (spentBy 5 3)
        [(0, 0, 0, to 1, 50)]
        [(0, 0, 0, 50, ""), (1, 1, 2, 11, ""), (2, 0, 0, 12, "")]
        `shouldReturn` (Coins {count = 1, amount = 11}, [])
    it "have the script that the scan kept, spent or not, and are refused with one of no funding" $ do
      let script = "\xef" <> B.replicate 32 7 <> "\x10\x01" <> paying 3
          long = "\xef" <> B.replicate 32 7 <> "\x60\xfd\x2c\x01" <> B.replicate 300 5 <> "\x01" <> paying 4
          paid = [(1, 0, 0, to 3, 1), (1, 1, 1, to 3, 2), (1, 1, 2, to 4, 3), (2, 0, 0, to 4, 4)]
          keptOutputs = [(1, 0, 0, 1, script), (1, 1, 1, 2, script), (1, 1, 2, 3, long)]
      coinsOf (const noHash) (spentBy 1 2) paid keptOutputs
        `shouldReturn` ( Coins {count = 3, amount = 9},
                         sortOn fst [coin 3 2 0 2 2 script, coin 4 3 0 3 4 (paying 4), coin 4 2 1 2 3 long]
                       )
      coinsOf (const noHash) unspent paid (keptOutputs <> [(2, 0, 1, 9, script)])
        `shouldThrow` refusal "a kept script is of no funding"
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
