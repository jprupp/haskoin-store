module Haskoin.Store.Web.PiecesSpec (spec) where

import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Haskoin.Store.Web.Pieces (pieced)
import Test.Hspec

-- | The pages of what the database names. warpy-server's tests hold those
-- of how pages are read and written.
spec :: Spec
spec = describe "the pages of keys" $
  it "cuts keys into pages of the size, and the last of what is left" $ do
    read' <- newIORef []
    let fetch ks = atomicModifyIORef' read' (\r -> (ks : r, ())) >> return ks
        pages = pieced 3 fetch [1 .. 8 :: Int]
    map fst pages `shouldBe` [3, 3, 2]
    mapM snd pages `shouldReturn` [[1, 2, 3], [4, 5, 6], [7, 8]]
    sort <$> readIORef read' `shouldReturn` [[1, 2, 3], [4, 5, 6], [7, 8]]
    map fst (pieced 3 fetch []) `shouldBe` []
