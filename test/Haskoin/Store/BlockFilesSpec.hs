module Haskoin.Store.BlockFilesSpec (spec) where

import Control.Concurrent.Async (forConcurrently_, withAsync, wait)
import Control.Concurrent.STM (atomically, modifyTVar', newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (throwIO)
import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.ByteString qualified as B
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (catMaybes, isJust, isNothing)
import Data.Word (Word32)
import Database.RocksDB.Query (retrieve)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    ChainFamily (..),
    Network (..),
    VarInt (..),
    bchRegTest,
    btcRegTest,
    headerHash,
  )
import Haskoin.Store.BlockFiles
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock, openStoreBlockFiles)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (FileInfoKey (..), LastFileKey (..))
import Haskoin.Store.Histories
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Util.Arbitrary.Block (arbitraryBlock)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTxOut)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.NodeFiles
  ( BlockRecord (..),
    End (..),
    Place (..),
    UndoRecord (..),
    Walk (..),
    blockRecords,
    bytesFile,
    diskMagic,
    noXorKey,
    readBlock,
    undoBytes,
    undoRecords,
    xorKey,
  )
import System.Directory
  ( Permissions (..),
    doesFileExist,
    getFileSize,
    getModificationTime,
    getPermissions,
    listDirectory,
    removeFile,
    setPermissions,
  )
import System.FilePath ((</>))
import System.IO (IOMode (..), hSetFileSize, withFile)
import Test.Hspec
import Test.QuickCheck (Gen, chooseInt, elements, generate, listOf1, resize, suchThat, vectorOf)

-- | A folder whose files roll after a few small blocks, so that the tests
-- see many files.
small :: Network -> FilePath -> BlockFilesConfig
small net dir = (blockFilesConfig net dir) {maxFileSize = 6000, blockChunk = 1024, undoChunk = 512}

-- | Some blocks and the undo data of each, at random.
blocksWithUndo :: Network -> Int -> IO [(Block, [[Utxo]])]
blocksWithUndo net n = generate . vectorOf n $ do
  -- a block has a coinbase at least
  b <- resize 4 (arbitraryBlock net) `suchThat` (not . null . (.txs))
  undo <- forM (drop 1 b.txs) $ \_ -> resize 3 (listOf1 coin)
  return (b, undo)
  where
    coin :: Gen Utxo
    coin = do
      o <- arbitraryTxOut net
      h <- chooseInt (1, 800000)
      cb <- elements [False, True]
      return Utxo {output = o, height = fromIntegral h, coinbase = cb}

