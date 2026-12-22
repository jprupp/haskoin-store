-- | Regtest blocks for tests. Their headers carry valid proof of work, so
-- they pass the store's import.
module Haskoin.Store.TestBlocks
  ( nextBlock,
    coinbaseTx,
    script,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    BlockHeight,
    LockTime (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    buildMerkleRoot,
    headerHash,
    nullOutPoint,
    txHash,
  )
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.Integration.Work (mineHeader)

-- | The next block, 600 seconds after its parent, with a coinbase in front
-- of the given transactions.
nextBlock :: BlockHeight -> BlockHeader -> [Tx n] -> (Block n, BlockNode)
nextBlock height parent txs =
  (Block header all_txs, BlockNode header (height + 1) 0)
  where
    prev = headerHash parent
    all_txs = coinbaseTx (height + 1) : txs
    -- The list always holds the coinbase, so the root cannot fail for an
    -- empty block.
    merkle = either error id (buildMerkleRoot (map txHash all_txs))
    candidate = BlockHeader 0x20000000 prev merkle (parent.timestamp + 600) parent.bits
    -- Regtest accepts about half of all hashes, so the nonce search is short.
    header = mineHeader candidate

-- | Coinbase of the block at this height, which its script holds in four
-- bytes, the most significant first.
coinbaseTx :: BlockHeight -> Tx n
coinbaseTx h =
  Tx
    1
    [TxIn nullOutPoint (runPut (putBE h)) (Sequence maxBound)]
    [TxOut (Satoshi 5000000000) script]
    []
    (LockTime 0)

-- | Every output pays to this pay-to-public-key-hash script, so that address
-- balances are kept for all of them.
script :: ByteString
script = "\x76\xa9\x14" <> B.replicate 20 0x11 <> "\x88\xac"
