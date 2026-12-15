-- |
-- Module      : Haskoin.Store.MirrorSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The checks of "Haskoin.Store.Mirror" against @docs\/mempool-mirror.md@,
-- of four kinds, and what each is worth:
--
-- * __every order of events of a small world__
--   ("Haskoin.Store.Mirror.Model"), on both nodes: nothing is sampled, so
--   a pass means that no order of events in those worlds breaks a rule;
--
-- * __sampled runs__ of random scripts in a larger world, and of random
--   inputs to the machine alone: there to say whether what holds in the
--   small worlds holds with more of everything;
--
-- * __one run of unceasing traffic__ on each node, the busiest order of a
--   world in which the node takes a transaction at every round: there to
--   show that the machine comes to be in sync and stays so;
--
-- * __examples__, which prove nothing and pin down what the rules mean,
--   among them the boundary of a reading's sequence number, which is easy
--   to get wrong by one.
module Haskoin.Store.MirrorSpec (spec) where

import Control.Monad (forM_)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Word (Word64)
import Haskoin.Store.Mirror hiding (step)
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Mirror.Model
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck

spec :: Spec
spec = do
  -- a group for each world, so that each runs in a process of its own
  -- (@slow-specs@ of haskell-dev): together they take most of a minute
  forM_ scenarios $ \sc ->
    describe ("Haskoin.Store.Mirror in every order of events of " <> sc.name) $
      it "breaks no check of the model, and comes to rest" $ do
        let result = explore sc
        case result.failure of
          Nothing -> result.restful `shouldSatisfy` (> 0)
          Just _ -> expectationFailure (describeResult result)
  describe "Haskoin.Store.Mirror in runs drawn at random" $ do
    -- a world larger than any that the checker goes through in every order
    modifyMaxSuccess (const 300) $
      forM_ [minBound .. maxBound] $ \c ->
        prop ("of random scripts in a larger world, " <> show c) $
          forAll (scriptOf (longer c)) $ \s ->
            forAll (listOf (chooseInt (0, 1000))) $ \choices ->
              case wander (longer c) {script = s} choices of
                Right () -> property True
                Left (what, path) -> counterexample (unlines (what : map ("  " <>) path)) False
    -- the node lists 3, then replaces 3 with 1 and 1 with 3 before the
    -- listing reaches the store, which has heard the R of 3, numbered at
    -- the listing's number, and not yet its new A. The reading does not
    -- name 3: 3 came back after it, and is fetched as it comes
    it "takes a transaction that left the node after its listing, and came back, as not named" $ do
      let acts = [Accept 3, Crash, Start, Accept 3, Accept 2, Evict 1, Crash, Start, Accept 3, Accept 1, Accept 3]
          choices =
            [ 257,
              565,
              330,
              165,
              898,
              552,
              516,
              779,
              298,
              739,
              986,
              668,
              526,
              474,
              678,
              212,
              905,
              172,
              919,
              537,
              40,
              649,
              234,
              358,
              740,
              11,
              540,
              638,
              490,
              482,
              295,
              350,
              81,
              302,
              935,
              576
            ]
      wander (longer BitcoinCore) {script = acts} choices `shouldBe` Right ()
    -- the pool loses 1 behind the keeper; the child 2 that the node takes
    -- later expires before its fetch, so nothing touches the loss, and the
    -- pool lacks 1 at rest, by design
    it "lets the pool lack at rest what it lost behind the keeper, if nothing touched it since" $ do
      let acts = [Accept 1, Evict 2, Evict 4, Accept 2, Accept 2, Expire 2, Expire 2]
          choices = [227, 207, 494, 830, 972, 197, 26, 337, 363, 721, 856, 598, 213, 659, 868, 290, 397]
      wander (longer BitcoinCore) {script = acts} choices `shouldBe` Right ()
    -- Bitcoin Cash Node mines a block that conflicts with 3, which leaves
    -- its mempool in silence, and takes the block back before the store
    -- takes it. 3 does not come back, and the store, which made no move,
    -- keeps it until its next block, as it keeps an eviction
    it "keeps on Bitcoin Cash Node what a block that the store never took took out" $ do
      let acts =
            [ Stop,
              Start,
              Accept 3,
              Accept 2,
              Accept 4,
              Accept 5,
              Accept 1,
              Accept 2,
              Reorg Nothing,
              Mine [1, 2, 4, 5],
              Reorg Nothing
            ]
          choices =
            [ 820,
              580,
              323,
              686,
              45,
              471,
              353,
              524,
              149,
              819,
              362,
              261,
              169,
              427,
              99,
              417,
              872,
              108,
              485,
              169,
              428,
              553,
              33,
              795,
              232
            ]
      wander (longer BitcoinCashNode) {script = acts} choices `shouldBe` Right ()
  -- a node that takes a transaction at every round, for ever: the machine
  -- takes in what its first reading named within three rounds, says that
  -- it is in sync, and stays so: the rule does not wait for an instant
  -- with nothing on its way ('isQuiet'), as none comes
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
          (m2, out) = step (Listed (readingOf m1) (Listing [1] (Just 11) [1, 2] True)) m1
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
          (_, out) = step (Listed r (Listing [1, 2] (Just 11) [2] True)) m2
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
  describe "the reading of Bitcoin Cash Node" $ do
    it "sweeps at every block that the store takes, and stays in sync" $ do
      let m = following cash [] 0
          (m1, out) = step (StoreMoved Forward) m
      [() | Ask (ReadPool _) <- out] `shouldBe` [()]
      sweeping m1 `shouldBe` True
      isDirty m1 `shouldBe` False
      isSynced m1 `shouldBe` True
    it "fetches what it hears while it sweeps" $ do
      let (m1, _) = step (StoreMoved Forward) (following cash [] 0)
          (_, out) = step (Heard Unbroken (Announced 3)) m1
      fetches out `shouldBe` [[3]]
    it "takes out, at a sweep on the tip, what the store keeps and the node lacks, and nothing else" $ do
      let (m1, _) = step (StoreMoved Forward) (following cash [] 0)
          (m2, out) = step (Listed (readingOf m1) (Listing [1] Nothing [1, 2] True)) m1
      out `shouldBe` [Remove 2 NotInNode]
      isDirty m2 `shouldBe` False
      isIdle m2 `shouldBe` True
    it "takes out nothing at a sweep while the node's chain is not the store's" $ do
      let (m1, _) = step (StoreMoved Forward) (following cash [] 0)
          (m2, out) = step (Listed (readingOf m1) (Listing [1] Nothing [1, 2] False)) m1
      out `shouldBe` []
      isDirty m2 `shouldBe` False
    it "reads whole when a sweep finds what the machine never heard of" $ do
      let (m1, _) = step (StoreMoved Forward) (following cash [] 0)
          (m2, out) = step (Listed (readingOf m1) (Listing [1, 5] Nothing [1] True)) m1
      [() | Ask (ReadPool _) <- out] `shouldBe` [()]
      sweeping m2 `shouldBe` False
      isDirty m2 `shouldBe` True
    it "fetches what it hears, and takes out nothing for a fetch that finds nothing" $ do
      let m = following cash [] 0
          (m1, o1) = step (Heard Unbroken (Announced 3)) m
          r = case fetching m1 of
            Just (q, _) -> q
            Nothing -> Req 99
          (_, o2) = step (Fetched r [(3, Nothing)]) m1
      fetches o1 `shouldBe` [[3]]
      o2 `shouldBe` []
  describe "a request that fails, a reading that cannot be read, a block of the store's view" $ do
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
    it "takes the subscription for lost when a request fails, and reads again on the next" $ do
      let (m1, _) = step Linked (start core)
          r = readingOf m1
          (m2, o2) = step (Failed r) m1
          (m3, o3) = step Linked m2
      o2 `shouldBe` [Resubscribe]
      isLinked m2 `shouldBe` False
      isJust (reading m3) `shouldBe` True
      [() | Ask (ReadPool _) <- o3] `shouldBe` [()]
    forM_ [core, cash] $ \c ->
      it (unwords ["keeps the subscription when the store cannot read its side of a reading,", moveName c]) $ do
        -- the next reading after the first, owed by a loss of the pool, is
        -- the one that the store cannot read
        let (m1, _) = step Linked (start c)
            (m2, _) = step (Listed (readingOf m1) (Listing [] (seqOf c) [] True)) m1
            (m3, _) = step PoolLost m2
            r = readingOf m3
            (m4, o4) = step (Unread r) m3
            (m5, o5) = step (StoreMoved Forward) m4
        o4 `shouldBe` []
        isLinked m4 `shouldBe` True
        reading m4 `shouldBe` Nothing
        isJust (reading m5) `shouldBe` True
        [() | Resubscribe <- o4 <> o5] `shouldBe` []
        [() | Ask (ReadPool _) <- o5] `shouldBe` [()]
  describe "the counts of /health, known and held" $ do
    it "are 0 and 0 for a fetched id whose offer a block of the store's view held" $ do
      -- the old count of held counted every list, "in a block" too: 1
      let m0 = following core [1] 1
          r0 = maybe (Req 99) fst (fetching m0)
          (m1, _) = step (Fetched r0 [(1, Just 1)]) m0
          (m2, _) = step (Offered 1 InBlock) m1
      counts m2 `shouldBe` (0, 0)
      remembered m2 `shouldSatisfy` (>= 1)
    it "are 1 and 1 for a refused id, 1 and 0 once it is wanted again, then 0 and 0 once it is taken in" $ do
      -- the child 2 is offered before its parent 1, refused, wanted again
      -- once the pool takes 1, fetched, and taken
      let m0 = following core [1, 2] 1
          r0 = maybe (Req 99) fst (fetching m0)
          (m1, _) = step (Fetched r0 [(1, Just 1), (2, Just 2)]) m0
          (m2, _) = step (Offered 2 NotTaken) m1
          (m3, _) = step (Offered 1 Taken) m2
          r3 = maybe (Req 99) fst (fetching m3)
          (m4, _) = step (Fetched r3 [(2, Just 2)]) m3
          (m5, _) = step (Offered 2 Taken) m4
      counts m2 `shouldBe` (1, 1)
      counts m3 `shouldBe` (1, 0)
      counts m5 `shouldBe` (0, 0)
    it "are 0 and 0 for a refused id wanted again and taken while still refused, and it is not fetched again" $ do
      -- the node says 1 again while it is refused: it is fetched and
      -- taken before the pool takes another
      let m0 = following core [1] 1
          r0 = maybe (Req 99) fst (fetching m0)
          (m1, _) = step (Fetched r0 [(1, Just 1)]) m0
          (m2, _) = step (Offered 1 NotTaken) m1
          (m3, _) = step (Heard Unbroken (Added 1 2)) m2
          r3 = maybe (Req 99) fst (fetching m3)
          (m4, _) = step (Fetched r3 [(1, Just 1)]) m3
          (m5, o5) = step (Offered 1 Taken) m4
      counts m5 `shouldBe` (0, 0)
      fetches o5 `shouldBe` []
      wanted m5 `shouldBe` []
  describe "a refusal of the pool that the next try settles" $
    forM_ [core, cash] $ \c ->
      it
        ( unwords
            ["is in step once the pool takes the refused id, and owes no reading at the next move:", show (chainOf c)]
        )
        $ do
          -- a child offered before its parent, as in one fetch after a lost
          -- message: refused, then tried again once the parent is taken
          let m0 = following c [1, 2] 1
              r0 = maybe (Req 99) fst (fetching m0)
              (m1, _) = step (Fetched r0 [(1, Just 1), (2, Just 2)]) m0
              (m2, _) = step (Offered 2 NotTaken) m1
              (m3, o3) = step (Offered 1 Taken) m2
              r3 = maybe (Req 99) fst (fetching m3)
              (m4, _) = step (Fetched r3 [(2, Just 2)]) m3
              (m5, _) = step (Offered 2 Taken) m4
          isDirty m2 `shouldBe` True
          isSynced m2 `shouldBe` False
          owesAtMove m2 `shouldBe` True
          fetches o3 `shouldBe` [[2]]
          isSynced m3 `shouldBe` False
          isDirty m5 `shouldBe` False
          isSynced m5 `shouldBe` True
          owesAtMove m5 `shouldBe` False
  describe "a refusal of the pool whose id leaves the node" $ do
    -- the pool may have lost the parent of the refused id, which the node
    -- still has: the reading at the next move finds it, whether the id
    -- left before it was tried again or after
    forM_ [core, cash] $ \c ->
      it ("owes the reading at the next move when the id leaves while refused: " <> show (chainOf c)) $ do
        let m0 = following c [2] 1
            r0 = maybe (Req 99) fst (fetching m0)
            (m1, _) = step (Fetched r0 [(2, Just 2)]) m0
            (m2, _) = step (Offered 2 NotTaken) m1
            (m3, o3) = step (Heard Unbroken (Removed 2 2)) m2
            (m4, o4) = step (StoreMoved Forward) m3
        o3 `shouldBe` [Remove 2 LeftNode]
        owesAtMove m3 `shouldBe` True
        isDirty m3 `shouldBe` True
        isJust (reading m4) `shouldBe` True
        [() | Ask (ReadPool _) <- o4] `shouldBe` [()]
    it "owes the reading at the next move when the id leaves after it is tried again" $ do
      -- 3 is refused, wanted again once the pool takes 1, and found gone
      -- by its fetch
      let m0 = following core [1, 3] 1
          r0 = maybe (Req 99) fst (fetching m0)
          (m1, _) = step (Fetched r0 [(1, Just 1), (3, Just 3)]) m0
          (m2, _) = step (Offered 3 NotTaken) m1
          (m3, _) = step (Offered 1 Taken) m2
          r3 = maybe (Req 99) fst (fetching m3)
          (m4, _) = step (Fetched r3 [(3, Nothing)]) m3
      fetching m3 `shouldBe` Just (r3, [3])
      owesAtMove m4 `shouldBe` True
      isDirty m4 `shouldBe` True
    -- found by the runs drawn at random (seed 1188946993): the pool loses
    -- 2; its child 4 is refused for it, then evicted by the node. The
    -- refusal still owes the reading that puts 2 back
    it "puts back a parent that the pool lost, once its refused child left the node" $ do
      let acts = [Mine [1, 3], Accept 2, Accept 5, Accept 1, Accept 4, Accept 3, Evict 4, Accept 1]
          choices =
            [892, 592, 493, 330, 728, 71, 226, 587, 231, 57, 704, 538, 741, 343, 212, 139, 215, 971, 597, 645, 256, 84]
              <> [ 580,
                   557,
                   318,
                   929,
                   138,
                   152,
                   141,
                   435,
                   610,
                   959,
                   195,
                   910,
                   898,
                   73,
                   604,
                   170,
                   262,
                   219,
                   370,
                   764,
                   712
                 ]
      wander (longer BitcoinCore) {script = acts} choices `shouldBe` Right ()
  describe "a refusal of the pool after a move back" $
    forM_ [core, cash] $ \c ->
      it ("is settled by the next reading on the tip, with no move after it: " <> show (chainOf c)) $ do
        -- the pool held 1, which 2 spends from; a move back takes 1 out,
        -- as it spends from a transaction of the abandoned block, while 2
        -- is on its way, and the pool refuses 2 for the parent
        -- that it lost. The reading that the move owes lists both, and
        -- once they are taken the mirror is in sync, though the tip does
        -- not move again: a reorganisation of Bitcoin Cash Node finds no
        -- block, and a debt for the next move would leave the mirror out of
        -- sync until a block came
        let (m1, _) = step Linked (start c)
            (m2, _) = step (Listed (readingOf m1) (Listing [1, 2] (seqOf c) [1] True)) m1
            (m3, _) = step (StoreMoved Back) m2
            (m4, _) = case fetching m3 of
              Just (q, ids) -> step (Fetched q [(i, Just i) | i <- ids]) m3
              Nothing -> (m3, [])
            (m5, _) = step (Offered 2 NotTaken) m4
            (m6, o6) = step (Listed (readingOf m5) (Listing [1, 2] (seqOf c) [] True)) m5
            taken m i = fst (step (Offered i Taken) m)
            m7 = case fetching m6 of
              Just (q, ids) -> foldl taken (fst (step (Fetched q [(i, Just i) | i <- ids]) m6)) ids
              Nothing -> m6
        fetches o6 `shouldBe` [[1, 2]]
        (isDirty m7, isSynced m7) `shouldBe` (False, True)
  describe "a reading while the node's chain is not the store's" $
    forM_ [core, cash] $ \c -> it ("takes nothing out, and reads again at the next move: " <> show (chainOf c)) $ do
      -- the node lists its mempool after a block that the store has not
      -- taken: 1 is confirmed there, not dropped
      let (m1, _) = step Linked (start c)
          (m2, _) = step (Listed (readingOf m1) (Listing [] (seqOf c) [] True)) m1
          (m3, _) = step PoolLost m2
          (m4, o4) = step (Listed (readingOf m3) (Listing [2] (seqOf c) [1] False)) m3
          (_, o5) = step (StoreMoved Forward) m4
      ([i | Remove i _ <- o4], fetches o4, length [() | Ask (ReadPool _) <- o5]) `shouldBe` ([], [[2]], 1)
  describe "what a withdrawal takes along" $ do
    it "is wanted again, and the fetch says what the node still has" $ do
      -- 2 and 3 spend from 1, which the listing lacks: the pool lets them
      -- go with 1, and the withdrawal says so. The listing still named 3,
      -- which the node let go since
      let (m1, _) = step PoolLost (following core [] 0)
          (m2, o2) = step (Listed (readingOf m1) (Listing [2, 3] (Just 3) [1, 2, 3] True)) m1
          (m3, o3) = step (Dragged [2, 3]) m2
          (m4, o4) = case fetching m3 of
            Just (q, _) -> step (Fetched q [(2, Just 2), (3, Nothing)]) m3
            Nothing -> (m3, [])
      o2 `shouldBe` [Remove 1 NotInNode]
      o3 `shouldBe` [Ask (Fetch (Req 2) [2, 3])]
      o4 `shouldBe` [Add 2 2]
      isSynced m4 `shouldBe` True
    it "is wanted no more once the node says that it left" $ do
      let m = following core [] 10
          (m1, o1) = step (Heard Unbroken (Removed 1 11)) m
          (m2, o2) = step (Dragged [2]) m1
          (m3, o3) = step (Heard Unbroken (Removed 2 12)) m2
          (_, o4) = case fetching m3 of
            Just (q, _) -> step (Fetched q [(2, Just 2)]) m3
            Nothing -> (m3, [])
      o1 `shouldBe` [Remove 1 LeftNode]
      fetches o2 `shouldBe` [[2]]
      o3 `shouldBe` [Remove 2 LeftNode]
      -- the answer of the fetch comes after the removal of 2: it is not
      -- offered
      o4 `shouldBe` []
  describe "what the machine holds" $
    it "is the few ids on their way under steady traffic, and nothing at the end" $ do
      let (worst, end) = traffic (conf BitcoinCore 10) 1000
      worst `shouldSatisfy` (<= 2 * 10)
      end `shouldBe` 0
  describe "no clock" $
    prop "from any state, answering its requests from a quiet node ends its requests" $
      forAll (listOf input) $ \ins ->
        let c = conf BitcoinCore 2
            m = foldl' (\s i -> fst (step i s)) (start c) ins
         in quiet c m

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

