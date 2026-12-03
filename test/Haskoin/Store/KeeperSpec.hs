-- | The mempool of the keeper ("Haskoin.Store.Keeper"), without Redis or
-- a node: what it answers on each chain in the words of the store. What
-- it answers against a real node is in "Haskoin.Store.KeeperNodeSpec".
module Haskoin.Store.KeeperSpec (spec) where

import Data.ByteString qualified as B
import Data.HashMap.Strict qualified as HashMap
import Data.IntMap.Strict qualified as IntMap
import Data.Int (Int64)
import Data.Text (Text)
import Data.Word (Word64)
import Haskoin
import Haskoin.Store.Fleet.Keeper (decodeVerdict, encodeVerdict)
import Haskoin.Store.Keeper
import Haskoin.Store.Scripted (otherKey, payScript, testKey)
import Haskoin.Store.Validate (TxClass (..), TxRefusal (..))
import Haskoin.Validation (ChainContext (..), Utxo (..))
import Test.Hspec

-- | Coins of the chain, each of 1 BTC locked to the key of the tests, made
-- at height 1 by transactions that are not a coinbase.
coins :: [OutPoint]
coins = [OutPoint (TxHash (sha256 (B.singleton n))) 0 | n <- [1 .. 8]]

worth :: Word64
worth = 100000000

-- | The chain at height 199: those coins, and nothing else.
chainOf :: Int64 -> Chain
chainOf now =
  Chain
    { next = ChainContext {height = 200, medianTimePast = 1700000000, medianTimeAt = const (Just 1700000000)},
      coins = \op -> HashMap.lookup op table,
      hashes = IntMap.empty,
      now
    }
  where
    table = HashMap.fromList [(op, Utxo (TxOut worth (payScript testKey)) 1 False) | op <- coins]

-- | A transaction that spends outputs of the key of the tests, each of so
-- much, signed with a key, and pays outputs to that key.
spendOf :: Network -> SecKey -> [(OutPoint, Word64)] -> [Word64] -> Tx
spendOf net key ins outs = either error id (signTx net unsigned sigs [key])
  where
    paid = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True testKey)))
    unsigned = Tx 2 [TxIn op "" maxBound | (op, _) <- ins] [TxOut v (payScript testKey) | v <- outs] [] 0
    sigs = [SigInput paid v op sigHashAll Nothing | (op, v) <- ins]

coin :: Int -> (OutPoint, Word64)
coin n = (coins !! n, worth)

-- | The class and reject string of a refusal, or the verdict otherwise.
said :: Admission -> Either (TxClass, Text) String
said a = case a.verdict of
  Refused r _ -> Left (r.kind, r.reason)
  Entered t -> Right ("entered, replacing " <> show t.replaced)
  v -> Right (show v)

