{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Step 4 of the first build on the regtest folder, into a temporary
-- folder: the address file and its table are read back and compared
-- with @chain.json@, through the lookups of the index.
--
-- The numbers were computed from @chain.json@ with Python, with no code
-- of the indexer. The transactions are numbered in the order of the
-- chain, from 0, and an output has its position among the outputs of
-- its block. The node gives an address to 922 outputs, of 13 addresses,
-- and 705 inputs spend one of them: 217 are unspent. The same program
-- wrote the address file by the layout of
-- "Haskoin.Store.Settled.Files.Address.Record": 4,647 bytes, whose SHA-256 is
-- here, and its table of first keys. It is
-- @test\/data\/regtest\/address_file.py@.
module Haskoin.Store.Settled.Build.AddressesSpec (spec) where

import Control.Monad (forM_)
import Crypto.Hash (SHA256 (..), hashWith)
import Data.ByteString qualified as BS
import Data.Either (isRight)
import Data.Functor.Identity (Identity (..))
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isSuffixOf, sort)
import Data.Maybe (isJust)
import Haskoin.Store.Settled.Build.Addresses
import Haskoin.Store.Settled.Build.AddressesFiles
import Haskoin.Store.Settled.Build.Runs hiding (addressesWith)
import Haskoin.Store.Settled.Build.Runs qualified as Runs
import Haskoin.Store.Settled.Build.ScanFiles
import Haskoin.Store.Settled.Build.Step (Settings)
import Haskoin.Store.Settled.Build.SpendersFiles
import Haskoin.Store.Settled.Build.TxidsFiles
import Haskoin.Store.Settled.Files.Address.Lookup
import Haskoin.Store.Settled.Files.Address.Record (Kind (..), Output (..), Start (..))
import Haskoin.Store.Settled.Files.Sorted (FirstKeys, loadKeys)
import Haskoin.Store.Settled.Hex (hex, txHash)
import Haskoin.Store.NodeFiles (File, bytesFile)
import Haskoin.Store.Settled.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Store.Settled.RegtestAddresses
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey, addressKeySize)
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, removeFile, removePathForcibly)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  fileSpec
  beforeAll (nodeAddresses <$> loadChain) addressesSpec
  plansSpec
  replacedSpec
  markerSpec
  failureSpec
  messagesSpec

-- | A memory that holds every bucket of the regtest chain at once.
ample :: Int
ample = 1000000000

