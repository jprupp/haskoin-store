-- | The watch of a node's files ("Haskoin.Store.Node.Watch") on copies of
-- the regtest folder of Bitcoin Core (@test\/data\/regtest@), masked with
-- a key and spread over five files, with stale branches and the zeros
-- that the node reserves. The block index of the node is a folder made
-- here: a manifest and a log, whose size a test changes to stand for a
-- flush, and whose manifest it renames to stand for a start of the node.
-- What the real nodes do is in "Haskoin.Store.Node.WatchNodeSpec".
module Haskoin.Store.Node.WatchSpec (spec) where

import Control.Monad (forM_, void)
import Data.ByteString qualified as B
import Data.Either (isLeft, isRight)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, blockHashToHex, hexToBlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Node.Watch
import Haskoin.Store.NodeFiles (Place (..), unmask, xorKey)
import Haskoin.Store.Settled.RegtestData
import System.Directory (createDirectory, removeFile, renameFile)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (choose, counterexample, elements, forAll, ioProperty)
import Text.Printf (printf)

spec :: Spec
spec = describe "Haskoin.Store.Node.Watch" $ do
  stampSpec
  findSpec
  growSpec
  placeSpec
  durableSpec
  staleSpec
  replacedSpec

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | A copy of the regtest folder with a block index, and its watch folder.
withWatched :: (FilePath -> WatchFolder -> IO a) -> IO a
withWatched action =
  withFolderOf regtestFiles $ \dir -> do
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    B.writeFile (dir </> "index" </> "LOCK") ""
    folder <- either (fail . describeWatchFailure) pure =<< openWatchFolder btcRegTest dir (dir </> "index")
    action dir folder

-- | What a flush of the node does to its block index: its log grows.
flush :: FilePath -> IO ()
flush dir = B.appendFile (dir </> "index" </> "000003.log") "+"

-- | What a start of the node does to its block index: a new manifest. The
-- log keeps its name, so that 'flush' goes on working.
reopen :: FilePath -> IO ()
reopen dir = do
  renameFile (dir </> "index" </> "MANIFEST-000002") (dir </> "index" </> "MANIFEST-000004")
  flush dir

-- | A value, or the test fails with the failure.
orFailWith :: Either WatchFailure a -> IO a
orFailWith = either (fail . describeWatchFailure) pure

-- | The watch, started with these settled blocks.
started :: WatchFolder -> [Settled] -> IO Watch
started folder settled = orFailWith =<< startWatch folder settled

-- | The watch after an update.
updated :: WatchFolder -> Watch -> IO Update
updated folder watch = orFailWith =<< updateWatch folder watch

-- | An update, then each block located.
follow :: WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
follow folder watch hashes = do
  u <- updated folder watch
  locateAll folder u.watch hashes

-- | Each block located, without an update.
locateAll :: WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAll folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <- orFailWith =<< locate folder w h
      go w' hs (answer : done)

-- | A block hash of the regtest data.
hashOf :: Text -> BlockHash
hashOf text = fromMaybe (error ("not a block hash: " <> T.unpack text)) (hexToBlockHash text)

-- | Where the node wrote each block and each undo record, by block hash,
-- with the bytes of each undo record.
data Truth = Truth
  { blocks :: Map BlockHash Place,
    undo :: Map BlockHash Place,
    order :: [(BlockHash, Place)]
  }

loadTruth :: IO Truth
loadTruth = do
  files <- loadFiles
  let blocks = [(hashOf b.hash, Place n b.offset b.size) | (n, f) <- zip [0 ..] files.blockFiles, b <- f.blocks]
      undo = [(hashOf u.block, Place n u.offset u.size) | (n, f) <- zip [0 ..] files.undoFiles, u <- f.records]
  pure Truth {blocks = Map.fromList blocks, undo = Map.fromList undo, order = blocks}

-- | The undo record of each block, unmasked, by block hash.
loadUndoBytes :: IO (Map BlockHash B.ByteString)
loadUndoBytes = Map.mapKeys hashOf <$> loadUndoRecords

-- | The bytes of an undo record that the watch gave, unmasked.
undoBytesAt :: FilePath -> Place -> IO B.ByteString
undoBytesAt dir place = do
  key <- either fail pure . xorKey =<< B.readFile (dir </> "xor.dat")
  file <- B.readFile (dir </> printf "rev%05d.dat" place.file)
  pure (unmask key place.offset (B.take (place.size + 32) (B.drop place.offset file)))

-- | Whether no answer of a watch is durable.
notDurable :: Watch -> Bool
notDurable watch = all (\h -> durable watch h == Just False) (Map.keys watch.answers)