spec :: Spec
spec = do
  describe "The mempool of Bitcoin Core" $ do
    let net = btcRegTest
        k0 = newKeeper net defaultKeeperConfig 0
        a = spendOf net testKey [coin 0] [worth - 10000]
        b = spendOf net testKey [coin 0] [worth - 20000]
        c = spendOf net testKey [coin 0] [worth - 15000]
        (admA, k1) = admit (chainOf 10) FromPeer a k0
        (admB, k2) = admit (chainOf 11) FromPeer b k1
        (admC, k3) = admit (chainOf 12) FromPeer c k2
    it "takes a transaction" $ do
      said admA `shouldBe` Right "entered, replacing []"
      size k1 `shouldBe` 1
    it "takes a replacement that pays more, and names what it replaced" $ do
      said admB `shouldBe` Right ("entered, replacing " <> show [txHash a])
      admB.departed `shouldBe` [Departure (txHash a) Replaced]
      (member (txHash a) k2, member (txHash b) k2) `shouldBe` (False, True)
    it "says that it has a transaction that a peer sends again, and refuses nothing" $ do
      said (fst (admit (chainOf 12) FromPeer b k2)) `shouldBe` Right "Present"
      size (snd (admit (chainOf 12) FromPeer b k2)) `shouldBe` 1
    it "refuses a replacement that pays less, with the reason of the node" $ do
      said admC `shouldBe` Left (TxNotRelayed, "insufficient fee")
      admC.departed `shouldBe` []
      size k3 `shouldBe` 1
    it "says which parents an orphan lacks" $ do
      let nowhere = TxHash (sha256 ("none" :: B.ByteString))
          o = spendOf net testKey [(OutPoint nowhere 0, worth)] [worth - 10000]
          (adm, k) = admit (chainOf 12) FromPeer o k0
      adm.verdict `shouldSatisfy` \case
        Missing ps _ -> ps == [nowhere]
        _ -> False
      size k `shouldBe` 0
    it "refuses for a client what a block has, and a fee over the highest" $ do
      let made op
            | op.hash == txHash a = Just (Utxo (TxOut 1 "") 1 False)
            | otherwise = Nothing
          inChain = (chainOf 10) {coins = made}
      (fst (admit inChain FromClient a k0)).verdict `shouldBe` Confirmed
      let greedy = spendOf net testKey [coin 1] [1000]
      said (fst (admit (chainOf 10) FromClient greedy k0)) `shouldBe` Left (TxNotRelayed, "max-fee-exceeded")
      said (fst (admit (chainOf 10) FromPeer greedy k0)) `shouldBe` Right "entered, replacing []"
    it "takes a parent with no fee in a package with a child that pays for it" $ do
      let parent = spendOf net testKey [coin 2] [worth]
          child = spendOf net testKey [(OutPoint (txHash parent) 0, worth)] [worth - 50000]
      said (fst (admit (chainOf 10) FromPeer parent k0)) `shouldSatisfy` either ((== TxNotRelayed) . fst) (const False)
      let (pkg, k) = admitPackage (chainOf 10) [parent, child] k0
      pkg.packageError `shouldBe` Nothing
      [isEntered v | (_, v) <- pkg.results] `shouldBe` [True, True]
      size k `shouldBe` 2
      map (txHash . fst) (transactions k) `shouldBe` [txHash parent, txHash child]
    it "lets go of what a block confirms and of what conflicts with it" $ do
      let (gone, k) = connect 20 [[c]] k2
      gone `shouldBe` [Departure (txHash b) Conflict]
      size k `shouldBe` 0
    it "takes back what a reorganisation abandoned" $ do
      let (_, k) = connect 20 [[b]] k2
          (_, back, k') = reorganise (chainOf 30) [[b]] [] k
      size k `shouldBe` 0
      back `shouldBe` [txHash b]
      member (txHash b) k' `shouldBe` True

  describe "The answers of the keeper in its inbox" $
    it "say the class and the words of each verdict" $ do
      let refusal = TxRefusal {kind = TxBreaksRules, reason = "bad-txns-in-belowout", punish = True}
          parents = [TxHash (sha256 (B.singleton n)) | n <- [1, 2]]
          verdicts =
            [ Present,
              Confirmed,
              Refused refusal "bad-txns-in-belowout, value in (0.01) < value out (0.02)",
              Missing parents "Missing inputs"
            ]
      map (decodeVerdict . encodeVerdict) verdicts `shouldBe` map Just verdicts
      fmap isEntered (decodeVerdict (encodeVerdict (Entered (Took [] 1 1 0)))) `shouldBe` Just True
      decodeVerdict "A" `shouldBe` Nothing

  describe "The mempool of Bitcoin Cash Node" $ do
    let net = bchRegTest
        k0 = newKeeper net defaultKeeperConfig 0
        a = spendOf net testKey [coin 0] [worth - 10000]
        b = spendOf net testKey [coin 0] [worth - 20000]
        (admA, k1) = admit (chainOf 10) FromPeer a k0
        (admB, k2) = admit (chainOf 11) FromPeer b k1
    it "takes a transaction" $ said admA `shouldBe` Right "entered, replacing []"
    it "refuses a double spend whatever its fee, and makes a proof of it" $ do
      said admB `shouldBe` Left (TxNotRelayed, "txn-mempool-conflict")
      map snd admB.madeProofs `shouldBe` [txHash a]
      map snd (proofs k2) `shouldBe` [txHash a]
      size k2 `shouldBe` 1
    it "takes no package" $
      (fst (admitPackage (chainOf 10) [a] k0)).packageError `shouldBe` Just "package-not-supported"
    it "punishes a peer that sends what breaks a rule of the chain" $ do
      let forged = spendOf net otherKey [coin 1] [worth - 10000]
          (adm, _) = admit (chainOf 10) FromPeer forged k0
      case adm.verdict of
        Refused r _ -> (r.kind, r.punish) `shouldBe` (TxBreaksRules, True)
        v -> expectationFailure (show v)
    it "lets go of what a block confirms" $ do
      let (gone, k) = connect 20 [[a]] k1
      gone `shouldBe` [Departure (txHash a) InBlock]
      size k `shouldBe` 0
    it "takes back what a reorganisation abandoned" $ do
      let (_, k) = connect 20 [[a]] k1
          (_, back, k') = reorganise (chainOf 30) [[a]] [] k
      (back, member (txHash a) k') `shouldBe` ([txHash a], True)

  -- the decision of the owner: what the RPC and ZMQ of the node give is
  -- trusted, what a peer gives is judged in full
  describe "Transactions of the node of the operator" $
    mapM_ fromNodeSpec [("Bitcoin Core", btcRegTest), ("Bitcoin Cash Node", bchRegTest)]
  where
    fromNodeSpec (name, net) = describe name $ do
      let k0 = newKeeper net defaultKeeperConfig 0
          -- the coin of the key of the tests, signed with another key
          forged = spendOf net otherKey [coin 3] [worth - 10000]
          orphan = spendOf net otherKey [(OutPoint (TxHash (sha256 (B.singleton 99))) 0, worth)] [worth - 10000]
      it "takes a transaction with a bad signature from the node" $ do
        let (adm, k) = admit (chainOf 10) FromNode forged k0
        said adm `shouldBe` Right "entered, replacing []"
        member (txHash forged) k `shouldBe` True
      it "refuses the same transaction from a peer" $ do
        let (adm, k) = admit (chainOf 10) FromPeer forged k0
        said adm `shouldSatisfy` either (const True) (const False)
        member (txHash forged) k `shouldBe` False
      it "refuses a transaction of the node that spends a coin that is not there" $
        case (fst (admit (chainOf 10) FromNode orphan k0)).verdict of
          Missing parents _ -> parents `shouldBe` [TxHash (sha256 (B.singleton 99))]
          v -> expectationFailure (show v)
    isEntered = \case
      Entered _ -> True
      _ -> False
