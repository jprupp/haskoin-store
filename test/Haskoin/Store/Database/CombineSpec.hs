{-# LANGUAGE RecordWildCards #-}

-- | The records of the sediment folder ("Haskoin.Store.Database.Records")
-- and the combine of each sorted run: the bytes of each kind of record,
-- fixed; each decoder reading back what its encoder writes; and each
-- combine associative, as the library needs, and giving the sums and the
-- order that its run needs.
module Haskoin.Store.Database.CombineSpec (spec) where

import Control.Exception (evaluate)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (Serial, decode, encode)
import Data.List (nub, sortOn)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin
  ( Address (..),
    BlockHeader,
    Hash160,
    Hash256,
    Net (..),
    TxHash,
    addressToScriptBS,
    decodeHex,
    encodeHex,
    ripemd160,
    sha256,
  )
import Haskoin.Store.Database.Records
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.Settled.Files.Spenders (Spender (..))
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash, arbitraryBlockHeader)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTxHash)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = describe "the records of the sediment folder" $ do
  describe "numbers in few bytes" $ do
    it "has the bytes of MIDI files" $
      map (encodeHex . vlq) [0, 127, 128, 300, 0x3fff, 0x4000, maxBound]
        `shouldBe` ["00", "7f", "8100", "822c", "ff7f", "818000", "81ffffffffffffffff7f"]
    it "refuses a number cut short, a first group of zeros and more than 64 bits" $ do
      vlqAt (hex "81") 0 `shouldBe` Number 0 1 (Just "a number cut short")
      vlqAt (hex "8001") 0 `shouldBe` Number 0 0 (Just "a number with a first group of zeros")
      vlqAt (hex "8280808080808080808000") 0 `shouldBe` Number 0 9 (Just "a number of more than 64 bits")
    prop "reads back every number, and where it ends" $
      forAll number $
        \n -> vlqAt (vlq n <> "\x2a") 0 === Number n (BS.length (vlq n)) Nothing

  describe "the bytes of each kind" $
    mapM_ golden goldens

  describe "read back what they write" $ do
    prop "block records" $
      forAll genBlockRecord $
        \r -> decodeBlockRecord (encodeBlockRecord r) === Right r
    prop "tx records, txids, tx numbers and spenders" $
      forAll ((,,,) <$> genTxRecord <*> arbitraryTxHash <*> arbitrary <*> (Spender <$> arbitrary <*> arbitrary)) $
        \(r, h, n, s) ->
          ( decodeTxRecord (encodeTxRecord r),
            decodeTxId (encodeTxId h),
            decodeTxNumber (encodeTxNumber n),
            decodeSpender (encodeSpender s)
          )
            === (Right r, Right h, Right n, Right s)
    prop "keys of the runs"
      $ forAll
        ((,,,,) <$> genAddressKey <*> arbitraryTxHash <*> arbitrary <*> arbitrary <*> genHolderAddress)
      $ \(a, c, n, i, h) ->
        conjoin
          [ decodeAddressesKey (balanceKey a) === Right (BalanceOf a),
            decodeAddressesKey (rowKey a (min n (maxBound - 1))) === Right (RowOf a (min n (maxBound - 1))),
            decodeCoinKey (coinKey a n i) === Right (a, n, i),
            conjoin
              [ decodeTokensKey (tokensKey k) === Right k
              | k <-
                  [TokBalOf a c, HolderOf c h, CatTxOf c n, CatOutOf c n i]
              ],
            map (BS.length . tokensKey) [TokBalOf a c, HolderOf c h, CatTxOf c n, CatOutOf c n i] === replicate 4 66
          ]
    prop "the keys of the holders of a category sort as the bytes of their addresses" $
      forAll ((,,) <$> arbitraryTxHash <*> genHolderAddress <*> genHolderAddress) $ \(c, a, b) ->
        compare (tokensKey (HolderOf c a)) (tokensKey (HolderOf c b)) === compare a b
    prop "values of the runs"
      $ forAll
        ((,,,,) <$> genBalVal <*> genTokBalVal <*> btcAddress <*> number <*> arbitraryTxHash)
      $ \(b, t, address, amount, txid) ->
        conjoin
          [ decodeBalance (encodeBalance b) === Right b,
            decodeTokBal (encodeTokBal t) === Right t,
            decodeCatOut (encodeCatOut category (OutVal amount "\x6a\x01"))
              === Right (category, OutVal amount "\x6a\x01"),
            decodeCoin address (encodeCoin address txid amount "\x6a") === Right (txid, amount, "\x6a"),
            case addressToScriptBS address of
              Just script ->
                decodeCoin address (encodeCoin address txid amount script) === Right (txid, amount, script)
              Nothing -> property True
          ]
    it "refuses records of another size and a balance with bytes after it" $ do
      decodeBlockRecord (BS.replicate 223 0) `shouldBe` Left "a block record of 223 bytes"
      decodeBalance (hex "0000000000" <> "\0") `shouldBe` Left "a balance with 1 bytes after it"
      decodeBalance (hex "00008001") `shouldBe` Left "a number with a first group of zeros"
      decodeBalance (hex "000000") `shouldBe` Left "a number cut short"
      decodeTokBal (BS.replicate 39 0) `shouldBe` Left "a token balance of 39 bytes"
      decodeAddressesKey (BS.replicate 15 0) `shouldBe` Left "a key of addresses of 15 bytes"
      decodeCatOut (encodeCatOut category (OutVal 1 "\x6a") <> "\0")
        `shouldBe` Left "an unspent output of a category with bytes after it"
    it "refuses a key of tokens whose end is not zeros, or a holder of an unknown kind of address" $ do
      let changeLast k = BS.init k <> BS.singleton 1
      mapM_
        (\k -> decodeTokensKey (changeLast (tokensKey k)) `shouldBe` Left "a key of tokens whose end is not zeros")
        [TokBalOf akey category, HolderOf category (addressBytes p2pkh), CatTxOf category 7, CatOutOf category 7 2]
      decodeTokensKey (BS.take 65 (tokensKey (CatTxOf category 7))) `shouldBe` Left "a key of tokens of 65 bytes"
      decodeTokensKey (BS.cons 0x14 (encode category) <> BS.cons 4 (BS.replicate 32 0))
        `shouldBe` Left "a holder key of an unknown kind of address"
      evaluate (tokensKey (HolderOf category (BS.cons 4 (BS.replicate 20 0)))) `shouldThrow` anyErrorCall
      evaluate (tokensKey (HolderOf category (BS.cons 5 (BS.replicate 20 0)))) `shouldThrow` anyErrorCall

  describe "the combine of addresses" $ do
    it "adds a balance and its differences, modulo 2^64" $ do
      let had = BalVal {confirmed = 5000, unconfirmed = 0, utxo = 2, txs = 7, received = 9000}
          spent = BalVal {confirmed = negate 3000, unconfirmed = 0, utxo = negate 1, txs = 1, received = 0}
      combineAddresses balance (encodeBalance had) (encodeBalance spent)
        `shouldBe` encodeBalance BalVal {confirmed = 2000, unconfirmed = 0, utxo = 1, txs = 8, received = 9000}
      let coins = encodeBalance (BalVal 0 0 0 0 (2 ^ (63 :: Int) - 1))
      foldl1 (combineAddresses balance) (replicate 3 coins)
        `shouldBe` encodeBalance (BalVal 0 0 0 0 (2 ^ (63 :: Int) - 3))
    it "keeps a balance of zeros: it never deletes" $ do
      let b = BalVal 5 0 1 1 5
          minus = BalVal (negate 5) 0 (negate 1) (negate 1) (negate 5)
      combineAddresses balance (encodeBalance b) (encodeBalance minus) `shouldBe` hex "0000000000"
    it "takes an empty record for nothing" $ do
      combineAddresses balance "" (encodeBalance (BalVal 1 2 3 4 5)) `shouldBe` hex "0102030405"
      combineAddresses balance (encodeBalance (BalVal 1 2 3 4 5)) "" `shouldBe` hex "0102030405"
      combineAddresses row "" (rowOf [Entry 3 1 0]) `shouldBe` rowOf [Entry 3 1 0]
    it "puts the newer entries of a history in front" $
      combineAddresses row (rowOf [Entry 5 100 0, Entry 2 0 7]) (rowOf [Entry 9 1 0, Entry 8 0 50])
        `shouldBe` rowOf [Entry 9 1 0, Entry 8 0 50, Entry 5 100 0, Entry 2 0 7]
    it "makes one entry of the two of one transaction where two records meet" $
      combineAddresses row (rowOf [Entry 5 100 0, Entry 2 0 7]) (rowOf [Entry 9 1 0, Entry 5 0 50])
        `shouldBe` rowOf [Entry 9 1 0, Entry 5 100 50, Entry 2 0 7]
    it "refuses a balance that is not one, and a row cut short" $ do
      evaluate (combineAddresses balance (hex "01") (encodeBalance (BalVal 1 2 3 4 5))) `shouldThrow` anyErrorCall
      evaluate (combineAddresses row (hex "0005") (rowOf [Entry 9 1 0])) `shouldThrow` anyErrorCall
    prop "is associative for balances, empty records with them" $
      forAll ((,,) <$> genBalance <*> genBalance <*> genBalance) $ \(a, b, c) ->
        associative combineAddresses balance a b c
    prop "is associative for rows, with the entries of one transaction where they meet" $
      forAll genRows $
        \(a, b, c) -> associative combineAddresses row a b c
    prop "gives the entries of all the rows, newest first, one per transaction" $
      forAll genRows $ \(a, b, c) ->
        let joined = combineAddresses row (combineAddresses row a b) c
            numbers = either (const []) (map (.number)) (decodeEntries 16 0 joined)
         in numbers === sortOn Down (nub numbers)

  describe "the combine of coins" $ do
    it "takes the newer record, and an empty one deletes" $ do
      combineCoins coin "\x01" "\x02" `shouldBe` "\x02"
      combineCoins coin "\x01" "" `shouldBe` ""
    prop "is associative" $
      forAll ((,,) <$> bytes <*> bytes <*> bytes) $
        \(a, b, c) -> associative combineCoins coin a b c

  describe "the combine of tokens" $ do
    it "adds token balances, stopping the amount received at 2^64 - 1" $ do
      let had = TokBalVal {amount = 50, nfts = 1, outputs = 2, count = 3, received = maxBound}
          spent = TokBalVal (negate 20) 0 (negate 1) 1 0
      combineTokens tokBal (encodeTokBal had) (encodeTokBal spent)
        `shouldBe` encodeTokBal TokBalVal {amount = 30, nfts = 1, outputs = 1, count = 4, received = maxBound}
      let supply = encodeTokBal (TokBalVal 0 0 0 0 (2 ^ (63 :: Int) - 1))
      foldl1 (combineTokens tokBal) (replicate 3 supply) `shouldBe` encodeTokBal (TokBalVal 0 0 0 0 (maxBound))
    it "adds the balances of holders" $
      combineTokens holder (encodeTokBal (TokBalVal 1 0 1 1 1)) (encodeTokBal (TokBalVal 2 0 0 1 2))
        `shouldBe` encodeTokBal (TokBalVal 3 0 1 2 3)
    it "keeps token balances and holders of zeros" $
      combineTokens
        tokBal
        (encodeTokBal (TokBalVal 1 0 1 1 0))
        (encodeTokBal (TokBalVal (negate 1) 0 (negate 1) (negate 1) 0))
        `shouldBe` BS.replicate 40 0
    it "takes the newer transaction or output of a category, and an empty one deletes" $ do
      combineTokens catTx (encodeCatTx category) "" `shouldBe` ""
      let output = encodeCatOut category (OutVal 1 "\x6a")
      combineTokens catOut "" output `shouldBe` output
    it "refuses a key of another kind" $
      evaluate (combineTokens (BS.cons 0x20 (BS.replicate 65 0)) "\x01" "\x02") `shouldThrow` anyErrorCall
    prop "is associative for every kind" $
      forAll ((,,) <$> genTokBal <*> genTokBal <*> genTokBal) $ \(a, b, c) ->
        forAll ((,,) <$> genHolder <*> genHolder <*> genHolder) $ \(d, e, f) ->
          forAll ((,,) <$> bytes <*> bytes <*> bytes) $ \(g, h, i) ->
            conjoin
              [ associative combineTokens tokBal a b c,
                associative combineTokens holder d e f,
                associative combineTokens catTx g h i,
                associative combineTokens catOut g h i
              ]
  where
    golden (name, value, chunks) = it name (encodeHex value `shouldBe` T.concat chunks)

