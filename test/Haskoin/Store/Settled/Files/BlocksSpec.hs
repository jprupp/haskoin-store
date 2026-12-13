{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The table of blocks: records written out in hex, the values that a
-- record cannot hold, and the blocks of a table of four made-up blocks.
module Haskoin.Store.Settled.Files.BlocksSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Serialize (decode)
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.Settled.Files.Blocks
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHeader)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, arbitrary, choose, chooseInt, forAll, oneof, (===))

spec :: Spec
spec = do
  describe "encodeEntry" $ do
    it "writes the first block of regtest, which has no undo data, in 180 bytes" $
      encodeEntry firstBlock `shouldBe` Right firstBlockBytes
    it "writes each number least significant byte first, and the place of the undo data" $
      encodeEntry busyBlock `shouldBe` Right busyBlockBytes
    it "refuses a place that does not fit in 4 bytes" $
      -- 4,294,967,296 = 2^32
      encodeEntry (busyWith (Place 3 4294967296 1000000) busyUndo busyWork) `shouldSatisfy` isLeft
    it "refuses a place with a negative number" $
      encodeEntry (busyWith (Place (-1) 8 1000000) busyUndo busyWork) `shouldSatisfy` isLeft
    it "refuses undo data of no byte, which reads as no undo data" $
      encodeEntry (busyWith busyPlace (Just (Place 3 8 0)) busyWork) `shouldSatisfy` isLeft
    it "refuses work of 2^256, which does not fit in 32 bytes" $
      encodeEntry (busyWith busyPlace busyUndo (2 ^ (256 :: Int))) `shouldSatisfy` isLeft
    it "refuses negative work" $
      encodeEntry (busyWith busyPlace busyUndo (-1)) `shouldSatisfy` isLeft

  describe "decodeEntry" $ do
    it "reads the first block of regtest" $
      decodeEntry firstBlockBytes `shouldBe` Right firstBlock
    it "reads each field of a block with undo data" $
      decodeEntry busyBlockBytes `shouldBe` Right busyBlock
    it "refuses 179 bytes" $
      decodeEntry (BS.take 179 busyBlockBytes) `shouldSatisfy` isLeft
    prop "reads back what encodeEntry wrote" $
      forAll entries $
        \entry -> (decodeEntry =<< encodeEntry entry) === Right entry

  describe "a table of four blocks with 1, 3, 2 and 1 transactions" $ do
    it "gives the block at a height" $
      fmap (\blocks -> fmap (\entry -> (entry.firstTx, entry.txCount)) (blockAt blocks 2)) fourBlocks
        `shouldBe` Right (Just (4, 2))
    it "has no block at the height after the last one" $
      fmap (`blockAt` 4) fourBlocks `shouldBe` Right Nothing

  describe "blocksTable" $ do
    it "leaves out the records after the count of settled blocks" $ do
      -- The file has four records and the manifest counts two: 1 + 3
      -- transactions
      let two = blocksTable 2 =<< fourBlocksBytes
      fmap blockCount two `shouldBe` Right 2
      fmap (`blockAt` 2) two `shouldBe` Right Nothing
    it "refuses a file with fewer records than the count of settled blocks" $
      (blocksTable 5 =<< fourBlocksBytes) `shouldSatisfy` isLeft
    it "gives a table without a block for a count of 0" $ do
      let none = blocksTable 0 ""
      fmap blockCount none `shouldBe` Right 0
      fmap (`blockAt` 0) none `shouldBe` Right Nothing

-- | The header of the first block of regtest, and of the block after it.
headerZero, headerOne :: Text
headerZero =
  "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd\
  \7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4adae5494dffff7f2002000000"
headerOne =
  "0000002006226e46111a0b59caaf126043eb5bbf28c34f3a5e332a1fc7b2b73cf188910fa91df09c\
  \9aacb4d63723814c2c040360a06c738c5024bedf35cc7de27c1729a0d8e34e68ffff7f2001000000"

-- | A header from the hex of its 80 bytes.
header :: Text -> BlockHeader
header = either error id . decode . hex

-- | The first block of regtest as the table has it: 285 bytes at offset 8
-- of @blk00000.dat@, one transaction that pays 50 coins.
firstBlock :: BlockEntry
firstBlock =
  BlockEntry
    { header = header headerZero,
      block = Place 0 8 285,
      undo = Nothing,
      firstTx = 0,
      txCount = 1,
      outputCount = 1,
      inputCount = 1,
      firstOutput = 0,
      fees = 0,
      outputValue = 5000000000,
      weight = 1140,
      work = 2
    }

-- | The 180 bytes of 'firstBlock'.
firstBlockBytes :: ByteString
firstBlockBytes =
  foldMap
    hex
    [ headerZero,
      -- the block: file 0, offset 8, 285 = 0x11d bytes
      "00000000" <> "08000000" <> "1d010000",
      -- no undo data
      "00000000" <> "00000000" <> "00000000",
      -- first transaction 0, then 1 transaction, 1 output, 1 input
      "00000000" <> "01000000" <> "01000000" <> "01000000",
      -- first output 0, no fees
      "0000000000000000" <> "0000000000000000",
      -- 5,000,000,000 = 0x12a05f200
      "00f2052a01000000",
      -- 1,140 = 0x474
      "74040000",
      -- work 2, in 32 bytes
      "0200000000000000000000000000000000000000000000000000000000000000"
    ]

