module Haskoin.Store.Web.AddressesSpec (spec) where

import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Lazy qualified as BL
import Data.List (intersperse)
import Data.Vector.Unboxed qualified as VU
import Haskoin (Address, Net (..), OutPoint (..), Satoshi (..), scriptToAddressBS)
import Haskoin.Store.Api.Json (txRefJson, unspentJson)
import Haskoin.Store.Common (PagesOf (..), RefPages (..))
import Haskoin.Store.Data (BlockRef (..), TxRef (..), Unspent (..))
import Haskoin.Store.Database.RefPage (RefPage (..), refPageList)
import Haskoin.Store.Web.Addresses (refStream, unspentStream)
import Test.Hspec
import Warpy.Json (Json, encodeJson, list)
import Warpy.Response (Outgoing (..), Payload (..), Pieces (..), Response (..), jsonList)
import Warpy.Stream (Stream (..), drain)

spec :: Spec
spec = do
  unspents
  transactions

unspents :: Spec
unspents = describe "the unspent outputs of addresses" $
  it "are sent in pages as they are in one, whatever the order of their addresses and with none" $ do
    let outputs = zipWith output [0 ..] [Just 1, Just 1, Just 2, Just 1, Nothing, Just 2, Just 2, Nothing, Just 3]
        paged = Pages (take 6 outputs) [return (Just (drop 6 outputs)), return Nothing]
    drain (unspentStream paged) `shouldReturn` outputs
    bodyOf unspentJson (unspentStream paged) `shouldReturn` encodeJson (list unspentJson) outputs
  where
    output :: Int -> Maybe Int -> Unspent 'BtcRegTest
    output i a =
      Unspent
        { block = BlockRef 5 (fromIntegral i),
          outpoint = OutPoint "0101010101010101010101010101010101010101010101010101010101010101" (fromIntegral i),
          value = Satoshi (fromIntegral i),
          script = maybe "\x6a" payTo a,
          address = address =<< a
        }
    address :: Int -> Maybe (Address 'BtcRegTest)
    address = either error Just . scriptToAddressBS . payTo
    payTo n = "\x76\xa9\x14" <> B.replicate 20 (fromIntegral n) <> "\x88\xac"

transactions :: Spec
transactions = describe "the transactions of an address" $ do
  it "are sent from arrays as they are from lists, in pages and in one" $
    sequence_
      [ do
          bodyOf txRefJson (refStream (RefArrays pages)) `shouldReturn` encodeJson (list txRefJson) refs
          bodyOf txRefJson (refStream (RefLists (inLists pages))) `shouldReturn` encodeJson (list txRefJson) refs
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
bodyOf :: Json a -> Stream a -> IO BL.ByteString
bodyOf item stream = go ((jsonList item).send stream).body
  where
    go = \case
      Bytes b -> return b
      Prepared body -> body >>= go
      InPieces p -> do
        pieces <- filter (not . BL.null) <$> untilNothing p.actions
        return (BB.toLazyByteString (p.before <> mconcat (intersperse p.between (map BB.lazyByteString pieces)) <> p.after))
    untilNothing [] = return []
    untilNothing (a : as) = a >>= maybe (return []) (\b -> (b :) <$> untilNothing as)
