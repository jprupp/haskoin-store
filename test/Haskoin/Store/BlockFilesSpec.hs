module Haskoin.Store.BlockFilesSpec (spec) where

import Control.Concurrent.Async (forConcurrently_)
import Control.Exception (throwIO)
import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.Bits (complement, xor)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.Either (isLeft, isRight)
import Data.Maybe (catMaybes, isJust)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    ChainFamily (..),
    KnownChain,
    KnownNetwork,
    Network,
    SomeNetwork (..),
    VarInt (..),
    bchRegTest,
    btcRegTest,
    headerHash,
  )
import Haskoin.Store.BlockFiles
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Histories
import Haskoin.Store.Integration.BlockWriter (newChainWriter, writeRecords)
import Haskoin.Store.Integration.NodeFilesWriter (undoBytes)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles (File (..), Place (..), unmask, xorKey)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Util.Arbitrary.Block (arbitraryBlock)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTxOut)
import System.Directory
  ( Permissions (..),
    createFileLink,
    getModificationTime,
    getPermissions,
    listDirectory,
    removeFile,
    renameFile,
    setPermissions,
  )
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import Test.Hspec
import Test.QuickCheck (Gen, chooseInt, elements, generate, listOf1, resize, suchThat, vectorOf)

-- | Some blocks and the undo data of each, at random.
blocksWithUndo :: (KnownNetwork n) => Network n -> Int -> IO [(Block n, [[Utxo]])]
blocksWithUndo net n = generate . vectorOf n $ do
  -- a block has a coinbase at least
  b <- resize 4 arbitraryBlock `suchThat` (not . null . (.txs))
  undo <- forM (drop 1 b.txs) $ \_ -> resize 3 (listOf1 coin)
  return (b, undo)
  where
    coin :: Gen Utxo
    coin = do
      o <- arbitraryTxOut net
      h <- chooseInt (1, 800000)
      cb <- elements [False, True]
      return Utxo {output = o, height = fromIntegral h, coinbase = cb}

-- | A folder of a made-up node, written as a node writes it, whose files
-- roll after a few small blocks so that the reader sees many files: the
-- places of the records of each block.
nodeFolder :: (KnownNetwork n) => Network n -> FilePath -> Int -> IO [((Block n, [[Utxo]]), BlockFileVal)]
nodeFolder net dir n = do
  blocks <- blocksWithUndo net n
  w <- newChainWriter net dir 6000
  forM blocks $ \bu@(b, undo) -> (,) bu <$> writeRecords w b (Just undo)

-- | Whether a block read from a place is the block, by its bytes, without
-- printing either.
holds :: (KnownChain n) => BlockReader n -> Place -> Block n -> IO Bool
holds bf p b = (== Just (encode b)) <$> readBlockBytes bf p

holdsUndo :: BlockReader n -> Place -> BlockHash -> [[Utxo]] -> IO Bool
holdsUndo bf p parent undo = (== Right (undoBytes undo)) <$> readUndoData bf p parent

-- | A function on what an action gives, when it gives something.
(<$$>) :: (a -> b) -> IO (Either e a) -> IO (Either e b)
f <$$> action = fmap f <$> action

-- | Every record of a folder is what was written there.
checkFolder :: (KnownChain n) => BlockReader n -> [((Block n, [[Utxo]]), BlockFileVal)] -> IO ()
checkFolder reader stored =
  forM_ stored $ \((b, undo), v) -> do
    holds reader v.block b `shouldReturn` True
    forM_ v.undo $ \pu -> holdsUndo reader pu b.header.prev undo `shouldReturn` True

