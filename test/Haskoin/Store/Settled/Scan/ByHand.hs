{-# LANGUAGE OverloadedStrings #-}

-- | Small blocks written out byte by byte, as hex, for the tests of the
-- scanners: a test of a refusal names the byte that is wrong, so it
-- needs a block whose every byte it knows.
--
-- A block of one 'plainTx' has its transaction at offset 81: its version
-- at 81, the count of inputs at 85, the outpoint at 86, the size of the
-- input script at 122, the sequence at 123, the count of outputs at 127,
-- the amount at 128, the size of the output script at 136 and the lock
-- time at 137. The block ends at 141.
module Haskoin.Store.Settled.Scan.ByHand
  ( block,
    input,
    output,
    txWith,
    plainTx,
    witnessTx,
    printf2,
  )
where

import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Store.Settled.Hex (hex)

-- | A block from the hex of its transactions: a header of 80 zero bytes,
-- which a scan does not read, the count in one byte, and the
-- transactions.
block :: [Text] -> ByteString
block txs = hex (T.replicate 160 "0" <> T.pack (printf2 (length txs)) <> mconcat txs)

-- | An input of 41 bytes: an outpoint of 36 bytes, an empty script and a
-- sequence number.
input :: Text
input = T.replicate 64 "0" <> "ffffffff" <> "00" <> "ffffffff"

-- | An output of 9 bytes: 50 coins, 5,000,000,000 satoshis, to an empty
-- script.
output :: Text
output = "00f2052a01000000" <> "00"

-- | A transaction without a witness of version 1, from the hex of its
-- inputs and of its outputs, each with its count, and of its lock time.
txWith :: Text -> Text -> Text -> Text
txWith inputs outputs lockTime = "01000000" <> inputs <> outputs <> lockTime

-- | The smallest transaction, 60 bytes: one input and one output, with
-- this lock time, which tells two of them apart.
plainTx :: Text -> Text
plainTx = txWith ("01" <> input) ("01" <> output)

-- | The smallest transaction in the extended format of BIP 144, with
-- these flags and this witness, and a lock time of 0.
witnessTx :: Text -> Text -> Text
witnessTx flags witness = "01000000" <> "00" <> flags <> "01" <> input <> "01" <> output <> witness <> "00000000"

-- | A byte as two hex digits.
printf2 :: Int -> String
printf2 byte = [digits !! (byte `div` 16), digits !! (byte `mod` 16)]
  where
    digits = "0123456789abcdef"
