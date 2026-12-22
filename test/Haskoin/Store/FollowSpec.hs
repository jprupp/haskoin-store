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
-- found on its best chain, a reorganisation of any depth, which leaves
-- the last blocks of its best chain for more blocks on another branch, a
-- shortening (@invalidateblock@), which leaves them for nothing, a crash
-- before a flush, which forgets them, and the end of such a crash, which
-- connects them again. A crash may also write other blocks over the
-- places of what it forgot: the files then no longer hold those blocks,
-- and a revert of one of them changes nothing. Once the list is spent the
-- node stays where it is. The model of the store is its chain, a list of
-- blocks from the first, and the walk takes blocks back from its end and
-- puts blocks on it. A walk that ends because the node is behind is made
-- again while the node moves, as the follower walks again at the node's
-- next block. The store takes back no more than it keeps, counted from
-- the highest that its tip has been in the run: deeper, the walk stops.
module Haskoin.Store.FollowSpec (spec) where

import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, btcRegTest, headerHash, sha256)
import Haskoin.Store.Follow
import System.Timeout (timeout)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = do
  describe "The next step of a store that follows a node" $ do
    it "is nothing when the tip is the node's best block" $
      next 10 deep (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 5 'a' True) `shouldBe` InSync
    it "takes in the next blocks, at most so many, when the tip is on the best chain below its end" $ do
      next 10 deep (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 30 'z' True) `shouldBe` Import [6 .. 15]
      next 10 deep (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 7 'z' True) `shouldBe` Import [6, 7]
      next 0 deep (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 7 'z' True) `shouldBe` Import [6]
    it "takes the tip back when the best chain has another block at its height, whether the node has it or not" $ do
      next 10 deep (tip 5 'a') (Just (seen 5 'a' False)) (Just (hashOf 'b')) (seen 7 'z' True)
        `shouldBe` Revert (Replaced (hashOf 'b')) (hashOf 'a')
      next 10 deep (tip 5 'a') Nothing (Just (hashOf 'b')) (seen 7 'z' True)
        `shouldBe` Revert (Replaced (hashOf 'b')) (hashOf 'a')
      -- however far the node's best block is, and with no floor
      next 10 deep (tip 900 'a') Nothing (Just (hashOf 'b')) (seen 900 'z' True)
        `shouldBe` Revert (Replaced (hashOf 'b')) (hashOf 'a')
    it "takes the tip back when the node has it off a shorter best chain" $
      next 10 deep (tip 5 'a') (Just (seen 5 'a' False)) Nothing (seen 2 'z' True) `shouldBe` Revert Shortened (hashOf 'a')
    it "takes nothing back, and waits, when the node does not have the tip and its chain is shorter" $
      next 10 deep (tip 5 'a') Nothing Nothing (seen 2 'z' True) `shouldBe` Stop (Behind (tip 5 'a') (hashOf 'z') 2)
    it "asks again when the node's answers do not agree" $ do
      next 10 deep (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 5 'z' True) `shouldBe` Again
      next 10 deep (tip 5 'a') (Just (seen 5 'a' False)) (Just (hashOf 'a')) (seen 7 'z' True) `shouldBe` Again
    it "never takes the genesis block back" $ do
      next 10 deep (tip 0 'g') (Just (seen 0 'g' False)) (Just (hashOf 'h')) (seen 9 'z' True)
        `shouldBe` Stop (Genesis (hashOf 'g') (hashOf 'h'))
      next 10 deep (tip 0 'g') (Just (seen 0 'g' False)) Nothing (seen 9 'z' True)
        `shouldSatisfy` \case
          Stop _ -> True
          _ -> False
  describe "How deep a store that follows a node takes its chain back" $ do
    it "is too deep only for a fork more than so many blocks below the highest tip" $ do
      tooDeep 100 1000 900 `shouldBe` False
      tooDeep 100 1000 899 `shouldBe` True
      tooDeep 100 1000 0 `shouldBe` True
      tooDeep 100 99 0 `shouldBe` False
      tooDeep 0 5 4 `shouldBe` True
      tooDeep 0 5 5 `shouldBe` False
      tooDeep 100 5 5 `shouldBe` False
      tooDeep 100 5 9 `shouldBe` False
      tooDeep maxBound maxBound 0 `shouldBe` False
    it "takes the tip back while its fork is no more than so many blocks below the highest tip" $ do
      next 10 (Depth 100 1000) (tip 1000 'a') Nothing (Just (hashOf 'b')) (seen 1001 'z' True)
        `shouldBe` Revert (Replaced (hashOf 'b')) (hashOf 'a')
      next 10 (Depth 100 1000) (tip 901 'a') Nothing (Just (hashOf 'b')) (seen 1001 'z' True)
        `shouldBe` Revert (Replaced (hashOf 'b')) (hashOf 'a')
      next 10 (Depth 100 1000) (tip 901 'a') (Just (seen 901 'a' False)) Nothing (seen 800 'z' True)
        `shouldBe` Revert Shortened (hashOf 'a')
    it "stops, taking nothing back, for a fork deeper than that" $ do
      next 10 (Depth 100 1000) (tip 900 'a') Nothing (Just (hashOf 'b')) (seen 1001 'z' True)
        `shouldBe` Stop (TooDeep (tip 900 'a') 1000 100)
      next 10 (Depth 100 1000) (tip 900 'a') (Just (seen 900 'a' False)) Nothing (seen 800 'z' True)
        `shouldBe` Stop (TooDeep (tip 900 'a') 1000 100)
      next 10 (Depth 0 5) (tip 5 'a') Nothing (Just (hashOf 'b')) (seen 7 'z' True)
        `shouldBe` Stop (TooDeep (tip 5 'a') 5 0)
    it "goes forward, waits and asks again whatever it keeps" $ do
      next 10 (Depth 0 900) (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 5 'a' True) `shouldBe` InSync
      next 10 (Depth 0 900) (tip 5 'a') (Just (seen 5 'a' True)) Nothing (seen 7 'z' True) `shouldBe` Import [6, 7]
      next 10 (Depth 0 900) (tip 5 'a') Nothing Nothing (seen 2 'z' True) `shouldBe` Stop (Behind (tip 5 'a') (hashOf 'z') 2)
      next 10 (Depth 0 900) (tip 5 'a') (Just (seen 5 'a' False)) (Just (hashOf 'a')) (seen 7 'z' True) `shouldBe` Again
    it "never takes the genesis block back, whatever it keeps" $
      next 10 (Depth 0 900) (tip 0 'g') (Just (seen 0 'g' False)) (Just (hashOf 'h')) (seen 9 'z' True)
        `shouldBe` Stop (Genesis (hashOf 'g') (hashOf 'h'))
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
    prop "ends with the node's best chain, waits for a node behind, or stops for a block that the files lost" $
      checkCoverage . forAll world $ \w -> ioProperty $ do
        r <- run maxBound w Nothing Nothing
        let moved = length [() | Reorganise _ _ <- w.schedule]
        return $
          cover 30 (r.reverted > 0) "took blocks back" $
            cover 10 (r.deepest > 6) "took back more than six blocks in one reorganisation" $
              cover 20 (moved > 0 && r.imported > 0) "took blocks in while the node reorganised" $
                counterexample (show (r.outcome, r.faults)) $
                  null r.faults .&&. ended r
    prop "never takes a block back because the node is behind, and follows it when it has the blocks again" $
      checkCoverage . forAll crashWorld $ \w -> ioProperty $ do
        r <- run maxBound w Nothing Nothing
        return $
          cover 20 (r.waited > 0) "waited for the node" $
            cover 20 (r.waited > 0 && isFollowed r.outcome) "followed the node once it had the blocks again" $
              cover 5 (isGone r.outcome) "stopped for a block that the files no longer hold" $
                counterexample (show (r.outcome, r.faults)) $
                  null r.faults .&&. ended r
    prop "stops at bytes that are not the block asked for, and takes nothing of them" $
      checkCoverage . forAll world $ \w -> forAll (choose (0, 40)) $ \n ->
        ioProperty $
          stopsAtBadRead <$> run maxBound w (Just n) Nothing
    prop "stops at a block that the node's files cannot give, and takes nothing of it" $
      checkCoverage . forAll world $ \w -> forAll (choose (0, 40)) $ \n ->
        ioProperty $
          stopsAtBadRead <$> run maxBound w Nothing (Just n)
    prop "takes back no more than it keeps, and stops for a reorganisation deeper than that" $
      checkCoverage . forAll world $ \w -> forAll (choose (1, 10)) $ \keep -> ioProperty $ do
        r <- run keep w Nothing Nothing
        return $
          cover 10 (isTooDeep r.outcome) "stopped for a reorganisation deeper than it keeps" $
            cover 10 (r.reverted > 0 && not (isTooDeep r.outcome)) "took blocks back within what it keeps" $
              counterexample (show (r.outcome, r.faults)) $
                null r.faults .&&. ended r
    -- the sixth read is of a block that the node forgot between its
    -- getblockhash and its getblock, a read that the properties above do
    -- not give
    it "stops at the bad read after one of a block that the node forgot meanwhile" . once . ioProperty $ do
      let forgot =
            World
              { shared = 6,
                storeOnly = 0,
                nodeOnly = 9,
                schedule =
                  [Shorten 8, Stay, Stay, Stay, Stay, Stay, Stay, Find 2, Recover, Stay, Stay, Stay, Find 3]
                    <> replicate 4 Stay
                    <> [Forget 7 False False, Stay, Recover, Reorganise 20 4, Stay, Stay, Stay, Recover]
              }
      rs <- mapM (uncurry (run maxBound forgot)) [(Just 5, Nothing), (Nothing, Just 5)]
      return . conjoin $ [property (r.vanished > 0 && isJust r.bad) .&&. stopsAtBadRead r | r <- rs]
  where
    tip :: BlockHeight -> Char -> Tip
    tip height c = Tip (hashOf c) height
    seen :: BlockHeight -> Char -> Bool -> Seen
    seen height c = Seen (hashOf c) height
    -- no floor: the store takes back any depth
    deep = Depth {keep = maxBound, top = 0}
    isTooDeep = \case
      Refused (TooDeep {}) -> True
      _ -> False
    hashOf :: Char -> BlockHash
    hashOf c = headerHash (header (btcRegTest.genesisHeader.prev) (fromIntegral (fromEnum c)))
    isFollowed = \case
      Followed _ _ -> True
      Refused _ -> False
    -- the walk stops at the bad read, with the problem that it is, and
    -- the store has nothing of it; with no bad read, it ends as any walk
    stopsAtBadRead r =
      cover 30 (isJust r.bad) "met the bad read" . counterexample (show (r.outcome, r.faults, r.bad)) $
        null r.faults .&&. case r.bad of
          Just p@(WrongBytes asked _ got) ->
            r.outcome === Refused p .&&. property (notElem asked r.store && notElem got r.store)
          Just p@(FilesWrong asked _ _) -> r.outcome === Refused p .&&. property (notElem asked r.store)
          Just p -> counterexample (show p) False
          Nothing -> ended r
    isGone = \case
      Refused (Gone {}) -> True
      _ -> False

