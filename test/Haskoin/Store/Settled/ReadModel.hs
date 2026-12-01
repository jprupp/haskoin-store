-- | A naive index of a chain, for the tests of the readers of the settled
-- files: every answer of "Haskoin.Store.Settled.Read" computed from the
-- blocks with maps, the way the store indexes a chain block by block
-- ("Haskoin.Store.Logic"), and nothing of the settled files.
module Haskoin.Store.Settled.ReadModel
  ( Model (..),
    ModelTx (..),
    modelOf,
    modelTxData,
    modelBalance,
    modelHistory,
    modelUnspent,
    pageAt,
  )
where

import Data.IntMap.Strict qualified as IntMap
import Data.List (sortBy, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin
  ( Address,
    Block (..),
    BlockHeader (..),
    BlockHeight,
    Network,
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    eitherToMaybe,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
  )
import Haskoin.Store.Settled.Read (unspentOrder)

-- | A transaction of the chain, with its place.
data ModelTx = ModelTx
  { ref :: !BlockRef,
    tx :: !Tx,
    timestamp :: !Word32
  }

-- | The naive index of a chain.
data Model = Model
  { network :: !Network,
    -- | each transaction by its id
    txs :: !(Map TxHash ModelTx),
    -- | every output made, by its outpoint, with its place
    outputs :: !(Map OutPoint (BlockRef, TxOut)),
    -- | the spender of every spent output
    spenders :: !(Map OutPoint Spender),
    -- | the transactions of each address
    history :: !(Map Address (Set TxRef))
  }

-- | The index of the blocks of a chain, with their heights, in order.
modelOf :: Network -> [(BlockHeight, Block)] -> Model
modelOf network blocks = foldl' add empty [(h, p, b, t) | (h, b) <- blocks, (p, t) <- zip [0 ..] b.txs]
  where
    empty = Model {network, txs = Map.empty, outputs = Map.empty, spenders = Map.empty, history = Map.empty}
    add m (height, position, block, tx) =
      let txid = txHash tx
          ref = BlockRef {height, position}
          made = Map.fromList [(OutPoint txid i, (ref, o)) | (i, o) <- zip [0 ..] tx.outputs]
          spends = if position == 0 then [] else
                [(input.outpoint, Spender {txid, index = i}) | (i, input) <- zip [0 ..] tx.inputs]
          outputs = Map.union made m.outputs
          addresses =
            mapMaybe (addressOf . (.script)) tx.outputs
              <> mapMaybe (\(o, _) -> Map.lookup o m.outputs >>= addressOf . (.script) . snd) spends
       in m
            { txs = Map.insert txid ModelTx {ref, tx, timestamp = block.header.timestamp} m.txs,
              outputs,
              spenders = Map.union (Map.fromList spends) m.spenders,
              history = foldl' (\hs a -> Map.insertWith Set.union a (Set.singleton TxRef {block = ref, txid}) hs)
                    m.history addresses
            }
    addressOf = eitherToMaybe . scriptToAddressBS network

-- | What the store keeps of a transaction.
modelTxData :: Model -> TxHash -> Maybe TxData
modelTxData m txid = do
  found <- Map.lookup txid m.txs
  let prevs
        | found.ref.position == 0 = IntMap.empty
        | otherwise =
            IntMap.fromList
              [ (i, Prev {script = o.script, value = o.value})
              | (i, input) <- zip [0 ..] found.tx.inputs,
                Just (_, o) <- [Map.lookup input.outpoint m.outputs]
              ]
      spenders = IntMap.fromList
            [(i, s) | i <- [0 .. length found.tx.outputs - 1], Just s <-
                  [Map.lookup (OutPoint txid (fromIntegral i)) m.spenders]]
  pure
    TxData
      { block = found.ref,
        tx = found.tx,
        prevs,
        deleted = False,
        rbf = False,
        timestamp = fromIntegral found.timestamp,
        spenders
      }

-- | The unspent outputs of an address, in the order of the store.
modelUnspent :: Model -> Address -> [Unspent]
modelUnspent m address =
  sortBy
    unspentOrder
    [ Unspent {block = ref, outpoint, value = o.value, script = o.script, address = Just address}
    | (outpoint, (ref, o)) <- Map.toList m.outputs,
      eitherToMaybe (scriptToAddressBS m.network o.script) == Just address,
      Map.notMember outpoint m.spenders
    ]

-- | The transactions of an address, newest first.
modelHistory :: Model -> Address -> [TxRef]
modelHistory m address = sortOn (\r -> Down (r.block, Down r.txid))
      (maybe [] Set.toList (Map.lookup address m.history))

-- | The balance of an address, or 'Nothing' for one that the chain never
-- paid.
modelBalance :: Model -> Address -> Maybe Balance
modelBalance m address = case Map.lookup address m.history of
  Nothing -> Nothing
  Just refs ->
    Just
      Balance
        { address,
          confirmed = sum [u.value | u <- unspent],
          unconfirmed = 0,
          utxo = fromIntegral (length unspent),
          txs = fromIntegral (Set.size refs),
          received =
            sum
              [ o.value
              | (_, (_, o)) <- Map.toList m.outputs,
                eitherToMaybe (scriptToAddressBS m.network o.script) == Just address
              ]
        }
  where
    unspent = modelUnspent m address

-- | The entries of a list, newest first, at or below a place, as a page of
-- the store starts.
pageAt :: (a -> BlockRef) -> Maybe BlockRef -> [a] -> [a]
pageAt place from = maybe id (\top -> dropWhile ((> top) . place)) from
