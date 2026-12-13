-- |
-- Module      : Haskoin.Store.XPub.Steps
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What each recent block did to addresses: its \/step\/. The cache of
-- extended public keys makes the layer of a block from that of an earlier
-- block with it ("Haskoin.Store.XPub.Layer").
--
-- A step is a function of its block and of nothing else: the block before
-- it, and the addresses of the outputs that its transactions spend and
-- make, which are the addresses whose balances the import of the block
-- changes. So a step never changes, and a store keeps those that it read.
-- It reads the transactions of a block once, for the first request that
-- needs its step, and the requests that need it meanwhile wait for that
-- one read.
module Haskoin.Store.XPub.Steps
  ( Step (..),
    Steps,
    stepsKept,
    newSteps,
    stepOf,
    touchedAddresses,
    Base (..),
    baseOf,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (mapMaybe)
import Data.Sequence (Seq, ViewL (..), viewl, (|>))
import Data.Sequence qualified as Seq
import Data.Serialize (encode)
import Data.Word (Word32)
import Haskoin (Address, BlockHash, BlockHeader (..), Network, Tx (..), TxOut (..), eitherToMaybe, scriptToAddressBS)
import Haskoin.Store.Data (BlockData (..), Prev (..), TxData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.XPub.Layer (Written (..))

-- | What a block did to addresses.
data Step = Step
  { height :: !Word32,
    -- | the block before it
    prev :: !BlockHash,
    -- | the addresses whose balances it changed
    touched :: !(HashSet Address)
  }

-- | The steps that a store read, of at most a number of blocks: those asked
-- for last.
data Steps = Steps
  { most :: !Int,
    held :: !(MVar (HashMap BlockHash (MVar (Maybe Step)), Seq BlockHash))
  }

-- | Of how many blocks a store keeps the steps, which is also how far back
-- a layer may be for the layer of a block to be made from it. Past that,
-- the balances of the whole key are read again.
stepsKept :: Int
stepsKept = 16

-- | Steps that remember those of at most so many blocks, none yet.
newSteps :: Int -> IO Steps
newSteps most = Steps most <$> newMVar (HashMap.empty, Seq.empty)

-- | The step of a block, read from a view of the database that has the
-- block, or kept from an earlier read. 'Nothing' if the view does not
-- have the block.
stepOf :: Steps -> DatabaseReader -> BlockHash -> IO (Maybe Step)
stepOf s r h = do
  cell <- modifyMVar s.held $ \(cells, order) -> case HashMap.lookup h cells of
    Just cell -> return ((cells, order), cell)
    Nothing -> do
      cell <- newMVar Nothing
      return (trim (HashMap.insert h cell cells, order |> h), cell)
  -- held while the block is read, so that it is read once; a read that
  -- fails leaves the cell empty for the next one
  modifyMVar cell $ \case
    Just step -> return (Just step, Just step)
    Nothing -> (\step -> (step, step)) <$> readStep r h
  where
    trim (cells, order)
      | Seq.length order > s.most,
        old :< rest <- viewl order =
          trim (HashMap.delete old cells, rest)
      | otherwise = (cells, order)

readStep :: DatabaseReader -> BlockHash -> IO (Maybe Step)
readStep r h =
  Q.getBlock r h >>= \case
    Nothing -> return Nothing
    Just b -> do
      found <- Q.getManyTxData r b.txs
      tds <- forM (zip b.txs found) $ \case
        (_, Just td) -> return td
        (th, Nothing) -> fail ("A transaction of a block that the database does not have: " <> show th)
      let touched = HashSet.fromList (concatMap (touchedAddresses r.net) tds)
      return (Just Step {height = b.height, prev = b.header.prev, touched})

-- | The addresses that a transaction touches: those of the outputs that it
-- spends and of the outputs that it makes, an output counting only when its
-- script has an address on the network. The addresses that the database
-- indexes the transaction under, and whose balances its import changes.
touchedAddresses :: Network -> TxData -> [Address]
touchedAddresses net td =
  mapMaybe (address . (.script)) (IntMap.elems td.prevs)
    <> mapMaybe (address . (.script)) td.tx.outputs
  where
    address = eitherToMaybe . scriptToAddressBS net

-- | A block to make a layer from: one of those that the cache has a layer
-- of, with the addresses that the blocks after it touched, up to the block
-- of the layer to make.
data Base = Base
  { -- | its hash, as its 32 bytes
    block :: !ByteString,
    touched :: !(HashSet Address)
  }

-- | Of the blocks that the cache has a layer of, the nearest one that is
-- before a block in its chain, as a view of the database at that block has
-- the chain, and at most as far back as the steps that the store keeps.
-- 'Nothing' if there is none: the layers are of blocks too far back, or of
-- another chain. It reads the steps of the blocks on the way, and none if
-- no block of the list can be reached.
baseOf :: Steps -> DatabaseReader -> BlockHash -> Word32 -> [Written] -> IO (Maybe Base)
baseOf s r tip height written
  | null near = return Nothing
  | otherwise = go tip HashSet.empty
  where
    near = [w | w <- written, w.height < height, height - w.height <= fromIntegral s.most]
    lowest = minimum (map (.height) near)
    go h touched =
      stepOf s r h >>= \case
        Nothing -> return Nothing
        Just step
          | step.height <= lowest -> return Nothing
          | otherwise ->
              let block = encode step.prev
                  reached = HashSet.union touched step.touched
               in if any (\w -> w.block == block && w.height + 1 == step.height) near
                    then return (Just Base {block, touched = reached})
                    else go step.prev reached
