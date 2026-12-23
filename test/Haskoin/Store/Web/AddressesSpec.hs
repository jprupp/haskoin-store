module Haskoin.Store.Web.AddressesSpec (spec) where

import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.List (intersperse)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Store.Api.Json (txRefJson)
import Haskoin.Store.Common (PagesOf (..), RefPages (..))
import Haskoin.Store.Data (TxRef)
import Haskoin.Store.Database.RefPage (RefPage (..), refPageList)
import Haskoin.Store.Web.Addresses (refStream)
import Test.Hspec
import Warpy.Json (encodeJson, list)
import Warpy.Response (Outgoing (..), Payload (..), Pieces (..), Response (..), jsonList)
import Warpy.Stream (Stream (..), drain)

spec :: Spec
spec = describe "the transactions of an address" $ do
  it "are sent from arrays as they are from lists, in pages and in one" $
    sequence_
      [ do
          bodyOf (refStream (RefArrays pages)) `shouldReturn` encodeJson (list txRefJson) refs
          bodyOf (refStream (RefLists (inLists pages))) `shouldReturn` encodeJson (list txRefJson) refs
          drain (refStream (RefArrays pages)) `shouldReturn` refs
      | sizes <- [[0], [1], [5], [5, 5, 1], [1, 0, 3]],
        let (pages, refs) = pagesOf sizes
      ]
  it "are in hand when the first page holds them all" $
    [inHand (refStream (RefArrays (fst (pagesOf sizes)))) | sizes <- [[0], [5], [5, 1]]] `shouldBe` [True, True, False]
  where
    inHand = \case
      InHand _ -> True
      EncodedInHand _ -> True
      _ -> False
    inLists (Pages first more) = Pages (refPageList first) (map (fmap (fmap refPageList)) more)

-- | Pages of some sizes, with all their transactions. The list ends at the
-- first action that gives nothing, and one stands after it, as in a list
-- that was read ahead past its end.
pagesOf :: [Int] -> (PagesOf RefPage, [TxRef])
pagesOf sizes = case zipWith page [0 ..] sizes of
  [] -> error "no first page"
  [first] -> (Pages first [], refPageList first)
  first : more -> (Pages first (map (return . Just) more <> [return Nothing, return Nothing]), concatMap refPageList (first : more))
  where
    page k size =
      RefPage
        { ids = B.pack (take (32 * size) (cycle [k ..])),
          places = VU.generate size (\i -> (fromIntegral k * 1000, fromIntegral (size - i)))
        }

-- | The body of an answer, as the server sends it.
bodyOf :: Stream TxRef -> IO BL.ByteString
bodyOf stream = go ((jsonList txRefJson).send stream).body
  where
    go = \case
      Bytes b -> return b
      Prepared body -> body >>= go
      InPieces p -> do
        pieces <- filter (not . BL.null) <$> untilNothing p.actions
        return (BB.toLazyByteString (p.before <> mconcat (intersperse p.between (map BB.lazyByteString pieces)) <> p.after))
    untilNothing [] = return []
    untilNothing (a : as) = a >>= maybe (return []) (\b -> (b :) <$> untilNothing as)
