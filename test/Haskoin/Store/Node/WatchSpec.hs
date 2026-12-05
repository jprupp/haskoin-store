-- | The watch of a node's files ("Haskoin.Store.Node.Watch") on copies of
-- the regtest folder of Bitcoin Core (@test\/data\/regtest@), masked with
-- a key and spread over five files, with stale branches and the zeros
-- that the node reserves. The block index of the node is a folder made
-- here: a manifest and a log, whose size a test changes to stand for a
-- flush, and whose manifest it renames to stand for a start of the node.
-- What the real nodes do is in "Haskoin.Store.Node.WatchNodeSpec".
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
import Data.Serialize (encode)
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    Hash256,
    Network (..),
    OutPoint (OutPoint),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    buildMerkleRoot,
    headerHash,
    nullOutPoint,
    sha256,
    txHash,
  )
import Data.Either (isLeft, isRight)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash (..), blockHashToHex, hexToBlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (ChainWriter, newChainWriter, rewindWriter, writeRecords, writerPlace)
import Haskoin.Store.Integration.Spends (folderSpends, writeSiblings)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Watch
import Haskoin.Store.NodeFiles (GenesisMismatch (..), Place (..), blockRecordBytes, diskMagic, unmask, xorKey)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Settled.RegtestData
import System.Directory (createDirectory, removeFile, renameFile)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (choose, counterexample, elements, forAll, ioProperty, shuffle, vectorOf)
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
  settledSpec
  replacedSpec
  genesisSpec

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
follow folder = followWith (folderSpends folder.blocks) folder

-- | 'follow' with the coins of made-up blocks, or others.
followWith :: Spends -> WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
followWith spends folder watch hashes = do
  u <- updated folder watch
  locateAllWith spends folder u.watch hashes

-- | Each block located, without an update, with the coins of the blocks
-- of the files.
locateAll :: WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAll folder = locateAllWith (folderSpends folder.blocks) folder

-- | 'locateAll' with the coins of made-up blocks, or others.
locateAllWith :: Spends -> WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
locateAllWith spends folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <- orFailWith =<< locate folder spends w HeldByNode h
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
        hashes <- mainHashes
        watch <- started folder []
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
              Left (SpendsUnknown _ _) -> False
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
  it "make durable what was given before an update that a flush follows, and the files before the last left for good" $
    withWatched $ \dir folder -> do
      hashes <- allHashes
      watch <- started folder []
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
      watch <- started folder []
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
      watch <- started folder []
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
      watch <- started folder []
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
      watch <- started folder []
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
madeBlock :: BlockHeader -> Word32 -> Shape -> (Block, [[Utxo]])
madeBlock parent tag (Shape pad coins) =
  (Block header [coinbase, spend], [replicate coins madeCoin])
  where
    coinbase = Tx 1 [TxIn nullOutPoint (encode tag) maxBound] [TxOut 5000000000 (B.replicate (pad + 1) 0x51)] [] 0
    spend = Tx 1 [TxIn (made k) "" maxBound | k <- [1 .. coins]] [TxOut 1 "\x51"] [] 0
    made k = OutPoint (TxHash (sha256 (encode (tag, k)) :: Hash256)) 0
    merkle = either (error "no merkle root") id (buildMerkleRoot [txHash coinbase, txHash spend])
    header = BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits tag

-- | The coin that each input of a made-up block spends.
madeCoin :: Utxo
madeCoin = Utxo {output = TxOut 1000 "\x51", height = 1, coinbase = False}

-- | The coins of made-up blocks, which spend outputs that no block made:
-- each is 'madeCoin'.
madeSpends :: Spends
madeSpends _ ops = pure (Just Spent {height = 1, coins = map (const (Just coin)) ops})
  where
    coin = Coin {output = madeCoin.output, made = Just (madeCoin.height, madeCoin.coinbase)}

