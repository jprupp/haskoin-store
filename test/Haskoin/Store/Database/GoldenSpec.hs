{-# LANGUAGE GADTs #-}

-- | The bytes of the database ("Haskoin.Store.Database.Types"), fixed: the
-- schema is final, so every key and value that the store writes must keep
-- the bytes it has, whatever library encodes it. Each case is a value, the
-- bytes that its encoder writes, and its decoder reads the value back from
-- those bytes. The bytes were taken from the encoders of 3.0.0, which used
-- cereal; persist writes the same bytes. An address of Bitcoin is at the
-- network type of Bitcoin's regtest, and one of Bitcoin Cash at that of
-- Bitcoin Cash's regtest: the bytes of an address do not depend on the
-- network.
module Haskoin.Store.Database.GoldenSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Persist (BigEndian (..), Persist, decode, encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Database.RocksDB qualified as R
import Database.RocksDB.Query (writeBatch)
import Haskoin
  ( Address (..),
    BlockHash (..),
    BlockHeader (..),
    Net (..),
    OutPoint (..),
    TxHash (..),
    btcRegTest,
    cashAddress,
    decodeHex,
    encodeHex,
    ripemd160,
    sha256,
    witnessAddress,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Store.Database.BlockIndex (getLeftForGood, leftForGoodOps)
import Haskoin.Store.Database.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Types
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeFiles (Place (..))
import Test.Hspec

-- | A value of a type that the database or the shared mempool keeps, or a
-- prefix of keys that a range query starts from. A prefix is only written,
-- never read back, so only its bytes are checked.
data Case where
  Case :: (Persist a, Eq a, Show a) => String -> a -> Case
  Prefix :: (Persist a) => String -> a -> Case

spec :: Spec
spec = describe "the bytes of the database" $ do
  mapM_ golden cases
  it "has the entries of a row as they were" $
    encodeHex (encodeEntries 16 entries) `shouldBe` entriesHex
  it "has the places of the transactions of a block as they were" $
    encodeHex (let TxPlaces b = txPlaces [(81, 225), (306, 0x01020304)] in b) `shouldBe` placesHex
  it "has the first block file that is not left for good as it was: four bytes, the most significant first" $
    withSystemTempDirectory "haskoin-store-golden-" $ \dir ->
      withLayeredReader btcRegTest 32 dir Nothing Nothing $ \db -> do
        writeBatch db.db [leftForGoodOps 0x01020304]
        R.get db.db "\x1d" `shouldReturn` Just "\x01\x02\x03\x04"
        getLeftForGood db `shouldReturn` Just 0x01020304
        R.put db.db "\x1d" "\x00\x00\x01\x02"
        getLeftForGood db `shouldReturn` Just 258
  where
    golden (Case name v, chunks) = it name $ do
      let hex = T.concat chunks
      encodeHex (encode v) `shouldBe` hex
      (decode =<< maybe (Left "not hex") Right (decodeHex hex)) `shouldBe` Right v
    golden (Prefix name v, chunks) =
      it name $
        encodeHex (encode v) `shouldBe` T.concat chunks

entries :: [Entry]
entries =
  [ entryOf 0x12345 0 70000 1000,
    entryOf 0x12344 0x0102030405 0 0,
    entryOf 7 5 6 0x010203040506
  ]

entriesHex :: Text
entriesHex = "2345030111700203e82344500102030405000711050606010203040506"

placesHex :: Text
placesHex = "00000051000000e10000013201020304"

cases :: [(Case, [Text])]
cases =
  [ (Case "AddrTxKey" (AddrTxKey p2pkh 0x123456), ["0500a79b7a52e65daf53d3a04d9120eb5cd6268bc674edcba9"]),
    (Case "AddrTxKey of span zero" (AddrTxKey p2wpkh 0), ["05026b4316809ae94545e754b8dea43f1565e1022865ffffff"]),
    (Prefix "AddrTxKeyA" (AddrTxKeyA p2sh), ["05015c76aec1993dec2672b85fa32e1c2760162d0182"]),
    (Prefix "AddrTxKeyS" (AddrTxKeyS :: AddrTxKey Btc), ["05"]),
    (Case "HistoryRow" (HistoryRow (BS.pack [1, 2, 3, 250])), ["010203fa"]),
    (Case "NumberKey" (NumberKey 0x0102030405), ["1ffefdfcfbfa"]),
    ( Case "NumberVal" (NumberVal 700000 block1),
      [ "000aae60b7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e2880"
      ]
    ),
    ( Case "AddrOutKey" (AddrOutKey p2wsh confirmed op),
      [ "0603bbee0205dc6d2a8eb00fdb3cdaca559e407077aaa6dca42deadd2b284f8f84d801fff5519ffffffffc7692c3ad35",
        "40bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed07000000"
      ]
    ),
    ( Case "AddrOutKey in the mempool" (AddrOutKey p2tr inPool op),
      [ "06040100000000000000205a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a00ffffffff",
        "9aac0eff7692c3ad3540bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed07000000"
      ]
    ),
    (Prefix "AddrOutKeyA" (AddrOutKeyA p2pkh), ["0600a79b7a52e65daf53d3a04d9120eb5cd6268bc674"]),
    ( Prefix "AddrOutKeyB" (AddrOutKeyB p2pkh confirmed),
      [ "0600a79b7a52e65daf53d3a04d9120eb5cd6268bc67401fff5519ffffffffc"
      ]
    ),
    (Prefix "AddrOutKeyS" (AddrOutKeyS :: AddrOutKey Btc), ["06"]),
    (Case "OutVal" (OutVal 5000000000 script), ["000000012a05f200000000000000000876a91401020388ac"]),
    (Case "TxKey" (TxKey tx1), ["027692c3ad3540bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed"]),
    (Prefix "TxKeyS" (TxKeyS (0xa1b2c3d4, 0xe5f6)), ["02a1b2c3d4e5f6"]),
    (Case "BlockRef of TxKey" confirmed, ["01fff5519ffffffffc"]),
    (Case "BlockRef of the mempool" inPool, ["00ffffffff9aac0eff"]),
    ( Case "UnspentKey" (UnspentKey op),
      [ "097692c3ad3540bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed00000007"
      ]
    ),
    ( Case "UnspentVal" (UnspentVal confirmed 123456789 script),
      [ "01fff5519ffffffffc00000000075bcd15000000000000000876a91401020388ac"
      ]
    ),
    ( Case "UnspentVal in the mempool" (UnspentVal inPool 0 BS.empty),
      [ "00ffffffff9aac0eff00000000000000000000000000000000"
      ]
    ),
    (Case "SpenderKey" (SpenderKey confirmed 3), ["1001fff5519ffffffffc00000003"]),
    (Prefix "SpenderKeyS" (SpenderKeyS confirmed), ["1001fff5519ffffffffc"]),
    (Case "SpenderVal" (SpenderVal confirmed 9), ["01fff5519ffffffffc00000009"]),
    (Case "BlockKey" (BlockKey block1), ["01b7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e2880"]),
    ( Case "BlockHead" blockHead,
      [ "000cd140010101000000000000000f0f0e0d0c0b0a0908070605040302010000002094e39ab60d4ea948dd8c8b1c38a6",
        "eb99405a01dbd1086d249806195690eb57947975edd9e7393c229e744913fe0d0bb86fb4cf46906e2e51152137e20ad1",
        "5590b7072366194203177d9863ea00237c71003ceec10000000000000bea000000003b9aca0000000000000026940000",
        "000000000eb20000000012a05f20"
      ]
    ),
    ( Case "BlockHead of a side chain" blockHead {main = False, work = 0},
      [ "000cd1400000000000000000002094e39ab60d4ea948dd8c8b1c38a6eb99405a01dbd1086d249806195690eb57947975",
        "edd9e7393c229e744913fe0d0bb86fb4cf46906e2e51152137e20ad15590b7072366194203177d9863ea00237c71003c",
        "eec10000000000000bea000000003b9aca0000000000000026940000000000000eb20000000012a05f20"
      ]
    ),
    ( Case "BlockTxsKey" (BlockTxsKey block1 2),
      [ "1eb7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e288000000002"
      ]
    ),
    ( Case "TxIdChunk" (TxIdChunk (BS.replicate 64 0xab)),
      [ "abababababababababababababababababababababababababababababababababababababababababababababababab",
        "abababababababababababababababab"
      ]
    ),
    ( Case "BlockFileKey" (BlockFileKey block1),
      [ "17b7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e2880"
      ]
    ),
    ( Case "BlockFileVal" (BlockFileVal (Place 1 8 285) (Just (Place 1 300 70000))),
      [ "00000001000000080000011d010000012c00011170"
      ]
    ),
    ( Case "BlockFileVal without undo" (BlockFileVal (Place 0x123456 0x7fffffff 1) Nothing),
      [ "001234567fffffff0000000100"
      ]
    ),
    (Case "BlockModeKey" BlockModeKey, ["1a"]),
    ( Case "BlockMode" (SharedFilesMode "/var/lib/bitcoind/blocks" "/a/b"),
      [ "01000000182f7661722f6c69622f626974636f696e642f626c6f636b73000000042f612f62"
      ]
    ),
    (Case "LeftForGoodKey" LeftForGoodKey, ["1d"]),
    (Case "Word32" (BigEndian (0x01020304 :: Word32)), ["01020304"]),
    (Case "Word32 of the version 24" (BigEndian (24 :: Word32)), ["00000018"]),
    (Case "TxPlacesKey" (TxPlacesKey block1), ["1bb7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e2880"]),
    (Case "TxPlaces" (TxPlaces (BS.pack [0, 0, 0, 81, 0, 0, 0, 225])), ["00000051000000e1"]),
    (Case "HeightKey" (HeightKey 840000), ["03000cd140"]),
    ( Case "list of BlockHash" (HeightVal [block1, block2]),
      [ "0000000000000002b7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e288094e39ab60d4ea948",
        "dd8c8b1c38a6eb99405a01dbd1086d249806195690eb5794"
      ]
    ),
    (Case "list of no BlockHash" (HeightVal []), ["0000000000000000"]),
    ( Case "list of one BlockHash" (HeightVal [block1]),
      ["0000000000000001b7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e2880"]
    ),
    (Case "BalKey of PubKeyAddress" (BalKey p2pkh), ["0400a79b7a52e65daf53d3a04d9120eb5cd6268bc674"]),
    (Case "BalKey of ScriptAddress" (BalKey p2sh), ["04015c76aec1993dec2672b85fa32e1c2760162d0182"]),
    (Case "BalKey of WitnessPubKeyAddress" (BalKey p2wpkh), ["04026b4316809ae94545e754b8dea43f1565e1022865"]),
    ( Case "BalKey of WitnessScriptAddress" (BalKey p2wsh),
      [ "0403bbee0205dc6d2a8eb00fdb3cdaca559e407077aaa6dca42deadd2b284f8f84d8"
      ]
    ),
    ( Case "BalKey of OtherWitnessAddress" (BalKey p2tr),
      [ "04040100000000000000205a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a"
      ]
    ),
    ( Case "BalKey of Script32Address" (BalKey p2sh32),
      [ "0405ea62d133e26c066768f3ae993af19fdc396539715f2f243dceee237af9487ad1"
      ]
    ),
    ( Case "BalKey of OtherCashAddress" (BalKey otherCash),
      [ "04060200000000000000143333333333333333333333333333333333333333"
      ]
    ),
    ( Case "BalVal" (BalVal 1 2 3 4 0x0102030405060708),
      [ "00000000000000010000000000000002000000000000000300000000000000040102030405060708"
      ]
    ),
    ( Case "TokBalKey" (TokBalKey p2pkh tx2),
      [ "1300a79b7a52e65daf53d3a04d9120eb5cd6268bc6743fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376",
        "b0dbe685e2f3"
      ]
    ),
    ( Prefix "TokBalKeyA" (TokBalKeyA p2sh32),
      ["1305ea62d133e26c066768f3ae993af19fdc396539715f2f243dceee237af9487ad1"]
    ),
    ( Case "HolderKey" (HolderKey tx2 p2pkh),
      [ "143fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f300a79b7a52e65daf53d3a04d9120eb",
        "5cd6268bc674"
      ]
    ),
    ( Prefix "HolderKeyC" (HolderKeyC tx2 :: HolderKey Btc),
      ["143fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f3"]
    ),
    ( Case "TokBalVal" (TokBalVal 0xffffffffffffffff 2 3 4 5),
      [ "ffffffffffffffff0000000000000002000000000000000300000000000000040000000000000005"
      ]
    ),
    ( Case "CatTxKey" (CatTxKey tx2 (TxRef confirmed tx1)),
      [ "153fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f301fff5519ffffffffc7692c3ad3540",
        "bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed"
      ]
    ),
    ( Case "CatTxKey in the mempool" (CatTxKey tx2 (TxRef inPool tx1)),
      [ "153fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f300ffffffff9aac0eff7692c3ad3540",
        "bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed"
      ]
    ),
    (Prefix "CatTxKeyC" (CatTxKeyC tx2), ["153fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f3"]),
    ( Prefix "CatTxKeyB" (CatTxKeyB tx2 confirmed),
      [ "153fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f301fff5519ffffffffc"
      ]
    ),
    ( Case "CatOutKey" (CatOutKey tx2 confirmed op),
      [ "163fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f301fff5519ffffffffc7692c3ad3540",
        "bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed07000000"
      ]
    ),
    (Prefix "CatOutKeyC" (CatOutKeyC tx2), ["163fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f3"]),
    ( Prefix "CatOutKeyB" (CatOutKeyB tx2 inPool),
      [ "163fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f300ffffffff9aac0eff"
      ]
    ),
    (Case "BestKey" BestKey, ["0000000000000000000000000000000000000000000000000000000000000000"]),
    (Case "VersionKey" VersionKey, ["0a"]),
    (Case "BlockHash" block1, ["b7259dc3a26b64dc29047edc2d016e9751c50ae3658e28700e9a415a296e2880"]),
    ( Case "MemSummary" (MemSummary 1 2 3 4 5 6 0x0102030405060708),
      [ "000000000000000100000000000000020000000000000003000000000000000400000000000000050000000000000006",
        "0102030405060708"
      ]
    ),
    ( Case "PoolTokens" (PoolTokens 1 2 3 4 5 6 7 0x0102030405060708),
      [ "000000000000000100000000000000020000000000000003000000000000000400000000000000050000000000000006",
        "00000000000000070102030405060708"
      ]
    ),
    ( Case "CategorySummary" (CategorySummary 1 2 0x0102030405060708),
      [ "000000000000000100000000000000020102030405060708"
      ]
    )
  ]

blockHead :: BlockHead
blockHead =
  BlockHead
    { height = 840000,
      main = True,
      work = 0x0102030405060708090a0b0c0d0e0f,
      header =
        BlockHeader
          { version = 0x20000000,
            prev = block2,
            merkle = sha256 ("merkle" :: ByteString),
            timestamp = 1713571767,
            bits = 0x17034219,
            nonce = 3932395645
          },
      size = 2325617,
      weight = 3993281,
      count = 3050,
      first = 1000000000,
      outputs = 9876,
      fee = 3762,
      subsidy = 312500000
    }

confirmed, inPool :: BlockRef
confirmed = BlockRef 700000 3
inPool = MemRef 1700000000

op :: OutPoint
op = OutPoint tx1 7

script :: ByteString
script = BS.pack [0x76, 0xa9, 0x14, 1, 2, 3, 0x88, 0xac]

tx1, tx2 :: TxHash
tx1 = TxHash (sha256 ("one" :: ByteString))
tx2 = TxHash (sha256 ("two" :: ByteString))

block1, block2 :: BlockHash
block1 = BlockHash (sha256 ("block one" :: ByteString))
block2 = BlockHash (sha256 ("block two" :: ByteString))

-- | The network types of the addresses of the cases.
type Btc = 'BtcRegTest

type Bch = 'BchRegTest

p2pkh, p2sh, p2wpkh, p2wsh, p2tr :: Address Btc
p2pkh = PubKeyAddress (ripemd160 ("key" :: ByteString))
p2sh = ScriptAddress (ripemd160 ("script" :: ByteString))
p2wpkh = WitnessPubKeyAddress (ripemd160 ("witness key" :: ByteString))
p2wsh = WitnessScriptAddress (sha256 ("witness script" :: ByteString))
p2tr = built "p2tr" (witnessAddress 1 (BS.replicate 32 0x5a))

p2sh32, otherCash :: Address Bch
p2sh32 = Script32Address (sha256 ("script 32" :: ByteString))
otherCash = built "otherCash" (cashAddress 2 (BS.replicate 20 0x33))

-- | An address that a smart constructor builds; a test value, so a refusal is
-- a bug in the test.
built :: String -> Maybe (Address n) -> Address n
built name = maybe (error ("cannot build " <> name)) id