-- | A made-up block with a different value in every field.
busyBlock :: BlockEntry
busyBlock = busyWith busyPlace busyUndo busyWork

-- | The place, the place of the undo data and the work of 'busyBlock':
-- the work is 2^95 + 1.
busyPlace :: Place
busyPlace = Place 3 0x01020304 1000000

busyUndo :: Maybe Place
busyUndo = Just (Place 3 0x0a0b0c0d 0x1234)

busyWork :: Integer
busyWork = 39614081257132168796771975169

-- | 'busyBlock' with another place, other undo data or other work.
busyWith :: Place -> Maybe Place -> Integer -> BlockEntry
busyWith block undo work =
  BlockEntry
    { header = header headerOne,
      block,
      undo,
      firstTx = 0x11223344,
      txCount = 2500,
      outputCount = 6000,
      inputCount = 5000,
      firstOutput = 0x123456789,
      fees = 0xabcdef,
      outputValue = 2100000000000000,
      weight = 3993000,
      work
    }

-- | The 180 bytes of 'busyBlock'.
busyBlockBytes :: ByteString
busyBlockBytes =
  foldMap
    hex
    [ headerOne,
      -- the block: file 3, offset 0x01020304, 1,000,000 = 0xf4240 bytes
      "03000000" <> "04030201" <> "40420f00",
      -- the undo data: file 3, offset 0x0a0b0c0d, 0x1234 bytes
      "03000000" <> "0d0c0b0a" <> "34120000",
      -- 2,500 = 0x9c4 transactions, 6,000 = 0x1770 outputs, 5,000 =
      -- 0x1388 inputs
      "44332211" <> "c4090000" <> "70170000" <> "88130000",
      "8967452301000000" <> "efcdab0000000000",
      -- 2,100,000,000,000,000 = 0x775f05a074000
      "0040075af0750700",
      -- 3,993,000 = 0x3ceda8
      "a8ed3c00",
      -- 2^95 + 1: byte 0 is 01, and bit 95 is the high bit of byte 11
      "0100000000000000000000800000000000000000000000000000000000000000"
    ]

-- | A block of a made-up table, from its header and its numbers.
entryOf :: BlockHeader -> Word32 -> Word32 -> Word64 -> Word32 -> BlockEntry
entryOf blockHeader firstTx txCount firstOutput outputCount =
  BlockEntry
    { header = blockHeader,
      block = Place 0 8 285,
      undo = Nothing,
      firstTx,
      txCount,
      outputCount,
      inputCount = txCount,
      firstOutput,
      fees = 0,
      outputValue = 0,
      weight = 1140,
      work = 2
    }

-- | The bytes of a table of four blocks with the first four headers of
-- the regtest chain, 1, 3, 2 and 1 transactions, and 2, 5, 3 and 1
-- outputs.
fourBlocksBytes :: Either String ByteString
fourBlocksBytes =
  mconcat
    <$> sequence
      [ encodeEntry (entryOf (header headerZero) 0 1 0 2),
        encodeEntry (entryOf (header headerOne) 1 3 2 5),
        encodeEntry (entryOf (header headerTwo) 4 2 7 3),
        encodeEntry (entryOf (header headerThree) 6 1 10 1)
      ]

-- | The table of 'fourBlocksBytes'.
fourBlocks :: Either String Blocks
fourBlocks = blocksTable 4 =<< fourBlocksBytes

-- | The headers of blocks 2 and 3 of the regtest chain.
headerTwo, headerThree :: Text
headerTwo =
  "000000209d2accb443e5cf8cd511abef41e53eb70b7d59eca631ad305ffd00820052ba2d22488efb\
  \894b3fa9116945d59032e3e5685d989cfcde45478619dc349d187b1130e64e68ffff7f2001000000"
headerThree =
  "000000202b8b649b50dc366b00faef21aea8cf1ea995d037980c0d5917bbfa74add5067ed4aa696e\
  \f93b277f7743775c0cf04961e78d02e43c626fa3258c0c1eb901fec788e84e68ffff7f2001000000"

-- | Blocks with any value that a record can hold in each field.
entries :: Gen BlockEntry
entries = do
  blockHeader <- arbitraryBlockHeader
  block <- place
  undo <- oneof [pure Nothing, Just <$> (Place <$> number <*> number <*> chooseInt (1, 0xffffffff))]
  firstTx <- arbitrary
  txCount <- arbitrary
  outputCount <- arbitrary
  inputCount <- arbitrary
  firstOutput <- arbitrary
  fees <- arbitrary
  outputValue <- arbitrary
  weight <- arbitrary
  work <- choose (0, 2 ^ (256 :: Int) - 1)
  pure
    BlockEntry
      { header = blockHeader,
        block,
        undo,
        firstTx,
        txCount,
        outputCount,
        inputCount,
        firstOutput,
        fees,
        outputValue,
        weight,
        work
      }
  where
    number = chooseInt (0, 0xffffffff)
    place = Place <$> number <*> number <*> number