-- | Whether the last walk of a run ended as it must, with the node where
-- it stayed: on the node's best chain; refused while the node is behind,
-- which does not have the tip on its best chain, shorter than the
-- store's, and does not have the tip or its files no longer hold it; or
-- refused for good for a tip that the node's best chain replaced and
-- whose records the files lost; or refused for good for a tip that the
-- node's best chain left, whose fork is deeper than the store keeps below
-- the highest tip of the run.
ended :: Ran -> Property
ended r = case r.outcome of
  Followed _ _ -> r.store === r.best
  Refused (Behind t _ height) ->
    counterexample "a wait for a node that is not behind" $
      t.hash === last r.store
        .&&. property (fromIntegral height < length r.store - 1)
        .&&. property (length r.best < length r.store)
        .&&. property (lookupAt t.height r.best /= Just t.hash)
        .&&. property (not (Map.member t.hash r.has) || Set.member t.hash r.lost)
  Refused (Gone t other) ->
    counterexample "a stop for good that is not right" $
      t.hash === last r.store
        .&&. property (Set.member t.hash r.lost)
        .&&. lookupAt t.height r.best === Just other
        .&&. property (other /= t.hash)
  Refused (TooDeep t top keep) ->
    counterexample "a stop for a reorganisation that is not too deep" $
      t.hash === last r.store
        .&&. top === r.top
        .&&. keep === r.keep
        .&&. property (tooDeep keep top (t.height - 1))
        .&&. property (lookupAt t.height r.best /= Just t.hash)
  Refused p -> counterexample (show p) False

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
  | -- | it leaves so many blocks of the end of its best chain, at most all
    -- but the first, and keeps them off it (@invalidateblock@)
    Shorten !Int
  | -- | it crashes before a flush, and forgets so many blocks of the end of
    -- its best chain, at most all but the first: it still knows them, off
    -- its best chain, if the first flag says so (it learned their headers
    -- again), and it wrote other blocks over their places in its files if
    -- the second does
    Forget !Int !Bool !Bool
  | -- | it connects again the blocks that it forgot last, if they still
    -- build on its best chain: it found them again, and wrote them anew
    Recover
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