-- | A combine is associative where older, middle and newer records give
-- the same, whichever two combine first.
associative ::
  (ByteString -> ByteString -> ByteString -> ByteString) ->
  ByteString ->
  ByteString ->
  ByteString ->
  ByteString ->
  Property
associative f key a b c = f key (f key a b) c === f key a (f key b c)

-------------------------------------------------------------------------------
-- The bytes of each kind of record
-------------------------------------------------------------------------------

goldens :: [(String, ByteString, [Text])]
goldens =
  [ ("a block record", encodeBlockRecord block0, blockHex <> ["000000000000000000000000"]),
    ( "a block record with an undo record",
      encodeBlockRecord block0 {undo = Just (Place 0 100 40)},
      blockHex <> ["0000006400000028", "01", "000000"]
    ),
    ( "a tx record",
      encodeTxRecord (TxRecord category 1 0x0203 0x04050607),
      [countHex, "00000001", "00000203", "04050607"]
    ),
    ("a txid", encodeTxId category, [countHex]),
    ("a tx number", encodeTxNumber 0x01020304, ["01020304"]),
    ("a spender (stamp, then input; both big-endian)", encodeSpender (Spender 0x01020304 5), ["01020304", "00000005"]),
    ("the bytes of an address", addressBytes p2pkh, ["00a79b7a52e65daf53d3a04d9120eb5cd6268bc674"]),
    ("an address key, with SHA-256 for the keyed hash", addressKeyBytes akey, [akeyHex]),
    ("the key of a balance", balanceKey akey, [akeyHex, "00000000"]),
    ("the key of a row", rowKey akey 5, [akeyHex, "fffffffa"]),
    ("the key of a coin", coinKey akey 7 2, [akeyHex, "fffffff802000000"]),
    ("the key of a token balance", tokensKey (TokBalOf akey category), ["13", akeyHex, countHex, zeros 21]),
    ( "the key of a holder of a pay to public key hash",
      tokensKey (HolderOf category (addressBytes p2pkh)),
      ["14", countHex, "00a79b7a52e65daf53d3a04d9120eb5cd6268bc674", zeros 12]
    ),
    ( "the key of a holder of a pay to script hash of 32 bytes",
      tokensKey (HolderOf category (addressBytes sh32)),
      ["14", countHex, "05", encodeHex (encode (sha256 ("script" :: ByteString)))]
    ),
    ("the key of a transaction of a category", tokensKey (CatTxOf category 7), ["15", countHex, "fffffff8", zeros 29]),
    ( "the key of an output of a category",
      tokensKey (CatOutOf category 7 2),
      ["16", countHex, "fffffff8", "02000000", zeros 25]
    ),
    ("a balance", encodeBalance (BalVal 1 0 300 2 maxBound), ["0100822c02", "81ffffffffffffffff7f"]),
    ( "a row",
      rowOf [Entry 0x12345 0 70000, Entry 0x12344 0x0102030405 0],
      ["234503011170", "2344500102030405"]
    ),
    ("a coin of a standard script", encodeCoin p2pkh category 0x0102 p2pkhScript, ["0000000000000102", countHex]),
    ("a coin of another script", encodeCoin p2pkh category 0x0102 "\x6a", ["0000000000000102", countHex, "6a"]),
    ( "a token balance",
      encodeTokBal (TokBalVal 1 2 3 4 5),
      [T.concat ["000000000000000" <> n | n <- ["1", "2", "3", "4", "5"]]]
    ),
    ("a transaction of a category", encodeCatTx category, [countHex]),
    ( "an output of a category",
      encodeCatOut category (OutVal 0x0102 "\x6a"),
      [countHex, "0000000000000102", "0000000000000001", "6a"]
    )
  ]