-- | How many of the 250 blocks of the files 'locate' finds with an undo
-- record, or as the genesis block: 246 undo records, the genesis block,
-- and the stale blocks that the node never connected whose undo data and
-- parent are those of a block that it did.
found :: Int
found = 248

-- | Every block of the files: the main chain, then the stale blocks.
allHashes :: IO [BlockHash]
allHashes = map (hashOf . (.hash)) <$> loadChainAndStale

-------------------------------------------------------------------------------
-- Tests
-------------------------------------------------------------------------------

stampSpec :: Spec
stampSpec = describe "compareStamps" $ do
  let stamp ms ls = IndexStamp {manifests = ms, logs = ls}
  it "sees nothing when nothing changed" $
    compareStamps (stamp ["MANIFEST-2"] [("3.log", Just 5)]) (stamp ["MANIFEST-2"] [("3.log", Just 5)])
      `shouldBe` Unchanged
  it "sees a flush in a log that grew, rolled or went" $ do
    let earlier = stamp ["MANIFEST-2"] [("3.log", Just 5)]
    compareStamps earlier (stamp ["MANIFEST-2"] [("3.log", Just 6)]) `shouldBe` Flushed
    compareStamps earlier (stamp ["MANIFEST-2"] [("5.log", Just 0)]) `shouldBe` Flushed
    compareStamps earlier (stamp ["MANIFEST-2"] [("3.log", Nothing)]) `shouldBe` Flushed
  it "sees a start of the node in another manifest, whatever the logs" $ do
    let earlier = stamp ["MANIFEST-2"] [("3.log", Just 5)]
    compareStamps earlier (stamp ["MANIFEST-4"] [("3.log", Just 5)]) `shouldBe` Reopened
    compareStamps earlier (stamp ["MANIFEST-4"] [("5.log", Just 9)]) `shouldBe` Reopened
  it "reads the stamp of a folder, and refuses a folder without a manifest" $
    withWatched $ \dir folder -> do
      first <- orFailWith =<< readIndexStamp folder.index
      first.manifests `shouldBe` ["MANIFEST-000002"]
      flush dir
      second <- orFailWith =<< readIndexStamp folder.index
      compareStamps first second `shouldBe` Flushed
      removeFile (dir </> "index" </> "MANIFEST-000002")
      readIndexStamp folder.index >>= \case
        Left (IndexUnreadable _ _) -> pure ()
        other -> expectationFailure ("a folder without a manifest was taken: " <> show other)

findSpec :: Spec
findSpec = describe "locate" $ do
  it "finds every block at the place where the node wrote it, with an undo record of the same bytes" $
    withWatched $ \dir folder -> do
      truth <- loadTruth
      undoBytes <- loadUndoBytes
      hashes <- allHashes
      watch <- started folder []
      (_, answers) <- follow folder watch hashes
      forM_ (zip hashes answers) $ \(hash, answer) -> case answer of
        Right l -> do
          Just l.block `shouldBe` Map.lookup hash truth.blocks
          case (l.undo, Map.lookup hash undoBytes) of
            (Nothing, truly) -> truly `shouldBe` Nothing
            -- blocks of one parent and one undo data share a record: the
            -- first one in the file is given, of the same bytes
            (Just u, Just truly) -> undoBytesAt dir u `shouldReturn` truly
            -- a block that the node never connected, whose undo data
            -- would be that of a block of the same parent that it did:
            -- the files cannot tell them apart
            (Just u, Nothing) -> checkUndoAt folder l.parent u `shouldReturn` Right ()
        Left (NoUndoYet place) -> do
          Just place `shouldBe` Map.lookup hash truth.blocks
          Map.lookup hash truth.undo `shouldBe` Nothing
        Left other -> expectationFailure ("block not found: " <> describeNotYet hash other)
      -- 250 blocks, 246 undo records; the genesis block has none
      length [() | Right _ <- answers] + length [() | Left (NoUndoYet _) <- answers] `shouldBe` 250
      length [() | Right l <- answers, isJust l.undo] `shouldBe` 246 + length [() | Right _ <- answers] - 247
      found `shouldBe` length [() | Right _ <- answers]
  it "gives the first copy of a block, which a leftover after it does not change" $
    withWatched $ \dir folder -> do
      truth <- loadTruth
      files <- loadFiles
      -- the record of the first block of file 1, frame included, copied
      -- into the zeros at the end of file 4, as a leftover of a past run of
      -- the node would be there
      first1 <- case (blockFileOf files 1).blocks of
        b : _ -> pure b
        [] -> fail "no block in file 1"
      unmasked1 <- loadUnmaskedBlockFile 1
      let hash = hashOf first1.hash
          record = B.take (first1.size + 8) (B.drop (first1.offset - 8) unmasked1)
      putBytes dir "blk00004.dat" (blockFileOf files 4).recordsEnd record
      watch <- started folder []
      (_, answers) <- follow folder watch [hash]
      map (fmap (.block)) answers `shouldBe` [maybe (Left NotWritten) Right (Map.lookup hash truth.blocks)]
  it "says that a block is not written" $
    withWatched $ \_ folder -> do
      watch <- started folder []
      (_, answers) <- follow folder watch [hashOf (T.replicate 64 "1")]
      answers `shouldBe` [Left NotWritten]

