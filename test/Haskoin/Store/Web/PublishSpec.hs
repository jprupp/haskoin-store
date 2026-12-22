{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Store.Web.PublishSpec (spec) where

import Control.Exception (throwIO)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store.Web.Exposure (Exposure (..))
import Haskoin.Store.Web.Publish
import Haskoin.Store.Web.State (newOnce, once, onceEnded)
import Haskoin.Store.Web.ToNode (nodeSaid)
import Test.Hspec

-- | An output, told apart by a number.
output :: Word32 -> OutPoint
output n = OutPoint (TxHash (doubleSHA256 (runPut (putBE n)))) n

-- | A transaction that spends outputs and pays a value.
spending :: [OutPoint] -> Word64 -> Tx n
spending ins v =
  Tx
    { version = 2,
      inputs = [TxIn {outpoint = o, script = "", sequence = Sequence maxBound} | o <- ins],
      outputs = [TxOut {value = Satoshi v, script = B.replicate 25 1}],
      witness = [],
      locktime = LockTime 0
    }

-- | A desk to publish at: the store has no transaction, the node answers
-- as it is told, and no protection was asked. It keeps what the node was
-- given.
desk :: Direct -> (Publishing n -> IO [TxHash] -> IO a) -> IO a
desk says go = do
  given <- newIORef []
  let p =
        Publishing
          { direct = \tx -> modifyIORef' given (txHash tx :) >> return says,
            holds = \_ -> return Absent,
            judge = \_ -> return Unjudged,
            decide = id,
            decided = return False,
            note = \_ _ -> return ()
          }
  go p (reverse <$> readIORef given)

-- | Rules that say these verdicts in turn, one at each call, and count
-- their calls: the reads that they would make.
ruling :: [Verdict n] -> IO (Tx n -> IO (Verdict n), IO Int)
ruling verdicts = do
  left <- newIORef verdicts
  calls <- newIORef (0 :: Int)
  let judge _ = do
        modifyIORef' calls (+ 1)
        readIORef left >>= \case
          v : rest -> writeIORef left rest >> return v
          [] -> fail "The rules were called more often than the test says"
  return (judge, readIORef calls)

-- | A rule broken, for the tests.
broken :: Exposure n
broken = PaysSpent (pubKeyAddr (derivePublicKey (wrapSecKey True secret)))
  where
    secret = fromMaybe (error "no key") (decodeSecKey (B.replicate 32 7))

spec :: Spec
spec = do
  -- The node judges every transaction ("Haskoin.Store.Web.Publish"): here
  -- is what the store does with its answer. The integration tests post
  -- transactions to stores that follow real nodes.
  describe "publishing" $ do
    let tx = spending [output 1] 900
    it "gives every transaction to the node, and answers what it said" $ do
      desk Sent $ \p given -> do
        publish p tx `shouldReturn` ToNode Unchecked
        given `shouldReturn` [txHash tx]
      desk (Declined "min relay fee not met") $ \p _ ->
        publish p tx `shouldReturn` Refused "min relay fee not met"
    it "gives the node again what the store has unconfirmed" $
      desk Sent $ \p given -> do
        publish p {holds = \_ -> return Pending} tx `shouldReturn` ToNode Unchecked
        given `shouldReturn` [txHash tx]
    it "sends nothing for what the store has in a block" $
      desk Sent $ \p given -> do
        publish p {holds = \_ -> return Confirmed} tx `shouldReturn` InBlock Unchecked
        given `shouldReturn` []
    it "says that the node is down when it does not answer" $
      desk Unavailable $ \p _ ->
        publish p tx `shouldReturn` NodeDown
    -- the store does not have it in a block, and the node does: the block
    -- is one that the fleet tip has not reached yet
    it "answers what the node has in a block as confirmed, not as refused" $
      desk InChain $ \p _ ->
        publish p tx `shouldReturn` InBlock Unchecked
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
        let answered = publish p {decide = once o, decided = onceEnded o} tx
        answered `shouldReturn` ToNode Unchecked
        answered `shouldReturn` ToNode Unchecked
        given `shouldReturn` [txHash tx]
    it "does not begin again a write that began and did not end" $ do
      o <- newOnce
      tries <- newIORef (0 :: Int)
      let failing = modifyIORef' tries (+ 1) >> throwIO (userError "the node's socket broke")
      (once o failing :: IO ()) `shouldThrow` anyIOException
      (once o failing :: IO ()) `shouldThrow` anyIOException
      readIORef tries `shouldReturn` 1
  -- With protect=true ("Haskoin.Store.Web.Exposure"): the rules run for
  -- a transaction that the store does not have, before the node gets it,
  -- and their verdict is part of what the request decides once.
  describe "publishing with protection" $ do
    let tx = spending [output 1] 900
    -- without protect=true the rules are 'Unjudged' at once, with no
    -- read ("Haskoin.Store.Web.Transactions"), as in the examples above
    it "sends unchecked what the rules did not judge" $
      desk Sent $ \p given -> do
        (judge, _) <- ruling [Unjudged]
        publish p {judge = judge} tx `shouldReturn` ToNode Unchecked
        given `shouldReturn` [txHash tx]
    it "says that the rules ran when the transaction keeps to them" $
      desk Sent $ \p given -> do
        (judge, calls) <- ruling [Passed]
        publish p {judge = judge} tx `shouldReturn` ToNode Checked
        calls `shouldReturn` 1
        given `shouldReturn` [txHash tx]
    it "says that the rules ran when the node has the transaction in a block" $
      desk InChain $ \p _ -> do
        (judge, _) <- ruling [Passed]
        publish p {judge = judge} tx `shouldReturn` InBlock Checked
    it "never gives the node a transaction that breaks a rule" $
      desk Sent $ \p given -> do
        (judge, _) <- ruling [Exposes broken]
        publish p {judge = judge} tx `shouldReturn` Exposed broken
        given `shouldReturn` []
    it "keeps the first verdict of a request answered twice, and sends once" $
      desk Sent $ \p given -> do
        o <- newOnce
        (judge, calls) <- ruling [Passed, Exposes broken]
        let answered = publish p {judge = judge, decide = once o, decided = onceEnded o} tx
        answered `shouldReturn` ToNode Checked
        answered `shouldReturn` ToNode Checked
        calls `shouldReturn` 1
        given `shouldReturn` [txHash tx]
    it "gives the same refusal to a request answered twice, and the node gets nothing" $
      desk Sent $ \p given -> do
        o <- newOnce
        (judge, calls) <- ruling [Exposes broken, Passed]
        let answered = publish p {judge = judge, decide = once o, decided = onceEnded o} tx
        answered `shouldReturn` Exposed broken
        answered `shouldReturn` Exposed broken
        calls `shouldReturn` 1
        given `shouldReturn` []
    it "sends a transaction that the store has in its pool with no check" $
      desk Sent $ \p given -> do
        (judge, calls) <- ruling []
        publish p {holds = \_ -> return Pending, judge = judge} tx `shouldReturn` ToNode Unchecked
        calls `shouldReturn` 0
        given `shouldReturn` [txHash tx]
    it "reads nothing for the rules once the request has decided" $
      desk Sent $ \p given -> do
        o <- newOnce
        (judge, calls) <- ruling [Passed]
        _ <- once o (return (Given Checked Sent))
        publish p {judge = judge, decide = once o, decided = onceEnded o} tx `shouldReturn` ToNode Checked
        calls `shouldReturn` 0
        given `shouldReturn` []
