{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Which scripts have an address, and the address key of each, whoever
-- answers: haskoin-core through "Haskoin.Store.Settled.Scan.AddressKey", which
-- is the definition, and the kernel in C each run these cases.
--
-- Every key is the start of a SHA-256 from Python's hashlib, and the
-- regtest node says which of its outputs have an address.
module Haskoin.Store.Settled.Scan.KeyCases
  ( keysOfExamples,
  )
where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Store.Settled.Hex (hex)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey)
import Haskoin.Network.Constants (bch, btc, btcRegTest)
import Haskoin.Network.Data (Network)
import Test.Hspec

-- | The cases, for one function that gives the address key of a script
-- on a network.
keysOfExamples :: (Network -> ByteString -> Maybe AddressKey) -> Spec
keysOfExamples keyOn = do
  forM_ keyExamples $ \(what, script, key) ->
    it ("gives " <> what <> " on Bitcoin") $
      keyOn btc (hex script) `shouldBe` key
  it "gives no key on Bitcoin to a hash of 32 bytes between OP_HASH256 and OP_EQUAL, which has an address on Bitcoin Cash only" $
    (keyOn btc scriptHash32, keyOn bch scriptHash32) `shouldBe` (Nothing, Just "1f9fab8405403efffe62697f")
  it "gives no key on Bitcoin Cash to a witness program, which has an address on Bitcoin only" $
    keyOn bch (hex ("0014" <> T.replicate 40 "a")) `shouldBe` Nothing
  it "gives the same keys on Bitcoin Cash as on Bitcoin to a key hash script and to a script hash script" $
    (keyOn bch (hex ("76a914" <> T.replicate 40 "a" <> "88ac")), keyOn bch (hex ("a914" <> T.replicate 40 "a" <> "87")))
      `shouldBe` (Just "0ea5aa996d9cffea9ddd4202", Just "e14c56d77eab7b13407e51a4")
  it "gives a key on regtest to each output of the regtest node that the node gives an address, and to no other" $ do
    described <- loadChainAndStale
    [ output.script
      | node <- described,
        tx <- node.transactions,
        output <- tx.outputs,
        isJust (keyOn btcRegTest (hex output.script)) /= isJust output.address
      ]
      `shouldBe` []

-- | Scripts with the address key that each must have on Bitcoin.
-- The keys are from Python's hashlib.
keyExamples :: [(String, Text, Maybe AddressKey)]
keyExamples =
  [ ("the start of the SHA-256 of a script that pays to a key hash", "76a914" <> T.replicate 40 "a" <> "88ac", Just "0ea5aa996d9cffea9ddd4202"),
    ("the start of the SHA-256 of a script that pays to a script hash", "a914" <> T.replicate 40 "a" <> "87", Just "e14c56d77eab7b13407e51a4"),
    ("a key to a witness program of version 0 and 20 bytes", "0014" <> T.replicate 40 "a", Just "8532ec6785e391b2af968b57"),
    ("a key to a witness program of version 0 and 32 bytes", "0020" <> T.replicate 64 "a", Just "a82c01d1de5d6042294c817b"),
    ("a key to a witness program of version 1 and 32 bytes", "5120" <> T.replicate 64 "a", Just "9b1cb86b55d1af04b8024a46"),
    ("a key to the pay-to-anchor script, a witness program of version 1 and 2 bytes", "51024e73", Just "a6fe0f77b8f1ea889782e640"),
    ("a key to a witness program of version 16 and 2 bytes, the shortest", "6002aaaa", Just "1d53eee0bbd50a88826954fb"),
    ("a key to a witness program of version 1 and 40 bytes, the longest", "5128" <> T.replicate 80 "a", Just "3e80781fae8f208e2a56923f"),
    ("no key to a script that pays to a public key of 33 bytes", "2102b965f915a4ff8b476f86c0290299574ce67483380bf9254bbfa88364773ed313ac", Nothing),
    ("no key to an empty script", "", Nothing),
    ("no key to a script that holds data after OP_RETURN", "6a0f6861736b6f696e2d696e6465786572", Nothing),
    ("no key to a witness program of version 0 and 21 bytes", "0015" <> T.replicate 42 "a", Nothing),
    ("no key to a witness program of version 1 and 1 byte", "5101aa", Nothing),
    ("no key to a witness program of version 1 and 41 bytes", "5129" <> T.replicate 82 "a", Nothing),
    ("no key to a key hash script with a byte after it", "76a914" <> T.replicate 40 "a" <> "88ac00", Nothing),
    ("no key to a key hash script whose hash has 19 bytes", "76a913" <> T.replicate 38 "a" <> "88ac", Nothing),
    ("no key to a script hash script that ends with OP_EQUALVERIFY", "a914" <> T.replicate 40 "a" <> "88", Nothing),
    ("no key to a script hash script whose hash is pushed with OP_PUSHDATA1", "a94c14" <> T.replicate 40 "a" <> "87", Nothing)
  ]

-- | A hash of 32 bytes between OP_HASH256 and OP_EQUAL.
scriptHash32 :: ByteString
scriptHash32 = hex ("aa20" <> T.replicate 64 "a" <> "87")
