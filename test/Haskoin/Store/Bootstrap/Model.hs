-- | The model that the tests of the bootstrap compare with: the blocks of
-- the best chain of a folder, decoded with haskoin-core, and the coins
-- after a block by a replay of the blocks in order with a map.
module Haskoin.Store.Bootstrap.Model
  ( Coin,
    chainOf,
    undoPlacesOf,
    plantUndo,
    copyFolder,
    fromCopy,
    replay,
    commitmentOf,
    coinsOfDb,
    tokensOfDb,
  )
where

import Control.Monad (filterM, foldM, forM, unless)
import Data.List (isPrefixOf)
import Haskoin.Store.Bootstrap (Event, Failure, HandOver, Settings (..), Source (..), bootstrap)
import Data.Bifunctor (first)
import Data.Maybe (mapMaybe)
import Data.Serialize qualified as S
import System.Directory (copyFile, createDirectoryIfMissing, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadWriteMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import Text.Printf (printf)
import Haskoin.Store.Settled.Kernel.Scan (unmask)
import Haskoin.Validation.Common (Utxo (..))
import Data.ByteString qualified as B
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Database.RocksDB.Query (matchingAsListCF)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    TxHash,
    BlockHeight,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    commitmentToHex,
    txHash,
  )
import Haskoin.Store.Bootstrap.Coins (isCoin)
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    catOutCF,
    catTxCF,
    holderCF,
    unspentCF,
    withLayeredReader,
  )
import Haskoin.Store.Database.Types
  ( CatOutKey (..),
    CatTxKey (..),
    HolderKey (..),
    OutVal,
    TokBalVal,
    UnspentKey (..),
    UnspentVal (..),
  )
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    Survey (..),
    openBlocksFolder,
    readUndo,
    surveyFolder,
    withNodeFile,
  )
import Haskoin.Store.NodeFiles (Place (..), checkUndo, decodeUndo, readBlock, undoBytes, undoChecksum)
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlocks)
import Haskoin.Validation.UtxoHash (addRawCoin, emptyUtxoHash, utxoCommitment)

-- | A coin of the model: amount, script, height, position in its block.
type Coin = (Integer, B.ByteString, BlockHeight, Int)

-- | The blocks of the best chain of a folder, decoded, lowest first.
chainOf :: Network -> FilePath -> IO [(BlockHeight, Block)]
chainOf net path = do
  folder <- openBlocksFolder net path
  survey <- either (fail . show) pure =<< surveyFolder 2 folder
  forM (chainBlocks (bestChain survey.tree survey.pairing)) $ \b -> do
    block <-
      withNodeFile folder BlockFile b.block.place.file $ \file ->
        readBlock folder.key file b.block.place b.block.hash
    either fail (pure . (,) b.block.height) block

-- | Where the undo data of each block of the best chain of a folder is.
undoPlacesOf :: Network -> FilePath -> IO [(BlockHeight, Place)]
undoPlacesOf net path = do
  folder <- openBlocksFolder net path
  survey <- either (fail . show) pure =<< surveyFolder 2 folder
  pure [(b.block.height, place) | b <- chainBlocks (bestChain survey.tree survey.pairing), Just place <- [b.undo]]

-- | A copy of the files of a folder, in a new folder: not of its folders.
copyFolder :: FilePath -> FilePath -> IO ()
copyFolder from to = do
  createDirectoryIfMissing True to
  names <- filterM (doesFileExist . (from </>)) =<< listDirectory from
  mapM_ (\name -> copyFile (from </> name) (to </> name)) names

-- | A bootstrap from a copy of the files of a node's folder, made in the
-- folder of the store's block files when it is not there yet, as files of
-- the store's own ('OwnFiles'). A bootstrap reads only the folder of a
-- running node in place, and asks it to flush; a static copy of a folder,
-- which has no node, is given to the store as files of its own, as the
-- take of the files of a node did before the bootstrap read them in
-- place.
fromCopy :: FilePath -> Settings -> (Event -> IO ()) -> IO (Either Failure HandOver)
fromCopy node settings tell = do
  there <- doesFileExist (settings.blocksDir </> "blk00000.dat")
  unless there $ do
    names <- filter taken <$> listDirectory node
    createDirectoryIfMissing True settings.blocksDir
    mapM_ (\name -> copyFile (node </> name) (settings.blocksDir </> name)) names
  bootstrap settings {source = OwnFiles} tell
  where
    taken name = name == "xor.dat" || any (`isPrefixOf` name) ["blk", "rev"]

