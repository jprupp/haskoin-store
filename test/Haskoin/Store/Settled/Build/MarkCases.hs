{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the marks of the unspent outputs of funding records must be,
-- whoever marks: the rules in Haskell and the kernel in C each run
-- these cases, so that neither stands on the other.
--
-- The chain of the cases has four blocks, with 1, 3, 2 and 1
-- transactions and 2, 5, 3 and 1 outputs: the blocks start at
-- transactions 0, 1, 4 and 6 and at outputs 0, 2, 7 and 10. Outputs 1,
-- 7, 9 and 10 are unspent.
module Haskoin.Store.Settled.Build.MarkCases
  ( Marker,
    marksOfCases,
    fourBlocks,
    fourBlocksBits,
    chainsWithRecords,
  )
where

import Data.Bits (setBit, shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Store.Settled.Build.UnspentMark
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec
import Test.QuickCheck (Gen, chooseInt, frequency, listOf, vectorOf)

-- | A marking: the blocks of a chain, the bits of its unspent outputs,
-- and funding records.
type Marker = ChainBlocks -> ByteString -> ByteString -> Marks

-- | The four blocks of the cases.
fourBlocks :: ChainBlocks
fourBlocks = ChainBlocks {firstTxs = VS.fromList [0, 1, 4, 6], txCount = 7, firstOutputs = VS.fromList [0, 2, 7, 10, 11]}

-- | The bits of the 11 outputs of the cases. Bit N modulo 8 of byte N
-- divided by 8 is the one of output N: outputs 1 and 7 are 0x02 and
-- 0x80 of the first byte, and outputs 9 and 10 are 0x02 and 0x04 of
-- the second.
fourBlocksBits :: ByteString
fourBlocksBits = hex "8206"

-- | The cases, for one marking.
marksOfCases :: Marker -> Spec
marksOfCases mark = do
  it "marks the record of position 1 of the block of transaction 0, which is output 1, and leaves its other bytes" $
    mark fourBlocks fourBlocksBits (fundingRecord key 0 1 5000) `shouldBe` Marks (markedFunding key 0 1 5000) 1 Nothing
  it "leaves the record of position 4 of the block of transaction 3 as it is: output 2 + 4 = 6 is spent" $
    mark fourBlocks fourBlocksBits (fundingRecord key 3 4 5000) `shouldBe` Marks (fundingRecord key 3 4 5000) 0 Nothing
  it "takes the block of a transaction that is the first of its block: transaction 4 is in the block of output 7" $
    mark fourBlocks fourBlocksBits (fundingRecord key 4 0 7) `shouldBe` Marks (markedFunding key 4 0 7) 1 Nothing
  it "takes the block of a transaction that is the last of its block: transaction 5 is in the block of output 7 too" $
    -- Output 7 + 2 = 9
    mark fourBlocks fourBlocksBits (fundingRecord key 5 2 7) `shouldBe` Marks (markedFunding key 5 2 7) 1 Nothing
  it "marks the record of the last output of the chain" $
    mark fourBlocks fourBlocksBits (fundingRecord key 6 0 1) `shouldBe` Marks (markedFunding key 6 0 1) 1 Nothing
  it "marks records of blocks in any order, and counts the marks" $
    -- Outputs 10, 1, 8, 9 and 2
    mark fourBlocks fourBlocksBits (foldMap (\(tx, position) -> fundingRecord key tx position 3) [(6, 0), (0, 1), (5, 1), (4, 2), (1, 0)])
      `shouldBe` Marks (markedFunding key 6 0 3 <> markedFunding key 0 1 3 <> fundingRecord key 5 1 3 <> markedFunding key 4 2 3 <> fundingRecord key 1 0 3) 3 Nothing
  it "marks an amount of 0" $
    mark fourBlocks fourBlocksBits (fundingRecord key 0 1 0) `shouldBe` Marks (markedFunding key 0 1 0) 1 Nothing
  it "gives no record and no mark for no record" $
    mark fourBlocks fourBlocksBits "" `shouldBe` Marks "" 0 Nothing
  it "leaves the bytes after the last whole record" $
    mark fourBlocks fourBlocksBits (fundingRecord key 0 1 5000 <> "abc") `shouldBe` Marks (markedFunding key 0 1 5000 <> "abc") 1 Nothing
  it "stops at the record of transaction 7, which the chain does not have, with the record before it marked" $
    mark fourBlocks fourBlocksBits (fundingRecord key 0 1 5000 <> fundingRecord key 7 0 1 <> fundingRecord key 6 0 1)
      `shouldBe` Marks (markedFunding key 0 1 5000 <> fundingRecord key 7 0 1 <> fundingRecord key 6 0 1) 1 (Just (1, NoTransaction))
  it "stops at the record of position 3 of a block of 3 outputs" $
    mark fourBlocks fourBlocksBits (fundingRecord key 4 3 1) `shouldBe` Marks (fundingRecord key 4 3 1) 0 (Just (0, NoOutput))
  it "stops at the record of position 1 of the last block, which has one output" $
    mark fourBlocks fourBlocksBits (fundingRecord key 6 1 1) `shouldBe` Marks (fundingRecord key 6 1 1) 0 (Just (0, NoOutput))
  it "stops at a record whose amount has its most significant bit set already" $
    mark fourBlocks fourBlocksBits (markedFunding key 0 1 5000) `shouldBe` Marks (markedFunding key 0 1 5000) 0 (Just (0, Marked))
  it "says that the transaction is not of the chain, when the amount of its record is marked too" $
    mark fourBlocks fourBlocksBits (markedFunding key 9 0 1) `shouldBe` Marks (markedFunding key 9 0 1) 0 (Just (0, NoTransaction))
  where
    key = "0102030405060708090a0b0c"

-- | A chain of a few blocks, the bits of its outputs, and funding
-- records, most of which fit the chain: some name a transaction or a
-- position past it, and some have an amount that is marked.
chainsWithRecords :: Gen (ChainBlocks, ByteString, ByteString)
chainsWithRecords = do
  blockCount <- chooseInt (1, 40)
  txCounts <- vectorOf blockCount (chooseInt (1, 5))
  outputCounts <- vectorOf blockCount (chooseInt (0, 9))
  let txs = sum txCounts
      outputs = sum outputCounts
      blocks =
        ChainBlocks
          { firstTxs = VS.fromList (map fromIntegral (init (scanl (+) 0 txCounts))),
            txCount = txs,
            firstOutputs = VS.fromList (map fromIntegral (scanl (+) 0 outputCounts))
          }
  unspent <- listOf (chooseInt (0, max 0 (outputs - 1)))
  let bits = BS.pack [foldl setBit 0 [output `mod` 8 | output <- unspent, output `div` 8 == byte, output < outputs] | byte <- [0 .. outputs `div` 8]]
  records <- listOf $ do
    tx <- frequency [(30, chooseInt (0, txs - 1)), (1, chooseInt (txs, txs + 3))]
    position <- chooseInt (0, 9)
    amount <- frequency [(30, fromIntegral <$> chooseInt (0, 1000000)), (1, pure (2 ^ (63 :: Int) + 5))]
    pure (fundingRecord "0102030405060708090a0b0c" (fromIntegral tx :: Word32) (fromIntegral position) (amount :: Word64))
  pure (blocks, bits, BS.concat records)

-- | A funding record of a bucket, 48 bytes: the key in hex, the
-- transaction number, the position of the output in its block, and the
-- amount, then the rest of the hash of the script ('withRest').
fundingRecord :: Text -> Word32 -> Word32 -> Word64 -> ByteString
fundingRecord key tx position amount =
  withRest (hex key <> BL.toStrict (toLazyByteString (word32BE tx <> word32BE position <> word64BE amount)))

-- | The first 28 bytes of a funding record with the 20 of the rest of the
-- hash of its script after them: in these cases, the first 20 bytes of
-- the key twice. Each key has one script, as a chain has, unless a case
-- says otherwise.
withRest :: ByteString -> ByteString
withRest record = record <> restOf (BS.take 12 record)

-- | The rest of the hash of the one script of a key, in these cases.
restOf :: ByteString -> ByteString
restOf key = BS.take 20 (key <> key)

-- | The same record with the mark of an unspent output: the most
-- significant bit of its amount, which is bit 63.
markedFunding :: Text -> Word32 -> Word32 -> Word64 -> ByteString
markedFunding key tx position amount = fundingRecord key tx position (amount .|. 1 `shiftL` 63)
