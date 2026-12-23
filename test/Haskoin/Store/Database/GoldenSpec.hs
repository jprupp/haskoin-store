{-# LANGUAGE GADTs #-}

-- | Bytes that the store writes in its folder and in Redis
-- ("Haskoin.Store.Database.Types"), fixed: a release must read what an
-- earlier one wrote, whatever library encodes it. Each case is a value, the
-- bytes that its encoder writes, and its decoder reads the value back from
-- those bytes. The bytes were taken from the encoders of 3.0.0, which used
-- cereal; bytewise writes the same bytes. An address of Bitcoin is at the
-- network type of Bitcoin's regtest, and one of Bitcoin Cash at that of
-- Bitcoin Cash's regtest: the bytes of an address do not depend on the
-- network. The bytes of the records of the folder are in
-- "Haskoin.Store.Database.CombineSpec".
module Haskoin.Store.Database.GoldenSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (BigEndian (..), Serial, decode, encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Haskoin
  ( Address (..),
    BlockHash (..),
    BlockHeader (..),
    Net (..),
    cashAddress,
    decodeHex,
    encodeHex,
    ripemd160,
    sha256,
    witnessAddress,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Types
import Haskoin.Store.NodeFiles (Place (..))
import Test.Hspec

-- | A value of a type that the folder or the shared mempool keeps.
data Case where
  Case :: (Serial a, Eq a, Show a) => String -> a -> Case

spec :: Spec
spec = describe "the bytes that the store writes" $ do
  mapM_ golden cases
  it "has the entries of a row as they were" $
    encodeHex (encodeEntries 16 entries) `shouldBe` entriesHex
  it "has the places of the transactions of a block as they were" $
    encodeHex (let TxPlaces b = txPlaces [(81, 225), (306, 0x01020304)] in b) `shouldBe` placesHex
  where
    golden (Case name v, chunks) = it name $ do
      let hex = T.concat chunks
      encodeHex (encode v) `shouldBe` hex
      (decode =<< maybe (Left "not hex") Right (decodeHex hex)) `shouldBe` Right v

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
  [ (Case "OutVal" (OutVal 5000000000 script), ["000000012a05f200000000000000000876a91401020388ac"]),
    (Case "BlockRef" confirmed, ["01fff5519ffffffffc"]),
    (Case "BlockRef of the mempool" inPool, ["00ffffffff9aac0eff"]),
    ( Case "BlockHead" blockHead,
      [ "000cd140010101000000000000000f0f0e0d0c0b0a0908070605040302010000002094e39ab60d4ea948dd8c8b1c38a6",
        "eb99405a01dbd1086d249806195690eb57947975edd9e7393c229e744913fe0d0bb86fb4cf46906e2e51152137e20ad1",
        "5590b7072366194203177d9863ea00237c71003ceec10000000000000bea000000003b9aca00000000003b9aca7b0000",
        "0000000026940000000000000eb20000000012a05f20"
      ]
    ),
    ( Case "BlockHead of a side chain" blockHead {main = False, work = 0},
      [ "000cd1400000000000000000002094e39ab60d4ea948dd8c8b1c38a6eb99405a01dbd1086d249806195690eb57947975",
        "edd9e7393c229e744913fe0d0bb86fb4cf46906e2e51152137e20ad15590b7072366194203177d9863ea00237c71003c",
        "eec10000000000000bea000000003b9aca00000000003b9aca7b00000000000026940000000000000eb20000000012a0",
        "5f20"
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
    ( Case "BlockMode" (SharedFilesMode "/var/lib/bitcoind/blocks" "/a/b"),
      [ "01000000182f7661722f6c69622f626974636f696e642f626c6f636b73000000042f612f62"
      ]
    ),
    (Case "Word32" (BigEndian (0x01020304 :: Word32)), ["01020304"]),
    (Case "TxPlaces" (TxPlaces (BS.pack [0, 0, 0, 81, 0, 0, 0, 225])), ["00000051000000e1"]),
    (Case "PubKeyAddress" p2pkh, ["00a79b7a52e65daf53d3a04d9120eb5cd6268bc674"]),
    (Case "ScriptAddress" p2sh, ["015c76aec1993dec2672b85fa32e1c2760162d0182"]),
    (Case "WitnessPubKeyAddress" p2wpkh, ["026b4316809ae94545e754b8dea43f1565e1022865"]),
    ( Case "WitnessScriptAddress" p2wsh,
      [ "03bbee0205dc6d2a8eb00fdb3cdaca559e407077aaa6dca42deadd2b284f8f84d8"
      ]
    ),
    ( Case "OtherWitnessAddress" p2tr,
      [ "040100000000000000205a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a"
      ]
    ),
    ( Case "Script32Address" p2sh32,
      [ "05ea62d133e26c066768f3ae993af19fdc396539715f2f243dceee237af9487ad1"
      ]
    ),
    ( Case "OtherCashAddress" otherCash,
      [ "060200000000000000143333333333333333333333333333333333333333"
      ]
    ),
    ( Case "BalVal" (BalVal 1 2 3 4 0x0102030405060708),
      [ "00000000000000010000000000000002000000000000000300000000000000040102030405060708"
      ]
    ),
    ( Case "TokBalVal" (TokBalVal 0xffffffffffffffff 2 3 4 5),
      [ "ffffffffffffffff0000000000000002000000000000000300000000000000040000000000000005"
      ]
    ),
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
      slot = 1000000123,
      outputs = 9876,
      fee = 3762,
      subsidy = 312500000
    }

confirmed, inPool :: BlockRef
confirmed = BlockRef 700000 3
inPool = MemRef 1700000000

script :: ByteString
script = BS.pack [0x76, 0xa9, 0x14, 1, 2, 3, 0x88, 0xac]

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
