{-# LANGUAGE OverloadedStrings #-}

-- | The manifest: one written out as text, the manifests that are
-- refused, the names that it can hold, and generated manifests.
module Haskoin.Store.Settled.Files.ManifestSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Either (isLeft)
import Data.ByteString.Short qualified as SBS
import Data.List (isInfixOf)
import Data.Maybe (fromJust, isNothing)
import Data.Set qualified as Set
import Haskoin.Store.Settled.Files.Manifest
import Haskoin.Store.Settled.Hex (blockHash)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..))
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, arbitrary, chooseInt, elements, forAll, listOf, listOf1, oneof, vectorOf, (===))

spec :: Spec
spec = do
  describe "encodeManifest" $ do
    it "writes an index with its recent files and two keys of the exact path as 14 lines of text" $
      encodeManifest withRecent `shouldBe` BC.unlines withRecentLines
    it "writes no line for the recent files of an index that the first build just wrote" $
      encodeManifest baseOnly `shouldBe` BC.unlines baseOnlyLines

  describe "decodeManifest" $ do
    it "reads an index with its recent files" $
      decodeManifest (BC.unlines withRecentLines) `shouldBe` Right withRecent
    it "reads an index without recent files" $
      decodeManifest (BC.unlines baseOnlyLines) `shouldBe` Right baseOnly
    it "refuses a manifest that was cut before its last line" $
      decodeManifest (BC.unlines (init baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses a manifest that was cut inside its last line" $
      decodeManifest (BC.init (BC.unlines baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses a file without a byte" $
      decodeManifest "" `shouldSatisfy` isLeft
    it "refuses another version of the format" $
      decodeManifest (BC.unlines ("haskoin-store-manifest 3" : drop 1 baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses version 1, which lists no key of the exact path, and says to bootstrap again" $
      either (\why -> "Bootstrap the store again" `isInfixOf` why) (const False)
        (decodeManifest (BC.unlines ("haskoin-store-manifest 1" : drop 1 (filter (/= "exact-keys") baseOnlyLines))))
        `shouldBe` True
    it "refuses a manifest without the line of the keys of the exact path" $
      decodeManifest (BC.unlines (filter (/= "exact-keys") baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses keys of the exact path that do not rise" $
      decodeManifest (BC.unlines (changed "exact-keys" ("exact-keys " <> keyOne <> " 0f4c2a1b9e8d7c6b5a493826")))
        `shouldSatisfy` isLeft
    it "refuses a key of the exact path that is there twice" $
      decodeManifest (BC.unlines (changed "exact-keys" ("exact-keys " <> keyOne <> " " <> keyOne)))
        `shouldSatisfy` isLeft
    it "refuses a key of the exact path that is not 12 bytes" $
      decodeManifest (BC.unlines (changed "exact-keys" "exact-keys 0f4c2a1b9e8d7c6b5a4938")) `shouldSatisfy` isLeft
    it "refuses a line that this version does not know" $
      decodeManifest (BC.unlines (init baseOnlyLines <> ["colour blue", "end"])) `shouldSatisfy` isLeft
    it "refuses a line that is there twice" $
      decodeManifest (BC.unlines (init baseOnlyLines <> ["height 5", "end"])) `shouldSatisfy` isLeft
    it "refuses a manifest without the line of the outputs" $
      decodeManifest (BC.unlines (filter (not . BC.isPrefixOf "outputs") baseOnlyLines)) `shouldSatisfy` isLeft
    it "refuses a height with a sign" $
      decodeManifest (BC.unlines (changed "height" "height -1")) `shouldSatisfy` isLeft
    it "refuses a count of transactions that 4 bytes do not hold" $
      -- 4,294,967,296 = 2^32
      decodeManifest (BC.unlines (changed "transactions" "transactions 4294967296")) `shouldSatisfy` isLeft
    it "refuses a number with a zero before it" $
      decodeManifest (BC.unlines (changed "height" "height 0978060")) `shouldSatisfy` isLeft
    it "refuses a hash that is not 32 bytes of hex" $
      decodeManifest (BC.unlines (changed "block" "block 00000000000000000001a0b2")) `shouldSatisfy` isLeft
    it "refuses a name with a folder in it" $
      decodeManifest (BC.unlines (changed "txs" "txs ../txs.dat")) `shouldSatisfy` isLeft
    it "refuses a sorted file without its size" $
      decodeManifest (BC.unlines (changed "txids-base" "txids-base txids.1 txids.1.keys")) `shouldSatisfy` isLeft
    prop "reads back what encodeManifest wrote" $
      forAll manifests $ \manifest -> decodeManifest (encodeManifest manifest) === Right manifest

  describe "fileName" $ do
    it "takes letters, digits, dots, dashes and underscores" $
      fmap fileNameText (fileName "addresses_Base-2.keys") `shouldBe` Just "addresses_Base-2.keys"
    it "refuses a name without a character" $
      fileName "" `shouldSatisfy` isNothing
    it "refuses the two names of folders, . and .." $
      map fileName [".", ".."] `shouldSatisfy` all isNothing
    it "refuses a name with a folder, a space or a line end" $
      map fileName ["a/b", "a b", "a\nb"] `shouldSatisfy` all isNothing
  where
    -- The lines of the manifest without recent files, with the line of
    -- this name replaced
    changed label line = [if (label <> " ") `BC.isPrefixOf` l || l == label then line else l | l <- baseOnlyLines]
    keyOne = "0f4c2a1b9e8d7c6b5a493827"

-- | The name of a file, which must be one that a manifest can hold.
name :: String -> FileName
name = fromJust . fileName

-- | An index at height 978,060 that the first build just wrote.
baseOnly :: Manifest
baseOnly =
  Manifest
    { height = 978060,
      hash = blockHash "00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
      txCount = 1489211034,
      outputCount = 4038170522,
      blocks = name "blocks.dat",
      txs = name "txs.dat",
      spenders = name "spenders.dat",
      txids = SortedFiles (SortedFile (name "txids.1") (name "txids.1.keys") 17870532408) Nothing,
      addresses = SortedFiles (SortedFile (name "addresses.1") (name "addresses.1.keys") 52204117730) Nothing,
      exactKeys = []
    }

-- | The lines of 'baseOnly'.
baseOnlyLines :: [ByteString]
baseOnlyLines =
  [ "haskoin-store-manifest 2",
    "height 978060",
    "block 00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
    "transactions 1489211034",
    "outputs 4038170522",
    "blocks blocks.dat",
    "txs txs.dat",
    "spenders spenders.dat",
    "txids-base txids.1 txids.1.keys 17870532408",
    "addresses-base addresses.1 addresses.1.keys 52204117730",
    "exact-keys",
    "end"
  ]

-- | The same index after a fold, with its two recent files.
withRecent :: Manifest
withRecent =
  Manifest
    { height = 978060,
      hash = blockHash "00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
      txCount = 1489211034,
      outputCount = 4038170522,
      blocks = name "blocks.dat",
      txs = name "txs.dat",
      spenders = name "spenders.dat",
      txids = SortedFiles (SortedFile (name "txids.1") (name "txids.1.keys") 17870532408) (Just (SortedFile (name "txids.2") (name "txids.2.keys") 20740512)),
      addresses =
        SortedFiles
          (SortedFile (name "addresses.1") (name "addresses.1.keys") 52204117730)
          (Just (SortedFile (name "addresses.2") (name "addresses.2.keys") 80112997)),
      exactKeys = ["0f4c2a1b9e8d7c6b5a493827", "a1b2c3d4e5f60718293a4b5c"]
    }

-- | The lines of 'withRecent'.
withRecentLines :: [ByteString]
withRecentLines =
  [ "haskoin-store-manifest 2",
    "height 978060",
    "block 00000000000000000001a0b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6",
    "transactions 1489211034",
    "outputs 4038170522",
    "blocks blocks.dat",
    "txs txs.dat",
    "spenders spenders.dat",
    "txids-base txids.1 txids.1.keys 17870532408",
    "txids-recent txids.2 txids.2.keys 20740512",
    "addresses-base addresses.1 addresses.1.keys 52204117730",
    "addresses-recent addresses.2 addresses.2.keys 80112997",
    "exact-keys 0f4c2a1b9e8d7c6b5a493827 a1b2c3d4e5f60718293a4b5c",
    "end"
  ]

-- | Manifests with any numbers and any names that a manifest can hold,
-- with and without recent files.
manifests :: Gen Manifest
manifests =
  Manifest
    <$> arbitrary
    <*> arbitraryBlockHash
    <*> arbitrary
    <*> arbitrary
    <*> names
    <*> names
    <*> names
    <*> sortedFiles
    <*> sortedFiles
    <*> (Set.toAscList . Set.fromList <$> listOf key)
  where
    key = AddressKey . SBS.pack <$> vectorOf 12 arbitrary
    names = name <$> listOf1 (elements (['a' .. 'z'] <> ['A' .. 'Z'] <> ['0' .. '9'] <> "_-")) :: Gen FileName
    sortedFile = SortedFile <$> names <*> names <*> chooseInt (0, maxBound)
    sortedFiles = SortedFiles <$> sortedFile <*> oneof [pure Nothing, Just <$> sortedFile]
