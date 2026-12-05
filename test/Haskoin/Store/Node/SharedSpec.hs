-- | The watch of a node's files as a store that shares them holds it
-- ("Haskoin.Store.Node.Shared"), on copies of the regtest folder of
-- Bitcoin Core (@test\/data\/regtest@), with a block index made here as in
-- "Haskoin.Store.Node.WatchSpec": a block read where the node wrote it,
-- the bytes that are not the block, an undo record whose checksum fails,
-- what a recorded place is to the watch before and after a start of the
-- node, durability for the fold, and what stops the follower. The store
-- following real nodes is in "Haskoin.Store.SharedNodeSpec".
module Haskoin.Store.Node.SharedSpec (spec) where

import Control.Concurrent.MVar (readMVar)
import Control.Exception (Exception (..), finally, try)
import Control.Monad (filterM, forM, forM_)
import Data.ByteString qualified as B
import Data.Either (isLeft)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Serialize (decode, encode)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (Block (..), BlockHash, Network (..), btcRegTest, headerHash, hexToBlockHash)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader, readBlockBytes)
import Haskoin.Store.Bootstrap (Confirmed (..), HandOver (..), encodeHandOver, handOverPath)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.BlockIndex (blockFileOps, getRawBlock)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Reader qualified as Reader
import Haskoin.Store.Histories (openLayered)
import Haskoin.Store.Integration.Spends (folderSpends, writeSiblings)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Database.RocksDB.Query (writeBatch)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Follower (StopKind (..), StopWitness (..), filesStopKind, walkDue)
import Haskoin.Store.Manager.Files (startShared)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Node.Shared
import Haskoin.Store.Node.Watch
  ( Located (..),
    NotYet (..),
    PlaceProblem (..),
    StampChange (..),
    Watch (..),
    WatchFailure (..),
    WatchFolder (..),
    describeWatchFailure,
    openWatchFolder,
  )
