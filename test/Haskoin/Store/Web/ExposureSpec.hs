{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The rules of @POST \/transactions?protect=true@
-- ("Haskoin.Store.Web.Exposure"), on transactions made here, with parents
-- and balances given as the view of a request would have them: no store,
-- no node.
module Haskoin.Store.Web.ExposureSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.HashMap.Strict qualified as HashMap
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Word (Word32, Word64, Word8)
import Haskoin
import Haskoin.Store.Data (Balance (..), BlockRef (..), Spender (..), TxData (..))
import Haskoin.Store.Web.Exposure
import Test.Hspec
import Test.QuickCheck

-- | A public key of the tests, compressed or not.
key :: Bool -> Word8 -> PublicKey
key c n =
  derivePublicKey . wrapSecKey c $
    fromMaybe (error "not a secret key") (decodeSecKey (B.replicate 31 0 <> B.singleton n))

-- | Addresses of the key of a number, by kind.
pkh :: Word8 -> Address n
pkh = pubKeyAddr . key True

wpkh, shwpkh :: (ChainOf n ~ 'Bitcoin) => Word8 -> Address n
wpkh n = pubKeyWitnessAddr (fromMaybe (error "no P2WPKH") (toCompressed (key True n)))
shwpkh n = pubKeyCompatWitnessAddr (fromMaybe (error "no P2SH-P2WPKH") (toCompressed (key True n)))

-- | Script addresses: P2SH, P2SH32 and P2WSH of a number.
sh :: Word8 -> Address n
sh n = ScriptAddress (ripemd160 (B.singleton n))

sh32 :: (ChainOf n ~ 'BitcoinCash) => Word8 -> Address n
sh32 n = Script32Address (doubleSHA256 (B.singleton n))

wsh :: (ChainOf n ~ 'Bitcoin) => Word8 -> Address n
wsh n = WitnessScriptAddress (sha256 (B.singleton n))

-- | A Taproot address, and the pay-to-anchor address.
taprootOf :: (ChainOf n ~ 'Bitcoin) => Word8 -> Address n
taprootOf n = fromMaybe (error "no Taproot") (witnessAddress 1 (B.replicate 32 n))

anchorAddr :: (ChainOf n ~ 'Bitcoin) => Address n
anchorAddr = fromMaybe (error "no anchor") (witnessAddress 1 "\x4e\x73")

-- | The locking script of an address, and of a key itself (P2PK).
lockTo :: Address n -> ByteString
lockTo a = fromMaybe (error ("no script for " <> show a)) (addressToScriptBS a)

p2pk :: PublicKey -> ByteString
p2pk k = either error encodeSerial (encodeOutput (PayPK k))

-- | A script with tokens in front (Bitcoin Cash).
withTokens :: ByteString -> ByteString
withTokens s = fromMaybe (error "no token prefix") (encodeTokenPrefix tok) <> s
  where
    tok = TokenData {category = TxHash (sha256 ("category" :: ByteString)), amount = TokenAmount 10, nft = Nothing}

-- | A coin of the view: its locking script, and whether the view has it
-- spent already (by a transaction of the pool).
data Held = Held !ByteString !Bool

unspentCoin, spentCoin :: ByteString -> Held
unspentCoin s = Held s False
spentCoin s = Held s True

-- | The parent of the tests: a transaction, numbered, that made these
-- coins.
parent :: Word32 -> [Held] -> TxData n
parent n coins =
  TxData
    { block = MemRef 0,
      tx =
        Tx
          2
          [TxIn (OutPoint (TxHash (sha256 (runPut (putBE n)))) 0) "" (Sequence maxBound)]
          [TxOut (Satoshi 1000) s | Held s _ <- coins]
          []
          (LockTime 0),
      prevs = IntMap.empty,
      deleted = False,
      rbf = False,
      timestamp = 0,
      spenders =
        IntMap.fromList
          [(i, Spender (TxHash (sha256 ("other" :: ByteString))) 0) | (i, Held _ True) <- zip [0 ..] coins]
    }

-- | The outpoint of the coin of a parent at an index.
coinOf :: TxData n -> Word32 -> OutPoint
coinOf td = OutPoint (txHash td.tx)

-- | A transaction that spends outpoints and pays scripts.
txOf :: [OutPoint] -> [ByteString] -> Tx n
txOf ins outs = Tx 2 [TxIn o "" (Sequence maxBound) | o <- ins] [TxOut (Satoshi 500) s | s <- outs] [] (LockTime 0)

-- | What an address has in the view: how many coins, all it received, and
-- what it holds now.
data Has = Has !Word32 !Word64 !Word64

-- | The verdict on a transaction, with these parents and these balances;
-- an address not given has never been used.
judged ::
  (KnownNetwork n) => Network n -> [Address n] -> [TxData n] -> [(Address n, Has)] -> Tx n -> Maybe (Exposure n)
judged net exempt parents has tx =
  case toRead net exempt tx byId of
    Left e -> Just e
    Right addrs ->
      either error id . verdict net exempt tx byId . HashMap.fromList $
        [(a, balanceOf a (lookup a has)) | a <- addrs]
  where
    byId = HashMap.fromList [(txHash td.tx, td) | td <- parents]
    balanceOf a = \case
      Just (Has u r h) -> Balance a (Satoshi h) (Satoshi 0) (fromIntegral u) 1 (Satoshi r)
      Nothing -> Balance a (Satoshi 0) (Satoshi 0) 0 0 (Satoshi 0)

-- | An address that has spent: it received 2000 and holds 1000.
spentBefore :: Has
spentBefore = Has 1 2000 1000

-- | The rules 1 to 3 for an address of a kind on a network, two numbers
-- of that kind: one that breaks each, and its nearest neighbour that
-- passes.
rulesOneToThree :: (KnownNetwork n) => Network n -> (Word8 -> Address n) -> Spec
rulesOneToThree net addr = do
  let a = addr 1
      b = addr 2
      c = addr 3
      p = parent 1 [unspentCoin (lockTo a), unspentCoin (lockTo a)]
  it "rule 1: change back to the address is refused; elsewhere it passes" $ do
    judged net [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0, coinOf p 1] [lockTo b, lockTo a])
      `shouldBe` Just (LeavesCoins a)
    judged net [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0, coinOf p 1] [lockTo b, lockTo c])
      `shouldBe` Nothing
  it "rule 1: one coin of two left behind is refused; both spent passes" $ do
    judged net [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0] [lockTo b])
      `shouldBe` Just (LeavesCoins a)
    judged net [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0, coinOf p 1] [lockTo b])
      `shouldBe` Nothing
  it "rule 2: paying an address that has spent is refused; one that never spent passes" $ do
    judged net [] [p] [(a, Has 2 2000 2000), (b, spentBefore)] (txOf [coinOf p 0, coinOf p 1] [lockTo b])
      `shouldBe` Just (PaysSpent b)
    judged net [] [p] [(a, Has 2 2000 2000), (b, Has 3 3000 3000)] (txOf [coinOf p 0, coinOf p 1] [lockTo b])
      `shouldBe` Nothing
  it "rule 3: paying an address twice is refused; two addresses pass" $ do
    judged net [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0, coinOf p 1] [lockTo b, lockTo b])
      `shouldBe` Just (PaysTwice b)
    judged net [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0, coinOf p 1] [lockTo b, lockTo c])
      `shouldBe` Nothing

