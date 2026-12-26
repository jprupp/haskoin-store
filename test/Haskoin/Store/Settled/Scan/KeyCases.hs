-- | Which scripts have an address, and the key of the address of each, for
-- whichever function answers: the cases take the function as an argument
-- (the kernel in C runs them in "Haskoin.Store.Settled.Kernel.ScanRecordsSpec").
--
-- The bytes of every address, as haskoin-core serializes it, are written
-- out here from the bytes of its script, and the regtest node says which of its outputs have an
-- address, and which.
module Haskoin.Store.Settled.Scan.KeyCases
  ( keysOfExamples,
  )
where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Short (ShortByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Network.Constants (KnownNetwork, bch, btc, btcRegTest)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.RecordCases (keyNamed, keyOfBytes)
import Test.Hspec

-- | The cases, for one function that gives the key, under
-- 'testSeed', of the address of a
-- script on a network.
keysOfExamples :: (forall n. (KnownNetwork n) => Network n -> ByteString -> Maybe ShortByteString) -> Spec
keysOfExamples keyOn = do
  forM_ addressExamples $ \(what, script, address) ->
    it ("gives the key of " <> what <> " on Bitcoin") $
      keyOn btc (hex script) `shouldBe` fmap keyOfBytes address
  it
    "gives no address on Bitcoin to a hash of 32 bytes between OP_HASH256 and OP_EQUAL, and tag 05 and the hash on \
    \Bitcoin Cash"
    $ (keyOn btc scriptHash32, keyOn bch scriptHash32) `shouldBe` (Nothing, Just (keyOfBytes ("05" <> aa 32)))
  it "gives no address on Bitcoin Cash to a witness program, which has an address on Bitcoin only" $
    keyOn bch (hex ("0014" <> aa 20)) `shouldBe` Nothing
  it "gives the same addresses on Bitcoin Cash as on Bitcoin to a key hash script and to a script hash script" $
    (keyOn bch (hex keyHashScript), keyOn bch (hex ("a914" <> aa 20 <> "87")))
      `shouldBe` (Just (keyOfBytes ("00" <> aa 20)), Just (keyOfBytes ("01" <> aa 20)))
  it "gives on Bitcoin Cash the address of the script after a token prefix: a category, flags 10 and an amount of 1" $
    keyOn bch (hex ("ef" <> aa 32 <> "10" <> "01" <> keyHashScript)) `shouldBe` Just (keyOfBytes ("00" <> aa 20))
  it "gives no address on Bitcoin Cash to a script that starts with ef and has no valid token prefix: flags 00" $
    keyOn bch (hex ("ef" <> aa 32 <> "00" <> keyHashScript)) `shouldBe` Nothing
  it
    "gives each output of the regtest node the key of the address that the node gives it, and no address to \
    \the others"
    $ do
      described <- loadChainAndStale
      [ output.script
        | node <- described,
          tx <- node.transactions,
          output <- tx.outputs,
          keyOn btcRegTest (hex output.script) /= fmap keyNamed output.address
        ]
        `shouldBe` []
  where
    keyHashScript = "76a914" <> aa 20 <> "88ac"

-- | Scripts with the bytes of the address that each must have on Bitcoin,
-- in hex.
addressExamples :: [(String, Text, Maybe Text)]
addressExamples =
  [ ( "tag 00 and the hash to a script that pays to a key hash",
      "76a914" <> aa 20 <> "88ac",
      Just ("00" <> aa 20)
    ),
    ( "tag 01 and the hash to a script that pays to a script hash",
      "a914" <> aa 20 <> "87",
      Just ("01" <> aa 20)
    ),
    ( "tag 02 and the program to a witness program of version 0 and 20 bytes",
      "0014" <> aa 20,
      Just ("02" <> aa 20)
    ),
    ( "tag 03 and the program to a witness program of version 0 and 32 bytes",
      "0020" <> aa 32,
      Just ("03" <> aa 32)
    ),
    ( "tag 04, version 1, length 32 in 8 bytes and the program to a witness program of version 1 and 32 bytes",
      "5120" <> aa 32,
      Just ("0401" <> "0000000000000020" <> aa 32)
    ),
    ( "tag 04, version 1 and length 2 to the pay-to-anchor script",
      "51024e73",
      Just ("0401" <> "0000000000000002" <> "4e73")
    ),
    ( "tag 04, version 16 and length 2 to a witness program of version 16 and 2 bytes, the shortest",
      "6002aaaa",
      Just ("0410" <> "0000000000000002" <> "aaaa")
    ),
    ( "tag 04, version 1 and length 40 to a witness program of version 1 and 40 bytes, the longest",
      "5128" <> aa 40,
      Just ("0401" <> "0000000000000028" <> aa 40)
    ),
    ("no address to a script that pays to a public key of 33 bytes", "21" <> "02" <> aa 32 <> "ac", Nothing),
    ("no address to an empty script", "", Nothing),
    ("no address to a script that holds data after OP_RETURN", "6a0f6861736b6f696e2d696e6465786572", Nothing),
    ("no address to a witness program of version 0 and 21 bytes", "0015" <> aa 21, Nothing),
    ("no address to a witness program of version 1 and 1 byte", "5101aa", Nothing),
    ("no address to a witness program of version 1 and 41 bytes", "5129" <> aa 41, Nothing),
    ("no address to a key hash script with a byte after it", "76a914" <> aa 20 <> "88ac00", Nothing),
    ("no address to a key hash script whose hash has 19 bytes", "76a913" <> aa 19 <> "88ac", Nothing),
    ("no address to a script hash script that ends with OP_EQUALVERIFY", "a914" <> aa 20 <> "88", Nothing),
    ("no address to a script hash script whose hash is pushed with OP_PUSHDATA1", "a94c14" <> aa 20 <> "87", Nothing)
  ]

-- | This count of bytes aa, in hex.
aa :: Int -> Text
aa count = T.replicate count "aa"

-- | A hash of 32 bytes between OP_HASH256 and OP_EQUAL.
scriptHash32 :: ByteString
scriptHash32 = hex ("aa20" <> aa 32 <> "87")
