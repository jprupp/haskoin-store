module Haskoin.Store.BlockFilesSpec (spec) where

import Control.Concurrent.Async (forConcurrently_)
import Control.Exception (throwIO)
import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.ByteString qualified as B
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Data.Maybe (catMaybes, isJust)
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
import Haskoin.Store.Database.BlockIndex (getBlockFileVal, getRawBlock)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Histories
import Haskoin.Store.Integration.BlockWriter (newChainWriter, writeRecords)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles (Place (..), undoBytes)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Util.Arbitrary.Block (arbitraryBlock)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTxOut)
import System.Directory
  ( Permissions (..),
    getModificationTime,
    getPermissions,
    listDirectory,
    removeFile,
    setPermissions,
  )
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck (Gen, chooseInt, elements, generate, listOf1, resize, suchThat, vectorOf)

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

-- | A folder of a made-up node, written as a node writes it, whose files
-- roll after a few small blocks so that the reader sees many files: the
-- places of the records of each block.
nodeFolder :: Network -> FilePath -> Int -> IO [((Block, [[Utxo]]), BlockFileVal)]
nodeFolder net dir n = do
  blocks <- blocksWithUndo net n
  w <- newChainWriter net dir 6000
  forM blocks $ \bu@(b, undo) -> (,) bu <$> writeRecords w b (Just undo)

-- | Whether a block read from a place is the block, by its bytes, without
-- printing either.
holds :: BlockReader -> Place -> Block -> IO Bool
holds bf p b = (== Just (runPutS (serialize b))) <$> readBlockBytes bf p

holdsUndo :: BlockReader -> Place -> BlockHash -> [[Utxo]] -> IO Bool
holdsUndo bf p parent undo = (== Right (undoBytes undo)) <$> readUndoData bf p parent

-- | A function on what an action gives, when it gives something.
(<$$>) :: (a -> b) -> IO (Either e a) -> IO (Either e b)
f <$$> action = fmap f <$> action

-- | Every record of a folder is what was written there.
checkFolder :: BlockReader -> [((Block, [[Utxo]]), BlockFileVal)] -> IO ()
checkFolder reader stored =
  forM_ stored $ \((b, undo), v) -> do
    holds reader v.block b `shouldReturn` True
    forM_ v.undo $ \pu -> holdsUndo reader pu b.header.prev undo `shouldReturn` True

spec :: Spec
spec = describe "the reader of a node's block files" $ do
  forM_ [btcRegTest, bchRegTest] $ \net -> describe net.name $ do
    it "gives back each block and its undo data, across the files" $
      withSystemTempDirectory "haskoin-store-blockfiles-" $ \dir -> do
        stored <- nodeFolder net (dir </> "blocks") 60
        maximum [v.block.file | (_, v) <- stored] `shouldSatisfy` (> 3)
        reader <- openNodeReader net (dir </> "blocks") >>= either throwIO return
        checkFolder reader stored
        closeBlockReader reader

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
    -- every block of the database has in the files the bytes that the
    -- database gives, as the raw routes made them before the files
    checkAll db = do
      Just best <- Q.getBestBlock db
      let go h = do
            Just bd <- Q.getBlock db h
            getRawBlock db h >>= \case
              Nothing -> expectationFailure ("no raw block " <> show (headerHash bd.header))
              Just bytes -> do
                txs <- Q.getManyTxBytes db bd.txs
                let old =
                      runPutS (serialize bd.header)
                        <> runPutS (serialize (VarInt (fromIntegral (length bd.txs))))
                        <> B.concat (catMaybes txs)
                (bytes == old) `shouldBe` True
            when (bd.height > 0) (go bd.header.prev)
      go best