growSpec :: Spec
growSpec = describe "a folder that the node writes" $ modifyMaxSuccess (const 25) $ do
  truth <- runIO loadTruth
  files <- runIO loadFiles
  let undone = Map.keys truth.undo
  it "finds each block that is whole, at its place, and then the rest as the files grow" $
    forAll ((,) <$> elements (map fst truth.order) <*> elements undone) $ \(lastBlock, lastUndo) ->
      ioProperty . withWatched $ \dir folder -> do
        grownTo dir (hex lastBlock) (hex lastUndo)
        hashes <- allHashes
        watch <- started folder []
        (watch1, early) <- follow folder watch hashes
        let wrong = [h | (h, Right l) <- zip hashes early, Just l.block /= Map.lookup h truth.blocks]
        -- then every file whole: the watch walks again what changed
        forM_ regtestFiles $ \name -> B.readFile (blocksFolder </> name) >>= B.writeFile (dir </> name)
        (_, late) <- follow folder watch1 hashes
        pure . counterexample (show (wrong, [(h, a) | (h, a) <- zip hashes late, isLeft a])) $
          wrong == [] && length [() | Right _ <- late] == found
  it "stops before a record cut at any byte of the last block file, with or without the zeros after it" $ do
    let file4 = blockFileOf files 4
    forAll ((,) <$> choose (0, file4.recordsEnd) <*> elements [False, True]) $ \(cut, zeros) ->
      ioProperty . withWatched $ \dir folder -> do
        let path = dir </> "blk00004.dat"
        bytes <- B.readFile path
        B.writeFile path (B.take cut bytes <> (if zeros then B.replicate (B.length bytes - cut) 0 else ""))
        let inFile = [(hashOf b.hash, b) | b <- file4.blocks]
        watch <- started folder []
        (_, answers) <- follow folder watch (map fst inFile)
        pure . counterexample (show answers) . and $
          [ case answer of
              Right l -> Just l.block == Map.lookup h truth.blocks && b.offset + b.size <= cut
              Left (NoUndoYet p) -> Just p == Map.lookup h truth.blocks && b.offset + b.size <= cut
              Left NotWritten -> b.offset + 80 > cut || b.offset + b.size > cut
              Left (BlockNotWhole _ _) -> b.offset + b.size > cut
          | ((h, b), answer) <- zip inFile answers
          ]
  it "finds no undo record cut at any byte of the last undo file" $ do
    let undo4 = case drop 4 files.undoFiles of
          f : _ -> f
          [] -> error "no undo file 4"
    forAll (choose (0, undo4.recordsEnd)) $ \cut ->
      ioProperty . withWatched $ \dir folder -> do
        let path = dir </> "rev00004.dat"
        bytes <- B.readFile path
        B.writeFile path (B.take cut bytes <> B.replicate (2048 + B.length bytes - cut) 0)
        let records = [(hashOf u.block, u) | u <- undo4.records]
        watch <- started folder []
        (_, answers) <- follow folder watch (map fst records)
        pure . and $
          [ case answer of
              Right l -> l.undo == Map.lookup h truth.undo && u.offset + u.size + 32 <= cut
              Left (NoUndoYet _) -> u.offset + u.size + 32 > cut
              Left _ -> False
          | ((h, u), answer) <- zip records answers
          ]

