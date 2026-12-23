-- | The mended places of blocks as a value: what its tag says, the blocks
-- for which it has no room, and what is no such tag.
module Haskoin.Store.Database.MendedSpec (spec) where

import Data.ByteString qualified as B
import Data.Either (isLeft)
import Data.Maybe (mapMaybe)
import Haskoin (BlockHash, Net (BtcRegTest), btcRegTest, headerHash)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Database.Mended
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.TestBlocks (nextBlock)
import Test.Hspec

spec :: Spec
spec = describe "The mended places" $ do
  it "come back from their tag, which is one printable word, with or without a block" $ do
    let full = foldl' (\m (h, v) -> mend h v m) (noneMended 5) (zip hashes places)
        again m = either error (\r -> map (`mendedPlace` r) hashes) (readMended 5 (mendedText m))
    again full `shouldBe` map Just places
    again (noneMended 5) `shouldBe` map (const Nothing) hashes
    mapM_ (\m -> mendedText m `shouldSatisfy` word) [full, noneMended 5]
  it "leave out a block for which there is no room, say so from then on, and still change those they hold" $ do
    let full = foldl' (\m (h, v) -> mend h v m) (noneMended 3) (zip (take 3 hashes) places)
        past = mend (hashes !! 3) (places !! 3) full
        changed = mend (hashes !! 0) (places !! 4) past
        roomy = forget (hashes !! 1) changed
    map isOver [full, past, changed, roomy] `shouldBe` [False, True, True, True]
    mapMaybe (`mendedPlace` changed) hashes `shouldBe` [places !! 4, places !! 1, places !! 2]
    mendedText past `shouldBe` mendedText full
    mendedCount roomy `shouldBe` 2
  it "are not read from a text that is no such tag" $ do
    counted "words" `shouldSatisfy` isLeft
    counted "00ff" `shouldSatisfy` isLeft
    counted (B.dropEnd 2 (mendedText (mend (hashes !! 0) (places !! 0) (noneMended 5)))) `shouldSatisfy` isLeft
  where
    counted = fmap mendedCount . readMended 5
    word t = not (B.null t) && B.all (\c -> c >= 0x21 && c <= 0x7e) t

hashes :: [BlockHash]
hashes = map (\n -> headerHash n.header) (take 5 (iterate next (genesisNode btcRegTest)))
  where
    next :: BlockNode -> BlockNode
    next n = snd (nextBlock @'BtcRegTest n.height n.header [])

places :: [BlockFileVal]
places =
  [ BlockFileVal {block = at file 200, undo = if even file then Nothing else Just (at file 60)}
  | file <- [1 .. 5]
  ]
  where
    at file size = Place {file, offset = 8, size}