-- | Plants a false undo record in a folder: the record of the highest
-- block, at this height at most, whose first spent output can be changed
-- by the function into a record of the same length. The record is
-- written with a right checksum, as a node that lies would write it.
-- Gives the height of that block and the id of its first transaction
-- after the coinbase, whose first input the record now lies about.
plantUndo :: Network -> FilePath -> BlockHeight -> (Utxo -> Utxo) -> IO (BlockHeight, TxHash)
plantUndo net path limit change = do
  folder <- openBlocksFolder net path
  blocks <- chainOf net path
  places <- undoPlacesOf net path
  let candidates = reverse [(h, place, block) | (h, place) <- places, h <= limit, (h', block) <- blocks, h' == h]
      attempt (h, place, block) = do
        record <- readUndo folder place
        pure $ case (checkUndo block.header.prev record >>= first show . decodeUndo net, drop 1 block.txs) of
          (Right ((coin : coins) : rest), spender : _)
            | B.length changed == place.size ->
                Just (h, place, changed <> S.encode (undoChecksum block.header.prev changed), txHash spender)
            where
              changed = undoBytes ((change coin : coins) : rest)
          _ -> Nothing
  found <- mapMaybe id <$> mapM attempt candidates
  case found of
    [] -> fail "no undo record to plant a false one in"
    (h, place, bytes, spender) : _ -> do
      -- the mask is its own inverse
      let masked = unmask folder.key place.offset bytes
      withBinaryFile (path </> printf "rev%05d.dat" place.file) ReadWriteMode $ \file -> do
        hSeek file AbsoluteSeek (fromIntegral place.offset)
        B.hPut file masked
      pure (h, spender)

-- | The coins after the block of a height, by a replay of the blocks in
-- order with a map: what the bootstrap must find with no order at all.
replay :: Network -> BlockHeight -> [(BlockHeight, Block)] -> Either String (Map OutPoint Coin)
replay net end blocks = foldM connect Map.empty [b | b@(h, _) <- blocks, h >= 1, h <= end]
  where
    -- On Bitcoin a transaction spends outputs made before it. On Bitcoin
    -- Cash the transactions of a block are in the order of their ids, so
    -- one can spend an output of a later one: all are made first.
    connect coins (height, block) = case net.chain of
      Bitcoin -> foldM (\cs t -> make height t <$> spends cs t) coins (zip [0 ..] block.txs)
      BitcoinCash -> foldM spends (foldl (flip (make height)) coins (zip [0 ..] block.txs)) (zip [0 ..] block.txs)
    spends coins (position, tx) = if position == (0 :: Int) then Right coins else foldM spend coins tx.inputs
    make height (position, tx) coins = foldl (made height position (txHash tx)) coins (zip [0 ..] tx.outputs)
    spend coins input
      | Map.member input.outpoint coins = Right (Map.delete input.outpoint coins)
      | otherwise = Left ("a missing output is spent: " <> show input.outpoint)
    made height position txid coins (index, out)
      | isCoin net out.script =
          Map.insert (OutPoint txid index) (toInteger out.value, out.script, height, position) coins
      | otherwise = coins

-- | The commitment of the coins of a model, as the node prints it.
commitmentOf :: Network -> Map OutPoint Coin -> Text
commitmentOf net coins = commitmentToHex (utxoCommitment (Map.foldlWithKey' add (emptyUtxoHash net) coins))
  where
    add h op (value, script, height, position) = addRawCoin op (fromInteger value) script height (position == 0) h

-- | The coins of the database of a store.
coinsOfDb :: Network -> FilePath -> IO [(OutPoint, Coin)]
coinsOfDb net dir =
  withLayeredReader net 20 20 dir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader -> do
    entries <- matchingAsListCF reader.db (unspentCF reader.db) UnspentKeyB :: IO [(UnspentKey, UnspentVal)]
    pure
      [ (op, (toInteger v.value, v.script, height, fromIntegral position))
      | (UnspentKey op, v) <- entries,
        BlockRef {height, position} <- [v.block]
      ]


-- | What the token indexes of a database hold of one category: its
-- holders with their tokens, and the counts of its transactions and of its
-- unspent outputs.
tokensOfDb :: Network -> FilePath -> TxHash -> IO ([(HolderKey, TokBalVal)], Int, Int)
tokensOfDb net dir c =
  withLayeredReader net 20 20 dir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader -> do
    holders <- matchingAsListCF reader.db (holderCF reader.db) (HolderKeyC c)
    txs <- matchingAsListCF reader.db (catTxCF reader.db) (CatTxKeyC c) :: IO [(CatTxKey, ())]
    outputs <- matchingAsListCF reader.db (catOutCF reader.db) (CatOutKeyC c) :: IO [(CatOutKey, OutVal)]
    pure (holders, length txs, length outputs)
