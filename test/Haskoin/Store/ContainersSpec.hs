-- |
-- Module      : Haskoin.Store.ContainersSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The table of the tests' images, @containers\/test-images@, which
-- @scripts\/publish-images@ writes (@docs\/containers.md@): that each image
-- is named once and pulled by its digest, so that every machine runs the
-- same image. That the images run is shown by every test of a node or of
-- Valkey ("Haskoin.Store.Integration.Image"); that their tags are the
-- versions that the flake builds, by @scripts\/check-nix-pins@.
module Haskoin.Store.ContainersSpec (spec) where

import Data.Char (isHexDigit)
import Data.List (sort, stripPrefix)
import Haskoin.Store.Integration.Image
  ( bchnImage,
    coreImage,
    testImages,
    toolsImage,
    valkeyImage,
  )
import Test.Hspec
import Test.Podman (Image (..))

spec :: Spec
spec = describe "The table of the tests' images" $ do
  it "lists the four images, each once" $
    sort [name | (name, _, _, _) <- testImages]
      `shouldBe` ["bitcoin-cash-node", "bitcoin-core", "tools", "valkey"]
  it "names each by its digest on ghcr.io, under its own name" $
    mapM_
      ( \(name, _, ref, _) ->
          (stripPrefix ("ghcr.io/jprupp/haskoin-test-" <> name <> "@") ref >>= sha256)
            `shouldBe` Just ()
      )
      testImages
  it "gives the content ID of each, which checks it against the source" $
    mapM_ (\(_, _, _, content) -> sha256 content `shouldBe` Just ()) testImages
  it "is where the tests take their images from" $
    [ref | Registry ref <- [coreImage, bchnImage, valkeyImage, toolsImage]]
      `shouldBe` [ref | n <- ["bitcoin-core", "bitcoin-cash-node", "valkey", "tools"], (m, _, ref, _) <- testImages, m == n]
  where
    sha256 s = case stripPrefix "sha256:" s of
      Just h | length h == 64 && all isHexDigit h -> Just ()
      _ -> Nothing