spec :: Spec
spec = describe "the reader of a node's block files" $ do
  -- The reader differs between the chains in its key alone: a folder of
  -- Bitcoin has one, which masks the files, and one of Bitcoin Cash has
  -- none. What does not depend on the key runs on Bitcoin, where the reads
  -- are masked, which is the path of Bitcoin Cash and the unmasking.
  forM_ [SomeNetwork btcRegTest, SomeNetwork bchRegTest] $ \(SomeNetwork net) -> describe net.name $ do
    let onBitcoin = when (net.chain == Bitcoin)
    it "gives back each block and its undo data, across the files" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        stored <- nodeFolder net (dir </> "blocks") 60
        maximum [v.block.file | (_, v) <- stored] `shouldSatisfy` (> 3)
        reader <- openNodeReader net (dir </> "blocks") >>= either throwIO return
        checkFolder reader stored
        closeBlockReader reader

    onBitcoin $
      it "is read by many threads at once, which share its descriptors" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          stored <- nodeFolder net (dir </> "blocks") 200
          reader <- openNodeReader net (dir </> "blocks") >>= either throwIO return
          forConcurrently_ [0 .. 7 :: Int] $ \k ->
            forM_ (take 60 (drop (k * 17) stored)) $ \((b, undo), v) -> do
              okb <- holds reader v.block b
              oku <- maybe (return True) (\pu -> holdsUndo reader pu b.header.prev undo) v.undo
              unless (okb && oku) (fail "a reader read what was not written")
          closeBlockReader reader

    onBitcoin $
      it "reads where a node keeps them, and nothing in the folder changes" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          let folder = dir </> "blocks"
          stored <- nodeFolder net folder 30
          -- a folder of the node that the store may only read
          names <- listDirectory folder
          let paths = map (folder </>) names
              look = forM paths $ \path -> (,,) path <$> B.readFile path <*> getModificationTime path
          earlier <- look
          forM_ paths $ \path -> getPermissions path >>= setPermissions path . \perms -> perms {writable = False}
          getPermissions folder >>= setPermissions folder . \perms -> perms {writable = False}
          reader <- openNodeReader net folder >>= either throwIO return
          checkFolder reader stored
          closeBlockReader reader
          later <- look
          listDirectory folder `shouldReturn` names
          -- the bytes and the times of the files, not the blocks themselves
          map (\(path, bytes, time) -> (path, B.length bytes, time)) later
            `shouldBe` map (\(path, bytes, time) -> (path, B.length bytes, time)) earlier
          and (zipWith (\(_, a, _) (_, b, _) -> a == b) earlier later) `shouldBe` True
          getPermissions folder >>= setPermissions folder . \perms -> perms {writable = True}

    it "refuses a node's folder that is gone, and on Bitcoin one without its key" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let folder = dir </> "blocks"
        _ <- nodeFolder net folder 2
        (const () <$$> openNodeReader net (dir </> "elsewhere"))
          `shouldReturn` Left (FolderMissing (dir </> "elsewhere"))
        case net.chain of
          Bitcoin -> do
            removeFile (folder </> "xor.dat")
            (const () <$$> openNodeReader net folder) `shouldReturn` Left (KeyMissing folder)
          BitcoinCash -> (const () <$$> openNodeReader net folder) `shouldReturn` Right ()

    case net.chain of
      Bitcoin ->
        it "refuses a key that is not 8 bytes, and reads with the key that is there" $
          withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
            let folder = dir </> "blocks"
            stored <- nodeFolder net folder 20
            old <- either fail pure . xorKey =<< B.readFile (folder </> "xor.dat")
            B.writeFile (folder </> "xor.dat") "short"
            openNodeReader net folder >>= \case
              Left (BadKey why) -> why `shouldSatisfy` (\w -> take (length folder) w == folder)
              _ -> expectationFailure "a key of 5 bytes was taken"
            -- every file masked again with a key of our own, which the
            -- reader must take off
            let key = B.pack [0x5a, 0x01, 0xff, 0x80, 0x33, 0x00, 0x7e, 0xc4]
            ours <- either fail pure (xorKey key)
            names <- filter (/= "xor.dat") <$> listDirectory folder
            forM_ names $ \name -> do
              bytes <- B.readFile (folder </> name)
              B.writeFile (folder </> name) (unmask ours 0 (unmask old 0 bytes))
            B.writeFile (folder </> "xor.dat") key
            reader <- openNodeReader net folder >>= either throwIO return
            checkFolder reader stored
            closeBlockReader reader
      BitcoinCash ->
        it "ignores an xor.dat in the folder, of any size, and reads the files unmasked" $
          withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
            let folder = dir </> "blocks"
            stored <- nodeFolder net folder 20
            forM_ ["short", B.pack [0x5a, 0x01, 0xff, 0x80, 0x33, 0x00, 0x7e, 0xc4]] $ \key -> do
              B.writeFile (folder </> "xor.dat") key
              reader <- openNodeReader net folder >>= either throwIO return
              checkFolder reader stored
              closeBlockReader reader

    onBitcoin $
      it "gives nothing for a record that its file does not hold whole, however long" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          let folder = dir </> "blocks"
          stored <- nodeFolder net folder 20
          reader <- openNodeReader net folder >>= either throwIO return
          let ((b, _), v) = last stored
              path = folder </> fileName BlockFile v.block.file
          -- the node is still writing the last block: its file ends inside it
          bytes <- B.readFile path
          B.writeFile path (B.take (v.block.offset + v.block.size - 1) bytes)
          readBlockBytes reader v.block `shouldReturn` Nothing
          -- a place that a damaged index names, longer than any file: no
          -- memory is taken for it
          readBlockBytes reader (Place v.block.file v.block.offset (2 ^ (40 :: Int))) `shouldReturn` Nothing
          readBlockBytes reader (Place v.block.file (-1) v.block.size) `shouldReturn` Nothing
          readUndoBytes reader (Place v.block.file v.block.offset (2 ^ (40 :: Int))) `shouldReturn` Nothing
          -- the blocks before it are still read
          forM_ (init stored) $ \((b', _), v') -> holds reader v'.block b' `shouldReturn` True
          b `seq` closeBlockReader reader

    onBitcoin $
      it "refuses an undo record that its file does not hold whole, or whose checksum differs" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          let folder = dir </> "blocks"
          stored <- nodeFolder net folder 20
          reader <- openNodeReader net folder >>= either throwIO return
          let withUndo = [(b, u, undo) | ((b, undo), v) <- stored, Just u <- [v.undo]]
              (b1, u1, _) = withUndo !! 3
              (b2, u2, _) = last withUndo
              path place = folder </> fileName UndoFile place.file
          -- a byte of the undo data changed: the checksum differs
          bytes <- B.readFile (path u1)
          let at = u1.offset + u1.size `div` 2
          B.writeFile (path u1) $
            B.take at bytes <> B.singleton (complement (B.index bytes at)) <> B.drop (at + 1) bytes
          readUndoData reader u1 b1.header.prev >>= (`shouldSatisfy` isLeft)
          -- the right data, against another parent: the checksum differs too
          readUndoData reader u2 b1.header.prev >>= (`shouldSatisfy` isLeft)
          -- the file ends inside the checksum of the last record
          later <- B.readFile (path u2)
          B.writeFile (path u2) (B.take (u2.offset + u2.size + 31) later)
          readUndoData reader u2 b2.header.prev
            `shouldReturn` Left (fileName UndoFile u2.file <> " is not there, or ends inside the record")
          closeBlockReader reader

    onBitcoin $
      it "reads a record of a file that is not there as one that is not whole, until the file is there" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          let folder = dir </> "blocks"
          stored <- nodeFolder net folder 20
          reader <- openNodeReader net folder >>= either throwIO return
          let (b, v, undoAt) = last [(b', v', u) | ((b', _), v') <- stored, Just u <- [v'.undo]]
              files = [folder </> fileName kind v.block.file | kind <- [BlockFile, UndoFile]]
          forM_ files $ \path -> renameFile path (path <> ".gone")
          readBlockBytes reader v.block `shouldReturn` Nothing
          readUndoBytes reader undoAt `shouldReturn` Nothing
          readUndoData reader undoAt b.header.prev
            `shouldReturn` Left (fileName UndoFile undoAt.file <> " is not there, or ends inside the record")
          withListedFile reader BlockFile v.block.file (.size) `shouldReturn` Nothing
          withNodeFile reader BlockFile v.block.file (.size) `shouldThrow` isDoesNotExistError
          forM_ files $ \path -> renameFile (path <> ".gone") path
          holds reader v.block b `shouldReturn` True
          readUndoData reader undoAt b.header.prev >>= (`shouldSatisfy` isRight)
          closeBlockReader reader

    onBitcoin $
      it "throws when the system refuses to open a file that is there" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          let folder = dir </> "blocks"
          stored <- nodeFolder net folder 20
          reader <- openNodeReader net folder >>= either throwIO return
          let (_, v) = last stored
              name = fileName BlockFile v.block.file
              refused e = not (isDoesNotExistError e)
          -- a link to itself, which no user can open
          removeFile (folder </> name)
          createFileLink name (folder </> name)
          readBlockBytes reader v.block `shouldThrow` refused
          withListedFile reader BlockFile v.block.file (.size) `shouldThrow` refused
          closeBlockReader reader

    onBitcoin $
      it "walks a file as its name holds it now, masked, and lists the files of each kind" $
        withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
          let folder = dir </> "blocks"
          stored <- nodeFolder net folder 30
          reader <- openNodeReader net folder >>= either throwIO return
          let files = [0 .. maximum [v.block.file | (_, v) <- stored]]
          fileNumbers reader BlockFile `shouldReturn` files
          fileNumbers reader UndoFile `shouldReturn` files
          let ((b, _), v) = stored !! 0
              path = folder </> fileName BlockFile v.block.file
          -- a record read first keeps its file open
          holds reader v.block b `shouldReturn` True
          bytes <- B.readFile path
          withNodeFile reader BlockFile v.block.file (\file -> (,) <$> file.size <*> file.range 0 (B.length bytes))
            `shouldReturn` (B.length bytes, bytes)
          -- a file made again under the same name: the walk reads the new one
          let other = B.map (`xor` 0xff) bytes
          B.writeFile (path <> ".new") other
          renameFile (path <> ".new") path
          withNodeFile reader BlockFile v.block.file (\file -> file.range 0 (B.length other)) `shouldReturn` other
          closeBlockReader reader

  describe "in the store" $
    it "serves every block that the store imports from its places, the same after a reorganisation" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        let net = btcRegTest
            folder = dir </> "blocks"
        w <- newChainWriter net folder 6000
        openLayered net (dir </> "db") $ \db0 -> do
          reader <- openNodeReader net folder >>= either throwIO return
          let db = db0 {blockFiles = Just reader}
          startChainIn w db
          hs <- replicateM 30 (mineIn w db [])
          -- a reorganisation: the places of the reverted block stay, as
          -- the node's records stay in its files
          revert db
          getBlockFileVal db (last hs) >>= (`shouldSatisfy` isJust)
          getRawBlock db (last hs) >>= (`shouldSatisfy` isJust)
          _ <- mineIn w db []
          checkAll db
          closeBlockReader reader
  where
    -- every block of the database has in the files the bytes that its
    -- transactions are, each read at its own place
    checkAll db = do
      Just best <- Q.getBestBlock db
      let go h = do
            Just bd <- Q.getBlock db h
            getRawBlock db h >>= \case
              Nothing -> expectationFailure ("no raw block " <> show (headerHash bd.header))
              Just bytes -> do
                txs <- (chainRead db).getManyTxBytes bd.txs
                let old =
                      encode bd.header
                        <> encode (VarInt (fromIntegral (length bd.txs)))
                        <> B.concat (catMaybes txs)
                (bytes == old) `shouldBe` True
            when (bd.height > 0) (go bd.header.prev)
      go best
