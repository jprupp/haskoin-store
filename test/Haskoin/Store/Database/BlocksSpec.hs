{-# LANGUAGE RecordWildCards #-}

module Haskoin.Store.Database.BlocksSpec (moreOf, spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin (BlockHash, BlockHeader (..), genesisBlock, headerHash)
import Haskoin qualified
import Haskoin.Store.Database.Blocks qualified as Blocks
import Haskoin.Store.Database.Records
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "The records of the blocks in memory" $ do
  it "hold the blocks added, past the end of a chunk" $
    checks (added [0 .. 599]) [0 .. 599]
  it "are the same when the blocks come one by one" $
    checks (foldl (\b h -> more [h] b) Blocks.noBlocks [0 .. 299]) [0 .. 299]
  it "forget the blocks above a height, and take others there" $
    property . withMaxSuccess 10 $
      forAll ((,,) <$> choose (1, 600) <*> choose (0, 600) <*> choose (1, 300)) $ \(n, kept, new) -> do
        let left = min n kept
            blocks = more [1000 + fromIntegral left .. 999 + fromIntegral (left + new)] (Blocks.truncate kept (added [0 .. fromIntegral n - 1]))
        checks blocks (take left [0 ..] <> [1000 + fromIntegral left .. 999 + fromIntegral (left + new)])
        [Blocks.heightOf blocks (hashOf h) | h <- [fromIntegral left .. fromIntegral n - 1]] `shouldSatisfy` all (== Nothing)
  it "find thousands of blocks by hash, sorted or added since" $
    checks (more [5000 .. 5100] (added [0 .. 4999])) [0 .. 5100]
  it "find the block of a tx number among blocks of any number of transactions, in any chunk" $
    property . withMaxSuccess 10 . forAll (counts 700) $ \ks ->
      findsNumbers (moreOf ks Blocks.noBlocks) ks
  it "find it after blocks were forgotten on each side of the start of a chunk, and others taken there" $
    property . withMaxSuccess 5 $
      forAll ((,) <$> counts 700 <*> counts 300) $ \(ks, others) ->
        forM_ [255, 256, 257, 511, 512, 513] $ \kept -> do
          let left = Blocks.truncate kept (moreOf ks Blocks.noBlocks)
          findsNumbers left (take kept ks)
          -- the numbers of the blocks forgotten are of no block
          map (Blocks.blockOfNumber left) (drop kept (firsts ks)) `shouldSatisfy` all (== Nothing)
          findsNumbers (moreOf others left) (take kept ks <> others)
  it "give the places of numbers in any order, close together and far apart" $
    property . withMaxSuccess 10 . forAll (counts 700) $ \ks ->
      -- one number in so many, from all of them to a few in the whole chain
      forAll (choose (1, 20000)) $ \apart -> do
        let blocks = moreOf ks Blocks.noBlocks
            end = last (firsts ks)
            newestFirst = [end - 1 - k | k <- [0, apart .. end - 1]]
        shuffled <- generate (shuffle (take 1000 newestFirst))
        forM_ [[], newestFirst, reverse newestFirst, shuffled] $ \numbers ->
          VU.toList <$> Blocks.placesOf blocks (VU.fromList numbers) `shouldBe` maybe (Left 0) Right (mapM (placeIn blocks) numbers)
  it "give the first of some numbers that no block holds" $ do
    let blocks = moreOf [2, 1, 3] Blocks.noBlocks
    Blocks.placesOf blocks (VU.fromList [5, 0, 7, 6]) `shouldBe` Left 7
    Blocks.placesOf blocks (VU.fromList [5, 3, 2, 1, 0]) `shouldBe` Right (VU.fromList [(2, 2), (2, 0), (1, 0), (0, 1), (0, 0)])
    Blocks.placesOf Blocks.noBlocks (VU.fromList [0]) `shouldBe` Left 0
  it "give what a body needs of a block, as the whole record has it" $
    property . withMaxSuccess 20 $
      forAll (vectorOf 300 anyRecord) $ \records -> do
        let blocks = either error id (Blocks.append (BS.concat (map encodeBlockRecord records)) Blocks.noBlocks)
            wanted r = Blocks.BodyBlock {hash = r.hash, time = r.header.timestamp, count = r.count, firstOutput = r.firstOutput, places = BlockFileVal {block = r.block, undo = r.undo}}
        map (Blocks.bodyAt blocks) [0 .. 299] `shouldBe` map (Just . wanted) records
        Blocks.bodyAt blocks 300 `shouldBe` Nothing
  it "refuse bytes that are not whole records" $
    either (const Nothing) (Just . Blocks.size) (Blocks.append (BS.drop 1 (record 0 0)) Blocks.noBlocks) `shouldBe` Nothing
  it "of an empty folder give nothing" $ do
    Blocks.size Blocks.noBlocks `shouldBe` 0
    Blocks.at Blocks.noBlocks 0 `shouldBe` Nothing
    Blocks.bodyAt Blocks.noBlocks 0 `shouldBe` Nothing
    Blocks.newest Blocks.noBlocks `shouldBe` Nothing
    Blocks.heightOfNumber Blocks.noBlocks 0 `shouldBe` Nothing

-- | The blocks are those of the seeds given, from height 0: each found at
-- its height, by its hash and by its first and last tx number.
checks :: Blocks.Blocks -> [Word32] -> Expectation
checks blocks seeds = do
  let n = length seeds
      heights = [0 .. fromIntegral n - 1]
  Blocks.size blocks `shouldBe` n
  map (Blocks.hashAt blocks) heights `shouldBe` map (Just . hashOf) seeds
  map (fmap (.hash) . Blocks.at blocks) heights `shouldBe` map (Just . hashOf) seeds
  map (Blocks.heightOf blocks . hashOf) seeds `shouldBe` map Just heights
  (Blocks.newest blocks >>= Blocks.heightOf blocks . (.hash)) `shouldBe` Just (fromIntegral n - 1)
  map (Blocks.heightOfNumber blocks) (concat [[firstOf h, firstOf h + 2] | h <- heights]) `shouldBe` concat [[Just h, Just h] | h <- heights]
  Blocks.heightOfNumber blocks (firstOf (fromIntegral n)) `shouldBe` Nothing
  let numbers = [Blocks.Numbers {height = h, first = firstOf h, end = firstOf (h + 1)} | h <- heights]
  map (Blocks.numbersAt blocks) heights `shouldBe` map Just numbers
  map (Blocks.blockOfNumber blocks . (.first)) numbers `shouldBe` map Just numbers
  Blocks.numbersAt blocks (fromIntegral n) `shouldBe` Nothing
  Blocks.at blocks (fromIntegral n) `shouldBe` Nothing

-- | The blocks, from height 0, have these numbers of transactions: each is
-- found by its first tx number, one in its middle and its last, and the
-- number after the last of all is of no block.
findsNumbers :: Blocks.Blocks -> [Word32] -> Expectation
findsNumbers blocks ks = do
  let ends = drop 1 (firsts ks)
      numbers = [Blocks.Numbers {height, first, end} | (height, first, end) <- zip3 [0 ..] (firsts ks) ends]
  Blocks.size blocks `shouldBe` length ks
  map (Blocks.numbersAt blocks) [0 .. fromIntegral (length ks) - 1] `shouldBe` map Just numbers
  forM_ [(.first), \b -> (b.first + b.end) `div` 2, \b -> b.end - 1] $ \numberOf ->
    -- the first block that is not found as it should be
    take 1 [(want, got) | want <- numbers, let { got = Blocks.blockOfNumber blocks (numberOf want) }, got /= Just want] `shouldBe` []
  Blocks.blockOfNumber blocks (last (firsts ks)) `shouldBe` Nothing

-- | The height and the position of a tx number, by a search for its block.
placeIn :: Blocks.Blocks -> Word64 -> Maybe (Word32, Word32)
placeIn blocks n = (\b -> (b.height, fromIntegral (n - b.first))) <$> Blocks.blockOfNumber blocks n

-- | The first tx number of each block of these numbers of transactions,
-- and the number after the last.
firsts :: [Word32] -> [Word64]
firsts = scanl (\n k -> n + fromIntegral k) 0

-- | Numbers of transactions of so many blocks: mostly few, some many.
counts :: Int -> Gen [Word32]
counts n = vectorOf n (frequency [(4, choose (1, 3)), (1, choose (4, 5000))])

added :: [Word32] -> Blocks.Blocks
added seeds = more seeds Blocks.noBlocks

-- | Blocks with the seeds given after others.
more :: [Word32] -> Blocks.Blocks -> Blocks.Blocks
more seeds blocks =
  either error id $
    Blocks.append (BS.concat (zipWith record [fromIntegral (Blocks.size blocks) ..] seeds)) blocks

-- | Blocks with these numbers of transactions after others.
moreOf :: [Word32] -> Blocks.Blocks -> Blocks.Blocks
moreOf ks blocks = either error id (Blocks.append (BS.concat (zipWith3 of' [size ..] ks (scanl (+) next (map fromIntegral ks)))) blocks)
  where
    size = fromIntegral (Blocks.size blocks)
    next = maybe 0 (\b -> b.first + fromIntegral b.count) (Blocks.newest blocks)
    of' height k first = recordWith k first height

-- | Three transactions a block.
firstOf :: Word32 -> Word64
firstOf height = 3 * fromIntegral height

hashOf :: Word32 -> BlockHash
hashOf = headerHash . headerOf

headerOf :: Word32 -> BlockHeader
headerOf seed = case genesisBlock @Haskoin.Btc of
  Haskoin.Block (BlockHeader v p m t bits _) _ -> BlockHeader v p m t bits seed

-- | The record at a height of the block of a seed.
record :: Word32 -> Word32 -> ByteString
record height = recordWith 3 (firstOf height)

-- | The record of the block of a seed, with its number of transactions and
-- the first tx number.
recordWith :: Word32 -> Word64 -> Word32 -> ByteString
recordWith count first seed =
  encodeBlockRecord
    BlockRecord
      { header = headerOf seed,
        hash = hashOf seed,
        work = 1,
        size = 1,
        weight = 4,
        count,
        first,
        firstOutput = 0,
        outputCount = 0,
        outputs = 0,
        fee = 0,
        subsidy = 0,
        block = Place 0 0 0,
        undo = Nothing
      }

-- | A record whose numbers fill their fields, with an undo record or not.
anyRecord :: Gen BlockRecord
anyRecord = do
  header <- (\h timestamp -> h {timestamp}) . headerOf <$> chooseAny <*> chooseAny
  size <- chooseAny
  weight <- chooseAny
  count <- chooseAny
  first <- chooseAny
  firstOutput <- chooseAny
  outputCount <- chooseAny
  outputs <- chooseAny
  fee <- chooseAny
  subsidy <- chooseAny
  block <- place =<< number
  undo <- oneof [return Nothing, Just <$> place block.file]
  return BlockRecord {hash = headerHash header, work = 2 ^ (200 :: Int), ..}
  where
    number = fromIntegral <$> chooseAny @Word32
    place file = Place file <$> number <*> number