-- | The file and its table, as bytes.
fileSpec :: Spec
fileSpec = describe "addressesToFiles, on the regtest chain" $ do
  it "writes the 4,647 bytes that a program in Python writes from chain.json: the records of 13 addresses" $
    addressed inOrder 1 ample $ \out _ -> do
      bytes <- BS.readFile (addressesFile (foldersIn out))
      (BS.length bytes, show (hashWith SHA256 bytes)) `shouldBe` (4647, "12c24194cede057760376dc7f2dae1be0bc97e3a1162f4268fc63ee99e301090")
  it "writes a table of two blocks: the first keys 046351c919a81ecf8b96ffc8 at byte 0 and d348adb1a5aab5aa8c20b815 at byte 3,965" $
    addressed inOrder 1 ample $ \out _ ->
      -- The record of the second key would end its block at byte 4,468.
      -- 3,965 = 0xf7d
      BS.readFile (addressKeysFile (foldersIn out))
        `shouldReturn` BS.concat (map hex ["046351c919a81ecf8b96ffc8", "000000000000", "d348adb1a5aab5aa8c20b815", "000000000f7d"])
  it "leaves the marker of block 240, the tip, with the sums of the 13 addresses" $
    addressed inOrder 1 ample $ \out written -> do
      written.marker
        `shouldBe` AddressesMarker
          { tipHeight = 240,
            tipHash = "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0",
            addresses = 13,
            bytes = 4647,
            -- 2 entries of 12 + 6 bytes
            keysBytes = 36,
            transactions = 795,
            unspent = 217,
            received = 989755030360,
            balance = 818748409273,
            replaced = 0,
            -- no two scripts of the chain share a key
            exactKeys = []
          }
      readAddressesMarker (foldersIn out) `shouldReturn` Just written.marker
  it "reads the 922 funding records and the 705 history records, and writes the file and its table" $
    addressed inOrder 1 ample $ \_ written ->
      -- 922 × 48 + 705 × 16 = 55,536, and 4,647 + 36
      fmap (\cost -> (cost.bytesRead, cost.bytesWritten, cost.buckets)) written.cost `shouldBe` Just (55536, 4683, 1)
  it "reads the whole id of no transaction: no two transactions of the chain share the start of their id" $
    addressed inOrder 1 ample $ \_ written ->
      fmap (.idsRead) written.cost `shouldBe` Just 0
  it "leaves the files of the steps before as they were" $
    withFolderOf [] $ \out -> do
      beforeAddresses plain out
      earlier <- writtenFiles out
      _ <- addressesInto out 2 ample >>= either (fail . describeAddressesFailure) pure
      later <- writtenFiles out
      [file | file <- later, fst file `notElem` ["index/addresses", "index/addresses.keys", "build/address-file/complete"]] `shouldBe` earlier
  it "tells the caller of each bucket once" $
    withFolderOf [] $ \out -> do
      beforeAddresses (planWith 7 [0] 4096) out
      told <- newIORef []
      folder <- openBlocksFolder btcRegTest blocksFolder
      result <- addressesToFiles (settingsIn out) folder (\bucket -> modifyIORef' told (bucket :))
      result `shouldSatisfy` isRight
      sort <$> readIORef told `shouldReturn` [0 .. 6]

-- | The records, through the lookups of the index.
addressesSpec :: SpecWith [NodeAddress]
addressesSpec = describe "the address file of the regtest chain, read through Files.Address.Lookup" $ do
  it "has the record of bcrt1qw2gtruah8crdqkazaefnfvdrue0gul9n7l6zfy: 9 transactions, 5 outputs received, 1 of them unspent" $ \_ ->
    addressed inOrder 1 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      Right (Just found) <- pure (findIn keys file "83750ea7b90cd18818a20440")
      -- 2,499,990,000 + 1,999,990,000 + 13,327,162,640 + 1,200,000,000
      -- + 1,500,000,000 received, in transactions 126, 143, 149, 407
      -- and 487
      (found.start.txCount, found.start.unspentCount, found.start.received, found.start.balance)
        `shouldBe` (9, 1, 20527142640, 1999990000)
      -- Output 5 of the block of transaction 143
      runIdentity (unspentOutputs file found (newest 10)) `shouldBe` Right [Output 143 5 1999990000]
      runIdentity (historyNumbers file found (newest 10)) `shouldBe` Right [505, 489, 487, 409, 408, 407, 149, 143, 126]
  it "has the record of 2NEmLj56cm7ftGwxkG1TAGtgr5j5TSHE1j5, which one transaction paid 15 times: 3 transactions and 2 unspent outputs" $ \_ ->
    addressed inOrder 1 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      Right (Just found) <- pure (findIn keys file "4a2b680cbe48804e84277348")
      -- 6,999,990,000 + 45,102
      (found.start.txCount, found.start.unspentCount, found.start.balance) `shouldBe` (3, 2, 7000035102)
      runIdentity (unspentOutputs file found (newest 10)) `shouldBe` Right [Output 490 3 6999990000, Output 140 286 45102]
      runIdentity (historyNumbers file found (newest 10)) `shouldBe` Right [490, 149, 140]
  it "has a record for each of the 13 addresses of chain.json, with its counts, what it received and its balance" $ \described ->
    addressed plain 2 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      length described `shouldBe` 13
      forM_ described $ \address -> do
        Right (Just found) <- pure (findIn keys file address.key)
        (address.name, found.start.txCount, found.start.unspentCount, found.start.received, found.start.balance)
          `shouldBe` (address.name, length address.history, length address.unspent, address.received, sum [amount | (_, _, amount) <- address.unspent])
  it "has the unspent outputs of each address of chain.json, newest first" $ \described ->
    addressed plain 2 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      forM_ described $ \address -> do
        Right (Just found) <- pure (findIn keys file address.key)
        (address.name, runIdentity (unspentOutputs file found (newest 1000)))
          `shouldBe` (address.name, Right [Output tx position amount | (tx, position, amount) <- address.unspent])
  it "has the history of each address of chain.json: each transaction that pays it or spends from it once, newest first" $ \described ->
    addressed plain 2 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      forM_ described $ \address -> do
        Right (Just found) <- pure (findIn keys file address.key)
        (address.name, runIdentity (historyNumbers file found (newest 1000))) `shouldBe` (address.name, Right address.history)
  it "has no record for the script of the first block, which pays to a public key" $ \_ ->
    addressed inOrder 1 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      -- The first 12 bytes of the SHA-256 of the script, by Python
      fmap isJust (findIn keys file "3318537dfb3135df9f3d950d") `shouldBe` Right False
  it "has no record for a key between two addresses" $ \_ ->
    addressed inOrder 1 ample $ \out _ -> do
      (keys, file) <- lookupsIn out
      fmap isJust (findIn keys file "83750ea7b90cd18818a20441") `shouldBe` Right False

-- | The same bytes, whatever the buckets, the tasks and the memory.
plansSpec :: Spec
plansSpec = describe "addressesToFiles, with other buckets, tasks and memory" $ do
  it "writes the same file and the same table with 7 buckets and 3 tasks as with 1 bucket and 1 task" $
    addressed inOrder 1 ample $ \one _ ->
      addressed (planWith 7 [0, 100, 200] 64) 3 ample $ \seven written -> do
        fmap (.buckets) written.cost `shouldBe` Just 7
        indexOf seven `shouldReturnSame` indexOf one
  it "writes the same file and the same table with 40 buckets, of which 27 at least have no record of the 13 addresses, as with 1 bucket" $
    addressed inOrder 1 ample $ \one _ ->
      addressed (planWith 40 [0, 100, 200] 64) 3 ample $ \forty written -> do
        fmap (.buckets) written.cost `shouldBe` Just 40
        indexOf forty `shouldReturnSame` indexOf one
  it "writes the same file and the same table with 4 buckets and 1 task as with 4 buckets and 3 tasks" $
    addressed plain 1 ample $ \one _ ->
      addressed plain 3 ample $ \three _ ->
        indexOf three `shouldReturnSame` indexOf one
  it "writes the same file when the tasks share no more memory than the largest of 4 buckets needs, which is three times an even share for 3 tasks" $
    addressed inOrder 1 ample $ \one _ ->
      -- The buckets have 507, 95, 250 and 70 funding records and 422,
      -- 49, 200 and 34 history records. The first one has 507 × 48 +
      -- 422 × 16 = 31,088 bytes of files, and takes half as much again
      -- for its records: 46,632. The step holds once 168 bytes of bits
      -- for 1,343 outputs and 12 × 241 + 8 bytes for 241 blocks: 3,068.
      addressed plain 3 (3068 + 46632) $ \tight written -> do
        fmap (\cost -> (cost.shared, cost.largestBucket)) written.cost `shouldBe` Just (46632, 46632)
        indexOf tight `shouldReturnSame` indexOf one
  it "refuses a bucket that needs one byte more than the tasks share, before it writes a file" $
    withFolderOf [] $ \out -> do
      beforeAddresses plain out
      fmap (.marker) <$> addressesInto out 3 (3068 + 46631) `shouldReturn` Left (BucketTooLarge 0 46632 46631)
      doesFileExist (addressesFile (foldersIn out)) `shouldReturn` False
  it "writes the same file when each task starts with room for one byte of records, and borrows the rest" $
    addressed inOrder 1 ample $ \one _ ->
      withFolderOf [] $ \out -> do
        beforeAddresses plain out
        written <- Runs.addressesWith (\custom -> custom {room = const 1}) out 3 ample blocksFolder >>= either (fail . describeAddressesFailure) pure
        -- Each of the 4 buckets has records
        fmap (.grown) written.cost `shouldBe` Just 4
        indexOf out `shouldReturnSame` indexOf one
  where
    indexOf out = mapM (BS.readFile . ($ foldersIn out)) [addressesFile, addressKeysFile]
    shouldReturnSame a b = do
      x <- a
      y <- b
      x `shouldBe` y

-- | Two transactions that share the start of their id: transactions
-- 143 and 144, of block 127. Transaction 143 has two outputs, at
-- positions 4 and 5 of the block: the first is spent, and the second
-- is the unspent output of bcrt1qw2gtruah8crdqkazaefnfvdrue0gul9n7l6zfy.
-- Transaction 144 has one output, which is unspent.
replacedSpec :: Spec
replacedSpec = describe "addressesToFiles, when two transactions share the first 8 bytes of their id" $ do
  it "changes nothing when their whole ids differ, as the node's files say, and reads both ids" $
    addressed inOrder 1 ample $ \usualOut _ ->
      withPair $ \out -> do
        written <- addressesInto out 2 ample >>= either (fail . describeAddressesFailure) pure
        (written.marker.replaced, written.marker.unspent, fmap (.idsRead) written.cost) `shouldBe` (0, 217, Just 2)
        written.marker.exactKeys `shouldBe` []
        BS.readFile (addressesFile (foldersIn out)) `shouldReturnSame` BS.readFile (addressesFile (foldersIn usualOut))
  it "takes the unspent output of the earlier one out of the unspent outputs and of the balance when their whole ids are the same" $
    withPair $ \out -> do
      written <- withOneId out
      -- 217 - 1 outputs, and 818,748,409,273 - 1,999,990,000 satoshis.
      -- The other output of transaction 143 was spent already.
      (written.marker.replaced, written.marker.unspent, written.marker.balance) `shouldBe` (1, 216, 816748419273)
  it "keeps the earlier transaction in the history of the address that it paid, and its output in what the address received" $
    withPair $ \out -> do
      written <- withOneId out
      (keys, file) <- lookupsIn out
      Right (Just found) <- pure (findIn keys file "83750ea7b90cd18818a20440")
      (found.start.txCount, found.start.unspentCount, found.start.received, found.start.balance) `shouldBe` (9, 0, 20527142640, 0)
      runIdentity (historyNumbers file found (newest 10)) `shouldBe` Right [505, 489, 487, 409, 408, 407, 149, 143, 126]
      (written.marker.received, written.marker.transactions) `shouldBe` (989755030360, 795)
  it "lists for the exact path the keys of the records that hold either of them, and no other" $
    withPair $ \out -> do
      written <- withOneId out
      (keys, file) <- lookupsIn out
      -- every key of the file, with whether its history holds 143 or 144
      let holdsTwin key = case findIn keys file key of
            Right (Just found) ->
              either (const False) (any (`elem` [143, 144])) (runIdentity (historyNumbers file found (newest 100000)))
            _ -> False
      all holdsTwin written.marker.exactKeys `shouldBe` True
      ["5d323a2d04f7e73e5df2df98", "83750ea7b90cd18818a20440"] `shouldSatisfy` all (`elem` written.marker.exactKeys)
  it "keeps the output of the later one unspent" $
    withPair $ \out -> do
      _ <- withOneId out
      (keys, file) <- lookupsIn out
      -- bcrt1pnzjxxazf6l3u6ufjf4utdq3jgxu5avt8mrasdu6v5r48uz2r93zqpzp56v
      Right (Just found) <- pure (findIn keys file "5d323a2d04f7e73e5df2df98")
      fmap (elem (Output 144 6 2999980000)) (runIdentity (unspentOutputs file found (newest 1000))) `shouldBe` Right True
  it "stops when a whole id cannot be read" $
    withPair $ \out ->
      fmap (.marker) <$> Runs.addressesWith (\custom -> custom {wholeId = \_ _ -> pure (Left "no such file")}) out 2 ample blocksFolder
        `shouldReturn` Left (TxNotRead 143 "no such file")
  where
    -- Steps 2 and 3, then the start of the id of transaction 144 is
    -- made the one of transaction 143, ee8f04151c41ae6b, in the file of
    -- step 2, which has 8 bytes for each transaction, and step 5 sorts
    -- the starts
    withPair action = withFolderOf [] $ \out -> do
      _ <- scanRegtest out
      _ <- spendersInto out 2 ample blocksFolder
      overwriteAt (txIdsFile (foldersIn out)) (8 * 144) (hex "ee8f04151c41ae6b")
      _ <- txidsInto out
      action out
    -- Step 4 with a reader that gives every transaction the id of
    -- transaction 143
    withOneId out =
      Runs.addressesWith (\custom -> custom {wholeId = \_ _ -> pure (Right (txHash "70bb11d65fec669cc21aa0a1e78a2723055035787c4276e66bae411c15048fee"))}) out 2 ample blocksFolder
        >>= either (fail . describeAddressesFailure) pure
    shouldReturnSame a b = do
      x <- a
      y <- b
      x `shouldBe` y

-- | A run that finds a marker, and a run that finds none.
markerSpec :: Spec
markerSpec = describe "the marker of addressesToFiles" $ do
  it "does nothing when the marker of the chain is there: a file that was changed since stays changed" $
    addressed inOrder 1 ample $ \out first -> do
      BS.writeFile (addressesFile (foldersIn out)) "changed"
      second <- addressesInto out 1 ample
      fmap (\written -> (written.cost, written.marker)) second `shouldBe` Right (Nothing, first.marker)
      BS.readFile (addressesFile (foldersIn out)) `shouldReturn` "changed"
  it "starts from nothing when there is no marker: the files of a run that stopped are deleted, and the new files are whole" $
    withFolderOf [] $ \out -> do
      let folders = foldersIn out
      beforeAddresses inOrder out
      createDirectoryIfMissing True (addressesFolder folders)
      BS.writeFile (addressesFolder folders </> "left.over") "x"
      BS.writeFile (addressesFile folders) (BS.replicate 9000 0)
      BS.writeFile (addressKeysFile folders) "a few keys"
      written <- addressesInto out 1 ample
      fmap (isJust . (.cost)) written `shouldBe` Right True
      doesFileExist (addressesFolder folders </> "left.over") `shouldReturn` False
      mapM (fmap BS.length . BS.readFile . ($ folders)) [addressesFile, addressKeysFile] `shouldReturn` [4647, 36]
  it "starts from nothing when the marker is the one of another chain" $
    addressed inOrder 1 ample $ \out first -> do
      let was = first.marker
          other =
            AddressesMarker 239 was.tipHash was.addresses was.bytes was.keysBytes was.transactions was.unspent
              was.received was.balance was.replaced was.exactKeys
      BS.writeFile (addressesMarkerFile (foldersIn out)) (encodeAddressesMarker other)
      second <- addressesInto out 1 ample
      fmap (\written -> (isJust written.cost, written.marker)) second `shouldBe` Right (True, first.marker)
  it "keeps the funding records and the history records of step 2: the first build deletes them when the index is complete" $
    addressed inOrder 1 ample $ \out _ ->
      mapM (doesDirectoryExist . kindFolder (foldersIn out)) [Fundings, Histories] `shouldReturn` [True, True]

-- | A step that cannot run.
failureSpec :: Spec
failureSpec = describe "a step 4 that stops" $ do
  it "stops when step 2 has no marker" $
    withFolderOf [] $ \out ->
      fmap (.marker) <$> addressesInto out 1 ample `shouldReturn` Left ScanNotComplete
  it "stops when step 3 has no marker" $
    afterSteps $ \out -> do
      removeFile (spendersMarkerFile (foldersIn out))
      fmap (.marker) <$> addressesInto out 1 ample `shouldReturn` Left SpendersNotComplete
  it "stops when the marker of step 3 names another tip than the marker of step 2" $
    afterSteps $ \out -> do
      Just marker <- readSpendersMarker (foldersIn out)
      BS.writeFile (spendersMarkerFile (foldersIn out)) (encodeSpendersMarker (SpendersMarker 239 marker.tipHash marker.outputs marker.spent marker.unspent))
      fmap (.marker) <$> addressesInto out 1 ample `shouldReturn` Left SpendersNotComplete
  it "stops when step 5 has no marker" $
    afterSteps $ \out -> do
      removeFile (txidsMarkerFile (foldersIn out))
      fmap (.marker) <$> addressesInto out 1 ample `shouldReturn` Left TxidsNotComplete
  it "stops when a file of funding records has one record less than the marker of step 2 says" $
    afterSteps $ \out -> do
      -- 922 records of 48 bytes
      cutFile (bucketFile (foldersIn out) Fundings 0) (921 * 48)
      differs =<< addressesInto out 1 ample
  it "stops when the bits of the unspent outputs have one byte more than the outputs of the chain need" $
    afterSteps $ \out -> do
      BS.appendFile (unspentFile (foldersIn out)) "\0"
      differs =<< addressesInto out 1 ample
  it "stops when the table of blocks has one block less than the chain of the marker of step 2" $
    afterSteps $ \out -> do
      -- 241 records of 180 bytes
      cutFile (blocksFile (foldersIn out)) (240 * 180)
      differs =<< addressesInto out 1 ample
  it "stops when a funding record names transaction 530, which the chain does not have" $
    afterSteps $ \out -> do
      -- The transaction number is bytes 12 to 15 of a record. 530 = 0x212
      overwriteAt (bucketFile (foldersIn out) Fundings 0) 12 (hex "00000212")
      differs =<< addressesInto out 1 ample
  it "stops when a funding record names position 1 of the first block, which has one output" $
    afterSteps $ \out -> do
      overwriteAt (bucketFile (foldersIn out) Fundings 0) 12 (hex "0000000000000001")
      differs =<< addressesInto out 1 ample
  it "stops when a history record has a key that no funding record has" $
    afterSteps $ \out -> do
      overwriteAt (bucketFile (foldersIn out) Histories 0) 0 (hex "000000000000000000000001")
      differs =<< addressesInto out 1 ample
  it "stops when the file of the transactions that share the start of their id is not there" $
    afterSteps $ \out -> do
      removeFile (sameStartsFile (foldersIn out))
      differs =<< addressesInto out 1 ample
  it "stops when the funding records and the history records were deleted and its marker is gone, and leaves the address file of the run before as it is" $
    withFolderOf [] $ \out -> do
      let folders = foldersIn out
      beforeAddresses inOrder out
      first <- addressesInto out 1 ample
      first `shouldSatisfy` isRight
      mapM_ (removePathForcibly . kindFolder folders) [Fundings, Histories]
      removeFile (addressesMarkerFile folders)
      second <- addressesInto out 1 ample
      second `shouldSatisfy` \case
        Left (BuildFilesDiffer what) -> "/scan/fundings/00000.dat is not there" `isSuffixOf` what
        _ -> False
      -- 4,647 bytes of records and 36 of table: the files of the first run
      mapM (fmap BS.length . BS.readFile . ($ folders)) [addressesFile, addressKeysFile] `shouldReturn` [4647, 36]
  it "leaves no marker when it stops" $
    afterSteps $ \out -> do
      cutFile (bucketFile (foldersIn out) Histories 0) 16
      _ <- addressesInto out 1 ample
      doesFileExist (addressesMarkerFile (foldersIn out)) `shouldReturn` False
  where
    afterSteps action = withFolderOf [] $ \out -> beforeAddresses inOrder out >> action out
    differs result = case fmap (.marker) result of
      Left (BuildFilesDiffer _) -> pure ()
      other -> expectationFailure ("the step did not say that the files differ: " <> show other)

-- | The failures as messages.
messagesSpec :: Spec
messagesSpec = describe "describeAddressesFailure" $ do
  it "says what a bucket needs, what the build has, and how much memory to add" $
    describeAddressesFailure (BucketTooLarge 17 700000000 480000000)
      `shouldBe` "Bucket 17 of the address records needs 700000000 bytes of memory, and the build has 480000000 bytes for it. Give the build 220000000 bytes more of memory. If one address has most of the records of the bucket, it has more records than this machine can sort."
  it "says which step is not complete" $
    map describeAddressesFailure [ScanNotComplete, SpendersNotComplete, TxidsNotComplete]
      `shouldBe` [ "The scan of the blocks is not complete: its marker is not in the build folder.",
                   "The file of spenders is not complete for the chain of the scan: its marker is not in the build folder.",
                   "The file of transaction ids is not complete for the chain of the scan: its marker is not in the build folder."
                 ]
  it "names the transaction that could not be read again" $
    describeAddressesFailure (TxNotRead 143 "no such file")
      `shouldBe` "Transaction number 143 could not be read again from the files of the node: no such file"

-- | The settings of a test, for a call of the step itself.
settingsIn :: FilePath -> Settings
settingsIn out = stepSettings out 3 ample

-- | The table of the address file of a test, and the file, for lookups.
lookupsIn :: FilePath -> IO (FirstKeys, File Identity)
lookupsIn out = do
  bytes <- BS.readFile (addressesFile (foldersIn out))
  stored <- BS.readFile (addressKeysFile (foldersIn out))
  keys <- either fail pure (loadKeys addressKeySize (BS.length bytes) stored)
  pure (keys, bytesFile bytes)

-- | The record of a key in the base address file of a test.
findIn :: FirstKeys -> File Identity -> AddressKey -> Either String (Maybe Found)
findIn keys file = runIdentity . findAddress Base keys file
