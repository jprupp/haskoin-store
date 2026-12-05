-- |
-- Module      : Haskoin.Store.FollowSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The plan of a store that follows a node ("Haskoin.Store.Follow"): each
-- step from given answers, and the walk against a model of a node whose
-- best chain moves at any moment, the walk included.
--
-- The model of the node is a tree of blocks with a best chain. Before
-- each answer, it takes the next of a list of moves: nothing, blocks
-- found on its best chain, or a reorganisation, which leaves the last
-- blocks of its best chain for more blocks on another branch. Once the
-- list is spent the node stays where it is, so that every walk ends. The
-- model of the store is its chain, a list of blocks from the first, and
-- the walk takes blocks back from its end and puts blocks on it. A
-- reorganisation can be deeper than the six blocks that the store follows
-- ('reorgWindow'): the store must then stop before it takes anything back.
module Haskoin.Store.FollowSpec (spec) where

import Control.Monad (unless, when)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.ByteString (ByteString)
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, Network (genesisHeader), btcRegTest, headerHash, sha256)

import Haskoin.Store.Follow
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
import System.Timeout (timeout)

spec :: Spec
spec = do
  describe "The next step of a store that follows a node" $ do
    it "is nothing when the tip is the node's best block" $
      next 10 low True (tip 5 'a') (Just (seen 5 'a' True)) (seen 5 'a' True) `shouldBe` InSync
    it "takes in the next blocks, at most so many, when the tip is on the best chain below its end" $ do
      next 10 low True (tip 5 'a') (Just (seen 5 'a' True)) (seen 30 'z' True) `shouldBe` Import [6 .. 15]
      next 10 low True (tip 5 'a') (Just (seen 5 'a' True)) (seen 7 'z' True) `shouldBe` Import [6, 7]
      next 0 low True (tip 5 'a') (Just (seen 5 'a' True)) (seen 7 'z' True) `shouldBe` Import [6]
    it "takes the tip back when the node has it off its best chain, or not at all" $ do
      next 10 low True (tip 5 'a') (Just (seen 5 'a' False)) (seen 7 'z' True) `shouldBe` Revert (hashOf 'a')
      next 10 low True (tip 5 'a') Nothing (seen 7 'z' True) `shouldBe` Revert (hashOf 'a')
    it "asks again when the node's answers do not agree" $
      next 10 low True (tip 5 'a') (Just (seen 5 'a' True)) (seen 5 'z' True) `shouldBe` Again
    it "stops rather than take back its floor" $
      next 10 (tip 0 'g') True (tip 0 'g') (Just (seen 0 'g' False)) (seen 9 'z' True)
        `shouldBe` Stop (TooDeep (tip 0 'g') (hashOf 'z') 9)
    it "stops before it takes anything back when the node's best chain leaves its floor" $ do
      let floor6 = tip 4 'f'
      next 10 floor6 False (tip 10 'b') (Just (seen 10 'b' False)) (seen 12 'z' True)
        `shouldBe` Stop (TooDeep floor6 (hashOf 'z') 12)
      next 10 floor6 True (tip 10 'b') (Just (seen 10 'b' False)) (seen 12 'z' True) `shouldBe` Revert (hashOf 'b')
  describe "The floor of a tip" $
    it "is six blocks below it, or the first block" $
      map (\h -> floorHeight (tip h 'a')) [0, 3, 6, 7, 100] `shouldBe` [0, 0, 0, 1, 94]
  describe "Whether a block that came fits on the tip" $ do
    let parent = header btcRegTest.genesisHeader.prev 1
        child = header (headerHash parent) 2
        t = Tip (headerHash parent) 1
    it "is so for the block asked for, on the tip" $
      fits t (headerHash child) child `shouldBe` Right ()
    it "is not for bytes of another block, wherever that block is" $ do
      fits t (headerHash parent) child `shouldBe` Left (Forged (headerHash child))
      fits t (headerHash child) parent `shouldBe` Left (Forged (headerHash parent))
    it "is not for a block on another parent: the node moved" $
      fits t (headerHash parent) parent `shouldBe` Left Moved
  describe "A store that walks the chain of a node that moves at any moment" $ do
    prop "ends with the node's best chain, every block taken in on its tip, or stops for a deep one" $
      checkCoverage . forAll world $ \w -> ioProperty $ do
        (outcome, store, best, faults) <- run w Nothing Nothing
        let moved = length [() | Reorganise _ _ <- w.schedule]
        return $
          cover 30 (reverted outcome > 0) "took blocks back" $
            cover 20 (moved > 0 && imported outcome > 0) "took blocks in while the node reorganised" $
              counterexample (show (outcome, faults)) $
                null faults .&&. case outcome of
                  Followed _ _ -> store === best
                  Refused (TooDeep at _ _) -> leftFloor store best at
                  Refused p -> counterexample (show p) False
    prop "takes back no block whose floor the node left, and stops then" $
      checkCoverage . forAll deepWorld $ \w -> ioProperty $ do
        (outcome, store, best, faults) <- run w Nothing Nothing
        return . cover 10 (not (isFollowed outcome)) "stopped" . cover 30 (isFollowed outcome) "followed" $
          counterexample (show (outcome, faults)) $
            null faults .&&. case outcome of
              Followed _ _ -> store === best
              Refused (TooDeep at _ _) -> leftFloor store best at
              Refused p -> counterexample (show p) False
    prop "stops at bytes that are not the block asked for, and takes nothing of them" $
      checkCoverage . forAll world $ \w -> forAll (choose (0, 40)) $ \n -> ioProperty $ do
        (outcome, store, _, faults) <- run w (Just n) Nothing
        return . cover 30 (not (isFollowed outcome)) "stopped" . counterexample (show (outcome, faults)) $
          null faults .&&. case outcome of
            Refused (WrongBytes asked _ got) -> property (asked /= got && notElem got store)
            -- a reorganisation deeper than the window came first
            Refused (TooDeep at _ _) -> property (at.height > 0)
            -- the store was in sync before it asked for so many blocks
            Followed _ on -> property (on <= n)
            Refused p -> counterexample (show p) False
    prop "stops at a block that the node's files cannot give, and takes nothing of it" $
      checkCoverage . forAll world $ \w -> forAll (choose (0, 40)) $ \n -> ioProperty $ do
        (outcome, store, _, faults) <- run w Nothing (Just n)
        return . cover 30 (not (isFollowed outcome)) "stopped" . counterexample (show (outcome, faults)) $
          null faults .&&. case outcome of
            Refused (FilesWrong asked _ why) -> property (notElem asked store && why == "unreadable")
            Refused (TooDeep at _ _) -> property (at.height > 0)
            Followed _ on -> property (on <= n)
            Refused p -> counterexample (show p) False
  where
    low = tip 0 'g'
    tip :: BlockHeight -> Char -> Tip
    tip height c = Tip (hashOf c) height
    seen :: BlockHeight -> Char -> Bool -> Seen
    seen height c = Seen (hashOf c) height
    hashOf :: Char -> BlockHash
    hashOf c = headerHash (header (btcRegTest.genesisHeader.prev) (fromIntegral (fromEnum c)))
    isFollowed = \case
      Followed _ _ -> True
      Refused _ -> False
    reverted = \case
      Followed back _ -> back
      Refused _ -> 0
    imported = \case
      Followed _ on -> on
      Refused _ -> 0