-- | Any history: reorganisations from one block deep to the whole chain
-- above the genesis block, shortenings, crashes and their ends.
world :: Gen World
world = do
  shared <- choose (1, 30)
  storeOnly <- frequency [(2, pure 0), (1, choose (1, 6)), (1, choose (7, 30))]
  nodeOnly <- frequency [(1, pure 0), (3, choose (1, 40))]
  schedule <- listOf move
  return World {shared, storeOnly, nodeOnly, schedule}
  where
    move =
      frequency
        [ (12, pure Stay),
          (4, Find <$> choose (1, 4)),
          (2, Reorganise <$> choose (1, 8) <*> choose (0, 4)),
          (1, Reorganise <$> choose (9, 80) <*> choose (0, 4)),
          (1, Shorten <$> choose (1, 12)),
          (1, Forget <$> choose (1, 12) <*> arbitrary <*> arbitrary),
          (1, pure Recover)
        ]

-- | A store in sync with its node, which crashes and forgets its newest
-- blocks, then finds more, and may find again what it forgot, or a
-- branch that leaves it.
crashWorld :: Gen World
crashWorld = do
  shared <- choose (2, 30)
  lost <- choose (1, 12)
  relearn <- arbitrary
  overwrite <- arbitrary
  first <- listOf (elements [Stay, Find 1])
  then' <-
    frequency
      [ (3, pure [Recover]),
        (1, (\k -> [Find k]) <$> choose (1, 20)),
        (1, (\k m -> [Reorganise k m]) <$> choose (1, 6) <*> choose (0, 20))
      ]
  more <- listOf (elements [Stay, Find 1])
  let schedule = first <> [Forget lost relearn overwrite] <> replicate 3 Stay <> then' <> more
  return World {shared, storeOnly = 0, nodeOnly = 0, schedule}