placeSpec :: Spec
placeSpec = describe "checkBlockAt and checkUndoAt" $ do
  truth <- runIO loadTruth
  chain <- runIO loadChainAndStale
  it "find every block and undo record at its place, whatever its offset modulo the key" $
    withWatched $ \_ folder -> do
      let parents = Map.fromList [(hashOf b.hash, maybe (hashOf b.hash) hashOf b.previous) | b <- chain]
      forM_ (Map.toList truth.blocks) $ \(hash, place) ->
        (isRight <$> checkBlockAt folder hash place) `shouldReturn` True
      forM_ (Map.toList truth.undo) $ \(hash, place) ->
        checkUndoAt folder (parents Map.! hash) place `shouldReturn` Right ()
  modifyMaxSuccess (const 40) $
    it "name a changed byte of a header, of a frame or of an undo record" $ do
      let parents = Map.fromList [(hashOf b.hash, maybe (hashOf b.hash) hashOf b.previous) | b <- chain]
      forAll ((,,) <$> elements (Map.toList truth.blocks) <*> choose (-8, 79) <*> elements (Map.toList truth.undo)) $
        \((hash, place), at, (undoHash, undoPlace)) -> ioProperty . withWatched $ \dir folder -> do
          changeByte (dir </> printf "blk%05d.dat" place.file) (place.offset + at)
          block <- checkBlockAt folder hash place
          let undoAt = undoPlace.offset + (at + 8) `mod` (undoPlace.size + 32)
          changeByte (dir </> printf "rev%05d.dat" undoPlace.file) undoAt
          undo <- checkUndoAt folder (parents Map.! undoHash) undoPlace
          pure $ case (block, undo) of
            (Left (FrameDiffers _), Left ChecksumWrong) -> at < 0
            (Left (OtherBlock _), Left ChecksumWrong) -> at >= 0
            _ -> False
  it "name a place past the end of its file, and a file that is not there" $
    withWatched $ \_ folder -> do
      let (hash, place) = Map.findMin truth.blocks
      checkBlockAt folder hash (Place place.file 1000000 place.size) >>= \case
        Left (PastEnd _ _) -> pure ()
        other -> expectationFailure ("past the end: " <> show other)
      checkBlockAt folder hash (Place 9 place.offset place.size) >>= \case
        Left (FileMissing _) -> pure ()
        other -> expectationFailure ("no file: " <> show other)

durableSpec :: Spec
durableSpec = describe "durable and leftForGood" $ do
  it "make durable what an update confirmed before a flush, and the files before the last one left for good" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder []
      (w1, _) <- follow folder watch hashes
      leftForGood w1 `shouldBe` 0
      notDurable w1 `shouldBe` True
      -- an update confirms the answers; no flush yet
      u2 <- updated folder w1
      (u2.change, notDurable u2.watch) `shouldBe` (Unchanged, True)
      flush dir
      u3 <- updated folder u2.watch
      u3.change `shouldBe` Flushed
      length [() | Just True <- map (durable u3.watch) hashes] `shouldBe` found
      leftForGood u3.watch `shouldBe` 4
      -- the next walks read nothing below the floors, and lose nothing
      (_, again) <- follow folder u3.watch hashes
      length [() | Right _ <- again] `shouldBe` found
  it "does not make durable an answer that no update confirmed before the flush" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder []
      (w1, _) <- follow folder watch hashes
      flush dir
      u2 <- updated folder w1
      u2.change `shouldBe` Flushed
      notDurable u2.watch `shouldBe` True
  it "never makes durable an answer of an instance of the node that stopped, until it is asked again" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder []
      (w1, _) <- follow folder watch hashes
      u2 <- updated folder w1
      reopen dir
      u3 <- updated folder u2.watch
      u3.change `shouldBe` Reopened
      flush dir
      u4 <- updated folder u3.watch
      u4.change `shouldBe` Flushed
      (notDurable u4.watch, leftForGood u4.watch) `shouldBe` (True, 0)
      -- asked again in the new instance, confirmed, then a flush
      (w5, _) <- locateAll folder u4.watch hashes
      u6 <- updated folder w5
      flush dir
      u7 <- updated folder u6.watch
      length [() | Just True <- map (durable u7.watch) hashes] `shouldBe` found