-- | The first 212 bytes of 'block0', up to its undo place: header, hash,
-- chain work, then the numbers, all most significant byte first.
blockHex :: [Text]
blockHex =
  [ "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd\
    \7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4adae5494dffff7f2002000000",
    countHex,
    "0000000000000000000000000000000000000000000000000000000000000002",
    "0000011d00000474" <> "00000001",
    "0000000000000000" <> "0000000000000000",
    "00000001",
    "000000012a05f200" <> "0000000000000000" <> "000000012a05f200",
    "00000000" <> "00000008" <> "0000011d"
  ]

-- | The genesis block of regtest, with a hash of the bytes 0 to 31.
block0 :: BlockRecord
block0 =
  BlockRecord
    { header =
        fromHex
          "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd\
          \7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4adae5494dffff7f2002000000" ::
          BlockHeader,
      hash = fromHex countHex,
      work = 2,
      size = 285,
      weight = 1140,
      count = 1,
      first = 0,
      firstOutput = 0,
      outputCount = 1,
      outputs = 5000000000,
      fee = 0,
      subsidy = 5000000000,
      block = Place 0 8 285,
      undo = Nothing
    }

-- | The bytes 0 to 31.
countHex :: Text
countHex = encodeHex (BS.pack [0 .. 31])

-- | A category, and a txid: the bytes 0 to 31.
category :: TxHash
category = fromHex countHex

