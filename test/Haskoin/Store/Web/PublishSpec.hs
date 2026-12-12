{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Store.Web.PublishSpec (spec) where

import Control.Exception (throwIO)
import Data.ByteString qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store.Web.Publish
import Haskoin.Store.Web.State (newOnce, once)
import Haskoin.Store.Web.ToNode (nodeSaid)
import Test.Hspec

-- | An output, told apart by a number.
output :: Word32 -> OutPoint
output n = OutPoint (TxHash (doubleSHA256 (encode n))) n

-- | A transaction that spends outputs and pays a value.
spending :: [OutPoint] -> Word64 -> Tx
spending ins v =
  Tx
    { version = 2,
      inputs = [TxIn {outpoint = o, script = "", sequence = maxBound} | o <- ins],
      outputs = [TxOut {value = v, script = B.replicate 25 1}],
      witness = [],
      locktime = 0
    }

-- | A desk to publish at: the store has no transaction, and the node
-- answers as it is told. It keeps what the node was given.
desk :: Direct -> (Publishing -> IO [TxHash] -> IO a) -> IO a
desk says go = do
  given <- newIORef []
  let p =
        Publishing
          { direct = \tx -> modifyIORef' given (txHash tx :) >> return says,
            holds = \_ -> return Absent,
            note = \_ _ -> return ()
          }
  go p (reverse <$> readIORef given)

spec :: Spec
spec =
  -- The node judges every transaction ("Haskoin.Store.Web.Publish"): here
  -- is what the store does with its answer. The integration tests post
  -- transactions to stores that follow real nodes.
  describe "publishing" $ do
    let tx = spending [output 1] 900
    it "gives every transaction to the node, and answers what it said" $ do
      desk Sent $ \p given -> do
        publish p tx `shouldReturn` ToNode
        given `shouldReturn` [txHash tx]
      desk (Declined "min relay fee not met") $ \p _ ->
        publish p tx `shouldReturn` Refused "min relay fee not met"
    it "gives the node again what the store has unconfirmed" $
      desk Sent $ \p given -> do
        publish p {holds = \_ -> return Pending} tx `shouldReturn` ToNode
        given `shouldReturn` [txHash tx]
    it "sends nothing for what the store has in a block" $
      desk Sent $ \p given -> do
        publish p {holds = \_ -> return Confirmed} tx `shouldReturn` InBlock
        given `shouldReturn` []
    it "says that the node is down when it does not answer" $
      desk Unavailable $ \p _ ->
        publish p tx `shouldReturn` NodeDown
    -- the store does not have it in a block, and the node does: the block
    -- is one that the fleet tip has not reached yet
    it "answers what the node has in a block as confirmed, not as refused" $
      desk InChain $ \p _ ->
        publish p tx `shouldReturn` InBlock
    it "reads the error of the node by its code, not by its words" $ do
      map
        (uncurry nodeSaid)
        [ (-27, "Transaction outputs already in utxo set"),
          (-27, "Transaction already in block chain"),
          (-26, "txn-already-in-mempool"),
          (-26, "txn-already-known (code 18)"),
          (-26, "min relay fee not met"),
          (-25, "bad-txns-inputs-missingorspent"),
          (-22, "TX decode failed"),
          -- a reason to come that has the word in it is a refusal
          (-26, "bad-txns-already-something"),
          -- a Bitcoin Cash Node past its expiry date, a node without
          -- peers, an error inside the node: nothing was refused
          (-100, "RPC disabled: this node software has expired"),
          (-9, "Error: Peer-to-peer functionality missing or disabled"),
          (-32603, "already broken")
        ]
        `shouldBe` [ InChain,
                     InChain,
                     Sent,
                     InChain,
                     Declined "min relay fee not met",
                     Declined "bad-txns-inputs-missingorspent",
                     Declined "TX decode failed",
                     Declined "bad-txns-already-something",
                     Unavailable,
                     Unavailable,
                     Unavailable
                   ]
    -- a request whose read finds the fleet tip moved is answered again from
    -- the start, with the same t'Once'
    it "gives the node a transaction once in a request, however many times it is answered" $
      desk Sent $ \p given -> do
        o <- newOnce
        let answered = publish p {direct = once o . p.direct} tx
        answered `shouldReturn` ToNode
        answered `shouldReturn` ToNode
        given `shouldReturn` [txHash tx]
    it "does not begin again a write that began and did not end" $ do
      o <- newOnce
      tries <- newIORef (0 :: Int)
      let failing = modifyIORef' tries (+ 1) >> throwIO (userError "the node's socket broke")
      (once o failing :: IO ()) `shouldThrow` anyIOException
      (once o failing :: IO ()) `shouldThrow` anyIOException
      readIORef tries `shouldReturn` 1
