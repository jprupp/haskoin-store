module Haskoin.Store.Web.PiecesSpec (spec) where

import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Haskoin.Store.Web.Pieces (Sizes (..), evenly, named, pieced, weighed)
import Test.Hspec
import Warpy.Stream (Stream (..))

-- | The pages of what the database names. warpy-server's tests hold those
-- of how pages are read and written.
spec :: Spec
spec = describe "the pages of keys" $ do
  it "cuts keys into pages of the size, and the last of what is left" $ do
    read' <- newIORef []
    let fetch ks = atomicModifyIORef' read' (\r -> (ks : r, ())) >> return ks
        pages = pieced (evenly 3) fetch [1 .. 8 :: Int]
    map fst pages `shouldBe` [3, 3, 2]
    mapM snd pages `shouldReturn` [[1, 2, 3], [4, 5, 6], [7, 8]]
    sort <$> readIORef read' `shouldReturn` [[1, 2, 3], [4, 5, 6], [7, 8]]
    map fst (pieced (evenly 3) fetch []) `shouldBe` []
  it "cuts a first page of its own size" $ do
    let pages = pieced Sizes {first = 1, next = 3} return [1 .. 8 :: Int]
    map fst pages `shouldBe` [1, 3, 3, 1]
    concat <$> mapM snd pages `shouldReturn` [1 .. 8]
  it "cuts items into pages by their size, after a first page of one" $ do
    weighed 10 id [] `shouldBe` []
    weighed 10 id [1] `shouldBe` [[1]]
    weighed 10 id [1, 4, 5, 1, 30, 2, 3] `shouldBe` [[1], [4, 5, 1], [30], [2, 3]]
    map length (weighed 1000 id (replicate 70 1)) `shouldBe` [1, 32, 32, 5]
  it "reads what a client names a page at a time, and leaves out what is not there" $ do
    asked <- newIORef []
    -- the odd keys are not there
    let fetch ks = atomicModifyIORef' asked (\r -> (r <> [ks], ())) >> return (filter even ks)
    named (evenly 3) fetch [1 .. 8 :: Int] >>= \case
      Paged _ pages -> do
        readIORef asked `shouldReturn` []
        sequence (take 1 pages) `shouldReturn` [Just [2]]
        readIORef asked `shouldReturn` [[1, 2, 3]]
        sequence (drop 1 pages) `shouldReturn` [Just [4, 6], Just [8]]
        readIORef asked `shouldReturn` [[1, 2, 3], [4, 5, 6], [7, 8]]
      _ -> expectationFailure "a list of three pages is not sent in pages"
  it "has a list of one page in hand" $
    named (evenly 3) (return . filter even) [1 .. 3 :: Int] >>= \case
      InHand xs -> xs `shouldBe` [2]
      _ -> expectationFailure "a list of one page is not in hand"
