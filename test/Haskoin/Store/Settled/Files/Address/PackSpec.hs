{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The address records that step 4 of the first build writes into
-- memory: the records of buckets that are written out in hex, and, on
-- buckets drawn at random, the same bytes as the builder of
-- "Haskoin.Store.Settled.Files.Address.Build" gives.
module Haskoin.Store.Settled.Files.Address.PackSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Bits (complement)
import Data.Either (isLeft)
import Data.IntSet qualified as IntSet
import Data.Set qualified as Set
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import Haskoin.Store.Settled.Files.Address.Build (bucketRecords)
import Haskoin.Store.Settled.Files.Address.Cases
import Haskoin.Store.Settled.Files.Address.Pack
import Haskoin.Store.Settled.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (forAll, sublistOf, (===))

spec :: Spec
spec = do
  describe "packedRecords" $ do
    it "writes the record of 23 bytes of an address that was paid once and spent once" $
      -- 1 funding record, 1 history record, 2 transactions, no unspent
      -- output, 150,000 received
      packedRecords spentOnceFunding spentOnceHistory
        `shouldBe` Right (spentOnceBytes, Packed 1 1 23 1 2 0 150000 0 [])
    it "writes the same record when a transaction spends from the address with two inputs" $
      fmap fst (packedRecords spentOnceFunding (spentOnceHistory <> spentOnceHistory)) `shouldBe` Right spentOnceBytes
    it "writes the outputs with a mark as unspent, newest first, without their marks, and sums them as the balance" $
      -- 3 funding records and 1 history record, 3 transactions, 2
      -- unspent outputs, 100,000 received, 5,000 + 70,000 = 75,000 held
      packedRecords threeFundingsMarked oneHistory
        `shouldBe` Right (twoUnspentBytes, Packed 3 1 60 1 3 2 100000 75000 [])
    it "writes the records of two addresses one after the other" $
      -- 60 + 23 = 83 bytes, 3 + 2 transactions
      packedRecords (threeFundingsMarked <> spentOnceFunding) (oneHistory <> spentOnceHistory)
        `shouldBe` Right (twoUnspentBytes <> spentOnceBytes, Packed 4 2 83 2 5 2 250000 75000 [])
    it "writes a record for an address without a history record" $
      fmap fst (packedRecords spentOnceFunding "") `shouldBe` Right (foldMap hex ["aabbccddeeff001122334455", "09", "01" <> "00", "899370", "000000c8"])
    it "keeps the unspent outputs of one transaction by rising position, with the newest transaction first" $
      fmap fst (packedRecords (foldMap (\(tx, position) -> markedFunding keyA tx position 1) [(10, 1), (10, 4), (20, 0), (20, 2)]) "")
        `shouldBe` Right
          ( foldMap
              hex
              [ keyA,
                -- 73 bytes follow: 4 of numbers, 64 of outputs, 5 of history
                "49",
                -- 2 transactions, 4 outputs, 4 received and 4 held
                "02" <> "04" <> "04" <> "04",
                "00000014" <> "00000000" <> "0000000000000001",
                "00000014" <> "00000002" <> "0000000000000001",
                "0000000a" <> "00000001" <> "0000000000000001",
                "0000000a" <> "00000004" <> "0000000000000001",
                -- transaction 20, then 10 less
                "00000014" <> "0a"
              ]
          )
    it "writes the size of a record of 128 bytes or more in two bytes, and the record after them" $
      -- 8 unspent outputs of 1 satoshi, in transactions 1 to 8
      fmap fst (packedRecords (foldMap (\tx -> markedFunding keyA tx 0 1) [1 .. 8]) "")
        `shouldBe` Right
          ( foldMap
              hex
              ( [ keyA,
                  -- 143 bytes follow: 4 of numbers, 8 × 16 of outputs
                  -- and 11 of history. 143 = 1 × 128 + 15
                  "810f",
                  "08" <> "08" <> "08" <> "08"
                ]
                  <> ["0000000" <> tx <> "00000000" <> "0000000000000001" | tx <- ["8", "7", "6", "5", "4", "3", "2", "1"]]
                  -- transaction 8, then 7 times 1 less
                  <> ["00000008" <> "01010101010101"]
              )
          )
    it "writes no record for a bucket without a record" $
      packedRecords "" "" `shouldBe` Right ("", Packed 0 0 0 0 0 0 0 0 [])
    it "refuses a history record whose key is between the keys of two addresses" $
      packedRecords (threeFundings <> spentOnceFunding) (historyRecord "020202020202020202020202" 7) `shouldSatisfy` isLeft
    it "refuses a history record whose key is after the last address" $
      packedRecords threeFundings (historyRecord "bbbbbbbbbbbbbbbbbbbbbbbb" 7) `shouldSatisfy` isLeft
    it "refuses a history record whose key is before the first address" $
      packedRecords spentOnceFunding (historyRecord "0102030405060708090a0b0c" 7) `shouldSatisfy` isLeft
    it "refuses funding records whose keys fall" $
      packedRecords (spentOnceFunding <> threeFundings) "" `shouldSatisfy` isLeft
    it "refuses the funding records of an address that are not sorted by transaction" $
      packedRecords (fundingRecord keyA 20 0 300 <> fundingRecord keyA 10 1 100) "" `shouldSatisfy` isLeft
    it "refuses two funding records of one output" $
      packedRecords (fundingRecord keyA 20 0 300 <> fundingRecord keyA 20 0 300) "" `shouldSatisfy` isLeft
    it "refuses the history records of an address that are not sorted" $
      packedRecords (fundingRecord keyA 20 0 300) (historyRecord keyA 40 <> historyRecord keyA 30) `shouldSatisfy` isLeft

  describe "packedRecords, on buckets drawn at random" . modifyMaxSuccess (const 300) $ do
    prop "writes the bytes that bucketRecords gives, with the marks in the place of its test" $
      forAll bucketAddresses $ \addresses ->
        fmap fst (packedRecords (bucketFundings True addresses) (bucketHistories addresses))
          === fmap BS.concat (sequence (bucketRecords isUnspentPlace (bucketFundings False addresses) (bucketHistories addresses)))
    prop "counts the records that it read, the addresses, their transactions once each, their unspent outputs and their sums" $
      forAll bucketAddresses $ \addresses ->
        fmap (withoutBytes . snd) (packedRecords (bucketFundings True addresses) (bucketHistories addresses))
          === Right
            Packed
              { fundingsDone = sum [length address.funded | address <- addresses],
                historiesDone = sum [length address.spending | address <- addresses],
                bytes = 0,
                addresses = length addresses,
                transactions = sum [Set.size (Set.fromList ([tx | (tx, _, _) <- address.funded] <> address.spending)) | address <- addresses],
                unspent = length [() | address <- addresses, (tx, position, _) <- address.funded, isUnspentPlace tx position],
                received = sum [amount | address <- addresses, (_, _, amount) <- address.funded],
                balance =
                  sum
                    [ amount
                    | address <- addresses,
                      (tx, position, amount) <- address.funded,
                      isUnspentPlace tx position
                    ],
                exactKeys = reverse [address.key | address <- addresses, twoScriptsIn address]
              }
    prop "lists the key of each address whose transactions include one that shares its id with another" $
      forAll bucketAddresses $ \addresses ->
        forAll (sublistOf (concatMap txsOf addresses)) $ \twins ->
          let numbers = IntSet.fromList (map fromIntegral twins)
              holds address = any ((`IntSet.member` numbers) . fromIntegral) (txsOf address)
              packed = packedWith numbers (bucketFundings True addresses) (bucketHistories addresses)
           in fmap (\(_, written) -> written.exactKeys) packed
                === Right (reverse [address.key | address <- addresses, twoScriptsIn address || holds address])

  describe "packedRecords, the keys of the exact path" $ do
    it "lists a key whose two funding records have two rests of the hash of their script" $
      fmap (\(_, packed) -> packed.exactKeys)
        (packedRecords (fundingRecord keyA 10 0 1 <> otherScript (fundingRecord keyA 11 0 1)) "")
        `shouldBe` Right [hex keyA]
    it "lists no key whose funding records have one rest" $
      fmap (\(_, packed) -> packed.exactKeys)
        (packedRecords (fundingRecord keyA 10 0 1 <> fundingRecord keyA 11 0 1) "")
        `shouldBe` Right []
    it "lists a key whose history holds a transaction that shares its id with another, and no other key" $
      fmap (\(_, packed) -> packed.exactKeys)
        (packedWith (IntSet.singleton 300) (threeFundings <> spentOnceFunding) (oneHistory <> spentOnceHistory))
        `shouldBe` Right [hex "aabbccddeeff001122334455"]

  describe "recordBound" $ do
    it "is 98 bytes for 2 transactions and no unspent output" $
      -- 82 of start, 6 of one entry of the table of blocks, 2 × 5
      recordBound 2 0 `shouldBe` 98
    it "is 7,642 bytes for 1,500 transactions and 3 unspent outputs" $
      -- 82 + 3 × 16 + 2 × 6 + 1,500 × 5
      recordBound 1500 3 `shouldBe` 7642

  describe "packBucket" $ do
    it "writes nothing into a buffer of 97 bytes, where the record of 2 transactions may take 98, and says that no record is done" $
      packInto 97 nothingPacked `shouldReturn` (Right nothingPacked, "")
    it "writes the record into a buffer of 98 bytes" $
      packInto 98 nothingPacked `shouldReturn` (Right (Packed 1 1 23 1 2 0 150000 0 []), spentOnceBytes)
  where
    keyA = "aabbccddeeff001122334455"
    withoutBytes packed = (packed :: Packed) {bytes = 0}
    -- Two scripts with the key: a funding record of each, at least
    twoScriptsIn address = address.twoScripts && length address.funded >= 2
    -- The transactions of an address
    txsOf address = [tx | (tx, _, _) <- address.funded] <> address.spending
    -- The record with another rest of the hash of its script
    otherScript record = BS.take 28 record <> BS.map complement (BS.drop 28 record)

-- | 'packBucket' on the bucket of 'spentOnce', into a buffer of this
-- many bytes: what it answers, and the bytes that it says it wrote.
packInto :: Int -> Packed -> IO (Either String Packed, ByteString)
packInto capacity from =
  unsafeUseAsCStringLen spentOnceFunding $ \(fundings, _) ->
    unsafeUseAsCStringLen spentOnceHistory $ \(spendings, _) ->
      allocaBytes capacity $ \buffer -> do
        answer <- packBucket (Bucket (castPtr fundings) 1 (castPtr spendings) 1 IntSet.empty) buffer capacity from
        written <- BS.packCStringLen (castPtr buffer, either (const 0) (.bytes) answer)
        pure (answer, written)
