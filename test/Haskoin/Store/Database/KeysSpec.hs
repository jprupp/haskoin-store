-- | The keys of the database ("Haskoin.Store.Database.Types"): what the
-- encoder of each full key writes, its decoder reads back. Nothing but the
-- tests decodes some of them, such as t'BestKey', and a key whose two
-- halves disagree would go unseen until a reader needed it.
module Haskoin.Store.Database.KeysSpec (spec) where

import Data.ByteString qualified as B
import Data.Persist (Persist, decode, encode)
import Haskoin (Address, Net (..))
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Store.Database.Types
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Transaction (arbitraryOutPoint, arbitraryTxHash)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = describe "the keys of the database" $ do
  it "has the best block under 32 bytes of zeros, which read back" $ do
    encode BestKey `shouldBe` B.replicate 32 0
    decode (encode BestKey) `shouldBe` Right BestKey
  prop "read back what they write, for every full key" $
    conjoin
      [ back (AddrTxKey <$> address <*> choose (0, 0xffffff)),
        back (NumberKey <$> choose (0, 0xffffffffff)),
        back (AddrOutKey <$> address <*> block <*> arbitraryOutPoint),
        back (TxKey <$> arbitraryTxHash),
        back (UnspentKey <$> arbitraryOutPoint),
        back (SpenderKey <$> block <*> arbitrary),
        back (BlockKey <$> arbitraryBlockHash),
        back (BlockTxsKey <$> arbitraryBlockHash <*> arbitrary),
        back (BlockFileKey <$> arbitraryBlockHash),
        back (TxPlacesKey <$> arbitraryBlockHash),
        back (pure BlockModeKey),
        back (HeightKey <$> arbitrary),
        back (BalKey <$> address),
        back (TokBalKey <$> address <*> arbitraryTxHash),
        back (HolderKey <$> arbitraryTxHash <*> address),
        back (CatTxKey <$> arbitraryTxHash <*> (TxRef <$> block <*> arbitraryTxHash)),
        back (CatOutKey <$> arbitraryTxHash <*> block <*> arbitraryOutPoint),
        back (pure BestKey),
        back (pure VersionKey)
      ]
  prop "make the key of a row of a span from the bytes of an address as its encoder does" $
    forAll ((,) <$> address <*> choose (0, 0xffffff)) $ \(a, sp) ->
      addrTxKeyBytes sp (encode a) === encode (AddrTxKey a sp)
  where
    address = arbitraryAddress :: Gen (Address 'BtcRegTest)
    block = BlockRef <$> arbitrary <*> arbitrary

-- | Every key of the generator reads back as itself.
back :: (Persist k, Eq k, Show k) => Gen k -> Property
back keys = forAll keys $ \k -> decode (encode k) === Right k