-- | A header on a parent, told apart by its nonce.
header :: BlockHash -> Word -> BlockHeader
header parent n =
  BlockHeader
    { version = 1,
      prev = parent,
      merkle = sha256 ("follow" :: ByteString),
      timestamp = 0,
      bits = 0,
      nonce = fromIntegral n
    }

-- | A move of the node, before one of its answers.
data Move
  = -- | nothing happens
    Stay
  | -- | it finds so many blocks on its best chain
    Find !Int
  | -- | it leaves so many blocks of the end of its best chain, at most all
    -- but the first, and finds so many on the new branch, at least one more
    Reorganise !Int !Int
  deriving (Show)

-- | Where the node and the store start, and how the node moves: the
-- length of the chain that both share, the blocks that the store has past
-- it that the node left, those that the node has past it, and the moves.
data World = World
  { shared :: !Int,
    storeOnly :: !Int,
    nodeOnly :: !Int,
    schedule :: ![Move]
  }
  deriving (Show)

world :: Gen World
world = do
  shared <- choose (1, 30)
  storeOnly <- frequency [(2, pure 0), (1, choose (1, 6))]
  nodeOnly <- frequency [(1, pure 0), (3, choose (1, 40))]
  schedule <- listOf move
  return World {shared, storeOnly, nodeOnly, schedule}
  where
    move =
      frequency
        [ (6, pure Stay),
          (2, Find <$> choose (1, 4)),
          (1, Reorganise <$> choose (1, 8) <*> choose (0, 4))
        ]

