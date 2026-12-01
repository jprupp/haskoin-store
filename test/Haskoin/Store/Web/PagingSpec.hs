module Haskoin.Store.Web.PagingSpec (spec) where

import Data.Word (Word32)
import Haskoin.Store.Web.Paging
import Numeric.Natural (Natural)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, choose, elements, forAll, frequency, oneof)

-- | 2^32: the first number that 32 bits do not hold.
wrap :: Natural
wrap = 4294967296

-- | A number that a request may ask for: small, near a limit of the
-- default settings, or past what 32 bits hold, by a little or by a lot.
asked :: Gen Natural
asked =
  frequency
    [ (3, fromInteger <$> choose (0, 300000)),
      (1, elements [0, 1, 99, 100, 101, 4999, 5000, 5001, 49999, 50000, 50001, 199999, 200000, 200001]),
      (2, (\k -> wrap - 2 + fromInteger k) <$> choose (0, 4)),
      (1, (\k -> wrap * fromInteger k + 1) <$> choose (1, 1000000))
    ]

-- | A setting: none (0), the default, or any number of 32 bits.
setting :: Gen Word32
setting = oneof [elements [0, 1, 100, 5000, 50000, 200000, maxBound], choose (0, maxBound)]

spec :: Spec
spec = describe "pages of the API" $ do
  describe "pageLimit" $ do
    it "has the default when the request asks nothing, and the maximum for 0" $ do
      pageLimit 200000 100 Nothing `shouldBe` 100
      pageLimit 200000 100 (Just 0) `shouldBe` 200000
    it "is what the request asks, up to the maximum and not past it" $
      map (pageLimit 200000 100 . Just) [199999, 200000, 200001] `shouldBe` [199999, 200000, 200000]
    it "cuts a default above the maximum down to it" $
      pageLimit 50 100 Nothing `shouldBe` 50
    it "has no limit when the server has none and the request asks for none" $ do
      pageLimit 0 0 Nothing `shouldBe` 0
      pageLimit 0 100 (Just 0) `shouldBe` 0
    -- the conversion to 32 bits once kept the low bits: 2^32 + 1 was 1
    it "is the maximum for a request of more than 32 bits hold" $ do
      pageLimit 200000 100 (Just (wrap + 1)) `shouldBe` 200000
      pageLimit 200000 100 (Just wrap) `shouldBe` 200000
    it "is no limit for such a request when the server has no maximum" $ do
      pageLimit 0 100 (Just (wrap + 1)) `shouldBe` 0
      pageLimit 0 100 (Just (wrap - 1)) `shouldBe` maxBound
    prop "is the request cut down to the maximum, in numbers of any size" $
      forAll setting $ \most -> forAll setting $ \fallback -> forAll asked $ \n -> do
        let m = toInteger most
            want = toInteger n
            expected
              | want == 0 = m
              | m == 0 = if want >= toInteger wrap then 0 else want
              | otherwise = min m want
        toInteger (pageLimit most fallback (Just n)) `shouldBe` expected

  describe "countLimit" $ do
    it "is what the request asks, or the default, up to the maximum" $ do
      countLimit 5000 100 Nothing `shouldBe` 100
      map (countLimit 5000 100 . Just) [0, 4999, 5000, 5001] `shouldBe` [0, 4999, 5000, 5000]
    it "is the largest number of 32 bits for more, without a maximum" $ do
      countLimit 0 100 (Just (wrap + 7)) `shouldBe` maxBound
      countLimit 5000 100 (Just (wrap + 7)) `shouldBe` 5000
    prop "is never above the request nor above the maximum" $
      forAll setting $ \most -> forAll asked $ \n -> do
        let c = toInteger (countLimit most 100 (Just n))
        (c <= toInteger n, most == 0 || c <= toInteger most) `shouldBe` (True, True)

  describe "pageOffset" $ do
    it "takes an offset up to the maximum and refuses one past it" $
      map (pageOffset 50000) [0, 49999, 50000, 50001] `shouldBe` [Right 0, Right 49999, Right 50000, Left 50000]
    -- 2^32 once became 0 before it was compared with the maximum
    it "refuses an offset of more than 32 bits hold, whatever its low bits" $ do
      pageOffset 50000 wrap `shouldBe` Left 50000
      pageOffset 50000 (wrap + 1) `shouldBe` Left 50000
    it "takes any offset of 32 bits when the server has no maximum, and no more" $ do
      pageOffset 0 (wrap - 1) `shouldBe` Right maxBound
      pageOffset 0 wrap `shouldBe` Left maxBound
    prop "takes exactly the offsets up to the maximum, and gives them unchanged" $
      forAll setting $ \most -> forAll asked $ \n ->
        let bound = if most == 0 then maxBound else most
         in case pageOffset most n of
              Right o -> (toInteger o, toInteger n <= toInteger bound) `shouldBe` (toInteger n, True)
              Left l -> (l, toInteger n > toInteger bound) `shouldBe` (bound, True)

  -- What Liquid Haskell once proved of these functions, as properties of
  -- the functions themselves, with and without a request.
  describe "the bounds of a page" $ do
    prop "a limit is at most the maximum and at least one, with a maximum" $
      forAll setting $ \most -> forAll setting $ \fallback -> forAll request $ \n -> do
        let l = pageLimit most fallback n
        most == 0 || (0 < l && l <= most) `shouldBe` True
    prop "a limit without a maximum is what was asked, if 32 bits hold it" $
      forAll setting $ \fallback -> forAll request $ \n -> do
        let want = maybe (toInteger fallback) toInteger n
        want > toInteger (maxBound :: Word32) || toInteger (pageLimit 0 fallback n) == want `shouldBe` True
    prop "a count is at most what was asked and at most the maximum" $
      forAll setting $ \most -> forAll setting $ \fallback -> forAll request $ \n -> do
        let c = toInteger (countLimit most fallback n)
            want = maybe (toInteger fallback) toInteger n
        (c <= want, most == 0 || c <= toInteger most) `shouldBe` (True, True)
    prop "an offset taken is the one asked; a refusal names a bound below it" $
      forAll setting $ \most -> forAll asked $ \n -> case pageOffset most n of
        Right o -> (toInteger o == toInteger n, most == 0 || o <= most) `shouldBe` (True, True)
        Left l -> toInteger l < toInteger n `shouldBe` True
    prop "a number is made 32 bits only if it fits, and then unchanged" $
      forAll asked $ \n ->
        fmap toInteger (fits n) `shouldBe` if n < wrap then Just (toInteger n) else Nothing

-- | What a request asks: nothing, or a number.
request :: Gen (Maybe Natural)
request = oneof [pure Nothing, Just <$> asked]
