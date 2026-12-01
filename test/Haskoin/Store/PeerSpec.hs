-- | The pure parts of the store as a peer ("Haskoin.Store.Peer"): the
-- verdicts that it gives the node, the service bits, and the transactions
-- that it keeps in memory. The store serving real nodes is tested against
-- them in "Haskoin.Store.ServeSpec".
module Haskoin.Store.PeerSpec (spec) where

import Data.ByteString.Char8 qualified as C8
import Data.Maybe (isJust, isNothing)
import Haskoin
import Haskoin.Network.Protocol qualified as P
import Haskoin.Store.BlockStore (Offer (..))
import Haskoin.Store.Ingest qualified as I
import Haskoin.Store.Peer
import Haskoin.Store.Validate (TxClass (..), TxRefusal (..))
import Test.Hspec

spec :: Spec
spec = describe "Haskoin.Store.Peer" $ do
  describe "the verdict on a block" $ do
    it "is accepted only when the store took it" $ do
      blockVerdict Taken `shouldBe` (P.BlockAccepted :: P.BlockVerdict 'P.Core)
      blockVerdict Had `shouldBe` (P.BlockDuplicate :: P.BlockVerdict 'P.Core)
      blockVerdict NotNow `shouldBe` (P.BlockDuplicate :: P.BlockVerdict 'P.Bchn)
      blockVerdict NoHeader `shouldBe` (P.BlockMissingParent :: P.BlockVerdict 'P.Core)
    it "blames the peer for a broken rule, not for a block that its header does not commit to" $ do
      blockVerdict (Refused True "bad-cb-amount")
        `shouldBe` (P.BlockInvalid True "bad-cb-amount" :: P.BlockVerdict 'P.Core)
      blockVerdict (Refused False "bad-txnmrklroot")
        `shouldBe` (P.BlockInvalid False "bad-txnmrklroot" :: P.BlockVerdict 'P.Bchn)
  describe "the verdict on a transaction" $ do
    let v :: Bool -> (I.Verdict TxHash, Maybe TxRefusal) -> P.TxVerdict 'P.Core
        v = txVerdict
        refusal k = Just TxRefusal {kind = k, reason = "why", punish = False}
    it "is known for what the pool had, and for what the store cannot judge yet" $ do
      v True (I.Settled, Nothing) `shouldBe` P.TxAlreadyKnown
      v False (I.Again, Nothing) `shouldBe` P.TxAlreadyKnown
      v False (I.Forged, refusal TxNotJudged) `shouldBe` P.TxAlreadyKnown
    it "is accepted when the pool took it, an orphan when a coin is missing" $ do
      v False (I.Settled, Nothing) `shouldBe` P.TxAcceptedToMempool
      v False (I.Orphan [], Nothing) `shouldBe` P.TxOrphan
      v False (I.Forged, refusal TxMissingCoins) `shouldBe` P.TxOrphan
    it "carries the reject string of the node, by the class of the refusal" $ do
      v False (I.Forged, refusal TxBreaksRules) `shouldBe` P.TxConsensusInvalid "why"
      v False (I.Forged, refusal TxNotRelayed) `shouldBe` P.TxPolicyReject "why"
      v False (I.Unverified, Nothing) `shouldBe` P.TxPolicyReject "unverified"
  describe "the service bits" $ do
    it "are every block, with its witness on Bitcoin, for a store that holds every block" $ do
      servedBits btc False `shouldBe` (nodeNetwork + nodeWitness)
      servedBits bch False `shouldBe` nodeNetwork
    it "are none for a store with settled files, and never the limited service" $ do
      servedBits btc True `shouldBe` 0
      servedBits bch True `shouldBe` 0
  describe "the transactions kept in memory" $ do
    it "are found by id and by the id of the witness form" $ do
      let tx = witnessTx 1
          r = addRecent tx emptyRecent
      txHash tx `shouldNotBe` txWitnessHash tx
      findRecent (txHash tx) r `shouldBe` Just tx
      findRecent (txWitnessHash tx) r `shouldBe` Just tx
      length (recentTxs (addRecent tx r)) `shouldBe` 1
    it "drop the oldest past the limit, with its witness id" $ do
      let txs = map witnessTx [1 .. 50001]
          r = foldl' (flip addRecent) emptyRecent txs
          first = witnessTx 1
      length (recentTxs r) `shouldBe` 50000
      isNothing (findRecent (txHash first) r) `shouldBe` True
      isNothing (findRecent (txWitnessHash first) r) `shouldBe` True
      isJust (findRecent (txWitnessHash (witnessTx 50001)) r) `shouldBe` True
  where
    -- a transaction with a witness, different for each number
    witnessTx :: Int -> Tx
    witnessTx n =
      Tx
        { version = 2,
          inputs = [TxIn (OutPoint (TxHash (sha256 (C8.pack (show n)))) 0) "" maxBound],
          outputs = [TxOut 1000 "\x51"],
          witness = [["\x01"]],
          locktime = 0
        }
