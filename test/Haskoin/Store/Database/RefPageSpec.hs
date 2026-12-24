module Haskoin.Store.Database.RefPageSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise (decode, encode, putBE, runPut)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Store.Api.Json (txRefJson)
import Haskoin.Store.Common (Limits (..), allPages)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Store.Database.Query.Pooled (PoolReads (..), emptyPool, mempoolPage, mempoolPages)
import Haskoin.Store.Database.Records (encodeTxId)
import Haskoin.Store.Database.RefPage
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
import Warpy.Json (encodeJson)

spec :: Spec
spec = describe "a page of a history in arrays" $ do
  it "writes for each transaction the JSON of the API, with heights and positions of every length" $ do
    let page = pageOf [(h, p) | h <- edges, p <- edges]
    map (written page) [0 .. refCount page - 1] `shouldBe` map (encodeJson txRefJson) (refPageList page)
  prop "writes for each transaction the JSON of the API" $
    forAll (listOf ((,) <$> number <*> number)) $ \places ->
      let page = pageOf places
       in map (written page) [0 .. refCount page - 1] === map (encodeJson txRefJson) (refPageList page)
  it "takes the most bytes for the highest place, and no more" $
    BL.length (written (pageOf [(maxBound, maxBound)]) 0) `shouldBe` fromIntegral refJsonMost
  it "gives the ids and the places that it holds, in their order" $ do
    let places = [(7, 0), (3, 12), (3, 1)]
        refs = refPageList (pageOf places)
    map (.block) refs `shouldBe` [BlockRef {height, position} | (height, position) <- places]
    B.concat (map (encodeTxId . (.txid)) refs) `shouldBe` (pageOf places).ids
  it "gives the list of the pool whole, or from an offset and at most so many, whatever the pages" $ do
    let count = 2 * mempoolPage + 5
        listed = map (.txid) (refPageList (pageOf [(n, 0) | n <- [1 .. fromIntegral count]]))
        numbered n h = either error id (decode (runPut (putBE n) <> B.drop 4 (encode h)))
        rows = zipWith numbered [0 :: Word32 ..] listed
        rest h = drop 1 (dropWhile (/= h) rows)
        pool = emptyPool {page = \from n -> return (take n (maybe rows rest from))}
        ends = [0, 1, mempoolPage - 1, mempoolPage, mempoolPage + 1, 2 * mempoolPage, count - 1, count, count + 1]
    forM_ [(o, l) | o <- ends, l <- ends] $ \(o, l) -> do
      ids <- mempoolPages pool (Limits (fromIntegral l) (fromIntegral o) Nothing) >>= allPages
      ids == (if l == 0 then id else take l) (drop o rows) `shouldBe` True
  where
    written page = BB.toLazyByteString . refJson page
    number = oneof [elements edges, chooseBoundedIntegral (0, maxBound)]

-- | The numbers at which their text grows by a digit, and the last ones.
edges :: [Word32]
edges = 0 : concat [[10 ^ k - 1, 10 ^ k] | k <- [1 .. 9 :: Int]] <> [maxBound - 1, maxBound]

-- | A page of transactions at some places. All the bytes of their ids
-- differ within an id, and every value of a byte comes in eight ids.
pageOf :: [(Word32, Word32)] -> RefPage
pageOf places =
  RefPage
    { ids = B.pack (take (32 * length places) (cycle [0 .. 255])),
      places = VU.fromList places
    }