-- | The watch of a folder of siblings ('writeSiblings'), and each sibling
-- with its places.
withSiblings :: [Int] -> (FilePath -> WatchFolder -> Watch -> [(BlockHash, BlockFileVal)] -> IO a) -> IO a
withSiblings spent action =
  withSystemTempDirectory "haskoin-store-watch-siblings-" $ \dir -> do
    made <- writeSiblings dir spent
    folder <- orFailWith =<< openWatchFolder btcRegTest dir (dir </> "index")
    watch <- started folder []
    action dir folder watch made

-- | Blocks of one parent with as many transactions, whose inputs have the
-- same shape: the checksum of each one's undo record fits every one of
-- them, and only the coins tell them.
siblingsSpec :: Spec
siblingsSpec = describe "blocks of one parent of the same shape" $ do
  it "each get their own undo record, not that of a stale sibling before it in the file" $
    -- the stale block spends the output of 1000 satoshis, the block of the
    -- chain that of 2000
    withSiblings [0, 1] $ \_ folder watch made -> case made of
      [(_, stale), (hash, own)] -> do
        (_, answers) <- follow folder watch [hash]
        map (fmap (.undo)) answers `shouldBe` [Right own.undo]
        stale.undo `shouldNotBe` own.undo
      _ -> fail "not two siblings"
  it "are given the first of twin undo records, the same bytes" $
    withSiblings [0, 0] $ \dir folder watch made -> case made of
      [(_, first), (hash, own)] -> do
        (_, answers) <- follow folder watch [hash]
        map (fmap (.undo)) answers `shouldBe` [Right first.undo]
        same <- (==) <$> traverse (undoBytesAt dir) first.undo <*> traverse (undoBytesAt dir) own.undo
        same `shouldBe` True
      _ -> fail "not two siblings"
  modifyMaxSuccess (const 30) $
    it "each get an undo record of their own bytes, whatever their number, coins and order in the file" $
      forAll drawn $ \(spent, order) ->
        ioProperty . withSiblings spent $ \dir folder watch made -> do
          let asked = map (made !!) order
          (_, answers) <- follow folder watch (map fst asked)
          got <- forM answers $ \case
            Right l -> traverse (undoBytesAt dir) l.undo
            Left notYet -> fail (show notYet)
          own <- forM asked $ \(_, val) -> traverse (undoBytesAt dir) val.undo
          pure (counterexample (show (spent, order)) (got == own))
  where
    -- the output that each sibling spends, in the order of the file, and
    -- the order in which they are asked for
    drawn = do
      n <- choose (2, 5)
      spent <- vectorOf n (choose (0, 3))
      order <- shuffle [0 .. n - 1]
      pure (spent, order)

-- | The layout made with the test writer, as the node and the store go
-- through it: blocks flushed and settled; blocks of the past instance
-- that the watch followed; a start of the node after an unclean stop,
-- which writes again from the end of the flushed blocks; 'written' new
-- blocks; a reader that asks for a forgotten block; the rest of the new
-- blocks. Then each new block, which the node has, asked for. The
-- answers, with the places where the writer put each new block.
restartAnswers ::
  (WatchFolder -> Watch -> BlockHash -> IO (Watch, Either NotYet Located)) ->
  Layout ->
  IO [(Either NotYet Located, BlockFileVal)]
