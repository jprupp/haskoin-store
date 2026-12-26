-- | The watch of a node's files as a store that shares them holds it
-- ("Haskoin.Store.Node.Shared"), on copies of the regtest folder of
-- Bitcoin Core (@test\/data\/regtest@), with a block index made here as in
-- "Haskoin.Store.Node.WatchSpec": a block read where the node wrote it,
-- the bytes that are not the block, an undo record whose checksum fails,
-- what a recorded place is to the watch before and after a start of the
-- node, when the places count as checked, in this run of the store and in
-- the next, and what stops the follower; and
-- the check of the places of a bootstrapped chain in many small files,
-- written out of order as a node writes them in its first download, and of
-- a block that moved before a restart. The
-- store following real nodes is in "Haskoin.Store.SharedNodeSpec".
module Haskoin.Store.Node.SharedSpec (spec) where

import Control.Concurrent.MVar (readMVar)
import Control.Exception (Exception (..), finally, try)
import Control.Monad (forM, forM_, void)
import Data.ByteString qualified as B
import Data.Bytewise (decode, encode, putBE, runPut)
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (addUTCTime)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    buildMerkleRoot,
    finalSequence,
    genesisBlock,
    headerHash,
    hexToBlockHash,
    nullOutPoint,
    txHash,
  )
import Haskoin.Store.BlockFiles (BlockReader (..), closeBlockReader, openNodeReader, readBlockBytes, tellingReads)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Bootstrap (Build (..), Folder (..), buildFolder)
import Haskoin.Store.Database.BlockIndex
  ( databaseName,
    getBlockFileVal,
    getRawBlock,
    noteMended,
    noteMoved,
    raiseLeftForGood,
    settledPlaces,
  )
import Haskoin.Store.Database.Folder (FolderOptions (..), storeOptions)
import Haskoin.Store.Database.Folder qualified as Database
import Haskoin.Store.Database.Logic (importBlockAt, initBest)
import Haskoin.Store.Database.Reader (DatabaseReader (..), productionSpanBits, readerOf, withStoreReader)
import Haskoin.Store.Database.Reader qualified as Reader
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Follower (StopKind (..), StopWitness (..), filesStopKind, importStopKind, walkDue)
import Haskoin.Store.Histories (openLayered)
import Haskoin.Store.Integration.BlockWriter (newChainWriter, writeChainBlock, writeConnected, writeRecords)
import Haskoin.Store.Integration.Spends (folderSpends, writeSiblings)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Manager.Files (startShared)
import Haskoin.Store.Node.Checked (Checked (..), writeChecked)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Node.Shared
import Haskoin.Store.Node.Watch
  ( Known (..),
    Located (..),
    NodeRun (..),
    NotYet (..),
    PlaceProblem (..),
    RecordedPlaces (..),
    StampChange (..),
    Watch (..),
    WatchFailure (..),
    WatchFolder (..),
    describeWatchFailure,
    openWatchFolder,
  )
import Haskoin.Store.NodeFiles (GenesisMismatch (..), Place (..))
import Haskoin.Store.Prepared (ImportException (..))
import Haskoin.Store.Samples (withSamples)
import Haskoin.Store.Settled.RegtestData
import Sediment qualified as S
import System.Directory
  ( createDirectory,
    getModificationTime,
    listDirectory,
    removeFile,
    renameFile,
    setModificationTime,
  )
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck (forAll, ioProperty, sublistOf, (===))
import Text.Printf (printf)

