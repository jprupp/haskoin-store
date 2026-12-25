-- | The watch of a node's files ("Haskoin.Store.Node.Watch") on copies of
-- the regtest folder of Bitcoin Core (@test\/data\/regtest@), masked with
-- a key and spread over five files, with stale branches and the zeros
-- that the node reserves. The block index of the node is a folder made
-- here: a manifest and a log, whose size a test changes to stand for a
-- flush, and whose manifest it renames to stand for a start of the node.
-- What a real node does is in "Haskoin.Store.SharedNodeSpec", whose node
-- killed with @SIGKILL@ has a watch beside its store.
--
-- The layouts of a node started again after an unclean stop, written
-- over the leftovers of its past instance, are made with the test writer
-- ("Haskoin.Store.Integration.BlockWriter"), which can write again from
-- an earlier place: a new record at the start of the leftovers, in their
-- middle, across two of them, with undo records of another size, and from
-- the start of a later file, each after a reader asked for a block that
-- the node forgot ('restartSpec').
module Haskoin.Store.Node.WatchSpec (spec) where

import Control.Monad (foldM, forM, forM_, void)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.Either (isLeft, isRight, lefts)
import Data.Int (Int64)
import Data.List (partition)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), fromGregorian)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    Hash256,
    LockTime (..),
    Net (..),
    OutPoint (OutPoint),
    Satoshi (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    buildMerkleRoot,
    finalSequence,
    headerHash,
    nullOutPoint,
    sha256,
    txHash,
  )