p2pkh :: Address 'Btc
p2pkh = PubKeyAddress (ripemd160 ("key" :: ByteString))

-- | An address of Bitcoin Cash with a hash of 32 bytes.
sh32 :: Address 'Bch
sh32 = Script32Address (sha256 ("script" :: ByteString))

-- | Zero bytes, in hex.
zeros :: Int -> Text
zeros n = T.replicate (2 * n) "0"

p2pkhScript :: ByteString
p2pkhScript = hex "76a914a79b7a52e65daf53d3a04d9120eb5cd6268bc67488ac"

-- | The key of 'p2pkh' with SHA-256 standing for the keyed hash, whose
-- bytes the library fixes.
akey :: AddressKey
akey = addressKey (encode . sha256) p2pkh

akeyHex :: Text
akeyHex = "f43ed23ca6dd1ba649a01611"

-------------------------------------------------------------------------------
-- Keys and values for the combines
-------------------------------------------------------------------------------

balance, row, coin, tokBal, holder, catTx, catOut :: ByteString
balance = balanceKey akey
row = rowKey akey 5
coin = coinKey akey 7 2
tokBal = tokensKey (TokBalOf akey category)
holder = tokensKey (HolderOf category (addressBytes p2pkh))
catTx = tokensKey (CatTxOf category 7)
catOut = tokensKey (CatOutOf category 7 2)

