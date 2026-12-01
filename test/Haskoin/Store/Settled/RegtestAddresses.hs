{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The addresses of the regtest chain, as the node's description of
-- its blocks gives them: for the tests of the address file.
--
-- This module uses nothing of the code under test but the type of an
-- address key. It reads the blocks of @chain.json@ in their order: the
-- transactions and the outputs are numbered as they come, an output is
-- spent when an input names it, and the node says which scripts have an
-- address. The key of a script is the one of
-- 'Haskoin.Store.Settled.Scan.RecordCases.keyOf'.
module Haskoin.Store.Settled.RegtestAddresses
  ( NodeAddress (..),
    nodeAddresses,
    addressOf,
    named,
  )
where

import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, textToAddr)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey)
import Haskoin.Store.Settled.Scan.RecordCases (keyOf)
import Haskoin.Network.Constants (btcRegTest)

-- | What blocks of the node say of an address.
data NodeAddress = NodeAddress
  { key :: AddressKey,
    -- | the address as the node writes it
    name :: String,
    -- | the sum of the amounts of the outputs that pay it, in satoshis
    received :: Word64,
    -- | Its outputs that no input spends, newest transaction first, and
    -- those of one transaction by rising position: the number of the
    -- transaction, the position of the output among the outputs of its
    -- block, and the amount.
    unspent :: [(Word32, Word32, Word64)],
    -- | The numbers of the transactions that pay it or spend from it,
    -- each once, newest first.
    history :: [Word32]
  }
  deriving (Eq, Show)

-- | The addresses of blocks that are a chain from its first block, by
-- rising key.
nodeAddresses :: [NodeBlock] -> [NodeAddress]
nodeAddresses nodes =
  [ NodeAddress
      { key,
        name,
        received = sum [amount | (_, _, amount, _) <- paid],
        unspent = sortOn (\(tx, position, _) -> (Down tx, position)) [(tx, position, amount) | (tx, position, amount, outpoint) <- paid, Set.notMember outpoint spent],
        history = Set.toDescList (Set.fromList ([tx | (tx, _, _, _) <- paid] <> Map.findWithDefault [] key spenders))
      }
  | (key, (name, paid)) <- Map.toAscList funded
  ]
  where
    txs = zip [0 ..] (concatMap (.transactions) nodes)
    -- The position of the first output of each transaction among the
    -- outputs of its block
    firstPositions = concat [init (scanl (+) 0 (map (length . (.outputs)) node.transactions)) | node <- nodes]
    -- Each output that the node gives an address: its key, its
    -- transaction, its position, its amount, and its name for an input
    outputs =
      [ (keyOf output.script, name, (number, fromIntegral (firstPosition + index), output.amount, (tx.txid, index)))
      | ((number, tx), firstPosition) <- zip txs firstPositions,
        (index, output) <- zip [0 :: Int ..] tx.outputs,
        Just name <- [output.address]
      ]
    funded = Map.fromListWith (\(name, new) (_, old) -> (name, old <> new)) [(key, (show name, [paid])) | (key, name, paid) <- outputs]
    keyOfOutput = Map.fromList [(outpoint, key) | (key, _, (_, _, _, outpoint)) <- outputs]
    inputs = [(number, (txid, vout)) | (number, tx) <- txs, NodeInput {txid = Just txid, vout = Just vout} <- tx.inputs]
    spent = Set.fromList (map snd inputs)
    spenders = Map.fromListWith (<>) [(key, [number]) | (number, outpoint) <- inputs, Just key <- [Map.lookup outpoint keyOfOutput]]

-- | An address of the chain, from the name that the node gives it.
addressOf :: NodeAddress -> Address
addressOf node = named (read node.name)

-- | An address of regtest from its name.
named :: String -> Address
named name = fromMaybe (error ("not an address of regtest: " <> name)) (textToAddr btcRegTest (T.pack name))