import Haskoin.Block.Common (BlockHash (..), blockHashToHex, hexToBlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.BlockFiles (Kind (..), fileName)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (ChainWriter, newChainWriter, rewindWriter, writeRecords, writerPlace)
import Haskoin.Store.Integration.NodeFilesWriter (blockRecordBytes)
import Haskoin.Store.Integration.Spends (folderSpends, writeSiblings)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Watch
import Haskoin.Store.NodeFiles (GenesisMismatch (..), Place (..), diskMagic, unmask, xorKey)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Settled.RegtestData
import System.Directory (createDirectory, createFileLink, getModificationTime, removeFile, renameFile)
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck (choose, conjoin, counterexample, elements, forAll, ioProperty, once, shuffle, vectorOf)
import Text.Printf (printf)

spec :: Spec
spec = do
  stampSpec
  findSpec
  growSpec
  placeSpec
  durableSpec
  staleSpec
  siblingsSpec
  restartSpec
  replacedSpec
  genesisSpec

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | A copy of the regtest folder with a block index, and its watch folder.
withWatched :: (FilePath -> WatchFolder 'BtcRegTest -> IO a) -> IO a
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

-- | The watch, started.
started :: WatchFolder 'BtcRegTest -> IO Watch
started folder = orFailWith =<< startWatch folder 0

-- | The watch after an update.
updated :: WatchFolder 'BtcRegTest -> Watch -> IO Update
updated folder watch = orFailWith =<< updateWatch folder watch

-- | An update, then each block located.
follow :: WatchFolder 'BtcRegTest -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
follow folder = followWith (folderSpends folder.blocks) folder

-- | 'follow' with the coins of made-up blocks, or others.
followWith :: Spends -> WatchFolder 'BtcRegTest -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
followWith spends folder watch hashes = do
  u <- updated folder watch
  locateAllWith spends folder u.watch hashes

-- | Each block located, without an update, with the coins of the blocks
-- of the files.
locateAll :: WatchFolder 'BtcRegTest -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAll folder = locateAllWith (folderSpends folder.blocks) folder

-- | 'locateAll' with the coins of made-up blocks, or others.
locateAllWith :: Spends -> WatchFolder 'BtcRegTest -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAllWith spends folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <- orFailWith =<< (fmap (fmap (fmap fst)) <$> locate folder spends w HeldByNode Nothing h)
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

-- | How many of these places a watch holds durable.
durableCount :: Watch -> [Located] -> Int
durableCount watch located = length [() | l <- located, durable watch l.block l.undo]

-- | The places that 'locate' gave.
given :: [Either NotYet Located] -> [Located]
given answers = [l | Right l <- answers]

-- | How many of the 250 blocks of the files 'locate' gives, asked in the
-- order of 'allHashes': the 246 that have an undo record and the genesis
-- block. A stale block that the node never connected has none of its
-- own; a sibling's of the same undo data fits it, but is forgotten once
-- 'locate' gave it to the sibling, asked first.
found :: Int
found = 247

-- | The blocks of the main chain, the genesis block first: those that a
-- store asks for.
mainHashes :: IO [BlockHash]
mainHashes = map (hashOf . (.hash)) <$> loadChain

-- | Every block of the files: the main chain, then the stale blocks.
allHashes :: IO [BlockHash]
allHashes = map (hashOf . (.hash)) <$> loadChainAndStale

-------------------------------------------------------------------------------
-- Tests
-------------------------------------------------------------------------------

stampSpec :: Spec
stampSpec = describe "compareStamps" $ do
  let stamp ms = stampAt ms Nothing
      stampAt ms opened ls = IndexStamp {run = NodeRun {manifests = ms, opened}, logs = ls}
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
  it "sees a start of the node in the time of CURRENT, when a new index took the same names" $ do
    let at second = Just (UTCTime (fromGregorian 2026 1 1) second)
        earlier = stampAt ["MANIFEST-2"] (at 5) [("3.log", Just 5)]
    compareStamps earlier (stampAt ["MANIFEST-2"] (at 5) [("3.log", Just 6)]) `shouldBe` Flushed
    compareStamps earlier (stampAt ["MANIFEST-2"] (at 6) [("3.log", Just 5)]) `shouldBe` Reopened
  it "reads the stamp of a folder, and refuses a folder without a manifest" $
    withWatched $ \dir folder -> do
      first <- orFailWith =<< readIndexStamp folder.index
      first.run `shouldBe` NodeRun {manifests = ["MANIFEST-000002"], opened = Nothing}
      B.writeFile (dir </> "index" </> "CURRENT") "MANIFEST-000002\n"
      written <- getModificationTime (dir </> "index" </> "CURRENT")
      current <- orFailWith =<< readIndexStamp folder.index
      current.run `shouldBe` first.run {opened = Just written}
      removeFile (dir </> "index" </> "CURRENT")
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
      watch <- started folder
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
      watch <- started folder
      (_, answers) <- follow folder watch [hash]
      map (fmap (.block)) answers `shouldBe` [maybe (Left NotWritten) Right (Map.lookup hash truth.blocks)]
  it "says that a block is not written" $
    withWatched $ \_ folder -> do
      watch <- started folder
      (_, answers) <- follow folder watch [hashOf (T.replicate 64 "1")]
      answers `shouldBe` [Left NotWritten]

growSpec :: Spec
growSpec = describe "a folder that the node writes" $ do
  truth <- runIO loadTruth
  files <- runIO loadFiles
  let undone = Map.keys truth.undo
  it "finds each block that is whole, at its place, and then the rest as the files grow" $
    forAll ((,) <$> elements (map fst truth.order) <*> elements undone) $ \(lastBlock, lastUndo) ->
      ioProperty . withWatched $ \dir folder -> do
        grownTo dir (hex lastBlock) (hex lastUndo)
        hashes <- mainHashes
        watch <- started folder
        (watch1, early) <- follow folder watch hashes
        let wrong = [h | (h, Right l) <- zip hashes early, Just l.block /= Map.lookup h truth.blocks]
        -- then every file whole: the watch walks again what changed
        forM_ regtestFiles $ \name -> B.readFile (blocksFolder </> name) >>= B.writeFile (dir </> name)
        -- the blocks that it gave are forgotten: the others are asked
        let gave = [h | (h, Right _) <- zip hashes early]
            rest = filter (`notElem` gave) hashes
        (_, late) <- follow folder watch1 rest
        let wrongLate = [h | (h, Right l) <- zip rest late, Just l.block /= Map.lookup h truth.blocks]
        pure . counterexample (show (wrong, wrongLate, [(h, a) | (h, a) <- zip rest late, isLeft a])) $
          wrong == [] && wrongLate == [] && length gave + length [() | Right _ <- late] == length hashes
  it "finds the files after a missing number, once a block in them was not found" $
    withWatched $ \dir folder -> do
      let moved = [(kind, n) | kind <- [BlockFile, UndoFile], n <- [3, 4]]
          away kind n = dir </> ("away-" <> fileName kind n)
      forM_ moved $ \(kind, n) -> renameFile (dir </> fileName kind n) (away kind n)
      (earlier, later) <- partition (\h -> ((.file) <$> Map.lookup h truth.blocks) < Just 3) <$> mainHashes
      (watch, early) <- started folder >>= \w -> follow folder w earlier
      lefts early `shouldBe` []
      -- no file 3 or 4: a node numbers its files without a gap
      forM_ moved $ \(kind, n) -> renameFile (away kind n) (dir </> fileName kind (n + 2))
      (watch1, unseen) <- follow folder watch later
      length (lefts unseen) `shouldBe` length later
      (_, late) <- follow folder (deepen watch1) later
      (length later, lefts late) `shouldSatisfy` \(count, missing) -> count > 0 && null missing
  -- every part of the last record that a cut may end in: the end of the
  -- record before, its frame, its header, its transactions, and all of it
  it "stops before a record cut at any byte of the last block file, with or without the zeros after it" $ do
    let file4 = blockFileOf files 4
        lastBlock = last file4.blocks
        ends = [lastBlock.offset + d | d <- [-8, -5, -1, 0, 40, 79, 80]] <> [lastBlock.offset + lastBlock.size - 1]
        cuts = [(cut, zeros) | cut <- ends <> [file4.recordsEnd], zeros <- [False, True]]
    once . conjoin . flip map cuts $ \(cut, zeros) ->
      ioProperty . withWatched $ \dir folder -> do
        let path = dir </> "blk00004.dat"
        bytes <- B.readFile path
        B.writeFile path (B.take cut bytes <> (if zeros then B.replicate (B.length bytes - cut) 0 else ""))
        let inFile = [(hashOf b.hash, b) | b <- file4.blocks]
        watch <- started folder
        (_, answers) <- follow folder watch (map fst inFile)
        pure . counterexample (show answers) . and $
          [ case answer of
              Right l -> Just l.block == Map.lookup h truth.blocks && b.offset + b.size <= cut
              Left (NoUndoYet p) -> Just p == Map.lookup h truth.blocks && b.offset + b.size <= cut
              Left NotWritten -> b.offset + 80 > cut || b.offset + b.size > cut
              Left (BlockNotWhole _ _) -> b.offset + b.size > cut
              Left (SpendsUnknown _ _) -> False
          | ((h, b), answer) <- zip inFile answers
          ]
  it "finds no undo record cut at any byte of the last undo file" $ do
    let undo4 = case drop 4 files.undoFiles of
          f : _ -> f
          [] -> error "no undo file 4"
        lastUndo = last undo4.records
        ends = [lastUndo.offset + d | d <- [-8, -1, 0, lastUndo.size, lastUndo.size + 31, lastUndo.size + 32]]
    once . conjoin . flip map ends $ \cut ->
      ioProperty . withWatched $ \dir folder -> do
        let path = dir </> "rev00004.dat"
        bytes <- B.readFile path
        B.writeFile path (B.take cut bytes <> B.replicate (2048 + B.length bytes - cut) 0)
        let records = [(hashOf u.block, u) | u <- undo4.records]
        watch <- started folder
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
  it "name a changed byte of a header, of a frame or of an undo record" $ do
    let parents = Map.fromList [(hashOf b.hash, maybe (hashOf b.hash) hashOf b.previous) | b <- chain]
        -- the first and last bytes of the frame and of the header, and
        -- one in each, of the first block and undo record and of the last
        ends xs = take 1 xs <> take 1 (reverse xs)
        placed = zip (ends (Map.toList truth.blocks)) (ends (Map.toList truth.undo))
    once . conjoin . flip map [(b, at, u) | (b, u) <- placed, at <- [-8, -5, -1, 0, 40, 79]] $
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
  it "make durable what was given before an update that a flush follows, and the files before the last left for good" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder
      (w1, answers) <- follow folder watch hashes
      let located = given answers
      leftForGood w1 `shouldBe` 0
      durableCount w1 located `shouldBe` 0
      -- it keeps nothing of what it gave: the two blocks that it could
      -- not give, with no undo record, are left
      Map.size w1.seen `shouldBe` length hashes - found
      -- an update; no flush yet
      u2 <- updated folder w1
      (u2.change, durableCount u2.watch located) `shouldBe` (Unchanged, 0)
      flush dir
      u3 <- updated folder u2.watch
      u3.change `shouldBe` Flushed
      durableCount u3.watch located `shouldBe` found
      leftForGood u3.watch `shouldBe` 4
      -- each place holds its block, with no walk
      forM_ located $ \l -> (isRight <$> checkPlaces folder l.hash l.block l.undo) `shouldReturn` True
  it "does not make durable what was given after the last update before the flush" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder
      (w1, answers) <- follow folder watch hashes
      flush dir
      u2 <- updated folder w1
      u2.change `shouldBe` Flushed
      durableCount u2.watch (given answers) `shouldBe` 0
      -- this instance of the node still vouches for them
      all (\l -> vouched u2.watch l.block l.undo) (given answers) `shouldBe` True
  it "never makes durable what an instance of the node that stopped wrote, until it is given again" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder
      (w1, answers) <- follow folder watch hashes
      u2 <- updated folder w1
      reopen dir
      u3 <- updated folder u2.watch
      u3.change `shouldBe` Reopened
      -- the new instance vouches for none of it
      any (\l -> vouched u3.watch l.block l.undo) (given answers) `shouldBe` False
      flush dir
      u4 <- updated folder u3.watch
      u4.change `shouldBe` Flushed
      (durableCount u4.watch (given answers), leftForGood u4.watch) `shouldBe` (0, 0)
      -- given again in the new instance, then an update and a flush
      (w5, again) <- locateAll folder u4.watch hashes
      map (fmap (.block)) again `shouldBe` map (fmap (.block)) answers
      u6 <- updated folder w5
      flush dir
      u7 <- updated folder u6.watch
      durableCount u7.watch (given again) `shouldBe` found

staleSpec :: Spec
staleSpec = describe "leftovers" $ do
  it "are walked again after a start of the node, which finds the blocks at the places where they are now" $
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
      watch <- started folder
      (w1, answers) <- follow folder watch (map (hashOf . (.hash)) file4.blocks)
      -- the records after the third one of file 4 become other bytes: the
      -- first block of file 3, then zeros, as a node started again writes
      zeroBytes (dir </> "blk00004.dat") from file4.recordsEnd
      putBytes dir "blk00004.dat" from other
      reopen dir
      u2 <- updated folder w1
      u2.change `shouldBe` Reopened
      let placed = [(l.hash, l) | l <- given answers]
          overHashes = map (hashOf . (.hash)) over
      [h | (h, l) <- placed, h `elem` overHashes, vouched u2.watch l.block l.undo] `shouldBe` []
      -- asked again: those that the node wrote over are not there, the
      -- others are where they were
      (_, again) <- locateAll folder u2.watch (map fst placed)
      sequence_
        [ if h `elem` overHashes then a `shouldBe` Left NotWritten else fmap (.block) a `shouldBe` Right l.block
        | ((h, l), a) <- zip placed again
        ]
      length [() | b <- kept, hashOf b.hash `elem` map fst placed] `shouldSatisfy` (> 0)
  it "that a walk read and the node wrote over are walked again before a block is given" $
    withWatched $ \dir folder -> do
      files <- loadFiles
      unmasked4 <- loadUnmaskedBlockFile 4
      (b0, b1, b2, b3) <- case (blockFileOf files 4).blocks of
        x0 : x1 : x2 : x3 : _ -> pure (x0, x1, x2, x3)
        _ -> fail "not four blocks in file 4"
      let record b = B.take (b.size + 8) (B.drop (b.offset - 8) unmasked4)
          start b = b.offset - 8
      -- the copy of the fourth block, written over the second, must leave
      -- room before the fourth
      (start b1 + b3.size + 8 < start b3) `shouldBe` True
      watch <- started folder
      (w1, first) <- follow folder watch [hashOf b0.hash]
      map (fmap (.block)) first `shouldBe` [Right (Place 4 b0.offset b0.size)]
      -- the node, started again before the watch, writes the fourth block
      -- where the second was, over leftovers that the walk read
      zeroBytes (dir </> "blk00004.dat") (start b1) (start b3)
      putBytes dir "blk00004.dat" (start b1) (record b3)
      (_, answers) <- locateAll folder w1 [hashOf b3.hash]
      map (fmap (.block)) answers `shouldBe` [Right (Place 4 (start b1 + 8) b3.size)]
      void (pure b2)

-- | A layout of a node's files around a start after an unclean stop, for
-- 'restartSpec': the blocks that the past instance wrote after the last
-- flush, which the present one forgot, and the blocks that the present
-- one writes over them, each with its shape; the forgotten block that a
-- reader asks for, and how many new blocks the node wrote before.
data Layout = Layout
  { forgotten :: ![Shape],
    new :: ![Shape],
    written :: !Int,
    asked :: !Int,
    fileSize :: !Int
  }

-- | The bytes a made-up block adds to its coinbase, and the inputs of its
-- one other transaction, each of which spends a made-up coin
-- ('madeSpends'): the size of its record in the block file and in the
-- undo file.
data Shape = Shape !Int !Int

-- | A block of a shape on a parent, told from the others by a tag, with
-- its undo data.
madeBlock :: BlockHeader -> Word32 -> Shape -> (Block 'BtcRegTest, [[Utxo]])
madeBlock parent tag (Shape pad coins) =
  (Block header [coinbase, spend], [replicate coins madeCoin])
  where
    coinbase =
      Tx
        1
        [TxIn nullOutPoint (runPut (putBE tag)) finalSequence]
        [TxOut (Satoshi 5000000000) (B.replicate (pad + 1) 0x51)]
        []
        (LockTime 0)
    spend = Tx 1 [TxIn (made k) "" finalSequence | k <- [1 .. coins]] [TxOut (Satoshi 1) "\x51"] [] (LockTime 0)
    made k = OutPoint (TxHash (sha256 (runPut (putBE tag >> putBE (fromIntegral k :: Int64))) :: Hash256)) 0
    merkle = either (error "no merkle root") id (buildMerkleRoot [txHash coinbase, txHash spend])
    header = BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits tag

-- | The coin that each input of a made-up block spends.
madeCoin :: Utxo
madeCoin = Utxo {output = TxOut (Satoshi 1000) "\x51", height = 1, coinbase = False}

-- | The coins of made-up blocks, which spend outputs that no block made:
-- each is 'madeCoin'.
madeSpends :: Spends
madeSpends _ ops = pure (Just Spent {height = 1, coins = map (const (Just coin)) ops})
  where
    coin = Coin {output = madeCoin.output, made = Just (madeCoin.height, madeCoin.coinbase)}

-- | The watch of a folder of siblings ('writeSiblings'), and each sibling
-- with its places. Those that spend more outputs in common than the file has
-- undo records are told by their shape first, the others by their coins.
withSiblings ::
  Int ->
  [Int] ->
  (FilePath -> WatchFolder 'BtcRegTest -> Watch -> [(BlockHash, BlockFileVal)] -> IO a) ->
  IO a
withSiblings common spent action =
  withSystemTempDirectory "haskoin-store-watch-siblings-" $ \dir -> do
    made <- writeSiblings dir common spent
    folder <- orFailWith =<< openWatchFolder btcRegTest dir (dir </> "index")
    watch <- started folder
    action dir folder watch made

-- | Blocks of one parent with as many transactions, whose inputs have the
-- same shape: the checksum of each one's undo record fits every one of
-- them, and only the coins tell them.
siblingsSpec :: Spec
siblingsSpec = describe "blocks of one parent of the same shape" $ do
  it "each get their own undo record, not that of a stale sibling before it in the file" $
    -- the stale block spends the output of 1000 satoshis, the block of the
    -- chain that of 2000
    withSiblings 0 [0, 1] $ \_ folder watch made -> case made of
      [(_, stale), (hash, own)] -> do
        (_, answers) <- follow folder watch [hash]
        map (fmap (.undo)) answers `shouldBe` [Right own.undo]
        stale.undo `shouldNotBe` own.undo
      _ -> fail "not two siblings"
  it "are given the first of twin undo records, the same bytes" $
    withSiblings 8 [0, 0] $ \dir folder watch made -> case made of
      [(_, first), (hash, own)] -> do
        (_, answers) <- follow folder watch [hash]
        map (fmap (.undo)) answers `shouldBe` [Right first.undo]
        same <- (==) <$> traverse (undoBytesAt dir) first.undo <*> traverse (undoBytesAt dir) own.undo
        same `shouldBe` True
      _ -> fail "not two siblings"
  it "are told without the coins of the store when all the records that fit are the same bytes" $
    withSiblings 8 [0, 0] $ \_ folder watch made -> do
      let noSpends _ _ = fail "the store was asked for coins"
      (_, answers) <- followWith noSpends folder watch (map fst made)
      length [() | Right _ <- answers] `shouldBe` 2
  it "get their own record when a walk before saw only a stale sibling's" $
    onlyStale $
      \file bytes _ own -> B.writeFile file (B.take own.offset bytes)
  it "get their own record when a walk before saw another in its place" $
    onlyStale $ \file bytes stale own ->
      B.writeFile file . B.concat $
        [B.take (own.offset - 8) bytes, B.take (own.size + 40) (B.drop (stale.offset - 8) bytes)]
  it "are not given a sibling's record when the node started again since the last update" $
    withSiblings 8 [0, 1] $ \dir folder _ made -> case made of
      [_, (hash, BlockFileVal {undo = Just own})] -> do
        let file = dir </> fileName UndoFile own.file
        bytes <- B.readFile file
        B.writeFile file (B.take (own.offset - 8) bytes)
        watch <- (.watch) <$> (updated folder =<< started folder)
        reopen dir
        (_, answers) <- locateAll folder watch [hash]
        case answers of
          [Left (NoUndoYet _)] -> pure ()
          other -> expectationFailure ("not refused: " <> show other)
      _ -> fail "not two siblings"
  it "are not given a sibling's record when the node may have forgotten them" $
    withSiblings 8 [0, 1] $ \dir folder _ made -> case made of
      [_, (hash, BlockFileVal {undo = Just own})] -> do
        let file = dir </> fileName UndoFile own.file
        bytes <- B.readFile file
        B.writeFile file (B.take (own.offset - 8) bytes)
        watch <- started folder
        (_, answer) <- orFailWith =<< locate folder (folderSpends folder.blocks) watch MaybeForgotten Nothing hash
        case answer of
          Left (NoUndoYet _) -> pure ()
          other -> expectationFailure ("not refused: " <> show (fmap fst other))
      _ -> fail "not two siblings"
  it "each get an undo record of their own bytes, whatever their number, coins and order in the file" $
    conjoin [forAll drawn (ownUndo 8), forAll drawn (ownUndo 0)]
  -- the edges: all twins, as many siblings as can be, asked in the order
  -- of the file and against it, and twins beside one of their own
  it "each get an undo record of their own bytes, all twins, five, and twins beside another" $
    once . conjoin $
      map
        (ownUndo 8)
        [([0, 0, 0], [2, 1, 0]), ([0, 1, 2, 3, 0], [4, 3, 2, 1, 0]), ([3, 3], [0, 1]), ([1, 2, 1], [1, 0, 2])]
  where
    ownUndo common (spent, order) =
      ioProperty . withSiblings common spent $ \dir folder watch made -> do
        let asked = map (made !!) order
        (_, answers) <- follow folder watch (map fst asked)
        got <- forM answers $ \case
          Right l -> traverse (undoBytesAt dir) l.undo
          Left notYet -> fail (show notYet)
        own <- forM asked $ \(_, val) -> traverse (undoBytesAt dir) val.undo
        pure (counterexample (show (spent, order)) (got == own))
    -- the watch walks an undo file that is not yet as the node leaves it;
    -- the node then writes the block's own record, and the block is asked
    -- for with no update between
    onlyStale prepare = withSiblings 8 [0, 1] $ \dir folder _ made -> case made of
      [(_, BlockFileVal {undo = Just stale}), (hash, BlockFileVal {undo = Just own})] -> do
        let file = dir </> fileName UndoFile own.file
        bytes <- B.readFile file
        prepare file bytes stale own :: IO ()
        watch <- (.watch) <$> (updated folder =<< started folder)
        B.writeFile file bytes
        (_, answers) <- locateAll folder watch [hash]
        map (fmap (.undo)) answers `shouldBe` [Right (Just own)]
      _ -> fail "not two siblings with undo records"
    -- the output that each sibling spends, in the order of the file, and
    -- the order in which they are asked for
    drawn = do
      n <- choose (2, 5)
      spent <- vectorOf n (choose (0, 3))
      order <- shuffle [0 .. n - 1]
      pure (spent, order)

-- | The layout made with the test writer, as the node and the store go
-- through it: blocks flushed; blocks of the past instance
-- that the watch followed; a start of the node after an unclean stop,
-- which writes again from the end of the flushed blocks; 'written' new
-- blocks; a reader that asks for a forgotten block; the rest of the new
-- blocks. Then each new block, which the node has, asked for. The
-- answers, with the places where the writer put each new block.
restartAnswers ::
  (WatchFolder 'BtcRegTest -> Watch -> BlockHash -> IO (Watch, Either NotYet Located)) ->
  Layout ->
  IO [(Either NotYet Located, BlockFileVal)]
restartAnswers askForgotten layout =
  withSystemTempDirectory "haskoin-store-watch-restart-" $ \dir -> do
    writer <- newChainWriter btcRegTest dir layout.fileSize
    let genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
    _ <- writeRecords writer genesis Nothing
    (tip, _) <- writeShapes writer genesis.header 1000 (replicate 3 (Shape 0 1))
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    folder <- orFailWith =<< openWatchFolder btcRegTest dir (dir </> "index")
    watch0 <- started folder
    flushedEnd <- writerPlace writer
    -- the past instance: the watch follows its blocks as the store does
    (_, old) <- writeShapes writer tip 2000 layout.forgotten
    (w1, followed) <- followWith madeSpends folder watch0 (map fst old)
    map (fmap (.block)) followed `shouldBe` map (Right . (.block) . snd) old
    -- killed, and started again at its flush
    reopen dir
    rewindWriter writer flushedEnd
    u2 <- updated folder w1
    u2.change `shouldBe` Reopened
    let (first, rest) = splitAt layout.written layout.new
    (top, early) <- writeShapes writer tip 3000 first
    u3 <- updated folder u2.watch
    -- a reader asks for a block that the node forgot, whose leftover is
    -- still there
    (w4, _) <- askForgotten folder u3.watch (fst (old !! layout.asked))
    (_, late) <- writeShapes writer top 4000 rest
    let made = early <> late
    u5 <- updated folder w4
    (_, answers) <- lookAll madeSpends folder u5.watch (map fst made)
    pure (zip answers (map snd made))

-- | Each block looked for as the store looks for a block that the node
-- has ("Haskoin.Store.Node.Shared", @placeOf@): 'locate', again after an
-- update, and again after an update that walks again from the cursors
-- ('deepen').
lookAll :: Spends -> WatchFolder 'BtcRegTest -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
lookAll spends folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <- look w h >>= again id h >>= again deepen h
      go w' hs (answer : done)
    look w h = orFailWith =<< (fmap (fmap (fmap fst)) <$> locate folder spends w HeldByNode Nothing h)
    again change h = \case
      (w, Left _) -> updated folder (change w) >>= \u -> look u.watch h
      answered -> pure answered

-- | Blocks of these shapes written one on the other from a parent, with
-- tags from a number: the last header, and each hash with its places.
writeShapes :: ChainWriter -> BlockHeader -> Word32 -> [Shape] -> IO (BlockHeader, [(BlockHash, BlockFileVal)])
writeShapes writer parent from shapes = do
  (top, done) <- foldM step (parent, []) (zip [from ..] shapes)
  pure (top, reverse done)
  where
    step (p, done) (tag, shape) = do
      let (block, undo) = madeBlock p tag shape
      val <- writeRecords writer block (Just undo)
      pure (block.header, (headerHash block.header, val) : done)

-- | Each new block found where the writer put it, block and undo record.
foundWhereWritten :: [(Either NotYet Located, BlockFileVal)] -> Expectation
foundWhereWritten answers =
  [fmap (\l -> (l.block, l.undo)) a | (a, _) <- answers] `shouldBe` [Right (v.block, v.undo) | (_, v) <- answers]

restartSpec :: Spec
restartSpec = describe "a node started again over its leftovers" $ do
  let small = Shape 0 1
      layout =
        Layout {forgotten = replicate 6 small, new = replicate 4 small, written = 0, asked = 2, fileSize = 1000000}
      ask folder w h =
        orFailWith =<< (fmap (fmap (fmap fst)) <$> locate folder madeSpends w MaybeForgotten Nothing h)
  it "finds a new block written at the start of the leftovers, after a reader asked for a forgotten block" $
    foundWhereWritten =<< restartAnswers ask layout
  it "finds a new block written over a forgotten one in the middle of the leftovers" $
    foundWhereWritten =<< restartAnswers ask layout {written = 1, asked = 3}
  it "finds a new block that straddles two forgotten ones" $
    foundWhereWritten =<< restartAnswers ask layout {new = replicate 4 (Shape 60 1), asked = 4}
  it "finds the undo record of a new block written over forgotten undo records of another size" $
    foundWhereWritten
      =<< restartAnswers ask layout {forgotten = replicate 6 (Shape 0 8), new = replicate 4 (Shape 0 1), asked = 1}
  it "finds a new block written from the start of a later file, after a reader asked for a forgotten block there" $
    foundWhereWritten
      =<< restartAnswers
        ask
        layout {forgotten = replicate 12 small, new = replicate 10 small, asked = 10, fileSize = 2400}

replacedSpec :: Spec
replacedSpec = describe "a folder reindexed or replaced" $ do
  it "is watched without a file that the node removed since the folder was listed" $
    withWatched $ \dir folder -> do
      -- a link to nothing is listed, and is not there when it is opened
      forM_ ["blk00005.dat", "rev00005.dat"] $ \name -> createFileLink "removed" (dir </> name)
      watch <- started folder
      _ <- updated folder watch
      pure ()
  it "is refused when a file with durable records went since the folder was listed" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      (first, _) <- started folder >>= \watch -> follow folder watch hashes
      second <- (.watch) <$> updated folder first
      flush dir
      watch <- (.watch) <$> updated folder second
      removeFile (dir </> "blk00004.dat")
      createFileLink "removed" (dir </> "blk00004.dat")
      updateWatch folder watch >>= \case
        Left (FileShrank path 0 _) -> path `shouldBe` dir </> "blk00004.dat"
        other -> expectationFailure ("not refused: " <> either describeWatchFailure (const "no failure") other)
  it "is refused when its first file does not start with the genesis block" $
    withWatched $ \dir folder -> do
      renameFile (dir </> "blk00000.dat") (dir </> "spare")
      renameFile (dir </> "blk00001.dat") (dir </> "blk00000.dat")
      startWatch folder 0 >>= \case
        Left (GenesisDiffers _ _) -> pure ()
        other -> expectationFailure ("another first file was taken: " <> either describeWatchFailure (const "") other)
  it "is refused without its block index" $
    withWatched $ \_ folder -> do
      startWatch folder {index = "/nonexistent-index"} 0 >>= \case
        Left (IndexUnreadable _ _) -> pure ()
        other -> expectationFailure ("no index was taken: " <> either describeWatchFailure (const "") other)

-- | A first block file whose first record is a genesis block of each size
-- class, alone or followed by a block, masked or not. Every network has a
-- genesis block of its own size: 285 bytes on mainnet and regtest, 261 on
-- testnet4.
genesisSpec :: Spec
genesisSpec = describe "the first record of the first block file" $ do
  -- 292 and 293 bytes with the frame of 8: the edges of a window of 300
  forM_ [261, 284, 285, 300, 1000] $ \size ->
    forM_ [(False, False), (True, False), (False, True), (True, True)] $ \(followed, masked) ->
      it (printf "accepts a genesis block of %d bytes%s%s" size (alone followed) (maskedOr masked)) $ do
        let genesis = blockOfSize size Nothing
            next = blockOfSize 500 (Just genesis.header)
            records = genesis : [next | followed]
        withFirstFile masked genesis.header (foldMap (blockRecordBytes magic) records) $ \folder ->
          startWatch folder 0 >>= \case
            Right _ -> pure ()
            Left failure -> expectationFailure (describeWatchFailure failure)
  it "refuses a first record of another magic, and says which magic it read" $ do
    let genesis = blockOfSize 261 Nothing
    withFirstFile True genesis.header (blockRecordBytes 0x0b110907 genesis) $ \folder ->
      startWatch folder 0 >>= \case
        Left failure@(GenesisDiffers _ (MagicDiffers 0x0b110907 m))
          | m == magic ->
              describeWatchFailure failure `shouldSatisfy` T.isInfixOf "magic 0b110907" . T.pack
        other -> expectationFailure ("not refused for its magic: " <> either describeWatchFailure (const "") other)
  it "refuses a first block that is not the genesis block, and says which block it read" $ do
    let genesis = blockOfSize 261 Nothing
        other = blockOfSize 262 Nothing
    withFirstFile False genesis.header (blockRecordBytes magic other <> blockRecordBytes magic genesis) $ \folder ->
      startWatch folder 0 >>= \case
        Left failure@(GenesisDiffers _ (GenesisHashDiffers firstHash expected))
          | firstHash == headerHash other.header && expected == headerHash genesis.header ->
              describeWatchFailure failure `shouldSatisfy` T.isInfixOf (hex firstHash) . T.pack
        result ->
          expectationFailure ("not refused for its first block: " <> either describeWatchFailure (const "") result)
  where
    magic = fromMaybe (error "regtest has a magic") (diskMagic btcRegTest)
    alone followed = if followed then ", followed by another" else ", alone" :: String
    maskedOr masked = if masked then ", masked" else "" :: String

-- | A block of so many bytes, on a parent if given: one transaction, whose
-- input script is as long as it must be.
blockOfSize :: Int -> Maybe BlockHeader -> Block 'BtcRegTest
blockOfSize size parent =
  case [b | pad <- [0 .. size], let b = with pad, B.length (encode b) == size] of
    b : _ -> b
    [] -> error ("no block of " <> show size <> " bytes")
  where
    with pad =
      let tx = Tx 1 [TxIn nullOutPoint (B.replicate pad 0x51) finalSequence] [TxOut (Satoshi 0) ""] [] (LockTime 0)
          prev = maybe (BlockHash (sha256 ("none" :: B.ByteString))) headerHash parent
          header = BlockHeader 1 prev (buildMerkle tx) 1700000000 0x207fffff (fromIntegral size)
       in Block header [tx]
    buildMerkle tx = either (error "no merkle root") id (buildMerkleRoot [txHash tx])

-- | A blocks folder of a network whose genesis block has this header, with
-- these bytes as its first block file, masked by a key of @xor.dat@ or not
-- (a key of zeros, as Bitcoin Core makes for a folder that an older node
-- began), and a block index.
withFirstFile :: Bool -> BlockHeader -> B.ByteString -> (WatchFolder 'BtcRegTest -> IO a) -> IO a
withFirstFile masked genesis bytes action =
  withSystemTempDirectory "first-file" $ \dir -> do
    let key = B.pack [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
    k <- either fail pure (xorKey key)
    if masked
      then B.writeFile (dir </> "xor.dat") key >> B.writeFile (dir </> "blk00000.dat") (unmask k 0 bytes)
      else B.writeFile (dir </> "xor.dat") (B.replicate 8 0) >> B.writeFile (dir </> "blk00000.dat") bytes
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    opened <- openWatchFolderWith genesis btcRegTest dir (dir </> "index")
    folder <- either (fail . describeWatchFailure) pure opened
    action folder

-- | The hex of a block hash, as the regtest data has it.
hex :: BlockHash -> Text
hex = blockHashToHex

-- | The block file of the regtest data with this number.
blockFileOf :: NodeFiles -> Int -> NodeBlockFile
blockFileOf files number = case drop number files.blockFiles of
  f : _ -> f
  [] -> error ("no block file " <> show number)
