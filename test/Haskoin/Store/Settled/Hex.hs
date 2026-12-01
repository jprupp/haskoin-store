-- | Values from the hex that a test writes out: bytes, the hash of a block,
-- the id of a transaction and a key of @xor.dat@. A test writes its bytes
-- as hex, and not as a Haskell string, so that each byte is two digits
-- that a reader can check.
--
-- Hex that does not decode is a mistake in the test, so each of these
-- helpers stops the test on it.
module Haskoin.Store.Settled.Hex
  ( hex,
    blockHash,
    txHash,
    key,
  )
where

import Data.ByteString (ByteString)
import Data.Maybe (fromJust)
import Data.Text (Text)
import Haskoin.Block.Common (BlockHash, hexToBlockHash)
import Haskoin.Validation.NodeFiles (XorKey, xorKey)
import Haskoin.Transaction.Common (TxHash, hexToTxHash)
import Haskoin.Util (decodeHex)

-- | Bytes from their hex.
hex :: Text -> ByteString
hex = fromJust . decodeHex

-- | A block hash from its hex, as the node prints it: the bytes of the
-- hash in the reverse order.
blockHash :: Text -> BlockHash
blockHash = fromJust . hexToBlockHash

-- | The id of a transaction from its hex, as the node prints it: the bytes
-- of the hash in the reverse order.
txHash :: Text -> TxHash
txHash = fromJust . hexToTxHash

-- | A key of @xor.dat@ from the hex of its 8 bytes.
key :: Text -> XorKey
key = either error id . xorKey . hex