spec :: Spec
spec = describe "The node's files shared by a store" $ do
  chain <- runIO (map (hashOf . (.hash)) <$> loadChain)
  describe "fetchBlock" $ do
    it "reads every block of the chain where the node wrote it, and changes nothing in the folder" $
      withShared $ \dir shared -> do
        earlier <- snapshot dir
        fetched <- forM chain $ \h ->
          fetchBlock shared 0 Nothing h >>= \case
            Fetched blk located -> return (headerHash blk.header == h && located.hash == h)
            other -> expectationFailure (T.unpack (describeFetched h other)) >> return False
        and fetched `shouldBe` True
        _ <- refresh shared
        snapshot dir `shouldReturn` earlier
    it "asks for the coins of a block on the tip once, for the two answers of its look" $
      withShared $ \_ shared0 -> do
        -- every block is new to the watch, as each block on the tip is
        -- to the follower: its look walks the gaps and answers twice, and
        -- the second answer reads nothing that the first read (@Memo@
        -- of "Haskoin.Store.Node.Watch")
        asked <- newIORef (0 :: Int)
        let shared = shared0 {spends = \parent ops -> modifyIORef' asked (+ 1) >> shared0.spends parent ops}
        counts <- forM chain $ \h -> do
          writeIORef asked 0
          fetchBlock shared 0 Nothing h >>= \case
            Fetched blk _ | headerHash blk.header == h -> readIORef asked
            other -> expectationFailure (T.unpack (describeFetched h other)) >> return 0
        filter (> 1) counts `shouldBe` []
        -- the blocks that spend something asked
        length (filter (== 1) counts) `shouldSatisfy` (> 0)
    it "refuses a block whose transactions changed at its place" $
      withShared $ \dir shared -> do
        let h = chain !! 120
        val <- valIn shared h
        let place = val.block
        -- a byte of the transactions, after the header and the count
        changeByte (dir </> printf "blk%05d.dat" place.file) (place.offset + 100)
        fetchBlock shared 0 (Just val) h >>= \case
          OtherBytes at what -> (at, what) `shouldBe` (place, merkleWords)
          NotInFiles (BlockNotWhole at _) -> at `shouldBe` place
          other -> expectationFailure ("changed bytes were taken: " <> T.unpack (describeFetched h other))
    it "refuses a block whose undo record has a checksum that fails" $
      withFolder $ \dir -> do
        let h = chain !! 77
        undo <- withSharedIn dir $ \shared -> do
          located <- either (fail . show) return =<< placeOf shared 0 Nothing h
          maybe (fail "no undo record") return located.undo
        changeByte (dir </> printf "rev%05d.dat" undo.file) (undo.offset + 3)
        withSharedIn dir $ \shared ->
          fetchBlock shared 0 Nothing h >>= \case
            NotInFiles (NoUndoYet _) -> return ()
            other -> expectationFailure ("a broken undo record was taken: " <> T.unpack (describeFetched h other))
  describe "startShared" $
    it "keeps every record of every file, from the first block" $
      withFolder $ \dir -> do
        reader <- either (fail . displayException) return =<< openNodeReader btcRegTest dir
        flip finally (closeBlockReader reader) . withSystemTempDirectory "haskoin-store-start-" $ \out -> do
          let files = SharedFolder {blocks = dir, index = dir </> "index"}
          openLayered btcRegTest (out </> "db") $ \db0 -> do
            let db = db0 {Reader.blockFiles = Just reader}
            held <- heldBy =<< startShared btcRegTest out files db
            filter (`notElem` held) chain `shouldBe` []
  describe "a start of the store that knows the places of its chain" $ do
    it "takes them without a read while the node runs on, and holds every other block" $
      withChecked chain $ \dir known@(_, vals) -> do
        others <- withSharedIn dir (fmap (filter (`notElem` chain)) . heldBy)
        others `shouldNotBe` []
        -- the files hold nothing of the chain any more: a start that read
        -- a byte of it would fail, or stop its walk there
        forM_ (drop 1 vals) $ \(_, v) -> do
          wipe (dir </> printf "blk%05d.dat" v.block.file) (v.block.offset - 8) (v.block.size + 8)
          forM_ v.undo $ \u -> wipe (dir </> printf "rev%05d.dat" u.file) (u.offset - 8) (u.size + 8 + 32)
        withSharedKnowing dir (knowing known) $ \shared -> do
          isChecked shared `shouldReturn` True
          held <- heldBy shared
          sort held `shouldBe` sort others
    it "is then the watch that found them itself: the same blocks, places and files left for good" $
      withSamples 15 . forAll (sublistOf (drop 1 chain)) $ \some ->
        ioProperty . withChecked (take 1 chain <> some) $ \dir known -> do
          let rest = filter (`notElem` map fst (snd known)) chain
              ends shared = do
                w <- readMVar shared.watch
                return (Map.keys w.seen, w.cursors, w.undoCursors, w.current, w.low)
              onwards shared = do
                found <- mapM (valIn shared) rest
                atEnd <- ends shared
                flush dir
                _ <- refresh shared
                low <- leftForGoodNow shared
                return (found, atEnd, low)
          itself <- withSharedIn dir $ \shared ->
            mapM_ (valIn shared . fst) (snd known) >> (,) <$> ends shared <*> onwards shared
          told <- withSharedKnowing dir (knowing known) $ \shared -> do
            isChecked shared `shouldReturn` True
            (,) <$> ends shared <*> onwards shared
          return (told === itself)
    it "checks them again after a start of the node, which its manifest or the time of CURRENT tells" $
      forM_ [reopen, laterCurrent] $ \startAgain ->
        withChecked chain $ \dir known -> do
          startAgain dir
          withSharedKnowing dir (knowing known) $ \shared -> do
            isChecked shared `shouldReturn` False
            held <- heldBy shared
            filter (`notElem` held) chain `shouldBe` []
    it "checks them again when a file is shorter than they say, or the index does not say when the node started" $
      forM_ [\dir -> B.writeFile (dir </> "blk00004.dat") "", \dir -> removeFile (dir </> "index" </> "CURRENT")] $
        \change ->
          withChecked chain $ \dir known -> do
            change dir
            withSharedKnowing dir (knowing known) $ \shared -> isChecked shared `shouldReturn` False
    it "takes what the folder of the network says of this database only, and of a block that it has" $
      withFolder $ \dir -> withSystemTempDirectory "haskoin-store-known-" $ \out -> do
        B.writeFile (dir </> "index" </> "CURRENT") "MANIFEST-000002\n"
        let files = SharedFolder {blocks = dir, index = dir </> "index"}
            above = take 30 (drop 1 chain)
            asChecked db = startShared btcRegTest out files db >>= isChecked
        withNodeReader dir $ \reader ->
          withSmall out reader $ \folder db -> do
            -- the step of the genesis block is in memory only
            settledPlaces db `shouldReturn` Nothing
            run <- withSharedIn dir $ \shared -> do
              forM_ (zip [1 ..] above) $ \(height, h) -> do
                val <- valIn shared h
                importRead reader db height val val
              markChecked shared =<< startsSeen shared
              maybe (fail "the places were not checked") return =<< checkedRun shared
            foldAll folder
            (height, hash) <- maybe (fail "no block in the files") return =<< settledPlaces db
            Just hash `shouldBe` lookup height (zip [1 ..] above)
            asChecked db `shouldReturn` False
            let said database at h ran = Checked {database, height = at, hash = h, run = ran}
                name = databaseName db
            forM_
              [ (said name height hash run, True),
                (said "another" height hash run, False),
                (said name height (chain !! 1) run, False),
                (said name 1000 hash run, False),
                (said name height hash NodeRun {manifests = run.manifests, opened = Nothing}, False)
              ]
              $ \(checked, taken) -> writeChecked out checked >> (asChecked db `shouldReturn` taken)
            -- the files do not have the new place of a block that moved
            -- before the next fold
            let moved = BlockFileVal {block = Place 4 8 80, undo = Nothing}
            noteMoved db (above !! 5) moved
            settledPlaces db `shouldReturn` Nothing
            noteMended db (above !! 5) moved
            settledPlaces db `shouldReturn` Nothing
    it "checks them again after a crash, when a fold took a block that moved with its old place only" $
      withFolder $ \dir -> withSystemTempDirectory "haskoin-store-unsettled-" $ \out -> do
        B.writeFile (dir </> "index" </> "CURRENT") "MANIFEST-000002\n"
        let hashes = take 14 (drop 1 chain)
        vals <- withSharedIn dir $ \shared -> mapM (valIn shared) hashes
        let files = SharedFolder {blocks = dir, index = dir </> "index"}
            -- the node wrote its two last blocks again, in the other order
            moved = take 2 (drop 8 (zip hashes vals))
            old =
              zipWith
                (\(_, own) (_, other) -> BlockFileVal {block = other.block, undo = own.undo})
                moved
                (reverse moved)
            placesIn db = mapM (getBlockFileVal db . fst) moved
            -- what the follower writes after a walk (@remember@)
            remembers db shared =
              ((,) <$> checkedRun shared <*> settledPlaces db) >>= \case
                (Just run, Just (height, hash)) ->
                  writeChecked out Checked {database = databaseName db, height, hash, run}
                _ -> return ()
            -- a walk that checks the chain (@checkChain@), and the next,
            -- which takes blocks in
            checksThen db shared takesIn = do
              since <- startsSeen shared
              forM_ moved $ \(h, val) -> do
                recorded <- getBlockFileVal db h
                checkRecorded shared since h recorded >>= \case
                  Moved _ located
                    | BlockFileVal {block = located.block, undo = located.undo} == val ->
                        noteMended db h val
                  other -> expectationFailure ("not found where it moved: " <> show other)
              markChecked shared since
              remembers db shared
              () <- takesIn
              remembers db shared
        withNodeReader dir $ \reader -> do
          let takes db = mapM_ (\(height, val) -> importRead reader db height val val)
              blocks = zip [1 ..] vals
              settled folder = fmap (.height) <$> Database.settledStep folder
          withSmall out reader $ \folder db -> do
            takes db (take 8 blocks)
            forM_ (zip (drop 8 blocks) old) $ \((height, val), recorded) -> importRead reader db height val recorded
            foldAll folder
            shared <- startShared btcRegTest out files db
            checksThen db shared $ do
              takes db (take 2 (drop 10 blocks))
              foldAll folder
            -- the steps of the blocks that moved, from before the check
            settled folder `shouldReturn` Just 10
          -- the end of a store that keeps nothing of its memory
          withSmall out reader $ \folder db -> do
            placesIn db `shouldReturn` map Just old
            shared <- startShared btcRegTest out files db
            isChecked shared `shouldReturn` False
            checksThen db shared $ do
              takes db (drop 10 blocks)
              foldAll folder
            settled folder `shouldReturn` Just 12
          -- now a step from after the check is in the files
          withSmall out reader $ \_ db -> do
            placesIn db `shouldReturn` map (Just . snd) moved
            shared <- startShared btcRegTest out files db
            isChecked shared `shouldReturn` True
            since <- startsSeen shared
            forM_ moved $ \(h, val) -> checkRecorded shared since h (Just val) `shouldReturn` Holds
  describe "a raw block read through the database" $
    it "is never other bytes: a place that holds another block asks where the block is, or gives nothing" $
      withShared $ \_ shared -> do
        let h = chain !! 120
            other = chain !! 121
        right <- either (fail . show) return =<< placeOf shared 0 Nothing h
        wrong <- either (fail . show) return =<< placeOf shared 0 Nothing other
        let val l = BlockFileVal {block = l.block, undo = l.undo}
        expected <- readBlockBytes shared.reader right.block
        withSystemTempDirectory "haskoin-store-raw-" $ \out ->
          openLayered btcRegTest out $ \db0 -> do
            let db :: DatabaseReader 'BtcRegTest
                db = db0 {Reader.blockFiles = Just shared.reader}
            noteMoved db h (val wrong)
            asked <- newIORef (0 :: Int)
            -- nobody to ask: the block is not in the files
            getRawBlock db h `shouldReturn` Nothing
            -- a follower that is wrong too: still nothing
            writeIORef db.relocate (\_ -> return (Just (val wrong)))
            getRawBlock db h `shouldReturn` Nothing
            -- the follower finds it at its place
            writeIORef db.relocate (\_ -> modifyIORef' asked (+ 1) >> return (Just (val right)))
            getRawBlock db h `shouldReturn` expected
            readIORef asked `shouldReturn` 1
            -- the store keeps that place: read at once, nobody asked
            writeIORef db.relocate (\_ -> fail "asked for a block at its place")
            getRawBlock db h `shouldReturn` expected
        expected `shouldSatisfy` isJust
  describe "checkBytes" $ do
    blocks <- runIO (mapM (fmap (decode @(Block 'BtcRegTest) . snd) . loadBlockAt) [1, 2, 120])
    it "takes the bytes of the block of the hash, and only those" $
      case blocks of
        [Right one, Right two, Right many] -> do
          let hashOfBlock b = headerHash b.header
              check = checkBytes @'BtcRegTest
          forM_ [one, two, many] $ \b ->
            (headerHash . (.header) <$> check (hashOfBlock b) (Just (encode b))) `shouldBe` Right (hashOfBlock b)
          check (hashOfBlock one) (Just (encode two)) `shouldSatisfy` isLeft
          check (hashOfBlock one) Nothing `shouldSatisfy` isLeft
          check (hashOfBlock one) (Just "not a block") `shouldBe` Left "are no block"
          -- the header of a block with the transactions of another, or
          -- with one more
          check (hashOfBlock one) (Just (encode one {txs = two.txs})) `shouldBe` Left merkleWords
          check (hashOfBlock many) (Just (encode many {txs = many.txs <> two.txs})) `shouldBe` Left merkleWords
        _ -> expectationFailure "the regtest blocks"
  describe "checkRecorded" $ do
    it "takes a place that the node vouches for where it is, and looks again for one it no longer does" $
      withShared $ \dir shared -> do
        vals <- mapM (valIn shared) chain
        forM_ (zip chain vals) $ \(h, val) -> checkRecorded shared 0 h (Just val) `shouldReturn` Holds
        -- a place of another block, which the node vouches for: the block
        -- is looked for, and was given before
        checkRecorded shared 0 (chain !! 10) (Just (vals !! 11)) `shouldReturn` Lost NotWritten
        -- after a start of the node, each is walked again and found
        reopen dir
        refresh shared `shouldReturn` Reopened
        isChecked shared `shouldReturn` False
        since <- startsSeen shared
        forM_ (zip chain vals) $ \(h, val) -> checkRecorded shared since h (Just val) `shouldReturn` Holds
    it "answers the same with the blocks read ahead, for those that hold, moved or changed" $
      withShared $ \dir shared -> do
        vals <- mapM (valIn shared) chain
        reopen dir
        refresh shared `shouldReturn` Reopened
        since <- startsSeen shared
        let changed = vals !! 150
        changeByte
          (dir </> printf "blk%05d.dat" changed.block.file)
          (changed.block.offset + changed.block.size - 1)
        -- one is recorded at the place of the next
        let recorded = [if n == 10 then vals !! 11 else val | (n, val) <- zip [0 :: Int ..] vals]
            blocks = zip3 [0 :: Int ..] chain recorded
        early <- mapM (\(_, h, val) -> readRecorded shared h val) blocks
        [n | ((n, _, _), Nothing) <- zip blocks early] `shouldBe` [10, 150]
        forM_ (zip blocks early) $ \((n, h, val), read') ->
          checkRecordedAhead shared read' since h (Just val) >>= \case
            Holds | n `notElem` [10, 150] -> return ()
            Moved _ located | n == 10 -> located.block `shouldBe` (vals !! 10).block
            Lost (BlockNotWhole at _) | n == 150 -> at `shouldBe` changed.block
            other -> expectationFailure ("block " <> show n <> ": " <> show other)
    it "fails when a durable place changed, once the places were checked since the node started" $
      withShared $ \dir shared -> do
        vals <- mapM (valIn shared) chain
        _ <- refresh shared
        flush dir
        refresh shared `shouldReturn` Flushed
        let h = chain !! 150
            val = vals !! 150
        changeByte (dir </> printf "blk%05d.dat" val.block.file) (val.block.offset + 4)
        -- not checked yet since the store started: it may be a place of a
        -- past instance of the node, and the block is looked for, at its
        -- place in a file that the flush left for good
        checkRecorded shared 0 h (Just val) >>= \case
          Lost (BlockNotWhole at _) -> at `shouldBe` val.block
          other -> expectationFailure ("a changed block was found: " <> show other)
        markChecked shared =<< startsSeen shared
        try (checkRecorded shared 0 h (Just val)) >>= \case
          Left (SharedFailed (DurableMoved moved _)) -> moved `shouldBe` h
          Left (SharedFailed other) -> expectationFailure (describeWatchFailure other)
          Right recorded -> expectationFailure ("a durable place changed silently: " <> show recorded)
  describe "compareRecorded" $ do
    let here = Place 1 100 80
        there = Place 2 8 80
        undo = Place 1 8 40
        located = Located {hash = chain !! 3, parent = chain !! 2, block = here, undo = Just undo, txCount = 1}
    it "says that a block is where the database recorded it" $
      compareRecorded (Just BlockFileVal {block = here, undo = Just undo}) (Right located) `shouldBe` Holds
    it "says where a block moved, its block or its undo record, and where one with no places is" $ do
      let moved = BlockFileVal {block = there, undo = Just undo}
          noUndo = BlockFileVal {block = here, undo = Nothing}
      compareRecorded (Just moved) (Right located) `shouldBe` Moved moved located
      compareRecorded (Just noUndo) (Right located) `shouldBe` Moved noUndo located
      compareRecorded Nothing (Right located) `shouldBe` Unrecorded located
    it "says that a block is lost, and why" $
      compareRecorded (Just BlockFileVal {block = here, undo = Just undo}) (Left NotWritten)
        `shouldBe` Lost NotWritten
  describe "checkRecorded after a reorganisation between blocks of one parent of the same shape" $ do
    -- at a start of the store, nothing is vouched, and each block of its
    -- chain is looked for again
    let checkedIn spent action =
          withSystemTempDirectory "haskoin-store-shared-siblings-" $ \dir -> do
            made <- writeSiblings dir 8 spent
            withSharedIn dir $ \shared -> do
              since <- startsSeen shared
              action shared (\(h, val) -> checkRecorded shared since h (Just val)) made
    it "holds the places of a block whose undo record comes after a stale sibling's" $
      checkedIn [0, 1] $ \_ check made -> case made of
        [_, block] -> check block `shouldReturn` Holds
        _ -> fail "not two siblings"
    it "says that twin undo records are twins, not that the block moved" $
      checkedIn [0, 0] $ \_ check made -> case made of
        [(_, first), block@(_, own)] ->
          check block >>= \case
            Twin was located -> (was, located.block, located.undo) `shouldBe` (own, own.block, first.undo)
            other -> expectationFailure ("twins were not taken as twins: " <> show other)
        _ -> fail "not two siblings"
    it "still says that a block moved when its recorded undo record is gone" $
      checkedIn [0, 1] $ \_ check made -> case made of
        [_, (h, own)] -> do
          let gone = BlockFileVal {block = own.block, undo = Just Place {file = 0, offset = 900000, size = 40}}
          check (h, gone) >>= \case
            Moved was located -> (was, located.block, located.undo) `shouldBe` (gone, own.block, own.undo)
            other -> expectationFailure ("a lost undo record was not seen: " <> show other)
        _ -> fail "not two siblings"
  describe "checkRecorded after a bootstrap on many block files written out of order" $
    it "finds every block of the chain, those in the files left for good too" $
      withBootstrapped $ \db shared blocks -> do
        low <- leftForGoodNow shared
        vals <- forM blocks $ \h -> maybe (fail "a block with no places") return =<< getBlockFileVal db h
        let order v = (v.block.file, v.block.offset)
        -- what the test is about: blocks of the chain in the files left for
        -- good and in the others, and blocks before their parents
        (any ((< low) . (.block.file)) vals, any ((>= low) . (.block.file)) vals) `shouldBe` (True, True)
        or (zipWith (\a b -> order b < order a) vals (drop 1 vals)) `shouldBe` True
        since <- startsSeen shared
        found <- forM (zip blocks vals) $ \(h, val) -> (h,) <$> checkRecorded shared since h (Just val)
        [r | r@(_, recorded) <- found, recorded /= Holds] `shouldBe` []
  describe "checkRecorded after a restart, of a block that moved, in a file left for good since" $
    it "finds the block where the check before the restart did, and not at the places of its record" $
      withFolder $ \dir -> withSystemTempDirectory "haskoin-store-moved-" $ \out -> do
        let files = SharedFolder {blocks = dir, index = dir </> "index"}
            above = drop 1 chain
            h = above !! 20
        withNodeReader dir $ \reader -> do
          (wrong, right) <- withSmall out reader $ \folder db -> do
            vals <- withSharedIn dir $ \shared -> mapM (valIn shared) above
            let right = vals !! 20
                -- where the node wrote the block before it crashed, and has
                -- another block now
                wrong = BlockFileVal {block = (vals !! 21).block, undo = right.undo}
                put (height, hash, val) = importRead reader db height val (if hash == h then wrong else val)
                (first, rest) = splitAt 100 (zip3 [1 ..] above vals)
            right.block.file `shouldSatisfy` (< 3)
            mapM_ put first
            -- what the check of the chain does, and what follows it
            noteMended db h right
            raiseLeftForGood db 3
            mapM_ put rest
            foldAll folder
            return (wrong, right)
          withSmall out reader $ \_ db -> do
            shared <- startShared btcRegTest out files db
            leftForGoodNow shared `shouldReturn` 3
            getBlockFileVal db h `shouldReturn` Just right
            since <- startsSeen shared
            -- every block that the database holds, those of the files left
            -- for good too
            vals <- filter (isJust . snd) <$> forM above (\b -> (b,) <$> getBlockFileVal db b)
            length vals `shouldSatisfy` (> 200)
            found <- forM vals $ \(b, val) -> (b,) <$> checkRecorded shared since b val
            [r | r@(_, recorded) <- found, recorded /= Holds] `shouldBe` []
            expected <- readBlockBytes reader right.block
            getRawBlock db h `shouldReturn` expected
            expected `shouldSatisfy` isJust
            -- what the test is about: the record alone would lose the block
            again <- startShared btcRegTest out files db
            seen <- startsSeen again
            checkRecorded again seen h (Just wrong) >>= \case
              Lost _ -> return ()
              other -> expectationFailure ("not lost at the recorded place: " <> show other)
  describe "the first check after a bootstrap of a block in a file left for good" $
    it "needs no record of its files but its own" $
      withBootstrapped $ \db shared blocks -> do
        low <- leftForGoodNow shared
        vals <- forM blocks $ \h -> maybe (fail "a block with no places") (return . (h,)) =<< getBlockFileVal db h
        let left = takeWhile ((< low) . (.block.file) . snd) vals
        length left `shouldSatisfy` (> 20)
        since <- startsSeen shared
        forM_ left $ \(h, val) ->
          -- a walk of either file stops at the zeros at its start
          withOnly (blockFile shared "blk" val.block.file) (val.block.offset - 8) (val.block.size + 8)
            . maybe id (\u -> withOnly (blockFile shared "rev" u.file) (u.offset - 8) (u.size + 8 + 32)) val.undo
            $ checkRecorded shared since h (Just val) `shouldReturn` Holds
  describe "the first check after a bootstrap on files of thousands of blocks" $
    it "asks for as many reads for each block, whatever the records of its undo file" $
      withBootstrappedOf 6100 (5000 * 179) (\height _ -> [coinbaseOf height 1]) $ \db made blocks -> do
        low <- leftForGoodNow made
        vals <- forM blocks $ \h -> maybe (fail "a block with no places") return =<< getBlockFileVal db h
        -- the blocks that the follower checks (@checkChain@): from a window
        -- of 1,024 below the first in a file that is not left for good
        let from = length (takeWhile ((< low) . (.block.file)) vals) - 1024
            checked = drop from (zip blocks vals)
        -- what the test is about: blocks of a file left for good, whose
        -- undo file holds the records of thousands of blocks below them,
        -- each a coinbase alone, all of one count of entries
        (low, from > 3500, any ((< low) . (.block.file) . snd) checked) `shouldBe` (1, True, True)
        asked <- newIORef (0 :: Int)
        let telling = tellingReads (\_ _ -> modifyIORef' asked (+ 1))
            Shared {folder = given, reader, spends, watch, checked = seen} = made
            WatchFolder {blocks = inFolder, index, genesisHeader} = given
            counted = WatchFolder {blocks = telling inFolder, index, genesisHeader}
            shared = Shared {folder = counted, reader = telling reader, spends, watch, checked = seen}
        since <- startsSeen shared
        works <- forM checked $ \(h, val) -> do
          writeIORef asked 0
          checkRecorded shared since h (Just val) `shouldReturn` Holds
          (val.block.file < low,) <$> readIORef asked
        -- the first block that is looked at reads what the later ones hold
        map snd (take 1 works) `shouldSatisfy` all (<= 19)
        [n | (True, n) <- drop 1 works] `shouldSatisfy` all (<= 3)
        -- in the newest file
        [n | (False, n) <- works] `shouldSatisfy` all (<= 4)
  describe "the first check after a bootstrap on blocks of many inputs" $
    it "finds each undo record by the one recorded, and asks the database for no coin" $
      withBootstrappedOf 1200 (512 * 1024) (heavyBlocks 200) $ \db shared0 blocks -> do
        low <- leftForGoodNow shared0
        vals <- forM blocks $ \h -> maybe (fail "a block with no places") return =<< getBlockFileVal db h
        -- blocks in files left for good and in the others, and blocks that
        -- spend 200 outputs each
        (any ((< low) . (.block.file)) vals, any ((>= low) . (.block.file)) vals) `shouldBe` (True, True)
        let shared = shared0 {spends = \_ _ -> fail "the check asked the database for the coins of a block"}
        since <- startsSeen shared
        found <- forM (zip blocks vals) $ \(h, val) -> (h,) <$> checkRecorded shared since h (Just val)
        [r | r@(_, recorded) <- found, recorded /= Holds] `shouldBe` []
  describe "markChecked and isChecked" $
    it "count a check of the places only if no start of the node was seen during it" $
      withShared $ \dir shared -> do
        isChecked shared `shouldReturn` False
        since <- startsSeen shared
        markChecked shared since
        isChecked shared `shouldReturn` True
        -- a start of the node: the places are to be checked again
        reopen dir
        refresh shared `shouldReturn` Reopened
        isChecked shared `shouldReturn` False
        -- a check that began before that start does not count
        markChecked shared since
        isChecked shared `shouldReturn` False
        markChecked shared =<< startsSeen shared
        isChecked shared `shouldReturn` True
  describe "filesWitness" $
    it "changes with a record written, a flush, a start of the node and a file written over, and only then" $
      withShared $ \dir shared -> do
        let now = maybe (fail "the files cannot be read") return =<< filesWitness shared
            last' = dir </> "blk00004.dat"
        w0 <- now
        now `shouldReturn` w0
        flush dir
        w1 <- now
        w1 `shouldNotBe` w0
        B.appendFile last' "\0"
        w2 <- now
        w2 `shouldNotBe` w1
        reopen dir
        w3 <- now
        w3 `shouldNotBe` w2
        -- the same size, a later time: written over in place
        setModificationTime last' . addUTCTime 1 =<< getModificationTime last'
        w4 <- now
        w4 `shouldNotBe` w3
        now `shouldReturn` w4
  describe "walkDue" $
    it "walks after a stop only once the node or its files changed, or at a new session of the link" $ do
      let seen = StopWitness {best = Just (chain !! 1), files = Nothing}
          moved = seen {best = Just (chain !! 2)}
      walkDue False Nothing seen `shouldBe` True
      walkDue False (Just seen) seen `shouldBe` False
      walkDue True (Just seen) seen `shouldBe` True
      walkDue False (Just seen) moved `shouldBe` True
  describe "a failure of an import" $
    it "stops the follower for good, but until a walk when the undo record cannot be used" $ do
      map importStopKind [PrevBlockNotBest, OrphanInput nullOutPoint, BestBlockNotFound, TxSpent]
        `shouldBe` replicate 4 Lasting
      importStopKind (UndoNotRead "rev00000.dat is not there, or ends inside the record") `shouldBe` Walked
  describe "a failure of the watch" $ do
    it "stops the follower for good when the folder was replaced or cut, and until a walk when unread" $ do
      let h = chain !! 0
      let replaced =
            [ GenesisDiffers "f" (FirstRecordShort 0),
              DurableMoved h ChecksumWrong,
              FileShrank "f" 0 9
            ]
      map filesStopKind replaced `shouldBe` replicate 3 Lasting
      map filesStopKind [NodeUnreadable "denied", IndexUnreadable "i" "denied"] `shouldBe` [Walked, Walked]
    it "names what to do, for the log and /health" $ do
      let said = displayException (SharedFailed (DurableMoved (chain !! 0) ChecksumWrong))
      said `shouldSatisfy` T.isInfixOf "bootstrap the store again" . T.pack
  where
    merkleWords = "are its header with transactions that do not hash to its Merkle root"

-- | A block hash of the regtest data.
hashOf :: Text -> BlockHash
hashOf text = fromMaybe (error ("not a block hash: " <> T.unpack text)) (hexToBlockHash text)

-- | A copy of the regtest folder with a block index.
withFolder :: (FilePath -> IO a) -> IO a
withFolder action =
  withFolderOf regtestFiles $ \dir -> do
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    action dir

-- | The reader of the block files of a folder.
withNodeReader :: FilePath -> (BlockReader 'BtcRegTest -> IO a) -> IO a
withNodeReader dir action = do
  reader <- either (fail . displayException) return =<< openNodeReader btcRegTest dir
  action reader `finally` closeBlockReader reader

-- | A database in a folder, which keeps nothing of its memory at its end:
-- it holds two blocks there, and a fold is due at each block above them.
withSmall :: FilePath -> BlockReader 'BtcRegTest -> (Database.Folder -> DatabaseReader 'BtcRegTest -> IO a) -> IO a
withSmall out reader action =
  Database.withFolder (out </> "db") False FolderOptions {keep = 2, foldEvery = 1, joinAbove = 1024 * 1024} $
    \folder -> do
      db <- readerOf btcRegTest 20 productionSpanBits Nothing folder
      initBest db >>= either (fail . show) return
      action folder db {Reader.blockFiles = Just reader}

-- | Import the block at a height, read at its places, and record it at
-- others, which may be the same.
importRead ::
  BlockReader 'BtcRegTest ->
  DatabaseReader 'BtcRegTest ->
  BlockHeight ->
  BlockFileVal ->
  BlockFileVal ->
  IO ()
importRead reader db height val recorded = do
  bytes <- maybe (fail "a block that cannot be read") return =<< readBlockBytes reader val.block
  block <- either fail return (decode bytes)
  importBlockAt db block BlockNode {header = block.header, height, work = 0} recorded
    >>= either (fail . show) (void . return)

-- | Fold the blocks of a database into its files until nothing is due.
foldAll :: Database.Folder -> IO ()
foldAll folder =
  S.maintain folder.sediment >>= \case
    Left e -> fail (show e)
    Right S.Idle -> return ()
    Right _ -> foldAll folder

-- | The blocks that the watch of shared files holds.
heldBy :: Shared 'BtcRegTest -> IO [BlockHash]
heldBy shared = Map.keys . (.seen) <$> readMVar shared.watch

-- | The shared files of a folder.
withSharedIn :: FilePath -> (Shared 'BtcRegTest -> IO a) -> IO a
withSharedIn dir = withSharedKnowing dir Nothing

-- | The shared files of a folder, for a store that starts with places that
-- it knows.
withSharedKnowing :: FilePath -> Maybe Known -> (Shared 'BtcRegTest -> IO a) -> IO a
withSharedKnowing dir known action = do
  folder <- either (fail . describeWatchFailure) return =<< openWatchFolder btcRegTest dir (dir </> "index")
  reader <- either (fail . displayException) return =<< openNodeReader btcRegTest dir
  flip finally (closeBlockReader reader) $
    openShared folder 0 known reader (folderSpends folder.blocks) >>= either (fail . describeWatchFailure) action

-- | A copy of the regtest folder whose block index says when the node
-- started, and what a store of the chain knows of it after it checked the places of
-- its blocks: the blocks given, with their places.
withChecked :: [BlockHash] -> (FilePath -> (NodeRun, [(BlockHash, BlockFileVal)]) -> IO a) -> IO a
withChecked hashes action = withFolder $ \dir -> do
  B.writeFile (dir </> "index" </> "CURRENT") "MANIFEST-000002\n"
  known <- withSharedIn dir $ \shared -> do
    vals <- mapM (valIn shared) hashes
    checkedRun shared `shouldReturn` Nothing
    markChecked shared =<< startsSeen shared
    run <- maybe (fail "the places were not checked") return =<< checkedRun shared
    return (run, zip hashes vals)
  action dir known

-- | What a start of the store is given of the places that it knows.
knowing :: (NodeRun, [(BlockHash, BlockFileVal)]) -> Maybe Known
knowing (run, vals) = Just Known {run, places = [RecordedPlaces {block = v.block, undo = v.undo} | (_, v) <- vals]}

-- | The shared files of a new copy of the regtest folder.
withShared :: (FilePath -> Shared 'BtcRegTest -> IO a) -> IO a
withShared action = withFolder $ \dir -> withSharedIn dir (action dir)

-- | Where the node wrote a block and its undo record, as the database
-- records them: a block that the node has, in its instance of the last
-- update.
valIn :: Shared 'BtcRegTest -> BlockHash -> IO BlockFileVal
valIn shared h = do
  since <- startsSeen shared
  either (fail . show) (\l -> return BlockFileVal {block = l.block, undo = l.undo}) =<< placeOf shared since Nothing h

-- | What a flush of the node does to its block index: its log grows.
flush :: FilePath -> IO ()
flush dir = B.appendFile (dir </> "index" </> "000003.log") "+"

-- | What a start of the node does to its block index: a new manifest.
reopen :: FilePath -> IO ()
reopen dir = do
  renameFile (dir </> "index" </> "MANIFEST-000002") (dir </> "index" </> "MANIFEST-000004")
  flush dir

-- | What a start of the node does to its block index when it made the index
-- anew, and its names came out the same.
laterCurrent :: FilePath -> IO ()
laterCurrent dir = setModificationTime current . addUTCTime 1 =<< getModificationTime current
  where
    current = dir </> "index" </> "CURRENT"

-- | Write zeros over the bytes of a file from an offset.
wipe :: FilePath -> Int -> Int -> IO ()
wipe path offset size = do
  bytes <- B.readFile path
  B.writeFile path (B.take offset bytes <> B.replicate size 0 <> B.drop (offset + size) bytes)

-- | An action while a file has zeros for all its bytes but some.
withOnly :: FilePath -> Int -> Int -> IO a -> IO a
withOnly path offset size action = do
  bytes <- B.readFile path
  let kept = B.take size (B.drop offset bytes)
      left = B.length bytes - offset - B.length kept
  B.writeFile path (B.replicate offset 0 <> kept <> B.replicate left 0)
  action `finally` B.writeFile path bytes

blockFile :: Shared n -> String -> Int -> FilePath
blockFile shared kind n = shared.folder.blocks.path </> printf "%s%05d.dat" kind n

-- | A database bootstrapped from block files as a node writes them in its
-- first download, with the watch of a store that starts on it, and the
-- blocks of its chain after the genesis block. The chain is 1,100 blocks
-- of a coinbase each, in files of 4 kB, about 20 blocks a file, so that
-- the last 1,025 blocks below the end of the bootstrap, which the files
-- left for good hold none of, do not start in the first file
-- ('withBootstrappedOf' for other sizes). The blocks
-- come in windows of 16, each written from its top down, as a node stores
-- the blocks of its download window as they come. The bootstrap ends six
-- blocks below the top, and the last six are imported with their places,
-- as the follower imports them, so that the database holds blocks of both.
withBootstrapped :: (DatabaseReader 'BtcRegTest -> Shared 'BtcRegTest -> [BlockHash] -> IO a) -> IO a
withBootstrapped = withBootstrappedOf 1100 4096 (\height _ -> [coinbaseOf height 1])

-- | 'withBootstrapped' with a chain of so many blocks, in block files of
-- at most so many bytes, each block with the transactions given for its
-- height and parent: a block of a coinbase alone of one output takes 179
-- bytes.
withBootstrappedOf ::
  Int ->
  Int ->
  (Word32 -> Block 'BtcRegTest -> [Tx 'BtcRegTest]) ->
  (DatabaseReader 'BtcRegTest -> Shared 'BtcRegTest -> [BlockHash] -> IO a) ->
  IO a
withBootstrappedOf count fileSize txsOf action =
  withSystemTempDirectory "haskoin-store-shared-bootstrap-" $ \dir -> do
    let net = btcRegTest
        folder = dir </> "blocks"
        genesis = genesisBlock @'BtcRegTest
        next (parentBlock, parent) =
          let height = parent.height + 1
              txs = txsOf height parentBlock
              header =
                mineHeader $
                  BlockHeader
                    0x20000000
                    (headerHash parent.header)
                    (either error id (buildMerkleRoot (map txHash txs)))
                    (parent.header.timestamp + 600)
                    parent.header.bits
           in (Block header txs, BlockNode {header, height, work = parent.work + headerWork header})
        chain = take count (drop 1 (iterate next (genesis, genesisNode net)))
        windows = \case
          [] -> []
          blocks -> let (window, rest) = splitAt 16 blocks in window : windows rest
    writer <- newChainWriter net folder fileSize
    _ <- writeChainBlock writer 0 genesis
    placed <- fmap concat . forM (windows chain) $ \window -> do
      -- the blocks of a window come from the top down, and are connected
      -- from the bottom up once they are all there
      arrived <- forM (reverse window) $ \(block, _) -> (.block) <$> writeRecords writer block Nothing
      forM (zip window (reverse arrived)) $ \((block, node), place) -> do
        undo <- writeConnected writer place.file node.height block
        return (headerHash block.header, BlockFileVal {block = place, undo = Just undo})
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    let shared = SharedFolder {blocks = folder, index = dir </> "index"}
        (early, late) = splitAt (length chain - 6) chain
    _ <-
      buildFolder
        Folder {keep = 100}
        Build
          { net,
            shared,
            end = headerHash (fst (last early)).header,
            dbDir = dir </> "db",
            buildDir = dir </> "build",
            spanBits = productionSpanBits,
            processors = 2,
            memory = 256 * 1024 * 1024,
            checkCoins = \_ _ _ -> pure (Right ()),
            tell = \_ -> pure ()
          }
    reader <- either (fail . displayException) return =<< openNodeReader net folder
    flip finally (closeBlockReader reader) $
      withStoreReader net False 20 (dir </> "db") storeOptions Nothing $ \db0 -> do
        let db = db0 {Reader.blockFiles = Just reader}
        forM_ late $ \(block, node) -> do
          places <- maybe (fail "a block not written") return (lookup (headerHash block.header) placed)
          importBlockAt db block node places >>= either (fail . show) (void . return)
        started <- startShared net dir shared db
        action db started (map (headerHash . (.header) . fst) chain)

-- | The coinbase of a block of a height, of so many outputs of one script,
-- which make 50 coins between them.
coinbaseOf :: Word32 -> Int -> Tx 'BtcRegTest
coinbaseOf height outputs =
  Tx
    1
    [TxIn nullOutPoint (runPut (putBE height) <> "\x00") finalSequence]
    (replicate outputs (TxOut each pkh))
    []
    (LockTime 0)
  where
    each = Satoshi (5000000000 `div` fromIntegral outputs)

-- | Blocks of many inputs, as those of a main network: a block at an even
-- height has a coinbase of so many outputs,
-- and the block after it, but the first, spends them all, in transactions of 10 inputs
-- and one output each.
heavyBlocks :: Int -> Word32 -> Block 'BtcRegTest -> [Tx 'BtcRegTest]
heavyBlocks outputs height parent
  | even height = [coinbaseOf height outputs]
  | height == 1 = [coinbaseOf height 1]
  | otherwise = coinbaseOf height 1 : map spend (chunks [0 .. fromIntegral outputs - 1])
  where
    made = case parent.txs of
      t : _ -> txHash t
      [] -> error "a block with no coinbase"
    spend indices =
      Tx 1 [TxIn (OutPoint made i) "" finalSequence | i <- indices] [TxOut (Satoshi 1000) pkh] [] (LockTime 0)
    chunks = \case
      [] -> []
      xs -> let (a, b) = splitAt 10 xs in a : chunks b

-- | The script of every output of the made-up chains.
pkh :: B.ByteString
pkh = "\x76\xa9\x14" <> B.replicate 20 7 <> "\x88\xac"

-- | The names and the bytes of the files of a folder, its block index
-- apart.
snapshot :: FilePath -> IO [(FilePath, B.ByteString)]
snapshot dir = do
  names <- sort . filter (/= "index") <$> listDirectory dir
  forM names $ \n -> (n,) <$> B.readFile (dir </> n)