-- | A world whose reorganisations are deeper, past the window of the
-- store more often.
deepWorld :: Gen World
deepWorld = do
  shared <- choose (8, 30)
  storeOnly <- frequency [(2, pure 0), (1, choose (1, 10))]
  nodeOnly <- frequency [(1, pure 0), (3, choose (1, 40))]
  schedule <- listOf move
  return World {shared, storeOnly, nodeOnly, schedule}
  where
    move =
      frequency
        [ (6, pure Stay),
          (2, Find <$> choose (1, 4)),
          (2, Reorganise <$> choose (4, 12) <*> choose (0, 4))
        ]

-- | Whether a stop is right: the floor that it names is the store's block
-- six below its tip, which the store still has, and the node's best chain
-- does not.
leftFloor :: [BlockHash] -> [BlockHash] -> Tip -> Property
leftFloor store best at =
  counterexample (show at) $
    at.height === floorHeight Tip {hash = last store, height = fromIntegral (length store - 1)}
      .&&. lookupAt at.height store === Just at.hash
      .&&. property (lookupAt at.height best /= Just at.hash)

-- | The node of the model.
data Node = Node
  { -- | every block that it has, with its height
    blocks :: !(Map BlockHash (BlockHeader, BlockHeight)),
    -- | its best chain, from the first block
    chain :: ![BlockHash],
    -- | the moves to come
    moves :: ![Move],
    -- | how many blocks it made, to tell the next apart
    made :: !Word
  }

-- | Make a block on a parent at a height.
mint :: IORef Node -> BlockHash -> BlockHeight -> IO BlockHash
mint ref parent height = do
  n <- readIORef ref
  let h = header parent (n.made + 1000)
      hash = headerHash h
  writeIORef ref n {blocks = Map.insert hash (h, height) n.blocks, made = n.made + 1}
  return hash

-- | Make so many blocks on the end of a chain, and give the chain.
grow :: IORef Node -> Int -> [BlockHash] -> IO [BlockHash]
grow ref count chain
  | count <= 0 = return chain
  | otherwise = do
      let parent = last chain
      h <- mint ref parent (fromIntegral (length chain))
      grow ref (count - 1) (chain <> [h])