import Haskoin.Store.NodeFiles (GenesisMismatch (..), Place (..))
import Haskoin.Store.Settled.RegtestData
import Data.Time (addUTCTime)
import System.Directory (createDirectory, getModificationTime, listDirectory, renameFile, setModificationTime)
import System.FilePath ((</>))
import Test.Hspec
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
          located <- either (fail . show) return =<< placeOf shared 0 h
          maybe (fail "no undo record") return located.undo
        changeByte (dir </> printf "rev%05d.dat" undo.file) (undo.offset + 3)
        withSharedIn dir $ \shared ->
          fetchBlock shared 0 Nothing h >>= \case
            NotInFiles (NoUndoYet _) -> return ()
            other -> expectationFailure ("a broken undo record was taken: " <> T.unpack (describeFetched h other))
  describe "startShared" $
    it "starts at the end block of a bootstrap not taken over yet, and keeps no record below it" $
      withFolder $ \dir -> do
        let end = chain !! 120
            below = take 121 chain
        val <- withSharedIn dir (`valIn` end)
        reader <- either (fail . displayException) return =<< openNodeReader btcRegTest dir
        flip finally (closeBlockReader reader) . withSystemTempDirectory "haskoin-store-start-" $ \out -> do
          let settledDir = out </> "settled"
              files = SharedFolder {blocks = dir, index = dir </> "index"}
              handOver =
                HandOver
                  { network = btcRegTest.name,
                    height = 120,
                    hash = end,
                    confirmed = Unconfirmed,
                    coins = 0,
                    amount = 0,
                    txCount = 0,
                    outputCount = 0
                  }
          createDirectory settledDir
          B.writeFile (handOverPath settledDir) (encodeHandOver handOver)
          openLayered btcRegTest (out </> "db") $ \db0 -> do
            let db = db0 {Reader.blockFiles = Just reader}
            -- what the bootstrap leaves: the places of its blocks, and no
            -- settled block until the store takes over
            writeBatch db.db [blockFileOps db.db end val]
            Q.getSettled db `shouldReturn` Nothing
            -- without the hand-over, every record of every file
            fromStart <- heldBy =<< startShared btcRegTest files Nothing db
            length (filter (`elem` fromStart) below) `shouldBe` 121
            handed <- heldBy =<< startShared btcRegTest files (Just settledDir) db
            filter (`elem` handed) below `shouldBe` []
  describe "a raw block read through the database" $
    it "is never other bytes: a place that holds another block asks where the block is, or gives nothing" $
      withShared $ \_ shared -> do
        let h = chain !! 120
            other = chain !! 121
        right <- either (fail . show) return =<< placeOf shared 0 h
        wrong <- either (fail . show) return =<< placeOf shared 0 other
        let val l = BlockFileVal {block = l.block, undo = l.undo}
        expected <- readBlockBytes shared.reader right.block
        withSystemTempDirectory "haskoin-store-raw-" $ \out ->
          openLayered btcRegTest out $ \db0 -> do
            let db :: DatabaseReader
                db = db0 {Reader.blockFiles = Just shared.reader}
            writeBatch db.db [blockFileOps db.db h (val wrong)]
            asked <- newIORef (0 :: Int)
            -- nobody to ask: the block is not in the files
            getRawBlock db h `shouldReturn` Nothing
            -- the follower finds it at its place
            writeIORef db.relocate (\_ -> modifyIORef' asked (+ 1) >> return (Just (val right)))
            getRawBlock db h `shouldReturn` expected
            readIORef asked `shouldReturn` 1
            -- a follower that is wrong too: still nothing
            writeIORef db.relocate (\_ -> return (Just (val wrong)))
            getRawBlock db h `shouldReturn` Nothing
            -- the place recorded right: read at once, nobody asked
            writeBatch db.db [blockFileOps db.db h (val right)]
            writeIORef db.relocate (\_ -> fail "asked for a block at its place")
            getRawBlock db h `shouldReturn` expected
        expected `shouldSatisfy` isJust
  describe "checkBytes" $ do
    blocks <- runIO (mapM (fmap (decode . snd) . loadBlockAt) [1, 2, 120])
    it "takes the bytes of the block of the hash, and only those" $
      case blocks of
        [Right one, Right two, Right many] -> do
          let hashOfBlock b = headerHash b.header
          forM_ [one, two, many] $ \b ->
            (headerHash . (.header) <$> checkBytes (hashOfBlock b) (Just (encode b))) `shouldBe` Right (hashOfBlock b)
          checkBytes (hashOfBlock one) (Just (encode two)) `shouldSatisfy` isLeft
          checkBytes (hashOfBlock one) Nothing `shouldSatisfy` isLeft
          checkBytes (hashOfBlock one) (Just "not a block") `shouldBe` Left "are no block"
          -- the header of a block with the transactions of another, or
          -- with one more
          checkBytes (hashOfBlock one) (Just (encode one {txs = two.txs})) `shouldBe` Left merkleWords
          checkBytes (hashOfBlock many) (Just (encode many {txs = many.txs <> two.txs})) `shouldBe` Left merkleWords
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
        -- past instance of the node, and the block is looked for
        checkRecorded shared 0 h (Just val) `shouldReturn` Lost NotWritten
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
    -- at a start of the store, nothing is vouched, and each block of the
    -- tip layer is looked for again
    let checkedIn spent action =
          withSystemTempDirectory "haskoin-store-shared-siblings-" $ \dir -> do
            made <- writeSiblings dir spent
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
  describe "isDurable and settleWhere" $ do
    it "make a block foldable once an update followed it, the node flushed and the places were checked" $
      withShared $ \dir shared -> do
        vals <- mapM (valIn shared) chain
        durables shared vals `shouldReturn` 0
        -- an update; no flush yet
        refresh shared `shouldReturn` Unchanged
        durables shared vals `shouldReturn` 0
        flush dir
        refresh shared `shouldReturn` Flushed
        -- none until the places of the tip layer are checked
        durables shared vals `shouldReturn` 0
        since <- startsSeen shared
        markChecked shared since
        durables shared vals `shouldReturn` length chain
        -- a start of the node seen during a check: the check does not count
        reopen dir
        refresh shared `shouldReturn` Reopened
        markChecked shared since
        isChecked shared `shouldReturn` False
    it "forget the blocks that the walks saw and the settled files hold" $
      withShared $ \_ shared -> do
        _ <- refresh shared
        let seenCount = Map.size . (.seen) <$> readMVar shared.watch
        walked <- seenCount
        settleWhere shared (return . (`elem` take 100 chain))
        seenCount `shouldReturn` (walked - 100)
    it "never makes durable a block of an instance of the node that stopped, until it is read again" $
      withShared $ \dir shared -> do
        vals <- mapM (valIn shared) chain
        _ <- refresh shared
        reopen dir
        refresh shared `shouldReturn` Reopened
        flush dir
        refresh shared `shouldReturn` Flushed
        markChecked shared =<< startsSeen shared
        durables shared vals `shouldReturn` 0
        again <- mapM (valIn shared) chain
        again `shouldBe` vals
        _ <- refresh shared
        flush dir
        _ <- refresh shared
        durables shared again `shouldReturn` length chain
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
  describe "a failure of the watch" $ do
    it "stops the follower for good when the folder was replaced or cut, and until a walk when unread" $ do
      let h = chain !! 0
      let replaced =
            [ GenesisDiffers "f" (FirstRecordShort 0),
              SettledMoved h ChecksumWrong,
              DurableMoved h ChecksumWrong,
              FileShrank "f" 0 9
            ]
      map filesStopKind replaced `shouldBe` replicate 4 Lasting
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

-- | The blocks that the watch of shared files holds.
heldBy :: Shared -> IO [BlockHash]
heldBy shared = Map.keys . (.seen) <$> readMVar shared.watch

-- | The shared files of a folder, from no settled block.
withSharedIn :: FilePath -> (Shared -> IO a) -> IO a
withSharedIn dir action = do
  folder <- either (fail . describeWatchFailure) return =<< openWatchFolder btcRegTest dir (dir </> "index")
  reader <- either (fail . displayException) return =<< openNodeReader btcRegTest dir
  shared <- either (fail . describeWatchFailure) return =<< openShared folder reader (folderSpends folder.blocks) []
  action shared `finally` closeBlockReader reader

-- | The shared files of a new copy of the regtest folder.
withShared :: (FilePath -> Shared -> IO a) -> IO a
withShared action = withFolder $ \dir -> withSharedIn dir (action dir)

-- | Where the node wrote a block and its undo record, as the database
-- records them: a block that the node has, in its instance of the last
-- update.
valIn :: Shared -> BlockHash -> IO BlockFileVal
valIn shared h = do
  since <- startsSeen shared
  either (fail . show) (\l -> return BlockFileVal {block = l.block, undo = l.undo}) =<< placeOf shared since h

-- | What a flush of the node does to its block index: its log grows.
flush :: FilePath -> IO ()
flush dir = B.appendFile (dir </> "index" </> "000003.log") "+"

-- | What a start of the node does to its block index: a new manifest.
reopen :: FilePath -> IO ()
reopen dir = do
  renameFile (dir </> "index" </> "MANIFEST-000002") (dir </> "index" </> "MANIFEST-000004")
  flush dir

-- | How many of the places recorded are durable.
durables :: Shared -> [BlockFileVal] -> IO Int
durables shared vals = length <$> filterM (isDurable shared) vals

-- | The names and the bytes of the files of a folder, its block index
-- apart.
snapshot :: FilePath -> IO [(FilePath, B.ByteString)]
snapshot dir = do
  names <- sort . filter (/= "index") <$> listDirectory dir
  forM names $ \n -> (n,) <$> B.readFile (dir </> n)