spec :: Spec
spec = describe "the rules of protection against key exposure" $ do
  describe "P2PKH on Bitcoin" $ rulesOneToThree btc pkh
  describe "P2PKH on Bitcoin Cash" $ rulesOneToThree bch pkh
  describe "P2WPKH on Bitcoin" $ rulesOneToThree btc wpkh
  describe "P2SH-P2WPKH on Bitcoin" $ rulesOneToThree btc shwpkh
  describe "P2SH on Bitcoin Cash" $ rulesOneToThree bch sh
  describe "P2SH32 on Bitcoin Cash" $ rulesOneToThree bch sh32
  describe "P2WSH on Bitcoin" $ rulesOneToThree btc wsh

  describe "rule 1, spend all or nothing" $ do
    let a = pkh 1
        b = pkh 2
    it "passes a full sweep" $ do
      let p = parent 1 (replicate 3 (unspentCoin (lockTo a)))
      judged btc [] [p] [(a, Has 3 3000 3000)] (txOf (map (coinOf p) [0, 1, 2]) [lockTo b]) `shouldBe` Nothing
    it "passes a sweep that the pool has already: its coins are spent in the view, and the address is empty" $ do
      let p = parent 1 (replicate 2 (spentCoin (lockTo a)))
      judged btc [] [p] [(a, Has 0 2000 0)] (txOf (map (coinOf p) [0, 1]) [lockTo b]) `shouldBe` Nothing
    it "passes a replacement of a sweep" $ do
      let p = parent 1 [spentCoin (lockTo a), spentCoin (lockTo a), unspentCoin (lockTo (pkh 9))]
      judged btc [] [p] [(a, Has 0 2000 0)] (txOf (map (coinOf p) [0, 1]) [lockTo b]) `shouldBe` Nothing
    it "counts two inputs of one outpoint once" $ do
      let p = parent 1 (replicate 2 (unspentCoin (lockTo a)))
      judged btc [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0, coinOf p 0] [lockTo b])
        `shouldBe` Just (LeavesCoins a)
      judged btc [] [p] [(a, Has 1 2000 1000)] (txOf [coinOf p 0, coinOf p 0] [lockTo b]) `shouldBe` Nothing
    it "refuses a P2PK input with change to the P2PKH address of its key" $ do
      let p = parent 1 [unspentCoin (p2pk (key True 1))]
      judged btc [] [p] [] (txOf [coinOf p 0] [lockTo b, lockTo a]) `shouldBe` Just (LeavesCoins a)
    it "passes a P2PK sweep when the P2PKH address of the key is empty" $ do
      let p = parent 1 [unspentCoin (p2pk (key True 1))]
      judged btc [] [p] [] (txOf [coinOf p 0] [lockTo b]) `shouldBe` Nothing
    it "refuses a P2PK sweep that leaves coins on the P2PKH address of its key, and passes one that spends them" $ do
      let p = parent 1 [unspentCoin (p2pk (key True 1)), unspentCoin (lockTo a), unspentCoin (lockTo a)]
      judged btc [] [p] [(a, Has 2 2000 2000)] (txOf [coinOf p 0] [lockTo b]) `shouldBe` Just (LeavesCoins a)
      judged btc [] [p] [(a, Has 2 2000 2000)] (txOf (map (coinOf p) [0, 1, 2]) [lockTo b]) `shouldBe` Nothing
    it "puts an uncompressed P2PK key under its own P2PKH address" $ do
      let u = pubKeyAddr (key False 1)
          p = parent 1 [unspentCoin (p2pk (key False 1))]
      judged btc [] [p] [] (txOf [coinOf p 0] [lockTo b, lockTo u]) `shouldBe` Just (LeavesCoins u)
      judged btc [] [p] [] (txOf [coinOf p 0] [lockTo b, lockTo a]) `shouldBe` Nothing
    it "holds a Taproot input to rule 1" $ do
      let t = taprootOf 7
          p = parent 1 [unspentCoin (lockTo t), unspentCoin (lockTo t)]
      judged btc [] [p] [(t, Has 2 2000 2000)] (txOf [coinOf p 0] [lockTo b]) `shouldBe` Just (LeavesCoins t)
      judged btc [] [p] [(t, Has 2 2000 2000)] (txOf (map (coinOf p) [0, 1]) [lockTo b]) `shouldBe` Nothing

  describe "rule 2, no payment to an address that has spent" $ do
    let a = pkh 1
        b = pkh 2
        p = parent 1 [unspentCoin (lockTo a)]
        tx = txOf [coinOf p 0] [lockTo b]
    -- the balance of the view is of the chain and the pool together: a
    -- spend in a block and one in the pool look the same to the rule
    it "refuses an address that spent in a block" $
      judged btc [] [p] [(a, Has 1 1000 1000), (b, Has 0 5000 0)] tx `shouldBe` Just (PaysSpent b)
    it "refuses an address that spent in the pool only" $
      judged btc [] [p] [(a, Has 1 1000 1000), (b, Has 1 5000 4000)] tx `shouldBe` Just (PaysSpent b)
    it "passes an address that received three times and never spent" $
      judged btc [] [p] [(a, Has 1 1000 1000), (b, Has 3 3000 3000)] tx `shouldBe` Nothing

  describe "rule 4, no output that shows its key" $ do
    let a = pkh 1
        p = parent 1 [unspentCoin (lockTo a)]
        paying s = txOf [coinOf p 0] [s]
        has = [(a, Has 1 1000 1000)]
    it "refuses a P2PK output, compressed or not, under the P2PKH address of the key, and passes it when exempt" $
      mapM_
        ( \k -> do
            judged btc [] [p] has (paying (p2pk k)) `shouldBe` Just (ShowsKey (pubKeyAddr k))
            judged btc [pubKeyAddr k] [p] has (paying (p2pk k)) `shouldBe` Nothing
        )
        [key True 5, key False 5]
    it "refuses a P2PK output that holds tokens (Bitcoin Cash), and passes it when exempt" $ do
      let k = key True 5
      judged bch [] [p] has (paying (withTokens (p2pk k))) `shouldBe` Just (ShowsKey (pubKeyAddr k))
      judged bch [pubKeyAddr k] [p] has (paying (withTokens (p2pk k))) `shouldBe` Nothing
    it "refuses a Taproot output, and passes it when exempt" $ do
      let t = taprootOf 5 :: Address 'Btc
      judged btc [] [p] has (paying (lockTo t)) `shouldBe` Just (ShowsKey t)
      judged btc [t] [p] has (paying (lockTo t)) `shouldBe` Nothing
    it "passes a pay-to-anchor output, and rule 2 does not look at the anchor address" $ do
      let anchor = anchorAddr :: Address 'Btc
      judged btc [] [p] has (paying (lockTo anchor)) `shouldBe` Nothing
      judged btc [] [p] ((anchor, spentBefore) : has) (paying (lockTo anchor)) `shouldBe` Nothing

  describe "rule 5, an input that the store cannot place" $ do
    it "refuses a missing parent, before any other rule" $ do
      let a = pkh 1
          p = parent 1 [unspentCoin (lockTo a)]
          missing = OutPoint (TxHash (sha256 ("missing" :: ByteString))) 3
      judged btc [] [p] [] (txOf [coinOf p 0, missing] [lockTo a, lockTo a, p2pk (key True 1)])
        `shouldBe` Just (Unplaced missing)
    it "refuses an output that the parent does not have" $ do
      let p = parent 1 [unspentCoin (lockTo (pkh 1))]
      judged btc [] [p] [] (txOf [coinOf p 4] [lockTo (pkh 2)]) `shouldBe` Just (Unplaced (coinOf p 4))

  describe "the exempt list" $ do
    let a = pkh 1
        b = pkh 2
        p = parent 1 [unspentCoin (lockTo a)]
        has = [(a, Has 1 1000 1000), (b, spentBefore)]
    it "refuses a payee that has spent, and passes it when exempt" $ do
      judged btc [] [p] has (txOf [coinOf p 0] [lockTo b]) `shouldBe` Just (PaysSpent b)
      judged btc [b] [p] has (txOf [coinOf p 0] [lockTo b]) `shouldBe` Nothing
    it "takes a token-aware address of Bitcoin Cash for the plain address of an output" $
      mapM_
        ( \(plain, aware) -> do
            let q = parent 2 [unspentCoin (lockTo a)]
                tx = txOf [coinOf q 0] [lockTo plain, withTokens (lockTo plain)]
                aware' = fromMaybe (error "no address") (textToAddr aware)
            judged bch [] [q] [(a, Has 1 1000 1000), (plain, spentBefore)] tx `shouldBe` Just (PaysSpent plain)
            judged bch [aware'] [q] [(a, Has 1 1000 1000), (plain, spentBefore)] tx `shouldBe` Nothing
        )
        [ (pkh 2, maybe (error "no text") addrToText (tokenAwareAddress (pkh 2 :: Address 'Bch))),
          (sh32 2, maybe (error "no text") addrToText (tokenAwareAddress (sh32 2 :: Address 'Bch)))
        ]
    it "exempts a P2PK input through the P2PKH address of its key" $ do
      let q = parent 2 [unspentCoin (p2pk (key True 1))]
      judged btc [] [q] [] (txOf [coinOf q 0] [lockTo b, lockTo a]) `shouldBe` Just (LeavesCoins a)
      judged btc [a] [q] [(b, Has 0 0 0)] (txOf [coinOf q 0] [lockTo b, lockTo a]) `shouldBe` Nothing
    it "with every parent present and every address exempt, refuses nothing, whatever the transaction does" $
      forAll (vectorOf 4 lockGen) $ \ins ->
        forAll (listOf1 lockGen) $ \outs -> do
          let q = parent 3 [Held s spent | (s, spent) <- ins]
              everyone = [a' | n <- [1 .. 4], a' <- kinds n]
              tx = txOf [coinOf q i | i <- [0 .. 3]] (map fst outs)
              allSpent = [(a', spentBefore) | a' <- everyone]
          judged btc everyone [q] allSpent tx `shouldBe` Nothing

  it "counts a P2PKH output that holds tokens under its address (Bitcoin Cash)" $ do
    let a = pkh 1
        b = pkh 2
        p = parent 1 [unspentCoin (lockTo a)]
    judged bch [] [p] [(a, Has 1 1000 1000), (b, spentBefore)] (txOf [coinOf p 0] [withTokens (lockTo b)])
      `shouldBe` Just (PaysSpent b)
    judged bch [] [p] [(a, Has 1 1000 1000)] (txOf [coinOf p 0] [lockTo b, withTokens (lockTo b)])
      `shouldBe` Just (PaysTwice b)

  describe "the rule reported" $ do
    let a = pkh 1
        b = pkh 2
        c = pkh 3
        p = parent 1 [unspentCoin (lockTo a), unspentCoin (lockTo b), unspentCoin (lockTo b)]
        has = [(a, Has 1 1000 1000), (b, Has 2 2000 2000), (c, spentBefore)]
    it "is the first broken, in the order 5, 1, 2, 3, 4" $ do
      let showsKey = p2pk (key True 9)
      judged btc [] [p] has (txOf [coinOf p 1] [lockTo c, lockTo a, lockTo a, showsKey])
        `shouldBe` Just (LeavesCoins b)
      judged btc [] [p] has (txOf (map (coinOf p) [0, 1, 2]) [lockTo a, lockTo a, lockTo c, showsKey])
        `shouldBe` Just (LeavesCoins a)
      judged btc [] [p] has (txOf (map (coinOf p) [0, 1, 2]) [showsKey, lockTo c, lockTo c])
        `shouldBe` Just (PaysSpent c)
      judged btc [] [p] has (txOf (map (coinOf p) [0, 1, 2]) [showsKey, lockTo (pkh 4), lockTo (pkh 4)])
        `shouldBe` Just (PaysTwice (pkh 4))
      judged btc [] [p] has (txOf (map (coinOf p) [0, 1, 2]) [lockTo (pkh 4), showsKey])
        `shouldBe` Just (ShowsKey (pubKeyAddr (key True 9)))
    it "names the first address that breaks it: inputs in input order, then outputs in output order" $ do
      judged btc [] [p] has (txOf [coinOf p 1, coinOf p 0] [lockTo b, lockTo a])
        `shouldBe` Just (LeavesCoins b)
      judged btc [] [p] has (txOf [coinOf p 0, coinOf p 1] [lockTo b, lockTo a])
        `shouldBe` Just (LeavesCoins a)
      judged btc [] [p] ((pkh 5, spentBefore) : has) (txOf (map (coinOf p) [0, 1, 2]) [lockTo (pkh 5), lockTo c])
        `shouldBe` Just (PaysSpent (pkh 5))

  it "words each refusal as the store answers it" $ do
    let o = OutPoint (TxHash (sha256 ("x" :: ByteString))) 2
    exposureText (PaysSpent (pkh 2) :: Exposure 'Btc)
      `shouldBe` "Not sent: the transaction pays " <> addrText (pkh 2) <> ", which has spent before"
    exposureText (Unplaced o :: Exposure 'Btc)
      `shouldBe` "Not sent: the store does not have the output "
        <> txHashToHex o.hash
        <> ":2 that the transaction spends"
  where
    addrText :: Address 'Btc -> Text
    addrText = addrToText
    -- the addresses of the key of a number, of every kind on Bitcoin
    kinds :: Word8 -> [Address 'Btc]
    kinds n = [pkh n, wpkh n, shwpkh n, sh n, wsh n, taprootOf n]
    -- a locking script of one of them, or a P2PK script of its key, and
    -- whether the view has it spent
    lockGen = do
      n <- elements [1 .. 4]
      s <- elements (p2pk (key True n) : map lockTo (kinds n))
      (s,) <$> arbitrary
