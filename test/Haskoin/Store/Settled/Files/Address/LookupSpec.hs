{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The lookup of an address in an address file: on a file of three
-- blocks, one of which is a record of 26,606 bytes, with the reads of the
-- file that each question costs, and on generated records.
module Haskoin.Store.Settled.Files.Address.LookupSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.ByteString.Short (toShort)
import Data.Functor.Identity (Identity (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Store.Settled.CountedFile (countedFile)
import Haskoin.Store.Settled.Files.Address.Build (addressStream)
import Haskoin.Store.Settled.Files.Address.Cases
import Haskoin.Store.Settled.Files.Address.Lookup
import Haskoin.Store.Settled.Files.Address.Record
import Haskoin.Store.Settled.Files.Sorted (FirstKeys, collect)
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Validation.NodeFiles (File, bytesFile)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, choose, chooseInt, counterexample, forAll, oneof, (===))
import Text.Printf (printf)

-- The file of these tests has 300 addresses, numbered 1 to 300, in the
-- order of their keys.
--
-- Every address but number 150 has a record of 22 bytes: two
-- transactions, 10 × N and 10 × N + 1, and 1,000 + N satoshis received.
--
-- Address 150 has 20,000 transactions, the even numbers from 100,000
-- down to 60,002, and 400 unspent outputs of 1,000 satoshis: output J of
-- the block of transaction 100,000 - 2 × J, for J from 0 to 399. Its
-- record has 26,606 bytes:
--
--   26      its start
--   6,400   400 outputs of 16 bytes
--   120     the table of its 20 blocks
--   20,060  its history: a newest block of 544 numbers, 547 bytes, and 19
--           blocks of 1,024 numbers, 1,027 bytes each
--
-- So the file has three blocks:
--
--   byte 0       addresses 1 to 149: 149 × 22 = 3,278 bytes
--   byte 3,278   address 150 alone
--   byte 29,884  addresses 151 to 300: 150 × 22 = 3,300 bytes
--
-- In the record of address 150, the unspent outputs start at byte 26,
-- the table of blocks at byte 6,426 and the history at byte 6,546: bytes
-- 3,304, 9,704 and 9,824 of the file.

spec :: Spec
spec = do
  beforeAll (either fail pure threeBlocks) onThreeBlocks
  describe "spentOutputs of a record of a recent file" $
    it "gives the outputs of the base that the record says are spent" $ do
      Right (bytes, keys) <- pure (collect (addressStream [recentSpendBytes]))
      Right (Just found) <- pure (runIdentity (findAddress Recent keys (bytesFile bytes) "0102030405060708090a0b0c"))
      runIdentity (spentOutputs (bytesFile bytes) found) `shouldBe` Right [Output 900 0 5000]
  describe "a page of a generated record" $ do
    prop "of the history is the transactions at or below the start, without those to leave out, up to the limit" $
      forAll (addressDatas Base) $ \address ->
        forAll (pages (VU.head address.history)) $ \page ->
          let expected = take page.limit (drop page.skip (filter (atOrBelow page.from) (VU.toList address.history)))
           in counterexample (show (VU.length address.history)) $
                answer address (\file found -> historyNumbers file found page) === Right expected
    prop "of the unspent outputs is the outputs of the transactions at or below the start, without those to leave out, up to the limit" $
      forAll (addressDatas Base) $ \address ->
        forAll (pages 50) $ \page ->
          let expected = take page.limit (drop page.skip (filter (\output -> atOrBelow page.from output.tx) (VU.toList address.unspent)))
           in answer address (\file found -> unspentOutputs file found page) === Right expected
  where
    atOrBelow from tx = maybe True (tx <=) from
    -- What a question gives on the file of one record
    answer :: AddressData -> (File Identity -> Found -> Identity (Either String a)) -> Either String a
    answer address question = do
      record <- encodeRecord Base address
      (bytes, keys) <- collect (addressStream [record])
      found <- maybe (Left "the address is not found") Right =<< runIdentity (findAddress Base keys (bytesFile bytes) address.key)
      runIdentity (question (bytesFile bytes) found)

-- | The tests on the file of three blocks that the head of this module
-- describes: each gets its bytes and its table of first keys.
onThreeBlocks :: SpecWith (ByteString, FirstKeys)
onThreeBlocks = do
  describe "findAddress" $ do
    it "finds a small address with one read of its block" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      Right (Just found) <- findAddress Base keys file (keyOf 100)
      (found.start.txCount, found.start.unspentCount, found.start.balance, found.start.received) `shouldBe` (2, 0, 0, 1100)
      asked `shouldReturn` [(0, 3278)]
    it "says where the record is in the file, and holds all the bytes of a small record" $ \(bytes, keys) -> do
      -- Address 100 is the 100th record of 22 bytes: byte 99 × 22
      Right (Just found) <- pure (runIdentity (findAddress Base keys (bytesFile bytes) (keyOf 100)))
      (found.place, BS.length found.loaded) `shouldBe` (2178, 22)
    it "finds an address in the last block, which ends with the file" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      Right (Just found) <- findAddress Base keys file (keyOf 300)
      found.start.received `shouldBe` 1300
      asked `shouldReturn` [(29884, 3300)]
    it "finds the start of a record of 26,606 bytes with one read of 4,096 bytes" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      Right (Just found) <- findAddress Base keys file (keyOf 150)
      (found.start.txCount, found.start.unspentCount, found.start.balance, found.start.received, found.start.size)
        `shouldBe` (20000, 400, 400000, 400000, 26606)
      asked `shouldReturn` [(3278, 4096)]
    it "finds no record, with one read, for a key that is between two keys of a block" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      findAddress Base keys file (between 100) `shouldReturn` Right Nothing
      asked `shouldReturn` [(0, 3278)]
    it "finds no record, with one read, for a key that is just above the key of the large record" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      findAddress Base keys file (between 150) `shouldReturn` Right Nothing
      asked `shouldReturn` [(3278, 4096)]
    it "finds no record, and reads nothing, for a key below the first key of the file" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      findAddress Base keys file "000000000000000000000000" `shouldReturn` Right Nothing
      asked `shouldReturn` []
    it "finds no record, with one read of the last block, for a key above the last key of the file" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      findAddress Base keys file "ffffffffffffffffffffffff" `shouldReturn` Right Nothing
      asked `shouldReturn` [(29884, 3300)]
    it "refuses a file that ends inside the block of the key" $ \(bytes, keys) -> do
      (file, _) <- countedFile (BS.take 30000 bytes)
      findAddress Base keys file (keyOf 200) >>= (`shouldSatisfy` isLeft)

  describe "historyNumbers" $ do
    it "gives the history of a small address with no read after the lookup" $ \(bytes, keys) -> do
      (file, asked) <- countedFile bytes
      Right (Just found) <- findAddress Base keys file (keyOf 100)
      historyNumbers file found (newest 10) `shouldReturn` Right [1001, 1000]
      asked `shouldReturn` [(0, 3278)]
    it "gives the newest 10 of 20,000 transactions with one read, of the most bytes that the newest block can take" $ \(bytes, keys) -> do
      -- 5,119 bytes at the start of the history, of its 20,060
      (found, file, asked) <- busyAddress bytes keys
      historyNumbers file found (newest 10) `shouldReturn` Right [100000, 99998, 99996, 99994, 99992, 99990, 99988, 99986, 99984, 99982]
      asked `shouldReturn` [(9824, 5119)]
    it "gives the newest 600 transactions, which are in two blocks, with one read" $ \(bytes, keys) -> do
      -- The newest block has 544 numbers. Number 600 is 100,000 - 2 × 599.
      (found, file, asked) <- busyAddress bytes keys
      Right numbers <- historyNumbers file found (newest 600)
      (length numbers, take 2 numbers, last numbers) `shouldBe` (600, [100000, 99998], 98802)
      asked `shouldReturn` [(9824, 10238)]
    it "gives transactions after 5,000 others with one read of the table of blocks and one of their block" $ \(bytes, keys) -> do
      -- 5,000 = 544 + 4 × 1,024 + 360: the sixth block, which is after
      -- 547 + 4 × 1,027 = 4,655 bytes of history. The table is read up
      -- to its sixth entry.
      (found, file, asked) <- busyAddress bytes keys
      historyNumbers file found (Page Nothing 5000 3) `shouldReturn` Right [90000, 89998, 89996]
      asked `shouldReturn` [(9704, 36), (14479, 1027)]
    it "gives the transactions at or below a number with one read of the table of blocks and one of two blocks" $ \(bytes, keys) -> do
      -- 70,000 is after 15,000 others: 544 + 14 × 1,024 + 120, in the
      -- sixteenth block, which is after 547 + 14 × 1,027 = 14,925 bytes.
      -- The block after it is read too: the sixteenth could hold no
      -- number at or below the start.
      (found, file, asked) <- busyAddress bytes keys
      historyNumbers file found (Page (Just 70001) 0 2) `shouldReturn` Right [70000, 69998]
      asked `shouldReturn` [(9704, 120), (24749, 2054)]
    it "gives the oldest transactions, at the end of the last block" $ \(bytes, keys) -> do
      (found, file, _) <- busyAddress bytes keys
      historyNumbers file found (Page Nothing 19998 10) `shouldReturn` Right [60004, 60002]
    it "gives nothing, and reads nothing, for a page after the last transaction" $ \(bytes, keys) -> do
      (found, file, asked) <- busyAddress bytes keys
      historyNumbers file found (Page Nothing 20000 10) `shouldReturn` Right []
      asked `shouldReturn` []
    it "gives nothing for a start below the oldest transaction" $ \(bytes, keys) -> do
      (found, file, _) <- busyAddress bytes keys
      historyNumbers file found (Page (Just 60001) 0 10) `shouldReturn` Right []
    it "refuses a file that ends inside the history" $ \(bytes, keys) -> do
      (found, _, _) <- busyAddress bytes keys
      (cut, _) <- countedFile (BS.take 12000 bytes)
      historyNumbers cut found (newest 10) >>= (`shouldSatisfy` isLeft)

  describe "unspentOutputs" $ do
    it "gives the newest unspent outputs of a large record with no read, when the lookup read them" $ \(bytes, keys) -> do
      (found, file, asked) <- busyAddress bytes keys
      unspentOutputs file found (newest 3) `shouldReturn` Right [Output 100000 0 1000, Output 99998 1 1000, Output 99996 2 1000]
      asked `shouldReturn` []
    it "gives outputs after 300 others with one read of their 16 bytes each" $ \(bytes, keys) -> do
      -- Output 300 is at byte 26 + 300 × 16 = 4,826 of the record
      (found, file, asked) <- busyAddress bytes keys
      unspentOutputs file found (Page Nothing 300 2) `shouldReturn` Right [Output 99400 300 1000, Output 99398 301 1000]
      asked `shouldReturn` [(8104, 32)]
    it "gives all 400 unspent outputs with one read of the list" $ \(bytes, keys) -> do
      (found, file, asked) <- busyAddress bytes keys
      Right outputs <- unspentOutputs file found (newest 1000)
      (length outputs, last outputs) `shouldBe` (400, Output 99202 399 1000)
      asked `shouldReturn` [(3304, 6400)]
    it "gives the unspent outputs of the transactions at or below a number" $ \(bytes, keys) -> do
      (found, file, _) <- busyAddress bytes keys
      unspentOutputs file found (Page (Just 99991) 1 2) `shouldReturn` Right [Output 99988 6 1000, Output 99986 7 1000]
    it "gives no output for an address that has none" $ \(bytes, keys) -> do
      Right (Just found) <- pure (runIdentity (findAddress Base keys (bytesFile bytes) (keyOf 100)))
      runIdentity (unspentOutputs (bytesFile bytes) found (newest 10)) `shouldBe` Right []

  describe "spentOutputs of a record of a base file" $
    it "gives none" $ \(bytes, keys) -> do
      Right (Just found) <- pure (runIdentity (findAddress Base keys (bytesFile bytes) (keyOf 150)))
      runIdentity (spentOutputs (bytesFile bytes) found) `shouldBe` Right []

-- | The key of the address with a number: the number in bytes 10 and 11
-- of 12, so that keys are in the order of the numbers, with room for a
-- key between two of them.
keyOf :: Int -> AddressKey
keyOf number = keyFrom (T.pack (printf "000000000000000000%04x00" number))

-- | A key that no address has, between the key of an address and the
-- next one.
between :: Int -> AddressKey
between number = keyFrom (T.pack (printf "000000000000000000%04x01" number))

-- | A key from its hex.
keyFrom :: Text -> AddressKey
keyFrom = AddressKey . toShort . hex

-- | The bytes of the file of three blocks that the head of this module
-- describes, and its table of first keys.
threeBlocks :: Either String (ByteString, FirstKeys)
threeBlocks = collect . addressStream =<< mapM (encodeRecord Base) ([small n | n <- [1 .. 149]] <> [busy] <> [small n | n <- [151 .. 300]])
  where
    small n =
      AddressData {key = keyOf n, received = 1000 + fromIntegral n, history = VU.fromList [10 * fromIntegral n + 1, 10 * fromIntegral n], unspent = VU.empty, spent = VU.empty}
    busy =
      AddressData
        { key = keyOf 150,
          received = 400000,
          history = VU.fromList [100000, 99998 .. 60002],
          unspent = VU.fromList [Output (100000 - 2 * j) j 1000 | j <- [0 .. 399]],
          spent = VU.empty
        }

-- | The record of address 150 as a lookup found it, with a file that
-- counts the reads from then on.
busyAddress :: ByteString -> FirstKeys -> IO (Found, File IO, IO [(Int, Int)])
busyAddress bytes keys = do
  Right (Just found) <- pure (runIdentity (findAddress Base keys (bytesFile bytes) (keyOf 150)))
  (file, asked) <- countedFile bytes
  pure (found, file, asked)

-- | Pages of a list whose newest transaction has this number: with and
-- without a start, which can be above every transaction, and with more
-- to leave out and a higher limit than a history of three blocks has.
pages :: Word32 -> Gen Page
pages top = Page <$> oneof [pure Nothing, Just <$> choose (0, top + 5)] <*> chooseInt (0, 3200) <*> chooseInt (0, 3200)