rowOf :: [Entry] -> ByteString
rowOf = encodeEntries 16

hex :: Text -> ByteString
hex t = maybe (error ("not hex: " <> T.unpack t)) id (decodeHex t)

fromHex :: (Serial a) => Text -> a
fromHex t = either error id (decode (hex t))

-------------------------------------------------------------------------------
-- Generators
-------------------------------------------------------------------------------

-- | Numbers of any size, small ones, and two's complements of small ones.
number :: Gen Word64
number = oneof [arbitrary, fromIntegral <$> choose (0, 300 :: Int), negate . fromIntegral <$> choose (1, 3 :: Int)]

received :: Gen Word64
received = oneof [arbitrary, fromIntegral <$> choose (0, 3 :: Int), pure maxBound]

genBalVal :: Gen BalVal
genBalVal = BalVal <$> number <*> number <*> number <*> number <*> number

-- | A token balance whose amount received is never a two's complement:
-- no record takes from it.
genTokBalVal :: Gen TokBalVal
genTokBalVal = TokBalVal <$> number <*> number <*> number <*> number <*> received

genBalance :: Gen ByteString
genBalance = frequency [(1, pure ""), (4, encodeBalance <$> genBalVal)]

genTokBal :: Gen ByteString
genTokBal = frequency [(1, pure ""), (4, encodeTokBal <$> genTokBalVal)]