restartAnswers askForgotten layout =
  withSystemTempDirectory "haskoin-store-watch-restart-" $ \dir -> do
    writer <- newChainWriter btcRegTest dir layout.fileSize
    let genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
    _ <- writeRecords writer genesis Nothing
    (tip, settled) <- writeShapes writer genesis.header 1000 (replicate 3 (Shape 0 1))
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    folder <- orFailWith =<< openWatchFolder btcRegTest dir (dir </> "index")
    let (lastHash, lastVal) = last settled
    watch0 <- started folder [Settled {hash = lastHash, block = lastVal.block, undo = lastVal.undo}]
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
lookAll :: Spends -> WatchFolder -> Watch -> [BlockHash] -> IO (Watch, [Either NotYet Located])
lookAll spends folder watch hashes = go watch hashes []
  where
    go w [] done = pure (w, reverse done)
    go w (h : hs) done = do
      (w', answer) <- look w h >>= again id h >>= again deepen h
      go w' hs (answer : done)
    look w h = orFailWith =<< locate folder spends w HeldByNode h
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
      ask folder w h = orFailWith =<< locate folder madeSpends w MaybeForgotten h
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

-- | What the watch keeps of the files around the settled block: only
-- what the store can still ask for. The files of the regtest data hold
-- stale branches below and above the settled block; the writer puts a
-- block after the settled one before it in the file, as a node does when
-- the blocks of its first download come out of order, and a branch below
-- it.
settledSpec :: Spec
settledSpec = describe "the records around the settled block" $ do
  it "are not kept below it, and every block of the main chain above it is found where the node wrote it" $
    withWatched $ \dir folder -> do
      truth <- loadTruth
      undoBytes <- loadUndoBytes
      chain <- mainHashes
      let (low, high) = splitAt 121 chain
          settledHash = last low
          settled =
            Settled
              { hash = settledHash,
                block = truth.blocks Map.! settledHash,
                undo = Map.lookup settledHash truth.undo
              }
      watch <- started folder [settled]
      filter (`Map.member` watch.seen) low `shouldBe` []
      (_, answers) <- lookAll (folderSpends folder.blocks) folder watch high
      -- each block at its place, with an undo record of its bytes: the
      -- node's own, or that of a stale sibling of the same parent and the
      -- same undo data, which the node wrote first
      got <- forM answers $ \case
        Right l -> (,) l.block <$> traverse (undoBytesAt dir) l.undo
        Left notYet -> fail (show notYet)
      let wrong =
            [ height
            | (height, h, answer) <- zip3 [121 :: Int ..] high got,
              answer /= (truth.blocks Map.! h, Map.lookup h undoBytes)
            ]
      wrong `shouldBe` []
  it "keeps a block after it that lies before it in the file, and drops a branch below it" $
    withSystemTempDirectory "haskoin-store-watch-settled-" $ \dir -> do
      writer <- newChainWriter btcRegTest dir 1000000
      let genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
          small = Shape 0 1
      _ <- writeRecords writer genesis Nothing
      (fork, _) <- writeShapes writer genesis.header 100 (replicate 4 small)
      (parent, early) <- writeShapes writer fork 104 (replicate 4 small)
      -- a branch of two blocks from the fourth block, and the block after
      -- the settled one, without its undo record yet: it came early
      (_, branch) <- writeShapes writer fork 200 (replicate 2 small)
      let (settledBlock, settledUndo) = madeBlock parent 300 small
          (next, nextUndo) = madeBlock settledBlock.header 301 small
      _ <- writeRecords writer next Nothing
      settledVal <- writeRecords writer settledBlock (Just settledUndo)
      -- the node connects the settled block, then the next, and writes
      -- the next again, with its undo record
      nextVal <- writeRecords writer next (Just nextUndo)
      createDirectory (dir </> "index")
      B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
      B.writeFile (dir </> "index" </> "000003.log") "log"
      folder <- orFailWith =<< openWatchFolder btcRegTest dir (dir </> "index")
      let settledHash = headerHash settledBlock.header
      watch <- started folder [Settled {hash = settledHash, block = settledVal.block, undo = settledVal.undo}]
      Map.keys watch.seen `shouldBe` [headerHash next.header]
      filter (`Map.member` watch.seen) (settledHash : map fst (early <> branch)) `shouldBe` []
      (_, answer) <- orFailWith =<< locate folder madeSpends watch HeldByNode (headerHash next.header)
      -- the first copy, before the settled block, with the undo record
      -- written after the settled one's
      fmap (\l -> (l.block.offset < settledVal.block.offset, l.undo)) answer `shouldBe` Right (True, nextVal.undo)

replacedSpec :: Spec
replacedSpec = describe "a folder reindexed or replaced" $ do
  let settledOf truth hash = Settled {hash, block = truth.blocks Map.! hash, undo = Map.lookup hash truth.undo}
  it "is refused when its first file does not start with the genesis block" $
    withWatched $ \dir folder -> do
      renameFile (dir </> "blk00000.dat") (dir </> "spare")
      renameFile (dir </> "blk00001.dat") (dir </> "blk00000.dat")
      startWatch folder [] >>= \case
        Left (GenesisDiffers _ _) -> pure ()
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
-- | A first block file whose first record is a genesis block of each size
-- class, alone or followed by a block, masked or not. Every network has a
-- genesis block of its own size: 285 bytes on mainnet and regtest, 261 on
-- testnet4, which a check of a fixed number of bytes refused once it met
-- a part of the next record in them.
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
          startWatch folder [] >>= \case
            Right _ -> pure ()
            Left failure -> expectationFailure (describeWatchFailure failure)
  it "refuses a first record of another magic, and says which magic it read" $ do
    let genesis = blockOfSize 261 Nothing
    withFirstFile True genesis.header (blockRecordBytes 0x0b110907 genesis) $ \folder ->
      startWatch folder [] >>= \case
        Left failure@(GenesisDiffers _ (MagicDiffers 0x0b110907 m)) | m == magic ->
          describeWatchFailure failure `shouldSatisfy` T.isInfixOf "magic 0b110907" . T.pack
        other -> expectationFailure ("not refused for its magic: " <> either describeWatchFailure (const "") other)
  it "refuses a first block that is not the genesis block, and says which block it read" $ do
    let genesis = blockOfSize 261 Nothing
        other = blockOfSize 262 Nothing
    withFirstFile False genesis.header (blockRecordBytes magic other <> blockRecordBytes magic genesis) $ \folder ->
      startWatch folder [] >>= \case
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
blockOfSize :: Int -> Maybe BlockHeader -> Block
blockOfSize size parent =
  case [b | pad <- [0 .. size], let b = with pad, B.length (encode b) == size] of
    b : _ -> b
    [] -> error ("no block of " <> show size <> " bytes")
  where
    with pad =
      let tx = Tx 1 [TxIn nullOutPoint (B.replicate pad 0x51) maxBound] [TxOut 0 ""] [] 0
          prev = maybe (BlockHash (sha256 ("none" :: B.ByteString))) headerHash parent
          header = BlockHeader 1 prev (buildMerkle tx) 1700000000 0x207fffff (fromIntegral size)
       in Block header [tx]
    buildMerkle tx = either (error "no merkle root") id (buildMerkleRoot [txHash tx])

-- | A blocks folder of a network whose genesis block has this header, with
-- these bytes as its first block file, masked by a key of @xor.dat@ or not,
-- and a block index.
withFirstFile :: Bool -> BlockHeader -> B.ByteString -> (WatchFolder -> IO a) -> IO a
withFirstFile masked genesis bytes action =
  withSystemTempDirectory "first-file" $ \dir -> do
    let key = B.pack [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
    k <- either fail pure (xorKey key)
    if masked
      then B.writeFile (dir </> "xor.dat") key >> B.writeFile (dir </> "blk00000.dat") (unmask k 0 bytes)
      else B.writeFile (dir </> "blk00000.dat") bytes
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    let net = btcRegTest {genesisHeader = genesis}
    folder <- either (fail . describeWatchFailure) pure =<< openWatchFolder net dir (dir </> "index")
    action folder

hex :: BlockHash -> Text
hex = blockHashToHex

-- | The block file of the regtest data with this number.
blockFileOf :: NodeFiles -> Int -> NodeBlockFile
blockFileOf files number = case drop number files.blockFiles of
  f : _ -> f
  [] -> error ("no block file " <> show number)