-- | What the database would hold after these writes.
commit :: Committed -> [Written] -> Committed
commit = foldl' step
  where
    step c w = Committed {lastFile = max c.lastFile w.lastFile, infos = foldl' put c.infos w.changed}
    put m (n, i) = IntMap.insert n i m

-- | Open a folder, or fail with why not.
open :: BlockFilesConfig -> Maybe Committed -> IO (BlockFiles, [Repair])
open cfg c = openBlockFiles cfg c >>= either throwIO return

-- | Append a block with its undo data and sync, as an import does: the
-- places of its records and the writes for the database.
store :: BlockFiles -> Word32 -> (Block, [[Utxo]]) -> IO (Place, Place, [Written])
store bf h (b, undo) = do
  wb <- appendBlock bf h (fromIntegral b.header.timestamp) b
  wu <- appendUndo bf wb.place.file b.header.prev undo
  syncBlockFiles bf
  return (wb.place, wu.place, [wb, wu])

-- | Whether a block read from a place is the block, by its bytes, without
-- printing either.
holds :: BlockReader -> Place -> Block -> IO Bool
holds bf p b = (== Just (runPutS (serialize b))) <$> readBlockBytes bf p

holdsUndo :: BlockReader -> Place -> BlockHash -> [[Utxo]] -> IO Bool
holdsUndo bf p parent undo = (== Right (undoBytes undo)) <$> readUndoData bf p parent

-- | A function on what an action gives, when it gives something.
(<$$>) :: (a -> b) -> IO (Either e a) -> IO (Either e b)
f <$$> action = fmap f <$> action

empty :: Committed
empty = Committed 0 IntMap.empty

spec :: Spec
spec = describe "the block files" $ do
  forM_ [btcRegTest, bchRegTest] $ \net -> describe net.name $ do
    it "give back each block and its undo data, after they roll and after they are opened again" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
        blocks <- blocksWithUndo net 60
        (bf, repairs) <- open cfg Nothing
        repairs `shouldBe` []
        stored <- forM (zip [1 ..] blocks) $ \(h, bu) -> (,) bu <$> store bf h bu
        let committed = commit empty (concatMap (\(_, (_, _, w)) -> w) stored)
            check f = forM_ stored $ \((b, undo), (pb, pu, _)) -> do
              f `holds'` (pb, b)
              holdsUndo (ownReader f) pu b.header.prev undo `shouldReturn` True
            holds' f (p, b) = holds (ownReader f) p b `shouldReturn` True
        committed.lastFile `shouldSatisfy` (> 3)
        check bf
        closeBlockFiles bf
        (bf', repairs') <- open cfg (Just committed)
        repairs' `shouldBe` []
        check bf'
        closeBlockFiles bf'

    it "roll as the nodes do, and every file walks as the nodes' files do" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
            magic = maybe (error "No disk magic") id (diskMagic net)
        blocks <- blocksWithUndo net 60
        (bf, _) <- open cfg Nothing
        stored <- forM (zip [1 ..] blocks) $ \(h, bu) -> store bf h bu
        let committed = commit empty (concatMap (\(_, _, w) -> w) stored)
        key <-
          if net.chain == btcRegTest.chain
            then either fail return . xorKey =<< B.readFile (cfg.folder </> "xor.dat")
            else return noXorKey
        unless (net.chain == btcRegTest.chain) $
          doesFileExist (cfg.folder </> "xor.dat") `shouldReturn` False
        forM_ [0 .. committed.lastFile] $ \n -> do
          let info = committed.infos IntMap.! n
              mine' = [(pb, pu) | (pb, pu, _) <- stored, pb.file == n]
          blk <- B.readFile (cfg.folder </> fileName BlockKind n)
          rev <- B.readFile (cfg.folder </> fileName UndoKind n)
          Right bw <- blockRecords magic key n 0 (bytesFile blk)
          Right uw <- undoRecords magic key n 0 (bytesFile rev)
          map (\r -> r.place) bw.records `shouldBe` map fst mine'
          map (\r -> r.place) uw.records `shouldBe` map snd mine'
          fromIntegral info.blocks `shouldBe` length mine'
          if n < committed.lastFile
            then do
              -- a file that was left is cut to its records
              (B.length blk, B.length rev) `shouldBe` (fromIntegral info.size, fromIntegral info.undoSize)
              bw.end `shouldBe` FileEnd
              -- it was left for a block that would have made it too large
              forM_ (take 1 [pb | (pb, _, _) <- stored, pb.file == n + 1]) $ \next ->
                fromIntegral info.size + next.size + 8 `shouldSatisfy` (>= cfg.maxFileSize)
            else do
              -- the current one has space reserved after its records, in
              -- chunks, of zeros that are not masked
              B.length blk `mod` cfg.blockChunk `shouldBe` 0
              B.length rev `mod` cfg.undoChunk `shouldBe` 0
              let used = fromIntegral info.size
              bw.end `shouldBe` (if B.length blk > used then Reserved used else FileEnd)
          -- the reader of haskoin-core reads each block
          forM_ (zip mine' [b | ((b, _), (pb, _, _)) <- zip blocks stored, pb.file == n]) $ \((pb, _), b) ->
            either (const False) ((== headerHash b.header) . headerHash . (.header))
              <$> readBlock key (bytesFile blk) pb (headerHash b.header)
              `shouldReturn` True

    it "put a block larger than a file alone into an empty file" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = (small net (dir </> "blocks")) {maxFileSize = 300}
        blocks <- blocksWithUndo net 5
        (bf, _) <- open cfg Nothing
        stored <- forM (zip [1 ..] blocks) $ \(h, bu) -> store bf h bu
        map (\(pb, _, _) -> pb.file) stored `shouldBe` [0 .. 4]
        forM_ (zip blocks stored) $ \((b, _), (pb, _, _)) -> holds (ownReader bf) pb b `shouldReturn` True

    it "are read by many readers while one writer appends" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
        blocks <- blocksWithUndo net 200
        (bf, _) <- open cfg Nothing
        published <- newTVarIO []
        done <- newTVarIO False
        let writer = do
              forM_ (zip [1 ..] blocks) $ \(h, bu@(b, undo)) -> do
                (pb, pu, _) <- store bf h bu
                -- named only once synced, as the database names them
                atomically (modifyTVar' published ((pb, pu, b, undo) :))
              atomically (writeTVar done True)
            reader k = do
              -- each turn waits for a block more, or for the end: a loop of
              -- reads alone allocates nothing, so GHC cannot stop it, and
              -- eight of them held every capability from the writer and the
              -- collector on a server of four cores
              let go seen = do
                    (ps, finished) <- atomically $ do
                      ps <- readTVar published
                      finished <- readTVar done
                      when (length ps == seen && not finished) retry
                      return (ps, finished)
                    bad <- fmap or . forM (take 20 (drop (k * 3) ps)) $ \(pb, pu, b, undo) -> do
                      okb <- holds (ownReader bf) pb b
                      oku <- holdsUndo (ownReader bf) pu b.header.prev undo
                      return (not (okb && oku))
                    when bad (fail "a reader read what was not written")
                    unless finished (go (length ps))
              go (0 :: Int)
        withAsync writer $ \w -> do
          forConcurrently_ [0 .. 7] reader
          wait w

    describe "after a crash" $ do
      let crashed name harm = it name $
            withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
              let cfg = small net (dir </> "blocks")
              blocks <- blocksWithUndo net 40
              (bf, _) <- open cfg Nothing
              let (kept, lost) = splitAt 25 blocks
              stored <- forM (zip [1 ..] kept) $ \(h, bu) -> store bf h bu
              let committed = commit empty (concatMap (\(_, _, w) -> w) stored)
              harm cfg bf committed (zip [26 ..] lost)
              -- the store stops without closing anything
              (bf', repairs) <- open cfg (Just committed)
              -- what the database names is all there
              forM_ (zip kept stored) $ \((b, undo), (pb, pu, _)) -> do
                holds (ownReader bf') pb b `shouldReturn` True
                holdsUndo (ownReader bf') pu b.header.prev undo `shouldReturn` True
              -- the files end where the database says
              forM_ [0 .. committed.lastFile] $ \n -> do
                let info = committed.infos IntMap.! n
                getFileSize (cfg.folder </> fileName BlockKind n) `shouldReturn` fromIntegral info.size
                undoThere <- doesFileExist (cfg.folder </> fileName UndoKind n)
                when undoThere $
                  getFileSize (cfg.folder </> fileName UndoKind n) `shouldReturn` fromIntegral info.undoSize
              names <- listDirectory cfg.folder
              length [() | nm <- names, take 3 nm `elem` ["blk", "rev"]]
                `shouldSatisfy` (<= 2 * (committed.lastFile + 1))
              -- and the next block goes right after
              (b, undo) : _ <- return blocks
              (pb, pu, w) <- store bf' 99 (b, undo)
              holds (ownReader bf') pb b `shouldReturn` True
              holdsUndo (ownReader bf') pu b.header.prev undo `shouldReturn` True
              let later = commit committed w
              closeBlockFiles bf'
              (bf'', again) <- open cfg (Just later)
              again `shouldBe` []
              holds (ownReader bf'') pb b `shouldReturn` True
              -- and it said what it repaired
              repairs `shouldSatisfy` (not . null)
      crashed "drop a block whose batch never reached the database, with its undo record" $ \_ bf _ lost ->
        forM_ (take 1 lost) $ \(h, bu) -> store bf h bu
      crashed "drop a block written without its undo record" $ \_ bf _ lost ->
        forM_ (take 1 lost) $ \(h, (b, _)) -> appendBlock bf h 0 b >> syncBlockFiles bf
      crashed "drop a record cut short" $ \cfg bf c lost -> do
        forM_ (take 1 lost) $ \(h, (b, _)) -> appendBlock bf h 0 b
        let info = c.infos IntMap.! c.lastFile
        withFile (cfg.folder </> fileName BlockKind c.lastFile) ReadWriteMode $ \hdl ->
          hSetFileSize hdl (fromIntegral info.size + 20)
      crashed "remove the files of a roll whose batch never reached the database" $ \_ bf _ lost ->
        -- enough blocks to roll at least once
        forM_ lost $ \(h, bu) -> store bf h bu

    it "repair a file shorter than the database says, and say which" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
        blocks <- blocksWithUndo net 10
        (bf, _) <- open cfg Nothing
        stored <- forM (zip [1 ..] blocks) $ \(h, bu) -> store bf h bu
        let committed = commit empty (concatMap (\(_, _, w) -> w) stored)
            n = committed.lastFile
            inLast = [pb | (pb, _, _) <- stored, pb.file == n]
            cut = (last inLast).offset + 10
        withFile (cfg.folder </> fileName BlockKind n) ReadWriteMode $ \hdl -> hSetFileSize hdl (fromIntegral cut)
        (bf', repairs) <- open cfg (Just committed)
        let end = (last inLast).offset - 8
        repairs `shouldBe` [Shortened BlockKind n end]
        getFileSize (cfg.folder </> fileName BlockKind n) `shouldReturn` fromIntegral end
        forM_ (zip blocks stored) $ \((b, _), (pb, _, _)) ->
          when (pb /= last inLast) (holds (ownReader bf') pb b `shouldReturn` True)

    it "are read where a node keeps them, and nothing in the folder changes" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
        blocks <- blocksWithUndo net 30
        (bf, _) <- open cfg Nothing
        stored <- forM (zip [1 ..] blocks) $ \(h, bu) -> store bf h bu
        closeBlockFiles bf
        -- a folder of the node that the store may only read
        names <- listDirectory cfg.folder
        let paths = map (cfg.folder </>) names
            look = forM paths $ \path -> (,,) path <$> B.readFile path <*> getModificationTime path
        earlier <- look
        forM_ paths $ \path -> getPermissions path >>= setPermissions path . \perms -> perms {writable = False}
        getPermissions cfg.folder >>= setPermissions cfg.folder . \perms -> perms {writable = False}
        reader <- openNodeReader net cfg.folder >>= either throwIO return
        forM_ (zip blocks stored) $ \((b, undo), (pb, pu, _)) -> do
          holds reader pb b `shouldReturn` True
          holdsUndo reader pu b.header.prev undo `shouldReturn` True
        closeBlockReader reader
        later <- look
        listDirectory cfg.folder `shouldReturn` names
        -- the bytes and the times of the files, not the blocks themselves
        map (\(path, bytes, time) -> (path, B.length bytes, time)) later
          `shouldBe` map (\(path, bytes, time) -> (path, B.length bytes, time)) earlier
        and (zipWith (\(_, a, _) (_, b, _) -> a == b) earlier later) `shouldBe` True
        getPermissions cfg.folder >>= setPermissions cfg.folder . \perms -> perms {writable = True}

    it "refuse a node's folder that is gone, and on Bitcoin one without its key" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
        blocks <- blocksWithUndo net 2
        (bf, _) <- open cfg Nothing
        mapM_ (\(h, bu) -> store bf h bu) (zip [1 ..] blocks)
        closeBlockFiles bf
        (const () <$$> openNodeReader net (dir </> "elsewhere"))
          `shouldReturn` Left (FolderMissing (dir </> "elsewhere"))
        case net.chain of
          Bitcoin -> do
            removeFile (cfg.folder </> "xor.dat")
            (const () <$$> openNodeReader net cfg.folder) `shouldReturn` Left (KeyMissing cfg.folder)
          BitcoinCash -> (const () <$$> openNodeReader net cfg.folder) `shouldReturn` Right ()

    it "refuse a folder with files for a new database, and a folder that is gone" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let cfg = small net (dir </> "blocks")
        blocks <- blocksWithUndo net 2
        (bf, _) <- open cfg Nothing
        stored <- forM (zip [1 ..] blocks) $ \(h, bu) -> store bf h bu
        closeBlockFiles bf
        (fmap (const ()) <$> openBlockFiles cfg Nothing) `shouldReturn` Left (FolderNotEmpty cfg.folder)
        let committed = commit empty (concatMap (\(_, _, w) -> w) stored)
            gone = cfg {folder = dir </> "elsewhere"}
        (fmap (const ()) <$> openBlockFiles gone (Just committed)) `shouldReturn` Left (FolderMissing gone.folder)

  describe "in the store" $ do
    it "hold every block that the store imports, the same after a reorganisation, and drop what a file lost" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let net = btcRegTest
            cfg = small net (dir </> "blocks")
            withFiles :: (DatabaseReader -> IO a) -> IO a
            withFiles k = openLayered net (dir </> "db") $ \db0 ->
              openStoreBlockFiles (\_ -> return ()) cfg db0 >>= k
        hashes <- withFiles $ \db -> do
          startChain db
          hs <- replicateM 30 (mine db [])
          -- a reorganisation: the reverted block stays in the files, and
          -- is not written again when it comes back
          sizes <- listSizes cfg
          revert db
          getBlockFileVal db (last hs) >>= (`shouldSatisfy` isJust)
          _ <- mine db []
          listSizes cfg `shouldReturn` sizes
          checkAll db
          mapM_ (maybe (return ()) closeStoreBlocks . (.blockFiles)) [db]
          return hs
        -- a file loses its end: the blocks past it are dropped from the
        -- index, and served from the database
        (lastFile, Just info) <- openLayered net (dir </> "db") $ \db -> do
          Just n <- retrieve db.db LastFileKey
          (,) n <$> (retrieve db.db (FileInfoKey n) :: IO (Maybe FileInfo))
        let path = cfg.folder </> fileName BlockKind (fromIntegral (lastFile :: Word32))
        withFile path ReadWriteMode $ \hdl -> hSetFileSize hdl (fromIntegral (info.size `div` 2))
        withFiles $ \db -> do
          missing <- fmap (filter id) . forM hashes $ \h -> isNothing <$> getRawBlock db h
          missing `shouldSatisfy` (not . null)
          checkAll db
  where
    listSizes cfg = do
      names <- listDirectory cfg.folder
      forM names $ \nm -> (,) nm <$> getFileSize (cfg.folder </> nm)
    -- every block of the database that the files hold has the bytes that
    -- the database gives, as the raw routes made them before the files
    checkAll db = do
      Just best <- Q.getBestBlock db
      let go h = do
            Just bd <- Q.getBlock db h
            getRawBlock db h >>= \case
              Nothing -> return ()
              Just bytes -> do
                txs <- Q.getManyTxBytes db bd.txs
                let old =
                      runPutS (serialize bd.header)
                        <> runPutS (serialize (VarInt (fromIntegral (length bd.txs))))
                        <> B.concat (catMaybes txs)
                (bytes == old) `shouldBe` True
            when (bd.height > 0) (go bd.header.prev)
      go best