-- | The machine on transactions that are their own ids.
step :: Input Int Int -> Mirror Int -> (Mirror Int, [Output Int Int])
step = Mirror.step

conf :: Chain -> Int -> Config
conf c b = either error id (config c b)

core :: Config
core = conf BitcoinCore 4

-- | A sequence number for a listing of Bitcoin Core, none for Bitcoin
-- Cash Node.
seqOf :: Config -> Maybe Word64
seqOf c = case chainOf c of
  BitcoinCore -> Just 1
  BitcoinCashNode -> Nothing

cash :: Config
cash = conf BitcoinCashNode 4

readingOf :: Mirror Int -> Req
readingOf m = case reading m of
  Just r -> r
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
      | k > n = (worst, remembered (drain m))
      | otherwise =
          let ks = [k .. min n (k + 4)]
              m1 = foldl' (\s i -> fst (step (Heard Unbroken (Added i (fromIntegral i))) s)) m ks
              m2 = drain m1
              m3 = foldl' (\s i -> fst (step (Heard Unbroken (Removed i (fromIntegral (n + i)))) s)) m2 ks
           in go m3 (maximum [worst, remembered m1, remembered m2]) (k + 5)
    drain m = case fetching m of
      Just (r, ids) -> drain (fst (step (Fetched r [(i, Just i) | i <- ids]) m))
      Nothing -> m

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
        <*> (Listing <$> listOf small <*> (Just . fromIntegral <$> chooseInt (0, 9)) <*> listOf small <*> arbitrary),
      Fetched <$> req <*> listOf ((,) <$> small <*> oneof [pure Nothing, Just <$> small]),
      Failed <$> req,
      Unread <$> req,
      Offered <$> small <*> elements [Taken, InBlock, NotTaken],
      Dragged <$> listOf small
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
      | Just r <- reading m = go (n - 1) (fst (step (Listed r (Listing [] seqNo [] True)) m))
      | Just (r, ids) <- fetching m = go (n - 1) (fst (step (Fetched r [(i, Nothing) | i <- ids]) m))
      | otherwise = False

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
