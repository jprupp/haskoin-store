-- |
-- Module      : Haskoin.Store.MirrorSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The checks of "Haskoin.Store.Mirror" against @docs\/mempool-mirror.md@,
-- of three kinds, and what each is worth:
--
-- * __every order of events of a small world__
--   ("Haskoin.Store.Mirror.Model"), on both nodes: nothing is sampled, so
--   a pass means that no order of events in those worlds breaks a rule;
--
-- * __sampled runs__ of random scripts in a larger world, and of random
--   inputs to the machine alone: there to say whether what holds in the
--   small worlds holds with more of everything, and of the bound;
--
-- * __one run of unceasing traffic__ on each node, the busiest order of a
--   world in which the node takes a transaction at every round: there to
--   show that the machine comes to be in sync and stays so, where the
--   rule that it replaced never did;
--
-- * __examples__, which prove nothing and pin down what the rules mean,
--   among them the boundary of a reading's sequence number, which is easy
--   to get wrong by one.
module Haskoin.Store.MirrorSpec (spec) where

import Control.Monad (forM_)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Store.Mirror hiding (step)
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Mirror.Capped qualified as Capped
import Haskoin.Store.Mirror.Model
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

spec :: Spec
spec = do
  -- a group for each world, so that each runs in a process of its own
  -- (@slow-specs@): together they take most of a minute
  forM_ scenarios $ \sc ->
    describe ("Haskoin.Store.Mirror in every order of events of " <> sc.name) $
      it "breaks no check of the model, and comes to rest" $ do
        let result = explore sc
        case result.failure of
          Nothing -> result.restful `shouldSatisfy` (> 0)
          Just _ -> expectationFailure (describeResult result)
  describe "Haskoin.Store.Mirror in runs drawn at random" $ do
    modifyMaxSuccess (const 300) $
      forM_ [minBound .. maxBound] $ \c ->
        prop ("of random scripts in a larger world, " <> show c) $
          forAll (scriptOf (longer c)) $ \s ->
            forAll (listOf (chooseInt (0, 1000))) $ \choices ->
              case wander (longer c) {script = s} choices of
                Right () -> property True
                Left (what, path) -> counterexample (unlines (what : map ("  " <> ) path)) False
    -- a run that the property drew (seed 1563933853): the node lists 3,
    -- then replaces 3 with 1 and 1 with 3 before the listing reaches the
    -- store, which has heard the R of 3, numbered at the listing's number,
    -- and not yet its new A. The reading does not name 3: 3 came back
    -- after it, and is fetched as it comes. The model took 3 for one that
    -- the reading named, since the node had it again when the listing
    -- arrived, and failed the machine for saying that it is in sync
    it "takes a transaction that left the node after its listing, and came back, as not named" $ do
      let acts = [Accept 3, Crash, Start, Accept 3, Accept 2, Evict 1, Crash, Start, Accept 3, Accept 1, Accept 3]
          choices =
            [ 257, 565, 330, 165, 898, 552, 516, 779, 298, 739, 986, 668, 526, 474, 678, 212, 905, 172,
              919, 537, 40, 649, 234, 358, 740, 11, 540, 638, 490, 482, 295, 350, 81, 302, 935, 576
            ]
      wander (longer BitcoinCore) {script = acts} choices `shouldBe` Right ()
    -- seed 1410: the pool loses 1 behind the keeper; the child 2 that the
    -- node takes later expires before its fetch, so nothing touches the
    -- loss, and the pool lacks 1 at rest, by design. The model took the
    -- child in the script for a touch
    it "lets the pool lack at rest what it lost behind the keeper, if nothing touched it since" $ do
      let acts = [Accept 1, Evict 2, Evict 4, Accept 2, Accept 2, Expire 2, Expire 2]
          choices = [227, 207, 494, 830, 972, 197, 26, 337, 363, 721, 856, 598, 213, 659, 868, 290, 397]
      wander (longer BitcoinCore) {script = acts} choices `shouldBe` Right ()
    -- seed 1364: Bitcoin Cash Node mines a block that conflicts with 3,
    -- which leaves its mempool in silence, and takes the block back before
    -- the store takes it. 3 does not come back, and the store, which made
    -- no move, keeps it until its next block, as it keeps an eviction. The
    -- model counted the removal as one that the store's move takes out
    it "keeps on Bitcoin Cash Node what a block that the store never took took out" $ do
      let acts =
            [ Stop, Start, Accept 3, Accept 2, Accept 4, Accept 5, Accept 1, Accept 2,
              Reorg Nothing, Mine [1, 2, 4, 5], Reorg Nothing
            ]
          choices =
            [ 820, 580, 323, 686, 45, 471, 353, 524, 149, 819, 362, 261, 169,
              427, 99, 417, 872, 108, 485, 169, 428, 553, 33, 795, 232
            ]
      wander (longer BitcoinCashNode) {script = acts} choices `shouldBe` Right ()
  -- a node that takes a transaction at every round, for ever: the machine
  -- takes in what its first reading named within three rounds, says that
  -- it is in sync, and stays so; the rule that it replaced waited for an
  -- instant with nothing on its way ('isQuiet'), which never comes
  describe "Haskoin.Store.Mirror under unceasing traffic" $
    forM_ [minBound .. maxBound] $ \c -> do
      let t = unceasing c 200
      it ("says that it is in sync within three rounds of its first reading, and stays so, " <> show c) $ do
        t.broken `shouldBe` Nothing
        t.landed `shouldBe` Just 1
        t.synced `shouldSatisfy` maybe False (<= 4)
        t.fell `shouldBe` Nothing
      it ("never has the instant with nothing on its way that the rule before waited for, " <> show c) $
        t.quiet `shouldBe` Nothing
  describe "the rule of being in sync" $ do
    let offer i m = fst (step (Offered i Taken) m)
        fetchedAll m = case fetching m of
          Just (q, ids) -> fst (step (Fetched q [(i, Just i) | i <- ids]) m)
          Nothing -> m
    it "is in sync at once after a reading that names nothing to fetch" $ do
      let m = following core [] 10
      isSynced m `shouldBe` True
      let (m1, _) = step PoolLost m
          (m2, out) = step (Listed (readingOf m1) (Listing [1] (Just 11) [kept 1 0 [] True, kept 2 1 [] True] True)) m1
      -- it takes out what the node lacks, and has nothing to fetch
      out `shouldBe` [Remove 2 NotInNode]
      map isSynced [m1, m2] `shouldBe` [False, True]
    it "is not in sync while an id that the reading named is wanted, asked for or offered" $ do
      let (m1, _) = step Linked (start core)
          (m2, _) = step (Listed (readingOf m1) (Listing [1, 2] (Just 5) [] True)) m1
          m3 = fetchedAll m2
          m4 = offer 1 m3
          m5 = offer 2 m4
      map isSynced [m2, m3, m4, m5] `shouldBe` [False, False, False, True]
    it "takes in an id that the node no longer has when it is fetched" $ do
      let (m1, _) = step Linked (start cash)
          (m2, _) = step (Listed (readingOf m1) (Listing [1, 2] Nothing [] True)) m1
          (m3, out) = case fetching m2 of
            Just (q, _) -> step (Fetched q [(1, Just 1), (2, Nothing)]) m2
            Nothing -> (m2, [])
      out `shouldBe` [Add 1 1]
      isSynced m3 `shouldBe` False
      isSynced (offer 1 m3) `shouldBe` True
    it "stays in sync while what the node takes after the reading is fetched" $ do
      let m = following core [] 10
          (m1, o1) = step (Heard Unbroken (Added 7 10)) m
          (m2, _) = step (Heard Unbroken (Added 8 11)) m1
          m3 = offer 7 (fetchedAll m2)
      fetches o1 `shouldBe` [[7]]
      map isSynced [m1, m2, m3] `shouldBe` [True, True, True]
      map isQuiet [m1, m2, m3] `shouldBe` [False, False, False]
    it "is not in sync once dirty, until what the next reading names is taken in" $ do
      let m = following core [] 10
          (m1, _) = step (Heard Broken (Added 7 12)) m
          (m2, _) = step (Listed (readingOf m1) (Listing [6, 7] (Just 13) [] True)) m1
          m3 = offer 7 (offer 6 (fetchedAll m2))
      map isSynced [m1, m2, m3] `shouldBe` [False, False, True]
    it "fetches nothing while a reading is out, and then what the reading names first, in its order" $ do
      -- 7 spends from 6, which the store lacks: offered first, 7 would be
      -- refused by the pool
      let (m1, _) = step Linked (start cash)
          (m2, o2) = step (Heard First (Announced 7)) m1
          (m3, o3) = step (Listed (readingOf m1) (Listing [5, 6] Nothing [] True)) m2
      fetches o2 `shouldBe` []
      -- the first message may have come after the reading: one more
      fetches o3 `shouldBe` []
      let (_, o4) = step (Listed (readingOf m3) (Listing [5, 6, 7] Nothing [] True)) m3
      fetches o4 `shouldBe` [[5, 6, 7]]
  describe "the reading of Bitcoin Core" $ do
    it "takes a change numbered at the reading's sequence number as newer, and one below it as in the list" $ do
      -- CTxMemPool::GetAndIncrementSequence returns the number and then
      -- adds one (txmempool.h), so the change that takes number S comes
      -- after a getrawmempool that returned mempool_sequence S, which is
      -- pool.GetSequence() under the same lock (rpc/mempool.cpp,
      -- MempoolToJSON). Dropping the change numbered S would lose it.
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          (m2, _) = step (Heard Unbroken (Added 5 10)) m1
          (m3, _) = step (Heard Unbroken (Added 6 9)) m2
          (_, out) = step (Listed r (Listing [] (Just 10) [] True)) m3
      fetches out `shouldBe` [[5]]
    it "after a reading, ignores a change numbered below it and follows one at it" $ do
      let m = following core [] 10
          (m1, o1) = step (Heard Unbroken (Added 7 9)) m
          (_, o2) = step (Heard Unbroken (Added 8 10)) m1
      fetches o1 `shouldBe` []
      fetches o2 `shouldBe` [[8]]
    it "takes out at once what the node says left" $ do
      let m = following core [] 10
          (_, out) = step (Heard Unbroken (Removed 4 11)) m
      out `shouldBe` [Remove 4 LeftNode]
    it "lays a removal heard during the reading over the list" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          (m2, _) = step (Heard Unbroken (Removed 2 12)) m1
          (_, out) = step (Listed r (Listing [1, 2] (Just 11) [kept 2 0 [] True] True)) m2
      out `shouldBe` [Remove 2 LeftNode, Ask (Fetch (Req 1) [1])]
    it "reads again after a lost message, and not after a block" $ do
      let m = following core [] 10
          (_, o1) = step (Heard Broken (Added 7 11)) m
          (_, o2) = step (StoreMoved Forward) m
      [() | Ask (ReadPool _) <- o1] `shouldBe` [()]
      o2 `shouldBe` []
  describe "the first message of a subscription" $ do
    -- its counter shows nothing of what was lost before it; the mirror
    -- makes sure that a reading made after it comes, and makes no more
    let readings out = length [() | Ask (ReadPool _) <- out]
    it "needs no reading on Bitcoin Core when it is numbered at or below the last reading's number" $ do
      let m = following core [] 10
      readings (snd (step (Heard First (Added 7 10)) m)) `shouldBe` 0
      readings (snd (step (Heard First (Removed 7 9)) m)) `shouldBe` 0
    it "reads once more on Bitcoin Core when it is numbered above, or is a block" $ do
      let m = following core [] 10
      readings (snd (step (Heard First (Added 7 11)) m)) `shouldBe` 1
      readings (snd (step (Heard First Other) m)) `shouldBe` 1
    it "reads once more on Bitcoin Cash Node, which numbers nothing" $
      readings (snd (step (Heard First (Announced 3)) (following cash [] 0))) `shouldBe` 1
    it "heard during a reading, needs no other on Bitcoin Core if the reading came after it" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          (m2, _) = step (Heard First (Added 5 9)) m1
          (m3, out) = step (Listed r (Listing [5] (Just 10) [] True)) m2
      readings out `shouldBe` 0
      isDirty m3 `shouldBe` False
    it "heard during a reading, reads once more after it on Bitcoin Core if it came before" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          (m2, _) = step (Heard First (Added 5 11)) m1
          (_, out) = step (Listed r (Listing [] (Just 10) [] True)) m2
      readings out `shouldBe` 1
    it "heard during a reading, reads once more after it on Bitcoin Cash Node" $ do
      let (m1, _) = step Linked (start cash)
          r = readingOf m1
          (m2, _) = step (Heard First (Announced 5)) m1
          (_, out) = step (Listed r (Listing [5] Nothing [] True)) m2
      readings out `shouldBe` 1
    it "adds no reading to one that is owed and not asked yet" $ do
      -- a reading that restores sends back what the node lacks; meanwhile
      -- the pool is lost, which owes a reading after the sending
      let (m1, _) = step Linked (start cash)
          (m2, _) = step (Listed (readingOf m1) (Listing [] Nothing [kept 1 0 [] True] True)) m1
          s = case sendingBack m2 of
            Just q -> q
            Nothing -> Req 99
          (m3, _) = step PoolLost m2
          (m4, o4) = step (Heard First (Announced 2)) m3
          (m5, o5) = step (SentBack s [(1, Accepted)]) m4
          (_, o6) = step (Listed (readingOf m5) (Listing [1, 2] Nothing [kept 1 0 [] True] True)) m5
      (readings o4, readings o5, readings o6) `shouldBe` (0, 1, 0)
    it "does not start the windows of a mempool larger than the room again" $ do
      -- the next window is owed already, and it comes after the message
      let (m1, _) = step Linked (start (conf BitcoinCore 2 1))
          (m2, _) = step (Listed (readingOf m1) (Listing [1, 2, 3, 4, 5] (Just 6) [] True)) m1
          (m3, out) = step (Heard First (Added 9 7)) m2
      readings out `shouldBe` 0
      (owed m3).now `shouldBe` Nothing
      (owed m3).drained `shouldBe` True
  describe "the reading of Bitcoin Cash Node" $ do
    it "reads at every block that the store takes" $ do
      let m = following cash [] 0
          (_, out) = step (StoreMoved Forward) m
      [() | Ask (ReadPool _) <- out] `shouldBe` [()]
    it "fetches what it hears, and takes out nothing for a fetch that finds nothing" $ do
      let m = following cash [] 0
          (m1, o1) = step (Heard Unbroken (Announced 3)) m
          r = case fetching m1 of
            Just (q, _) -> q
            Nothing -> Req 99
          (_, o2) = step (Fetched r [(3, Nothing)]) m1
      fetches o1 `shouldBe` [[3]]
      o2 `shouldBe` []
  describe "a store whose node lost its mempool" $ do
    it "sends back what it keeps, oldest first and parents first, and lets go what the node refuses" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          ks = [kept 2 5 [1] True, kept 1 5 [] True, kept 3 1 [] False]
          (m2, o2) = step (Listed r (Listing [] (Just 1) ks True)) m1
          s = case sendingBack m2 of
            Just q -> q
            Nothing -> Req 99
          (m3, o3) = step (SentBack s [(3, Accepted), (1, Refused), (2, Refused)]) m2
      o2 `shouldBe` [Ask (SendBack s [3, 1, 2])]
      take 2 o3 `shouldBe` [Remove 1 RefusedByNode, Remove 2 RefusedByNode]
      -- and reads again, to offer what the removals dragged along and the
      -- node still has
      isJust (reading m3) `shouldBe` True
    it "owes nothing for an offer that a block of the store's view already holds" $ do
      let (m1, _) = step Linked (start core)
          (m2, o2) = step (Offered 1 InBlock) m1
      o2 `shouldBe` []
      owed m2 `shouldBe` owed m1
    it "does not fetch again what a block of the store's view holds, until the store's tip moves" $ do
      let (m1, _) = step Linked (start core)
          (m2, _) = step (Offered 1 InBlock) m1
          (m3, o3) = step (Listed (readingOf m2) (Listing [1] (Just 1) [] True)) m2
          (m4, _) = step (StoreMoved Forward) m3
          (m5, _) = step PoolLost m4
          (_, o6) = step (Listed (readingOf m5) (Listing [1] (Just 2) [] True)) m5
      fetches o3 `shouldBe` []
      fetches o6 `shouldBe` [[1]]
    it "neither removes nor reads again for what it could not send, whose body the store no longer has" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          ks = [kept 1 5 [] True, kept 2 5 [] True]
          (m2, _) = step (Listed r (Listing [] (Just 1) ks True)) m1
          s = case sendingBack m2 of
            Just q -> q
            Nothing -> Req 99
          (m3, o3) = step (SentBack s [(1, Accepted), (2, Unsent)]) m2
      o3 `shouldBe` []
      reading m3 `shouldBe` Nothing
      sendingBack m3 `shouldBe` Nothing
    it "takes the subscription for lost when a request fails, and restores on the next" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          (m2, o2) = step (Failed r) m1
          (m3, o3) = step Linked m2
      o2 `shouldBe` [Resubscribe]
      isLinked m2 `shouldBe` False
      fmap snd (reading m3) `shouldBe` Just Restoring
      [() | Ask (ReadPool _) <- o3] `shouldBe` [()]
    forM_ [core, cash] $ \c ->
      it (unwords ["keeps the subscription when the store cannot read its side of a reading,", moveName c]) $ do
        -- the first reading restores; the next one, owed by a loss of
        -- the pool, is the one that the store cannot read
        let (m1, _) = step Linked (start c)
            (m2, _) = step (Listed (readingOf m1) (Listing [] (seqOf c) [] True)) m1
            (m3, _) = step PoolLost m2
            r = readingOf m3
            (m4, o4) = step (Unread r) m3
            (m5, o5) = step (StoreMoved Forward) m4
        o4 `shouldBe` []
        isLinked m4 `shouldBe` True
        reading m4 `shouldBe` Nothing
        fmap snd (reading m5) `shouldBe` Just Mirroring
        [() | Resubscribe <- o4 <> o5] `shouldBe` []
        [() | Ask (ReadPool _) <- o5] `shouldBe` [()]
  describe "a reading while the node's chain is not the store's" $
    forM_ [core, cash] $ \c -> it ("takes nothing out, and reads again at the next move: " <> show (chainOf c)) $ do
      -- the node lists its mempool after a block that the store has not
      -- taken: 1 is confirmed there, not dropped
      let (m1, _) = step Linked (start c)
          (m2, _) = step (Listed (readingOf m1) (Listing [] (seqOf c) [] True)) m1
          (m3, _) = step PoolLost m2
          (m4, o4) = step (Listed (readingOf m3) (Listing [2] (seqOf c) [kept 1 0 [] True] False)) m3
          (_, o5) = step (StoreMoved Forward) m4
      ([i | Remove i _ <- o4], fetches o4, length [() | Ask (ReadPool _) <- o5]) `shouldBe` ([], [[2]], 1)
  describe "a restoring put off to the next move" $
    forM_ [core, cash] $ \c ->
      it ("is made by the next reading on the tip, whatever it is for: " <> show (chainOf c)) $ do
        -- the first reading after the subscription is made while the
        -- node has a block that the store has not taken: it sends nothing
        -- back. The next one, on the tip, is owed by a loss of the pool,
        -- and must send 1 back rather than take it out
        let (m1, _) = step Linked (start c)
            (m2, o2) = step (Listed (readingOf m1) (Listing [] (seqOf c) [kept 1 0 [] True] False)) m1
            (m3, _) = step PoolLost m2
            (_, o4) = step (Listed (readingOf m3) (Listing [] (seqOf c) [kept 1 0 [] True] True)) m3
        fmap snd (reading m3) `shouldBe` Just Mirroring
        ([i | Remove i _ <- o2 <> o4], [ts | Ask (SendBack _ ts) <- o4]) `shouldBe` ([], [[1]])
  describe "a removal that drags along what the node still has" $
    it "wants it again, after the removal" $ do
      -- 2 spends from 1, which a block that the store has not taken yet
      -- confirmed: the node lists 2 and not 1
      let (m1, _) = step PoolLost (following core [] 0)
          r = readingOf m1
          (_, out) = step (Listed r (Listing [2] (Just 3) [kept 1 0 [] True, kept 2 1 [1] True] True)) m1
      out `shouldBe` [Remove 1 NotInNode, Ask (Fetch (Req 2) [2])]
  describe "the bound" $ do
    prop "a burst of more changes than the room holds no more than the limit, and reads once drained" $
      forAll (chooseInt (1, 30)) $ \room ->
        let c = conf BitcoinCore room (max 1 (room `div` 3))
            m0 = following c [] 0
            go (m, most) n =
              let (m', _) = step (Heard Unbroken (Added n (fromIntegral n))) m
               in (m', max most (held m'))
            (m1, worst) = foldl' go (m0, 0) [1 .. 10 * limit c]
         in worst <= limit c && (owed m1).drained
    it "holds the same few ids under twenty times its room of transactions, and nothing at the end" $ do
      let c = conf BitcoinCore 50 10
          (worst, end) = traffic c 1000
      worst `shouldSatisfy` (<= limit c)
      worst `shouldSatisfy` (<= 2 * 10)
      end `shouldBe` 0
    prop "is kept by every sequence of inputs" $
      forAll (listOf input) $ \ins ->
        let c = conf BitcoinCore 3 2
            states = scanl (\m i -> fst (step i m)) (start c) ins
         in all (\m -> held m <= limit c) states
  describe "a node's mempool larger than the room" $ do
    prop "is mirrored from a quiet node after one reading for each room of it, each taking a room more" $
      forAll ((,) <$> elements [BitcoinCore, BitcoinCashNode] <*> chooseInt (2, 12)) $ \(ch, room) ->
        forAll ((,) <$> chooseInt (1, room) <*> chooseInt (0, 20 * room)) $ \(batch, n) ->
          let f = filling id (conf ch room batch) n 0 0
           in f.reads === max 1 ((n + room - 1) `div` room)
                .&&. f.sizes === take f.reads [0, room ..]
                .&&. f.same
    modifyMaxSuccess (const 25) $
      prop "is mirrored while new transactions come, if they come slower than the fetches" $
        forAll ((,) <$> elements [BitcoinCore, BitcoinCashNode] <*> chooseInt (4, 12)) $ \(ch, room) ->
          forAll (chooseInt (1, (room - 1) `div` 2)) $ \rate ->
            forAll (chooseInt (rate + 1, room)) $ \batch ->
              -- the newest first in each listing, so that new transactions
              -- take what they can of each window; a reading is out over
              -- two answers at most here, during which 2 * rate come
              let n = 20 * room
                  f = filling reverse (conf ch room batch) n rate (40 * room)
                  bound = (n + room - 2 * rate - 1) `div` (room - 2 * rate)
               in counterexample (show f) $
                    maybe False (<= bound) f.readsToFirst
                      .&&. and (zipWith (<) f.sizes (drop 1 f.sizes))
                      .&&. f.same
  describe "no clock" $
    prop "from any state, answering its requests from a quiet node ends its requests" $
      forAll (listOf input) $ \ins ->
        let c = conf BitcoinCore 3 2
            m = foldl' (\s i -> fst (step i s)) (start c) ins
         in quiet c m
  describe "Haskoin.Store.Mirror.Capped" $ do
    prop "never holds more than its capacity, and keeps the order of first insertion" $
      forAll (chooseInt (0, 6)) $ \cap ->
        forAll (listOf (chooseInt (0, 9))) $ \ks ->
          let c = foldl' (\acc k -> maybe acc id (Capped.insert k () acc)) (Capped.empty cap) ks
              firsts = take cap (foldl' (\seen k -> if k `elem` seen then seen else seen <> [k]) [] ks)
           in Capped.size c <= Capped.capacity c && Capped.keys c == firsts
    it "refuses a new key when full, and takes a known one" $ do
      let c = Capped.fromList 2 [(1 :: Int, 'a'), (2, 'b')]
      Capped.insert 3 'c' c `shouldBe` Nothing
      fmap Capped.toList (Capped.insert 1 'z' c) `shouldBe` Just [(1, 'z'), (2, 'b')]

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | The machine on transactions that are their own ids.
step :: Input Int Int -> Mirror Int -> (Mirror Int, [Output Int Int])
step = Mirror.step

conf :: Chain -> Int -> Int -> Config
conf c r b = either error id (config c r b)

core :: Config
core = conf BitcoinCore 8 4

-- | A sequence number for a listing of Bitcoin Core, none for Bitcoin
-- Cash Node.
seqOf :: Config -> Maybe Word64
seqOf c = case chainOf c of
  BitcoinCore -> Just 1
  BitcoinCashNode -> Nothing

cash :: Config
cash = conf BitcoinCashNode 8 4

kept :: Int -> Word -> [Int] -> Bool -> Kept Int
kept i t ps p = Kept {txid = i, time = fromIntegral t, parents = ps, pooled = p}

readingOf :: Mirror Int -> Req
readingOf m = case reading m of
  Just (r, _) -> r
  Nothing -> Req 99

fetches :: [Output Int Int] -> [[Int]]
fetches out = [ids | Ask (Fetch _ ids) <- out]

-- | A machine subscribed, after a reading of an empty mempool and store
-- at a sequence number.
following :: Config -> [Int] -> Word -> Mirror Int
following c node s =
  let (m1, _) = step Linked (start c)
      seqNo = case chainOf c of
        BitcoinCore -> Just (fromIntegral s)
        BitcoinCashNode -> Nothing
      (m2, _) = step (Listed (readingOf m1) (Listing node seqNo [] True)) m1
   in m2

-- | Transactions that each come, are fetched and leave, a few at a time:
-- the most ids held at once, and the ids held at the end.
traffic :: Config -> Int -> (Int, Int)
traffic c n = go (following c [] 0) 0 1
  where
    go m worst k
      | k > n = (worst, held (drain m))
      | otherwise =
          let ks = [k .. min n (k + 4)]
              m1 = foldl' (\s i -> fst (step (Heard Unbroken (Added i (fromIntegral i))) s)) m ks
              m2 = drain m1
              m3 = foldl' (\s i -> fst (step (Heard Unbroken (Removed i (fromIntegral (n + i)))) s)) m2 ks
           in go m3 (maximum [worst, held m1, held m2]) (k + 5)
    drain m = case fetching m of
      Just (r, ids) -> drain (fst (step (Fetched r [(i, Just i) | i <- ids]) m))
      Nothing -> m

-- | What became of a store that started empty against a node of many
-- transactions ('filling').
data Filled = Filled
  { -- | the readings asked for before the node's first transactions were
    -- all in the store's pool
    readsToFirst :: Maybe Int,
    -- | the readings asked for in all
    reads :: Int,
    -- | the size of the store's pool when each reading was answered
    sizes :: [Int],
    -- | whether the store's pool was the node's mempool at the end
    same :: Bool
  }
  deriving (Show)

-- | A store that starts empty against a node of transactions @1 .. n@,
-- which takes @rate@ new ones before each of its first @busy@ answers,
-- tells of them, answers the store's requests one an answer in order, and
-- lists its mempool in the order that @order@ makes of the ids. The
-- store's pool takes every transaction.
filling :: ([Int] -> [Int]) -> Config -> Int -> Int -> Int -> Filled
filling order c n rate busy = go (0 :: Int) m1 (asks o1) Set.empty (Set.fromList first) Nothing 0 []
  where
    first = [1 .. n]
    (m1, o1) = step Linked (start c)
    asks out = [r | Ask r <- out]
    heardOf i k = case chainOf c of
      BitcoinCore -> Added i (fromIntegral k)
      BitcoinCashNode -> Announced i
    seqNo node = case chainOf c of
      BitcoinCore -> Just (fromIntegral (Set.size node))
      BitcoinCashNode -> Nothing
    -- t: answers so far; the node's ids are 1 .. its size, each its own
    -- sequence number
    go t m queue pool node0 firstDone nReads sizes
      | t > 100 * (n + busy + 10) = Filled firstDone nReads (reverse sizes) False
      | otherwise =
          let new
                | t < busy = [Set.size node0 + 1 .. Set.size node0 + rate]
                | otherwise = []
              node = foldr Set.insert node0 new
              hearOne w i = apply w (step (Heard Unbroken (heardOf i (i - 1))) (fst3 w))
              (m2, q2, p2) = foldl' hearOne (m, queue, pool) new
              firstDone'
                | isNothing firstDone && all (`Set.member` p2) first = Just nReads
                | otherwise = firstDone
           in case q2 of
                []
                  | t >= busy -> Filled firstDone' nReads (reverse sizes) (p2 == node)
                  | otherwise -> go (t + 1) m2 q2 p2 node firstDone' nReads sizes
                r : rest ->
                  let (answer, nReads', sizes') = case r of
                        ReadPool q ->
                          let kepts = [kept i 0 [] True | i <- Set.toList p2]
                              listing = Listing (order (Set.toList node)) (seqNo node) kepts True
                           in (Listed q listing, nReads + 1, Set.size p2 : sizes)
                        Fetch q ids ->
                          let body i = if Set.member i node then Just i else Nothing
                           in (Fetched q [(i, body i) | i <- ids], nReads, sizes)
                        SendBack q ids -> (SentBack q [(i, Accepted) | i <- ids], nReads, sizes)
                      (m4, q4, p4) = apply (m2, rest, p2) (step answer m2)
                   in go (t + 1) m4 q4 p4 node firstDone' nReads' sizes'
    fst3 (a, _, _) = a
    apply (_, queue, pool) (m, out) = foldl' one (m, queue, pool) out
    one (m, queue, pool) o = case o of
      Ask r -> (m, queue <> [r], pool)
      Add i _ -> (m, queue, Set.insert i pool)
      Remove i _ -> (m, queue, Set.delete i pool)
      Resubscribe -> (m, queue, pool)

-- | The end of the name of a test of what the machine does at the next
-- move, on a chain.
moveName :: Config -> String
moveName c = "and reads at the move: " <> show (chainOf c)

-- | An input of any kind, with numbers small enough to meet.
input :: Gen (Input Int Int)
input =
  oneof
    [ pure Linked,
      pure Unlinked,
      Heard <$> elements [Unbroken, Broken, First] <*> heard,
      StoreMoved <$> elements [Forward, Back],
      pure PoolLost,
      Listed
        <$> req
        <*> (Listing <$> listOf small <*> (Just . fromIntegral <$> chooseInt (0, 9)) <*> listOf keptG <*> arbitrary),
      Fetched <$> req <*> listOf ((,) <$> small <*> oneof [pure Nothing, Just <$> small]),
      SentBack <$> req <*> listOf ((,) <$> small <*> elements [Accepted, Refused, Unsent]),
      Failed <$> req,
      Unread <$> req,
      NotRemoved <$> small,
      Offered <$> small <*> elements [Taken, InBlock, NotTaken]
    ]
  where
    small = chooseInt (0, 6)
    req = Req . fromIntegral <$> chooseInt (0, 8)
    heard =
      oneof
        [ Added <$> small <*> (fromIntegral <$> chooseInt (0, 9)),
          Removed <$> small <*> (fromIntegral <$> chooseInt (0, 9)),
          Announced <$> small,
          pure Other
        ]
    keptG = (\i t p b -> kept i (fromIntegral t) p b) <$> small <*> chooseInt (0, 5) <*> listOf small <*> arbitrary

-- | Whether answering every request of the machine from a node with an
-- empty mempool that takes nothing, with no other event, leaves it with no
-- request out within a few answers.
quiet :: Config -> Mirror Int -> Bool
quiet c = go (20 :: Int)
  where
    seqNo = case chainOf c of
      BitcoinCore -> Just 100
      BitcoinCashNode -> Nothing
    go n m
      | null (outstanding m) = True
      | n == 0 = False
      | Just (r, _) <- reading m = go (n - 1) (fst (step (Listed r (Listing [] seqNo [] True)) m))
      | Just (r, ids) <- fetching m = go (n - 1) (fst (step (Fetched r [(i, Nothing) | i <- ids]) m))
      | Just r <- sendingBack m = go (n - 1) (fst (step (SentBack r []) m))
      | otherwise = isNothing (sendingBack m)

-- | A script of the node over the transactions of a world, ending with
-- the node up.
scriptOf :: Scenario -> Gen [Act]
scriptOf sc = do
  acts <- resize 10 (listOf act)
  return (fixUp True acts)
  where
    hs = Map.keys sc.txs
    act =
      frequency
        [ (6, Accept <$> elements hs),
          (2, Evict <$> elements hs),
          (1, Expire <$> elements hs),
          (2, Mine <$> sublistOf hs),
          (1, Reorg <$> oneof [pure Nothing, Just <$> sublistOf hs]),
          (1, pure Crash),
          (1, pure Stop)
        ]
    -- a node that stops starts again before it acts, and at the end
    fixUp up [] = [Start | not up]
    fixUp up (a : rest) = case a of
      Crash | up -> Crash : Start : fixUp True rest
      Stop | up -> Stop : Start : fixUp True rest
      Crash -> fixUp up rest
      Stop -> fixUp up rest
      _ -> a : fixUp up rest