staleSpec :: Spec
staleSpec = describe "stale places" $ do
  it "are reported when the node writes over records that were not durable" $
    withWatched $ \dir folder -> do
      files <- loadFiles
      let file4 = blockFileOf files 4
          (kept, over) = splitAt 3 file4.blocks
      from <- case over of
        b : _ -> pure (b.offset - 8)
        [] -> fail "no block to write over"
      other <- case (blockFileOf files 3).blocks of
        b : _ -> B.take (b.size + 8) . B.drop (b.offset - 8) <$> loadUnmaskedBlockFile 3
        [] -> fail "no block in file 3"
      watch <- started folder []
      (w1, _) <- follow folder watch (map (hashOf . (.hash)) file4.blocks)
      let answered = filter (`Map.member` w1.answers) . map (hashOf . (.hash))
      -- the records after the third one of file 4 become other bytes: the
      -- first block of file 3, then zeros, as a node started again writes
      zeroBytes (dir </> "blk00004.dat") from file4.recordsEnd
      putBytes dir "blk00004.dat" from other
      u2 <- updated folder w1
      map (\s -> s.was.hash) u2.stale `shouldMatchList` answered over
      all (\s -> s.now == Left NotWritten) u2.stale `shouldBe` True
      Map.keys u2.watch.answers `shouldMatchList` answered kept
  it "stop the watch when a durable place changes" $
    withWatched $ \dir folder -> do
      truth <- loadTruth
      hashes <- allHashes
      watch <- started folder []
      (w1, _) <- follow folder watch hashes
      u2 <- updated folder w1
      flush dir
      u3 <- updated folder u2.watch
      let (hash, place) = Map.findMin (Map.filter (\p -> p.file == 2) truth.blocks)
      durable u3.watch hash `shouldBe` Just True
      changeByte (dir </> "blk00002.dat") (place.offset + 4)
      updateWatch folder u3.watch >>= \case
        Left (DurableMoved moved (OtherBlock _)) -> moved `shouldBe` hash
        other -> expectationFailure ("a durable place changed silently: " <> either describeWatchFailure (const "") other)

replacedSpec :: Spec
replacedSpec = describe "a folder reindexed or replaced" $ do
  let settledOf truth hash = Settled {hash, block = truth.blocks Map.! hash, undo = Map.lookup hash truth.undo}
  it "is refused when its first file does not start with the genesis block" $
    withWatched $ \dir folder -> do
      renameFile (dir </> "blk00000.dat") (dir </> "spare")
      renameFile (dir </> "blk00001.dat") (dir </> "blk00000.dat")
      startWatch folder [] >>= \case
        Left (GenesisDiffers _) -> pure ()
        other -> expectationFailure ("another first file was taken: " <> either describeWatchFailure (const "") other)
  it "is refused when a settled block is no longer at its place" $
    withWatched $ \dir folder -> do
      truth <- loadTruth
      chain <- loadChain
      let inFile1 = [h | b <- chain, let h = hashOf b.hash, (truth.blocks Map.! h).file == 1]
      moved <- case inFile1 of
        h : _ -> pure h
        [] -> fail "no block of the main chain in file 1"
      let settled = map (settledOf truth) (map (hashOf . (.hash)) (take 1 chain) <> [moved])
      void (started folder settled)
      reindexed dir
      startWatch folder settled >>= \case
        Left (SettledMoved hash _) -> hash `shouldBe` moved
        other -> expectationFailure ("a reindexed folder was taken: " <> either describeWatchFailure (const "") other)
  it "is refused when a file is shorter than its settled records, or gone" $
    withWatched $ \dir folder -> do
      truth <- loadTruth
      chain <- loadChain
      top <- case reverse chain of
        b : _ -> pure (settledOf truth (hashOf b.hash))
        [] -> fail "no chain"
      watch <- started folder [top]
      leftForGood watch `shouldBe` top.block.file
      cutFile (dir </> printf "blk%05d.dat" top.block.file) (top.block.offset + 10)
      startWatch folder [top] >>= \case
        Left (SettledMoved _ (PastEnd _ _)) -> pure ()
        other -> expectationFailure ("a cut file was taken at start: " <> either describeWatchFailure (const "") other)
      updateWatch folder watch >>= \case
        Left (FileShrank _ _ _) -> pure ()
        other -> expectationFailure ("a cut file was taken: " <> either describeWatchFailure (const "") (void other))
      removeFile (dir </> printf "blk%05d.dat" top.block.file)
      updateWatch folder watch >>= \case
        Left (FileShrank _ 0 _) -> pure ()
        other -> expectationFailure ("a file gone was taken: " <> either describeWatchFailure (const "") (void other))
  it "is refused without its block index" $
    withWatched $ \_ folder -> do
      startWatch folder {index = "/nonexistent-index"} [] >>= \case
        Left (IndexUnreadable _ _) -> pure ()
        other -> expectationFailure ("no index was taken: " <> either describeWatchFailure (const "") other)

-- | The hex of a block hash, as the regtest data has it.
hex :: BlockHash -> Text
hex = blockHashToHex

-- | The block file of the regtest data with this number.
blockFileOf :: NodeFiles -> Int -> NodeBlockFile
blockFileOf files number = case drop number files.blockFiles of
  f : _ -> f
  [] -> error ("no block file " <> show number)