-- | The node takes its next move.
step :: IORef Node -> IO ()
step ref = do
  n <- readIORef ref
  case n.moves of
    [] -> return ()
    m : rest -> do
      writeIORef ref n {moves = rest}
      case m of
        Stay -> return ()
        Find k -> grow ref k n.chain >>= \c -> modifyIORef' ref (\n' -> n' {chain = c})
        Reorganise back more -> do
          let back' = min back (length n.chain - 1)
              kept = take (length n.chain - back') n.chain
          c <- grow ref (back' + 1 + more) kept
          modifyIORef' ref (\n' -> n' {chain = c})

-- | Run a walk in a world, with the node giving the bytes of another block
-- for the block asked for after so many if it does: how the walk ended,
-- the store's chain, the node's best chain, and what the walk did wrong.
run :: World -> Maybe Int -> Maybe Int -> IO (Outcome, [BlockHash], [BlockHash], [String])
run w forgeAfter unreadableAfter = do
  let genesis = headerHash btcRegTest.genesisHeader
  ref <-
    newIORef
      Node {blocks = Map.singleton genesis (btcRegTest.genesisHeader, 0), chain = [genesis], moves = [], made = 0}
  common <- grow ref (w.shared - 1) [genesis]
  ours <- grow ref w.storeOnly common
  theirs <- grow ref w.nodeOnly common
  modifyIORef' ref (\n -> n {chain = theirs, moves = w.schedule})
  store <- newIORef ours
  faults <- newIORef []
  asked <- newIORef (0 :: Int)
  let fault s = modifyIORef' faults (<> [s])
      answer :: (Node -> IO a) -> IO a
      answer f = step ref >> readIORef ref >>= f
      storeTip = do
        c <- readIORef store
        return Tip {hash = last c, height = fromIntegral (length c - 1)}
      seenOf n h = case Map.lookup h n.blocks of
        Nothing -> Nothing
        Just (_, height) -> Just Seen {hash = h, height, onBest = lookupAt height n.chain == Just h}
      walker =
        Walk
          { tip = storeTip,
            chainAt = \height -> do
              c <- readIORef store
              case lookupAt height c of
                Just h -> return Tip {hash = h, height}
                Nothing -> fail "the walk asked for a block above the store's tip",
            best = answer $ \n -> case seenOf n (last n.chain) of
              Just s -> return s
              Nothing -> fail "the model lost its best block",
            seen = \h -> answer (\n -> return (seenOf n h)),
            hashesAt = \hs -> answer $ \n -> return (takeWhile' [lookupAt h n.chain | h <- hs]),
            block = \h -> answer $ \n -> do
              k <- readIORef asked
              writeIORef asked (k + 1)
              return $ case Map.lookup h n.blocks of
                Nothing -> Right Nothing
                Just (hd, _)
                  | Just k == forgeAfter -> Right (Just hd {nonce = hd.nonce + 7})
                  | Just k == unreadableAfter -> Left "unreadable"
                  | otherwise -> Right (Just hd),
            headerOf = id,
            revert = \h -> do
              t <- storeTip
              unless (t.hash == h) (fault "took back a block that is not the tip")
              when (t.height == 0) (fault "took back the first block")
              -- the node does not move between its last answer and this
              ours' <- readIORef store
              n <- readIORef ref
              let f = floorHeight t
              unless (lookupAt f ours' == lookupAt f n.chain) (fault "took back a block whose floor the node left")
              modifyIORef' store (\c -> take (length c - 1) c),
            import' = \t hd -> do
              t' <- storeTip
              unless (t == t') (fault "imported on a tip that is not the store's")
              unless (hd.prev == t'.hash) (fault "imported a block that is not on the tip")
              modifyIORef' store (<> [headerHash hd])
          }
  -- a walk that goes on once the node stays is a fault of the walk
  outcome <-
    timeout 10000000 (walk 5 walker) >>= \case
      Just o -> return o
      Nothing -> fail "The walk did not end, ten seconds after the node had stopped moving"
  (,,,) outcome <$> readIORef store <*> ((.chain) <$> readIORef ref) <*> readIORef faults
  where
    takeWhile' = \case
      Just h : rest -> h : takeWhile' rest
      _ -> []

-- | The block of a chain at a height.
lookupAt :: BlockHeight -> [BlockHash] -> Maybe BlockHash
lookupAt height chain = case drop (fromIntegral height) chain of
  h : _ -> Just h
  [] -> Nothing
