-- |
-- Module      : Haskoin.Store.ContainersSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The Containerfiles of the repository (@containers\/@,
-- @docs\/containers.md@): the images of the nodes and of Valkey that the
-- tests run, read as text: what a reader of the files is promised,
-- checked without building them. That the images build and run is shown
-- by every test of a node or of Valkey, which runs them
-- ("Haskoin.Store.Integration.Image"). The images of the pods are built
-- by Nix, from no Containerfile ("Haskoin.Store.QuadletSpec").
module Haskoin.Store.ContainersSpec (spec) where

import Data.ByteString.Char8 qualified as C8
import Data.Char (isHexDigit)
import Data.List (isInfixOf, isPrefixOf)
import Haskoin.Store.Integration.Image
  ( bchnContainerfile,
    coreContainerfile,
    toolsImage,
    valkeyContainerfile,
  )
import Test.Hspec
import Test.Podman (Image (..), ImageSpec (..))

spec :: Spec
spec = do
  describe "Every image" $ do
    it "starts from the same base, by its digest, and the same snapshot of the archive" $ do
      let pins f = [l | l <- f, any (`isPrefixOf` l) ["ARG BASE=", "ARG SNAPSHOT="]]
      map pins [bchn, valkey] `shouldBe` [pins core, pins core]
      pins core `shouldSatisfy` any ("ARG BASE=docker.io/library/ubuntu@sha256:" `isPrefixOf`)
    it "takes its packages from the snapshot alone, never from the live archive" $
      mapM_
        ( \whole -> do
            -- the comments of a recipe may name what it avoids
            let f = filter (not . ("#" `isPrefixOf`)) whole
            -- apt's own --snapshot reads the live archive as well, whose
            -- indexes at times disagree with themselves: a build then fails
            f `shouldSatisfy` not . any ("--snapshot" `isInfixOf`)
            f `shouldSatisfy` not . any ("archive.ubuntu.com" `isInfixOf`)
            f `shouldSatisfy` not . any ("security.ubuntu.com" `isInfixOf`)
            -- the base writes the list of sources, and every step reads it
            let sources = [l | l <- stage "base" f, "URIs: " `isInfixOf` l]
            sources `shouldSatisfy` ((== 1) . length)
            sources `shouldSatisfy` all ("https://snapshot.ubuntu.com/ubuntu/${SNAPSHOT}/" `isInfixOf`)
            stage "base" f `shouldSatisfy` any ("> /etc/apt/sources.list.d/ubuntu.sources" `isInfixOf`)
        )
        [core, bchn, valkey, tools]
    it "runs as an ordinary user, never as root of its container" $
      mapM_ (\f -> lastUser f `shouldSatisfy` maybe False (`notElem` ["root", "0", "0:0"])) [core, bchn, valkey]
  describe "Each node's image" $ do
    it "pins a version and the SHA-256 of the archive for each architecture" $
      mapM_
        ( \f -> do
            [l | l <- f, "ARG VERSION=" `isPrefixOf` l] `shouldSatisfy` ((== 1) . length)
            mapM_ (\arch -> argOf ("SHA256_" <> arch) f `shouldSatisfy` maybe False sha256) ["AMD64", "ARM64"]
        )
        [core, bchn]
    it "checks the archive against the pins, in a stage after the download" $
      mapM_
        ( \f -> do
            let check = stage "check" f
            check `shouldSatisfy` any ("amd64) h=${SHA256_AMD64}" `isInfixOf`)
            check `shouldSatisfy` any ("arm64) h=${SHA256_ARM64}" `isInfixOf`)
            check `shouldSatisfy` any ("sha256sum /release.tar.gz" `isInfixOf`)
        )
        [core, bchn]
    it "downloads in a stage that names no hash, so that a new hash downloads nothing again" $
      mapM_
        ( \f -> do
            stage "fetch" f `shouldSatisfy` any ("curl -fsSL -o /release.tar.gz" `isInfixOf`)
            stage "fetch" f `shouldSatisfy` all (not . ("SHA256" `isInfixOf`))
        )
        [core, bchn]
    it "keeps neither the archive nor curl in the image" $
      mapM_
        ( \f -> do
            stage "" f `shouldSatisfy` any ("COPY --from=check" `isInfixOf`)
            stage "" f `shouldSatisfy` all (\l -> not (any (`isInfixOf` l) ["curl", "release.tar.gz"]))
        )
        [core, bchn]
  where
    core = lines (C8.unpack coreContainerfile)
    bchn = lines (C8.unpack bchnContainerfile)
    valkey = lines (C8.unpack valkeyContainerfile)
    -- the image of the tests' own tools: the recipe of Valkey and one step
    tools = case toolsImage of
      Built s -> lines (C8.unpack s.containerfile)
      _ -> error "the image of the tools is built from a recipe"
    lastUser f = case reverse [drop 5 l | l <- f, "USER " `isPrefixOf` l] of
      u : _ -> Just u
      [] -> Nothing
    argOf name f = case [drop (length name + 5) l | l <- f, ("ARG " <> name <> "=") `isPrefixOf` l] of
      [v] -> Just v
      _ -> Nothing
    sha256 v = length v == 64 && all isHexDigit v

-- | The lines of a stage of a Containerfile, without its comments: the
-- one named, from its @FROM@ to the next, or with no name the last, the
-- image itself.
stage :: String -> [String] -> [String]
stage name f = filter (not . ("#" `isPrefixOf`)) (takeWhile (not . from) (drop 1 start))
  where
    from = ("FROM " `isPrefixOf`)
    start
      | null name = case reverse (breaks f) of
          s : _ -> s
          [] -> []
      | otherwise = dropWhile (\l -> not (from l && (" AS " <> name) `isInfixOf` l)) f
    -- the lines from each FROM
    breaks ls = case dropWhile (not . from) ls of
      [] -> []
      (l : rest) -> (l : takeWhile (not . from) rest) : breaks rest