genHolder :: Gen ByteString
genHolder = genTokBal

-- | The 'addressBytes' of an address of each kind that a script gives on
-- Bitcoin Cash: 21 bytes for the kinds of 20 bytes, 33 for that of 32.
genHolderAddress :: Gen ByteString
genHolderAddress =
  oneof
    [ addressBytes . (PubKeyAddress :: Hash160 -> Address 'Bch) . ripemd160 <$> bytes,
      addressBytes . (ScriptAddress :: Hash160 -> Address 'Bch) . ripemd160 <$> bytes,
      addressBytes . (Script32Address :: Hash256 -> Address 'Bch) . sha256 <$> bytes
    ]

bytes :: Gen ByteString
bytes = BS.pack <$> listOf arbitrary

btcAddress :: Gen (Address 'Btc)
btcAddress = arbitraryAddress

genAddressKey :: Gen AddressKey
genAddressKey = either error id . addressKeyFrom . BS.pack <$> vectorOf 12 arbitrary

genTxRecord :: Gen TxRecord
genTxRecord = TxRecord <$> arbitraryTxHash <*> arbitrary <*> arbitrary <*> arbitrary

genBlockRecord :: Gen BlockRecord
genBlockRecord = do
  header <- arbitraryBlockHeader
  hash <- arbitraryBlockHash
  work <- choose (0, 2 ^ (256 :: Int) - 1)
  file <- place
  block <- Place file <$> place <*> place
  undo <- oneof [pure Nothing, Just <$> (Place file <$> place <*> place)]
  size <- arbitrary
  weight <- arbitrary
  count <- arbitrary
  outputCount <- arbitrary
  first <- arbitrary
  firstOutput <- arbitrary
  outputs <- arbitrary
  fee <- arbitrary
  subsidy <- arbitrary
  pure BlockRecord {..}
  where
    place = fromIntegral <$> (arbitrary :: Gen Word32)

-- | Three rows of one span, older to newer: entries of numbers that go
-- down from the newer row to the older, where the last entry of a row
-- may be of the transaction of the first entry of the row before, as
-- when two records of one block meet; empty rows among them.
genRows :: Gen (ByteString, ByteString, ByteString)
genRows = do
  ns <- sortOn Down . nub <$> listOf (choose (0, 40 :: Word64))
  i <- choose (0, length ns)
  j <- choose (i, length ns)
  let (cs, rest) = splitAt i ns
      (bs, as) = splitAt (j - i) rest
  shareCB <- arbitrary
  shareBA <- arbitrary
  let bs' = if shareCB && not (null cs) then last cs : bs else bs
      as' = if shareBA && not (null bs') then last bs' : as else as
      entries = mapM (\n -> Entry n <$> small <*> small)
  (,,) <$> (rowOf <$> entries as') <*> (rowOf <$> entries bs') <*> (rowOf <$> entries cs)
  where
    small = oneof [pure 0, fromIntegral <$> choose (1, 100000 :: Int)]
