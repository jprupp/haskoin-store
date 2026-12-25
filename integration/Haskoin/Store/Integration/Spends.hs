-- |
-- Module      : Haskoin.Store.Integration.Spends
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The coins that a block spends, for the tests of the watch of a node's
-- files, which have no database of a store: from the blocks themselves,
-- as of the block's parent ("Haskoin.Store.Node.Spends"). An output
-- counts only if a block on the parent's chain made it, so that a block of
-- one branch is never told by the outputs of another, as the store's own
-- ("Haskoin.Store.Node.Spends") does.
--
-- It also writes the folder that the tests of that need: blocks of one
-- parent of the same shape, whose undo records all have a checksum that
-- fits each of them ('writeSiblings').
module Haskoin.Store.Integration.Spends
  ( folderSpends,
    writeSiblings,
  )
where

import Control.Monad (forM)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.Either (rights)
import Data.List (find)
import Data.Map.Lazy qualified as LazyMap
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    KnownChain,
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    buildMerkleRoot,
    headerHash,
    nullOutPoint,
    txHash,
  )
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), fileNumbers, withNodeFile)
import Haskoin.Store.Database.Types (BlockFileVal)
import Haskoin.Store.Integration.BlockWriter (newChainWriter, writeChainBlock)
import Haskoin.Store.Node.Watch (Coin (..), Spends, Spent (..))
import Haskoin.Store.NodeFiles (BlockRecord (..), blockRecords, readBlock, recordsUpTo)
import System.Directory (createDirectory)
import System.FilePath ((</>))

-- | The coins that a block spends, from these blocks: the outputs that a
-- block on the parent's chain made, the parent included. A parent that is
-- not among them has none. A block whose parent is not among them is at
-- height 0.
chainSpends :: [Block n] -> Spends
chainSpends blocks parent ops = pure $ do
  _ <- Map.lookup parent byHash
  let line = Set.fromList (ancestry parent)
      coin op = do
        (h, n, tx) <- find (\(h, _, _) -> Set.member h line) (Map.findWithDefault [] op.hash made)
        out <- listToMaybe (drop (fromIntegral op.index) tx.outputs)
        pure Coin {output = out, made = Just (heightOf h, n == (0 :: Int))}
  pure Spent {height = heightOf parent, coins = map coin ops}
  where
    byHash = Map.fromList [(headerHash b.header, b) | b <- blocks]
    made =
      Map.fromListWith
        (<>)
        [(txHash tx, [(headerHash b.header, n, tx)]) | b <- blocks, (n, tx) <- zip [0 ..] b.txs]
    ancestry h = case Map.lookup h byHash of
      Just b -> h : ancestry b.header.prev
      Nothing -> []
    -- lazy: each height is that of the parent, one more
    heights :: LazyMap.Map BlockHash Word32
    heights = LazyMap.map (\b -> maybe 0 (+ 1) (LazyMap.lookup b.header.prev heights)) byHash
    heightOf h = LazyMap.findWithDefault 0 h heights

-- | 'chainSpends' of every block in the block files of a folder, read
-- again at each call: a test writes blocks after it starts the watch.
folderSpends :: forall n. (KnownChain n) => BlockReader n -> Spends
folderSpends folder parent ops = do
  numbers <- fileNumbers folder BlockFile
  blocks <- concat <$> mapM blocksIn numbers
  chainSpends blocks parent ops
  where
    blocksIn :: Int -> IO [Block n]
    blocksIn number = withNodeFile folder BlockFile number $ \file -> do
      records <- recordsUpTo (blockRecords folder.magic folder.key number 0) file
      rights <$> mapM (\r -> readBlock folder.key file r.place (headerHash r.header)) records

-- | A folder of regtest block files, with a block index that never
-- changes, that holds the genesis block, a block that makes four outputs
-- of 1000, 2000, 3000 and 4000 satoshis, and as many more as asked, and
-- then blocks on that one, in
-- the order given, each with an undo record: one for each number, with a
-- transaction that spends the output of that number, and then all of those
-- asked for. Each is the block
-- and the undo record that the node writes when it connects it: blocks of
-- one parent that a node connected in turn, as in reorganisations between
-- them. Two blocks that spend the same output are twins: their undo
-- records are the same bytes. Gives each of these blocks, with its places.
writeSiblings :: FilePath -> Int -> [Int] -> IO [(BlockHash, BlockFileVal)]
writeSiblings dir common spent = do
  writer <- newChainWriter btcRegTest dir 1000000
  let genesis = Block btcRegTest.genesisHeader [btcRegTest.genesisTx]
      outputs = coinbase 1 [TxOut (Satoshi (1000 * k)) "\x51" | k <- [1 .. 4 + fromIntegral common]]
      funding = child genesis.header 1 outputs []
      sibling n coin =
        child
          funding.header
          (100 + n)
          (coinbase (100 + n) [TxOut (Satoshi 5000000000) "\x51"])
          [ Tx
              1
              [ TxIn (OutPoint (txHash outputs) (fromIntegral k)) "" (Sequence maxBound)
              | k <- coin : [4 .. 3 + common]
              ]
              [TxOut (Satoshi 1) "\x51"]
              []
              (LockTime 0)
          ]
  _ <- writeChainBlock writer 0 genesis
  _ <- writeChainBlock writer 1 funding
  made <- forM (zip [0 ..] spent) $ \(n, coin) -> do
    let b = sibling n coin
    (,) (headerHash b.header) <$> writeChainBlock writer 2 b
  createDirectory (dir </> "index")
  B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
  B.writeFile (dir </> "index" </> "000003.log") "log"
  pure made
  where
    -- a coinbase told from the others by a tag, its four bytes with the
    -- most significant first
    coinbase :: Word32 -> [TxOut] -> Tx 'BtcRegTest
    coinbase tag outs = Tx 1 [TxIn nullOutPoint (runPut (putBE tag)) (Sequence maxBound)] outs [] (LockTime 0)
    -- a block on a parent, with the tag of its coinbase as its nonce
    child parent tag cb txs =
      let merkle = either (error "no merkle root") id (buildMerkleRoot (map txHash (cb : txs)))
          header = BlockHeader 0x20000000 (headerHash parent) merkle (parent.timestamp + 600) parent.bits tag
       in Block header (cb : txs)
