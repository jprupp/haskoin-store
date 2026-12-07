-- |
-- Module      : Haskoin.Store.Mirror.RunSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The timing of the pool after a block, case by case: when a measure
-- starts ('startAt', 'startMoved' of "Haskoin.Store.Fleet.Member"), and
-- when the keeper's mirror ends it or drops it ('blockTimed' of
-- "Haskoin.Store.Mirror.Run"). These are the decisions whole: the runner
-- and the member only read the clock and the state that they take.
module Haskoin.Store.Mirror.RunSpec (spec) where

import Data.ByteString (ByteString)
import Haskoin (BlockHash (..), doubleSHA256)
import Haskoin.Store.Fleet.Lease (Tenure (..))
import Haskoin.Store.Fleet.Member (BlockStart (..), startAt, startMoved)
import Haskoin.Store.Mirror.Run (Timed (..), blockTimed)
import Test.Hspec

spec :: Spec
spec = describe "Haskoin.Store.Mirror.Run timing of the pool after a block" $ do
  it "starts at an import while the store keeps, and not otherwise" $ do
    startAt (Just ours) 10 blockB Nothing
      `shouldBe` Just BlockStart {tenure = ours, since = 10, block = blockB, moved = Nothing}
    startAt Nothing 10 blockB Nothing `shouldBe` Nothing
    startAt Nothing 20 blockC (Just (moveTo 15 blockB (startOf 10 blockB))) `shouldBe` Nothing
  it "ends at the first state in step after the move to its block, while linked" $ do
    let s = moveTo 15 blockB (startOf 10 blockB)
    blockTimed (Just ours) True False (Just blockB) s `shouldBe` Wait
    blockTimed (Just ours) True True (Just blockB) s `shouldBe` Done 15
  it "goes on while the fleet tip is not at its block, in step or not" $ do
    let s = startOf 10 blockB
    blockTimed (Just ours) True True (Just blockA) s `shouldBe` Wait
    blockTimed (Just ours) True True Nothing s `shouldBe` Wait
  it "keeps the first start for a second block before the pool is in step" $ do
    let first = moveTo 15 blockB (startOf 10 blockB)
        second = startAt (Just ours) 20 blockC (Just first)
    second `shouldBe` Just BlockStart {tenure = ours, since = 10, block = blockC, moved = Nothing}
    -- in step at the first block: one sample covers both, at the second
    fmap (blockTimed (Just ours) True True (Just blockB)) second `shouldBe` Just Wait
    fmap (blockTimed (Just ours) True True (Just blockC) . moveTo 25 blockC) second `shouldBe` Just (Done 25)
  it "measures a move back as a move forward" $ do
    -- block C imported, then the node took it back: the store reverted
    -- to B, and the keeper moved the fleet tip back from C to B
    let s = moveTo 30 blockB <$> startAt (Just ours) 20 blockB (Just (startOf 10 blockC))
    fmap (blockTimed (Just ours) True True (Just blockB)) s `shouldBe` Just (Done 30)
  it "takes a move only to its own block" $
    startMoved 15 blockA (startOf 10 blockB) `shouldBe` startOf 10 blockB
  it "is dropped when the store loses the keeping before the pool is in step" $ do
    let s = moveTo 15 blockB (startOf 10 blockB)
    blockTimed Nothing True True (Just blockB) s `shouldBe` Drop
    blockTimed Nothing False False (Just blockA) s `shouldBe` Drop
  it "is dropped in another tenure: the keeping was lost and taken again" $ do
    let s = moveTo 15 blockB (startOf 10 blockB)
    blockTimed (Just theirs) True True (Just blockB) s `shouldBe` Drop
    startAt (Just theirs) 20 blockC (Just s)
      `shouldBe` Just BlockStart {tenure = theirs, since = 20, block = blockC, moved = Nothing}
  it "is dropped while the machine is not linked" $ do
    let s = moveTo 15 blockB (startOf 10 blockB)
    blockTimed (Just ours) False False (Just blockB) s `shouldBe` Drop
    blockTimed (Just ours) False False (Just blockA) s `shouldBe` Drop
  it "is dropped when the fleet tip is at its block without the keeper's move" $
    blockTimed (Just ours) True True (Just blockB) (startOf 10 blockB) `shouldBe` Drop
  where
    ours = Tenure "store-a:1"
    theirs = Tenure "store-a:2"
    startOf t b = BlockStart {tenure = ours, since = t, block = b, moved = Nothing}
    moveTo = startMoved
    blockA = named "a"
    blockB = named "b"
    blockC = named "c"
    named :: ByteString -> BlockHash
    named = BlockHash . doubleSHA256
