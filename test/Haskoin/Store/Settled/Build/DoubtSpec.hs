{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The undo record of a block of a doubt, on made-up blocks: by the
-- scan, and by what the chain holds.
module Haskoin.Store.Settled.Build.DoubtSpec (spec) where

import Data.ByteString (ByteString)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (Block (..), BlockHeader (..))
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Settled.Build.Doubt
import Haskoin.Store.Settled.Kernel.ScanRecords (UndoPlace (..))
import Haskoin.Transaction.Common
  ( LockTime (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    txHash,
  )
import Test.Hspec

spec :: Spec
spec = do
  describe "settleUndo" $ do
    -- A made-up scan: the records that a block gives with the undo
    -- record at an offset, as a text, or nothing for a refusal
    let scanWith :: [(Int, Maybe String)] -> UndoPlace -> Maybe String
        scanWith answers place = maybe Nothing id (lookup place.offset answers)
        first = UndoPlace 100 26
        second = UndoPlace 200 26
    it "takes the second record when the scanner refuses the first" $
      settleUndo (scanWith [(100, Nothing), (200, Just "records")]) [first, second] `shouldBe` Settled second
    it "takes the first record when the scanner refuses the second" $
      settleUndo (scanWith [(100, Just "records"), (200, Nothing)]) [first, second] `shouldBe` Settled first
    it "takes the first record when both give the same records" $
      settleUndo (scanWith [(100, Just "records"), (200, Just "records")]) [first, second] `shouldBe` Settled first
    it "settles nothing when both are accepted and give records that differ" $
      settleUndo (scanWith [(100, Just "records"), (200, Just "other records")]) [first, second]
        `shouldBe` Unsettled [first, second]
    it "says that none is accepted when the scanner refuses both" $
      settleUndo (scanWith [(100, Nothing), (200, Nothing)]) [first, second] `shouldBe` NoneAccepted
    it "scans a record once when it is listed twice: the one of the map, and again among those of the doubt" $
      settleUndo (scanWith [(100, Just "records"), (200, Just "other records")]) [second, first, second]
        `shouldBe` Unsettled [second, first]

  describe "claims" $ do
    it
      "says for each input but the one of the coinbase which output the chain holds: its height, its \
      \transaction and index, its amount and its script"
      $ claims spending [[Utxo (TxOut (Satoshi 4000) "\x51") 7 False]]
        `shouldBe` Just
          [Claim {height = 7, coinbase = False, spent = OutPoint (txHash payment) 1, amount = 4000, script = "\x51"}]
    it "gives nothing for undo data with two outputs for a transaction of one input" $
      claims spending [[Utxo (TxOut (Satoshi 4000) "\x51") 7 False, Utxo (TxOut (Satoshi 1) "") 7 False]]
        `shouldBe` Nothing
    it "gives nothing for undo data of two transactions for a block of one transaction besides the coinbase" $
      claims spending [[Utxo (TxOut (Satoshi 4000) "\x51") 7 False], []] `shouldBe` Nothing

  describe "holdsClaims" $ do
    -- Block 7 of the made-up chain: a coinbase, and a payment whose
    -- output 1 is 4,000 satoshis to the script 51
    let claim =
          Claim {height = 7, coinbase = False, spent = OutPoint (txHash payment) 1, amount = 4000, script = "\x51"}
    it "holds a claim of an output that the block has" $
      holdsClaims funding [claim] `shouldBe` True
    it "does not hold a claim of another amount" $
      holdsClaims funding [Claim 7 False (OutPoint (txHash payment) 1) 5000 "\x51"] `shouldBe` False
    it "does not hold a claim of another script" $
      holdsClaims funding [Claim 7 False (OutPoint (txHash payment) 1) 4000 "\x52"] `shouldBe` False
    it "does not hold a claim of an output that the transaction does not have" $
      holdsClaims funding [Claim 7 False (OutPoint (txHash payment) 2) 4000 "\x51"] `shouldBe` False
    it "does not hold a claim of a transaction that the block does not have" $
      holdsClaims funding [Claim 7 False (OutPoint (txHash spender) 0) 3000 ""] `shouldBe` False
    it "does not hold a claim that says the coinbase made an output of another transaction" $
      holdsClaims funding [Claim 7 True (OutPoint (txHash payment) 1) 4000 "\x51"] `shouldBe` False
    it "holds a claim of the output of the coinbase, which says so" $
      holdsClaims funding [Claim 7 True (OutPoint (txHash coinbaseTx) 0) 5000000000 "\x51"] `shouldBe` True
    it "does not hold claims of which one is wrong" $
      holdsClaims funding [claim, Claim 7 False (OutPoint (txHash payment) 0) 1 "\x51"] `shouldBe` False

-- | A block of the made-up chain: a coinbase and 'payment'.
funding :: Block 'BtcRegTest
funding = Block header [coinbaseTx, payment]

-- | A block that spends output 1 of 'payment'.
spending :: Block 'BtcRegTest
spending = Block header [coinbaseTx, spender]

-- | A coinbase of 50 coins to the script 51.
coinbaseTx :: Tx 'BtcRegTest
coinbaseTx =
  tx [OutPoint "0000000000000000000000000000000000000000000000000000000000000000" maxBound] [(5000000000, "\x51")]

-- | A transaction with two outputs: 1,000 satoshis to an empty script,
-- and 4,000 to the script 51.
payment :: Tx 'BtcRegTest
payment =
  tx [OutPoint "1111111111111111111111111111111111111111111111111111111111111111" 0] [(1000, ""), (4000, "\x51")]

-- | A transaction that spends output 1 of 'payment'.
spender :: Tx 'BtcRegTest
spender = tx [OutPoint (txHash payment) 1] [(3000, "")]

-- | A transaction of version 1 with no witness, from the outputs that it
-- spends and the amounts and scripts of its outputs.
tx :: [OutPoint] -> [(Word64, ByteString)] -> Tx 'BtcRegTest
tx spent outputs =
  Tx
    1
    [TxIn outpoint "" (Sequence (maxBound :: Word32)) | outpoint <- spent]
    [TxOut (Satoshi value) script | (value, script) <- outputs]
    []
    (LockTime 0)

-- | A header that nothing reads.
header :: BlockHeader
header =
  BlockHeader
    1
    "0000000000000000000000000000000000000000000000000000000000000000"
    "0000000000000000000000000000000000000000000000000000000000000000"
    0
    0
    0