-- | The node of the model.
data Node = Node
  { -- | every block that it has, with its height
    blocks :: !(Map BlockHash (BlockHeader, BlockHeight)),
    -- | its best chain, from the first block
    chain :: ![BlockHash],
    -- | the blocks that it forgot last, oldest first, with their headers
    -- and heights
    forgotten :: ![(BlockHash, (BlockHeader, BlockHeight))],
    -- | the blocks that its files no longer hold
    lost :: !(Set BlockHash),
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
      let cut k = min k (length n.chain - 1)
          kept k = take (length n.chain - cut k) n.chain
          left k = drop (length n.chain - cut k) n.chain
      case m of
        Stay -> return ()
        Find k -> grow ref k n.chain >>= \c -> modifyIORef' ref (\n' -> n' {chain = c})
        Reorganise back more -> do
          c <- grow ref (cut back + 1 + more) (kept back)
          modifyIORef' ref (\n' -> n' {chain = c})
        Shorten k -> modifyIORef' ref (\n' -> n' {chain = kept k})
        Forget k relearn overwrite -> do
          let gone = [(h, b) | h <- left k, Just b <- [Map.lookup h n.blocks]]
          modifyIORef' ref $ \n' ->
            n'
              { chain = kept k,
                forgotten = gone,
                blocks = if relearn then n'.blocks else foldr (Map.delete . fst) n'.blocks gone,
                lost = if overwrite then foldr (Set.insert . fst) n'.lost gone else n'.lost
              }
        Recover -> case n.forgotten of
          (_, (first, _)) : _
            | first.prev == last n.chain ->
                modifyIORef' ref $ \n' ->
                  n'
                    { chain = n'.chain <> map fst n.forgotten,
                      forgotten = [],
                      blocks = foldr (uncurry Map.insert) n'.blocks n.forgotten,
                      lost = foldr (Set.delete . fst) n'.lost n.forgotten
                    }
          _ -> return ()

-- | What a run gave: how its last walk ended, the store's chain, the
-- node's best chain, every block that the node has, those that its files
-- lost, what the walks did wrong, how many blocks were taken back and in,
-- the most taken back in one walk, how many walks ended waiting for the
-- node, the bad read if the node gave one (as the problem that the walk
-- must stop with), how many reads were of a block that the node no
-- longer had, the highest height of the store's tip, and how many blocks
-- the store keeps.
data Ran = Ran
  { outcome :: !Outcome,
    store :: ![BlockHash],
    best :: ![BlockHash],
    has :: !(Map BlockHash (BlockHeader, BlockHeight)),
    lost :: !(Set BlockHash),
    faults :: ![String],
    reverted :: !Int,
    imported :: !Int,
    deepest :: !Int,
    waited :: !Int,
    bad :: !(Maybe Problem),
    vanished :: !Int,
    top :: !BlockHeight,
    keep :: !Word32
  }

-- | Run walks in a world, with the node giving the bytes of another block
-- for the block asked for after so many reads if it does, or failing to
-- read it after so many: walk again while the node still moves, as the
-- follower does at its next block, unless a walk stopped for good. Only
-- the reads of a block that the node has are counted: a block that it no
-- longer has gives nothing, and the walk rightly asks again, so a bad read
-- put on it would be no read at all. The store keeps so many blocks.
run :: Word32 -> World -> Maybe Int -> Maybe Int -> IO Ran
run keep w forgeAfter unreadableAfter = do
  let genesis = headerHash btcRegTest.genesisHeader
  ref <-
    newIORef
      Node
        { blocks = Map.singleton genesis (btcRegTest.genesisHeader, 0),
          chain = [genesis],
          forgotten = [],
          lost = Set.empty,
          moves = [],
          made = 0
        }
  common <- grow ref (w.shared - 1) [genesis]
  ours <- grow ref w.storeOnly common
  theirs <- grow ref w.nodeOnly common
  modifyIORef' ref (\n -> n {chain = theirs, moves = w.schedule})
  store <- newIORef ours
  faults <- newIORef []
  asked <- newIORef (0 :: Int)
  bad <- newIORef Nothing
  vanished <- newIORef (0 :: Int)
  back <- newIORef (0 :: Int)
  highest <- newIORef (0 :: BlockHeight)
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
            top = do
              t <- storeTip
              modifyIORef' highest (max t.height)
              readIORef highest,
            best = answer $ \n -> case seenOf n (last n.chain) of
              Just s -> return s
              Nothing -> fail "the model lost its best block",
            seen = \h -> answer (\n -> return (seenOf n h)),
            hashesAt = \hs -> answer $ \n -> return (takeWhile' [lookupAt h n.chain | h <- hs]),
            block = \h -> answer $ \n -> case Map.lookup h n.blocks of
              Nothing -> modifyIORef' vanished (+ 1) >> return (Right Nothing)
              Just (hd, height) -> do
                k <- readIORef asked
                writeIORef asked (k + 1)
                let forged = hd {nonce = hd.nonce + 7}
                    badRead p r = writeIORef bad (Just p) >> return r
                if Just k == forgeAfter
                  then badRead (WrongBytes h height (headerHash forged)) (Right (Just forged))
                  else
                    if Just k == unreadableAfter
                      then badRead (FilesWrong h height "unreadable") (Left "unreadable")
                      else return (Right (Just hd)),
            headerOf = id,
            revert = \h -> do
              t <- storeTip
              unless (t.hash == h) (fault "took back a block that is not the tip")
              when (t.height == 0) (fault "took back the first block")
              hi <- readIORef highest
              when (tooDeep keep hi (t.height - 1)) (fault "took back more than the store keeps")
              -- the node does not move between its last answer and this
              n <- readIORef ref
              when (lookupAt t.height n.chain == Just h) (fault "took back a block of the node's best chain")
              when (not (Map.member h n.blocks) && length n.chain <= fromIntegral t.height) $
                fault "took back a block because the node is behind"
              if Set.member h n.lost
                then return False
                else do
                  modifyIORef' store (\c -> take (length c - 1) c)
                  modifyIORef' back (+ 1)
                  return True,
            import' = \t hd -> do
              t' <- storeTip
              unless (t == t') (fault "imported on a tip that is not the store's")
              unless (hd.prev == t'.hash) (fault "imported a block that is not on the tip")
              readIORef bad >>= \case
                Just (WrongBytes _ _ got) | got == headerHash hd -> fault "imported the bytes of the bad read"
                _ -> return ()
              modifyIORef' store (<> [headerHash hd])
          }
      -- walk again after a wait, or after the walk followed, while the
      -- node moves: the last walk begins once the node stays, so that
      -- every answer that it reads is of where the node stays
      walks (reverted, imported, deepest, waited) = do
        moving <- not . null . (.moves) <$> readIORef ref
        was <- readIORef back
        o <- walk 5 keep walker
        taken <- subtract was <$> readIORef back
        let totals = case o of
              Followed _ on -> (reverted + taken, imported + on, max deepest taken, waited)
              Refused (Behind {}) -> (reverted + taken, imported, max deepest taken, waited + 1)
              Refused _ -> (reverted + taken, imported, max deepest taken, waited)
        case o of
          Followed {} | moving -> walks totals
          Refused (Behind {}) | moving -> walks totals
          _ -> return (o, totals)
  -- a walk that goes on once the node stays is a fault of the walk
  (outcome, (reverted, imported, deepest, waited)) <-
    timeout 10000000 (walks (0, 0, 0, 0)) >>= \case
      Just o -> return o
      Nothing -> fail "The walk did not end, ten seconds after the node had stopped moving"
  n <- readIORef ref
  s <- readIORef store
  fs <- readIORef faults
  b <- readIORef bad
  v <- readIORef vanished
  hi <- readIORef highest
  return
    Ran
      { outcome,
        store = s,
        best = n.chain,
        has = n.blocks,
        lost = n.lost,
        faults = fs,
        reverted,
        imported,
        deepest,
        waited,
        bad = b,
        vanished = v,
        top = hi,
        keep
      }
  where
    takeWhile' = \case
      Just h : rest -> h : takeWhile' rest
      _ -> []

-- | The block of a chain at a height.
lookupAt :: BlockHeight -> [BlockHash] -> Maybe BlockHash
lookupAt height chain = case drop (fromIntegral height) chain of
  h : _ -> Just h
  [] -> Nothing
