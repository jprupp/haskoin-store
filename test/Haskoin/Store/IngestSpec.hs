-- |
-- Module      : Haskoin.Store.IngestSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The checks of "Haskoin.Store.Ingest" against
-- @docs\/mempool-ingestion.md@. Three kinds, and what each is worth:
--
-- * __every order of events of a small world__
--   ("Haskoin.Store.Ingest.Model"): nothing is sampled, so a pass means
--   that no order of events in that world breaks a rule, and that from
--   every state the store comes to rest with the mempool of its sources;
--
-- * __sampled runs of a larger world__: weaker, and there to say whether
--   what holds in the small worlds still does with more of everything;
--
-- * __examples__, which prove nothing and show what the rules mean.
module Haskoin.Store.IngestSpec (spec) where

import Control.Monad (forM_)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.List (partition)
import Data.Sequence qualified as Seq
import Haskoin.Store.Ingest
import Haskoin.Store.Ingest.Model
import Test.Hspec hiding (pending)
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (arbitrary, choose, counterexample, forAll, property, vectorOf)

spec :: Spec
spec = do
  -- a group for each world, so that haskell-dev runs them in different
  -- processes (haskell-dev.toml)
  forM_ scenarios $ \sc ->
    describe ("In every order of events of " <> sc.name) $
      it "keeps the rules and converges" $ do
        let result = explore sc
        case result.failure of
          Nothing -> result.states `shouldSatisfy` (> 100)
          Just _ -> expectationFailure (describeResult result)
  describe "With a source that names a transaction before what it spends from, against A5" $
    it "a store with room for one id goes round for ever: the order is needed at the bound" $
      case (explore withoutOrder).failure of
        Just (what, _) -> what `shouldContain` "goes round for ever"
        Nothing -> expectationFailure "The world that breaks A5 converges"
  describe "in runs drawn from a larger world" $
    modifyMaxSuccess (const 2000) $
      it ("keeps the rules and converges: " <> large.name) $
        forAll (choose (0, 400) >>= \n -> vectorOf n arbitrary) $ \choices ->
          case wander large choices of
            Right () -> property True
            Left (what, path) -> counterexample (unlines (what : map ("  " <>) path)) False
  describe "A source whose check the pool does not answer, after it answered another's" $
    it "has the id wanted of both, and asks the one that still has it" $
      -- drawn once from the larger world, in 230 steps, and cut down:
      -- sources 1 and 2 name transaction 1, the pool answers the check of
      -- what peer 1 named and not that of peer 2, and peer 1's node drops
      -- it. Peer 2 was forgotten, and 1 given up as one that no node has.
      case replay large lostNamer of
        Right () -> return ()
        Left (what, path) -> expectationFailure (unlines (what : map ("  " <>) path))
  describe "A whole mempool that comes at once, most of it spending from the rest" $
    it "is offered to the pool once each, and no transaction twice" $ do
      -- as many as a full mempool of Bitcoin, in chains of 24
      let count = 65000
          (taken, refused, time) = refill count
      -- every one is in the pool, in the time of that many offers and of
      -- the seconds in which the machine waits for nothing
      taken `shouldBe` count
      time `shouldSatisfy` (< count + 5000)
      -- and the pool was asked for nothing that it could only refuse
      refused `shouldBe` 0
  describe "for example" $ do
    it "offers a chain root first, whatever the order its transactions come in" $ do
      -- 3 spends from 2, which spends from 1, and they come child first
      let came = [Body (Just 1) 3 [2], Body (Just 1) 2 [1], Body (Just 1) 1 []]
          (s, outs) = run ([Named 1 [1, 2, 3], Checked 1 [] [1, 2, 3]] <> came)
      [h | Offer h _ <- outs] `shouldBe` [1 :: Int]
      let (_, more) = run' [Offered 1 Settled, Offered 2 Settled, Offered 3 Settled] s
      [h | Offer h _ <- more] `shouldBe` [2, 3]
      [h | Gone h Done <- more] `shouldBe` [1, 2, 3]
    it "keeps what a peer names while the store is out of sync, and asks for it after" $ do
      let (s, outs) = run' [Synced False, Named 1 [7], Checked 1 [] [7]] ready
      [() | Get {} <- outs] `shouldBe` []
      placeOf 7 s `shouldSatisfy` \case
        Just (Wanted _) -> True
        _ -> False
      snd (run' [Synced True] s) `shouldBe` [Get 1 [7 :: Int]]
    it "reads a peer of the network again ten minutes after it gave something up, and not sooner" $ do
      let tight = (start defaultConfig {room = 1} 0 :: Ingest Int Int [Int])
          (s, outs) = run' [PeerUp 1 True, Synced True, Named 1 [1, 2], Checked 1 [] [1, 2]] tight
      [h | Gone h (GaveUp NoRoom) <- outs] `shouldBe` [2]
      isDirty s `shouldBe` True
      -- not after the gap of ten seconds, nor before ten minutes
      let readings ins st = [p | Sweep p <- snd (run' ins st)]
      readings [Tick 10000] s `shouldBe` []
      readings [Tick 599999] s `shouldBe` []
      readings [Tick 600000] s `shouldBe` [1]
      -- what is given up meanwhile waits for the same reading, and is
      -- read once for all
      let (more, _) = run' [Tick 100000, Dropped, Tick 300000] s
      isDirty more `shouldBe` True
      readings [Tick 600000, Tick 610000, Tick 1100000] more `shouldBe` [1]
      -- the floor is a setting
      let quick = (start defaultConfig {room = 1, recoverGap = 30000} 0 :: Ingest Int Int [Int])
          (q, _) = run' [PeerUp 1 True, Synced True, Named 1 [1, 2], Checked 1 [] [1, 2]] quick
      readings [Tick 29999] q `shouldBe` []
      readings [Tick 30000] q `shouldBe` [1]
      -- the RPC of a node is read again after the gap: the call is local
      let rpc = fst (run' [SourceUp 2, Own 2, Synced True, Answered 2] (start defaultConfig {room = 1} 0))
          (r, _) = run' [Named 2 [1, 2], Checked 2 [] [1, 2]] (rpc :: Ingest Int Int [Int])
      readings [Tick 10000] r `shouldBe` [2]
      -- a pool that lost what it had is filled again after the gap, from
      -- a peer of the network too
      readings [Emptied, Tick 10000] ready `shouldBe` [1]
    it "asks a peer of the network for its mempool once, however long it stays and whatever comes" $ do
      -- transactions come and are taken, peers come and go, for an hour
      let came h = [Named 1 [h], Checked 1 [] [h], Body (Just 1) h [], Offered h Settled]
          hour =
            concat [came h <> [Tick (h * 60000)] | h <- [1 .. 60]]
              <> [PeerUp 2 False, PeerUp 3 True, PeerDown 2, Tick 3700000, PeerUp 4 False, Tick 4000000]
          (s, outs) = run hour
      [p | Sweep p <- outs] `shouldBe` [3]
      isDirty s `shouldBe` False
    it "reads every source once more after a block is taken back, and only once" $ do
      let (s, outs) = run' [Tick 60000, Reverted] ours
      [p | Sweep p <- outs] `shouldBe` [1]
      standing s `shouldBe` PoolSynced
      snd (run' [Tick 70000, Tick 700000, Tick 3600000] s) `shouldBe` []
      -- taken back while the store does not have the blocks: read once it has them
      let (behind, early) = run' [Synced False, Reverted, Tick 61000] ours
      early `shouldBe` []
      [p | Sweep p <- snd (run' [Synced True, Tick 62000] behind)] `shouldBe` [1]
    it "does not ask the RPC of a node again while a reading has no answer" $ do
      let (rpc, first) = run' [SourceUp 1, Own 1, Synced True] fresh
          came h = [Named 1 [h], Checked 1 [] [h], Body (Just 1) h [], Offered h Settled]
          (silent, more) = run' (concat [came h <> [Tick (h * 60000)] | h <- [1 .. 60]] <> [Dropped, Tick 4000000]) rpc
      [p | Sweep p <- first] `shouldBe` [1]
      [p | Sweep p <- more] `shouldBe` []
      -- once it answers, it is read again: the clock and what it owes
      [p | Sweep p <- snd (run' [Answered 1, Tick 4001000] silent)] `shouldBe` [1]
    it "reads the RPC of a node after thirty seconds while transactions come, and ever less often when none do" $ do
      -- a transaction that the pool lacks is named, comes and is taken
      let came h = [Named 1 [h], Checked 1 [] [h], Body (Just 1) h [], Offered h Settled]
          readings t s = [() | Sweep _ <- snd (run' [Tick t] s)]
          -- the RPC answers each reading
          at t s = fst (run' [Tick t, Answered 1] s)
          rpc = fst (run' [SourceUp 1, Own 1, Synced True, Answered 1] fresh)
          (s1, _) = run' (came 1) rpc
      -- not before thirty seconds, and then
      readings 29999 s1 `shouldBe` []
      readings 30000 s1 `shouldBe` [()]
      -- one more comes: thirty seconds again
      let (s2, _) = run' (came 2) (at 30000 s1)
      readings 59999 s2 `shouldBe` []
      readings 60000 s2 `shouldBe` [()]
      -- none comes: thirty seconds, and then a minute for good
      let times = [90000, 150000, 210000, 270000, 330000]
          quiet = scanl (flip at) (at 60000 s2) times
      forM_ (zip quiet times) $ \(s, t) -> do
        readings (t - 1) s `shouldBe` []
        readings t s `shouldBe` [()]
      -- and thirty seconds after one comes again
      let (s4, _) = run' (came 3) (last quiet)
      readings (330000 + 29999) s4 `shouldBe` []
      readings (330000 + 30000) s4 `shouldBe` [()]
    it "asks a peer for no more than its window, which grows as the peer answers" $ do
      let (s, outs) = run [Named 1 [1 .. 100], Checked 1 [] [1 .. 100]]
      [length hs | Get _ hs <- outs] `shouldBe` [16]
      pending s `shouldBe` 16
      let (s', more) = run' [Body (Just 1) 1 []] s
      [length hs | Get _ hs <- more] `shouldBe` [2]
      windowOf 1 s' `shouldBe` Just 17
    it "does not offer at its time what waits for a transaction that has a place, and does once it has none" $ do
      -- 2 spends from 1, and comes first: it waits for 1, which is asked for
      let (s, outs) = run [Named 1 [1, 2], Checked 1 [] [1, 2], Body (Just 1) 2 [1]]
      [h | Offer h _ <- outs] `shouldBe` []
      -- its time comes, after two seconds, four and eight, and 1 is still
      -- on its way: nothing to offer
      let (s', more) = run' [Tick 2000, Tick 4000, Tick 8000] s
      [h | Offer h _ <- more] `shouldBe` []
      -- the node says that it has not 1, which is given up: at its next
      -- time 2 is offered, since nothing else would wake it
      let (_, last') = run' [Missing 1 [1], Tick 16000] s'
      [h | Gone h (GaveUp NodeHasNot) <- last'] `shouldBe` [1]
      [h | Offer h _ <- last'] `shouldBe` [2 :: Int]
    it "holds what a stranger sent and the store cannot verify until a node of the operator names it" $ do
      -- peer 1 is a stranger, and what it sent is not vouched for
      let (s, outs) = run [Named 1 [7], Checked 1 [] [7], Body (Just 1) 7 []]
      [h | Offer h _ <- outs] `shouldBe` [7 :: Int]
      vouchedFor 7 s `shouldBe` False
      -- the store cannot verify it: held, and not offered when time passes
      let (doubting, more) = run' [Offered 7 Unverified, Tick 1000, Tick 2000] s
      [h | Offer h _ <- more] `shouldBe` []
      placeOf 7 doubting `shouldSatisfy` \case
        Just (Held _ _ (Doubted _)) -> True
        _ -> False
      -- peer 2, a node of the operator, names it: offered again, as
      -- vouched for
      let (named, last') = run' [PeerUp 2 True, Own 2, Named 2 [7]] doubting
      [h | Offer h _ <- last'] `shouldBe` [7]
      vouchedFor 7 named `shouldBe` True
    it "gives up what nobody vouched for after twenty minutes, and reads no source for it" $ do
      let (s, _) = run [Named 1 [7], Checked 1 [] [7], Body (Just 1) 7 [], Offered 7 Unverified]
          (later', outs) = run' [Tick 1199000, Tick 1201000] s
      [h | Gone h (GaveUp NotVouched) <- outs] `shouldBe` [7 :: Int]
      isDirty later' `shouldBe` False
    it "gives up a forged transaction with all that waits for it, and reads no source for them" $ do
      -- 8 spends from 7, and waits for it
      let came = [Named 1 [7, 8], Checked 1 [] [7, 8], Body (Just 1) 8 [7], Body (Just 1) 7 []]
          (s, outs) = run' [Offered 7 Forged] (fst (run came))
      [h | Gone h (GaveUp IsForged) <- outs] `shouldBe` [7, 8 :: Int]
      isDirty s `shouldBe` False
    it "takes a node of the operator at its word, for what it sends and for what that spends from" $ do
      -- peer 1 is a node of the operator; 8 spends from 7, which the pool
      -- lacks and nobody named
      let own = fst (run' [Own 1] ready)
          (s, _) = run' [Named 1 [8], Checked 1 [] [8], Body (Just 1) 8 [7], Offered 8 (Orphan [7])] own
      vouchedFor 8 s `shouldBe` True
      vouchedFor 7 s `shouldBe` True
    it "takes nothing of a peer in until the store first has its blocks, and reads its source when it has" $ do
      let cold = fst (run' [PeerUp 1 True, Own 1] (start defaultConfig 0)) :: Ingest Int Int [Int]
          (s, outs) = run' [Named 1 [7], Body (Just 1) 8 [], Tick 30000] cold
      outs `shouldBe` []
      idCount s `shouldBe` 0
      -- it has them: the source is asked for its mempool, which has all
      -- that its node has now
      let (s1, outs1) = run' [Synced True] s
      [p | Sweep p <- outs1] `shouldBe` [1]
      -- and what is named from then on is asked of the pool
      [hs | Check _ hs <- snd (run' [Named 1 [7]] s1)] `shouldBe` [[7]]
      -- a block behind for a moment, it still keeps what is named, and
      -- asks no peer for it until it has the block
      let (s2, outs2) = run' [Synced False, Named 1 [9], Checked 1 [] [9]] s1
      idCount s2 `shouldBe` 1
      [() | Get _ _ <- outs2] `shouldBe` []
      [hs | Get _ hs <- snd (run' [Synced True] s2)] `shouldBe` [[9]]
    it "says that the pool is syncing until its node had the time to answer and nothing is on its way" $ do
      -- the node was asked for its mempool when it connected
      standing ours `shouldBe` PoolSyncing
      standing (fst (run' [Tick 19999] ours)) `shouldBe` PoolSyncing
      -- twenty seconds, and it named nothing: it has nothing
      standing (fst (run' [Tick 20000] ours)) `shouldBe` PoolSynced
      -- what it named is on its way: asked of the pool, then fetched
      let (asking, _) = run' [Named 1 [7], Tick 20000] ours
      standing asking `shouldBe` PoolSyncing
      let (fetching, _) = run' [Checked 1 [] [7]] asking
      standing fetching `shouldBe` PoolSyncing
      let (full, _) = run' [Body (Just 1) 7 [], Offered 7 Settled] fetching
      standing full `shouldBe` PoolSynced
      -- and it stays so while transactions come and go
      standing (fst (run' [Named 1 [8], Checked 1 [] [8]] full)) `shouldBe` PoolSynced
      -- until the pool loses what it had
      standing (fst (run' [Emptied] full)) `shouldBe` PoolSyncing
    it "with no source, is in sync once it has a peer and the blocks of its nodes, and never unknown" $ do
      -- no peer, no blocks
      standing fresh `shouldBe` PoolSyncing
      standing (fst (run' [Synced True] fresh)) `shouldBe` PoolSyncing
      -- a peer, and no blocks yet
      standing (fst (run' [PeerUp 1 False] fresh)) `shouldBe` PoolSyncing
      -- a peer that is no source, and the blocks: synced, with no source
      let alone = fst (run' [PeerUp 1 False, Synced True] fresh)
      standing alone `shouldBe` PoolSynced
      hasSource alone `shouldBe` False
      -- whoever the peer is
      standing (fst (run' [Own 1] alone)) `shouldBe` PoolSynced
      -- a block behind for a moment: still synced; a long move: syncing
      -- until the store has the blocks
      standing (fst (run' [Synced False] alone)) `shouldBe` PoolSyncing
      standing (fst (run' [Moved] alone)) `shouldBe` PoolSyncing
      standing (fst (run' [Moved, Synced True] alone)) `shouldBe` PoolSynced
      -- the pool lost what it had: there is nothing to read it from
      standing (fst (run' [Emptied] alone)) `shouldBe` PoolSynced
      -- the peer goes: syncing until one is back
      let gone = fst (run' [PeerDown 1] alone)
      standing gone `shouldBe` PoolSyncing
      standing (fst (run' [PeerUp 2 False] gone)) `shouldBe` PoolSynced
      -- a store of a fleet: not before the fleet tip is at its best block
      let behind = fst (run' [AtTip False, PeerUp 1 False, Synced True] fresh)
      standing behind `shouldBe` PoolSyncing
      standing (fst (run' [AtTip True] behind)) `shouldBe` PoolSynced
    it "takes a stranger that gives its mempool for a source, and waits for it to answer" $ do
      hasSource ready `shouldBe` True
      standing ready `shouldBe` PoolSyncing
      standing (fst (run' [Tick 19999] ready)) `shouldBe` PoolSyncing
      standing (fst (run' [Tick 20000] ready)) `shouldBe` PoolSynced
      -- what it named is on its way
      let (asking, _) = run' [Named 1 [7], Tick 20000] ready
      standing asking `shouldBe` PoolSyncing
    it "remembers that it was in sync when it loses its source, and follows the rule of no source" $ do
      -- synced with its node, and a peer that is no source
      let (synced, ever0) = lived [Tick 20000, PeerUp 2 False] (ours, False)
      standing synced `shouldBe` PoolSynced
      hasSource synced `shouldBe` True
      ever0 `shouldBe` True
      -- the node goes: no source, a peer, the blocks
      let (lost, ever1) = lived [PeerDown 1] (synced, ever0)
      hasSource lost `shouldBe` False
      standing lost `shouldBe` PoolSynced
      ever1 `shouldBe` True
      -- the last peer goes too: syncing, and it was synced once
      let (none, ever2) = lived [PeerDown 2] (lost, ever1)
      standing none `shouldBe` PoolSyncing
      ever2 `shouldBe` True
      -- the node is back: syncing until it read it again, since what the
      -- node took meanwhile is not known
      let back = fst (run' [PeerUp 1 True, Own 1] lost)
      standing back `shouldBe` PoolSyncing
      standing (fst (run' [Tick 40000] back)) `shouldBe` PoolSynced
      -- a store that was never in sync says so
      snd (lived [PeerUp 1 True, Synced True] (fresh, False)) `shouldBe` False
    it "is in sync while a stranger's transaction is held for a node of the operator to name it" $ do
      -- peer 2 is a stranger, whose transaction the store cannot verify:
      -- it is held for twenty minutes, and is no part of what the pool
      -- should have. A store among strangers said that it was filling
      -- for as long as one was held.
      let both = fst (run' [PeerUp 2 True, Tick 20000] ours)
      standing both `shouldBe` PoolSynced
      let held = fst (run' [Named 2 [7], Checked 2 [] [7], Body (Just 2) 7 [], Offered 7 Unverified] both)
      holding held `shouldBe` 1
      standing held `shouldBe` PoolSynced
      -- the same from a start: the held transaction does not keep the
      -- store from being in sync
      let waiting = [PeerUp 2 True, Named 2 [7], Checked 2 [] [7], Body (Just 2) 7 [], Offered 7 Unverified]
      standing (fst (run' (waiting <> [Tick 20000]) ours)) `shouldBe` PoolSynced
    it "is in sync as soon as its node's RPC has named its whole mempool, with no time to wait" $ do
      -- the RPC is asked for the mempool of the node when it connects
      let (rpc, outs) = run' [SourceUp 1, Own 1, Synced True] (start defaultConfig 0 :: Ingest Int Int [Int])
      [p | Sweep p <- outs] `shouldBe` [1]
      standing rpc `shouldBe` PoolSyncing
      -- an empty mempool: in sync at once, at the same moment
      standing (fst (run' [Answered 1] rpc)) `shouldBe` PoolSynced
      -- one transaction: in sync once the pool has it, with no tick
      let (named, _) = run' [Named 1 [7], Answered 1] rpc
      standing named `shouldBe` PoolSyncing
      standing (fst (run' [Checked 1 [] [7], Body (Just 1) 7 [], Offered 7 Settled] named)) `shouldBe` PoolSynced
    it "does not take the answer of the RPC to a reading asked before it may have missed something" $ do
      let rpc = fst (run' [SourceUp 1, Own 1, Synced True] (start defaultConfig 0)) :: Ingest Int Int [Int]
          -- a peer that is no source connects while the reading is on its
          -- way: what the node took before it is owed by the RPC
          (late, outs) = run' [PeerUp 2 False, Answered 1] rpc
      outs `shouldBe` []
      standing late `shouldBe` PoolSyncing
      -- read again after the gap, and that answer counts
      let (again, more) = run' [Tick 10000] late
      [p | Sweep p <- more] `shouldBe` [1]
      standing again `shouldBe` PoolSyncing
      standing (fst (run' [Answered 1] again)) `shouldBe` PoolSynced
    it "waits for a peer the time that it is given, which the configuration says, and takes no word of it" $ do
      let quick = (start defaultConfig {sweepWait = 3000} 0 :: Ingest Int Int [Int])
          peer = fst (run' [PeerUp 1 True, Own 1, Synced True] quick)
      -- a peer of the protocol cannot say that it answered: no word of it
      -- is taken
      standing (fst (run' [Answered 1] peer)) `shouldBe` PoolSyncing
      standing (fst (run' [Tick 2999] peer)) `shouldBe` PoolSyncing
      standing (fst (run' [Tick 3000] peer)) `shouldBe` PoolSynced
      -- and twenty seconds by default
      standing (fst (run' [Tick 19999] ours)) `shouldBe` PoolSyncing
      standing (fst (run' [Tick 20000] ours)) `shouldBe` PoolSynced
    it "says that it is syncing at once when the chain moves far, and is in sync once it has the blocks" $ do
      let rpc = fst (run' [SourceUp 1, Own 1, Synced True, Answered 1] (start defaultConfig 0)) :: Ingest Int Int [Int]
      standing rpc `shouldBe` PoolSynced
      -- a block behind for a moment: still in sync
      standing (fst (run' [Synced False] rpc)) `shouldBe` PoolSynced
      -- the chain moved by more than a block or two: syncing, from the
      -- moment that the store knows it, and while it takes the blocks
      let (moved, outs) = run' [Moved] rpc
      outs `shouldBe` []
      standing moved `shouldBe` PoolSyncing
      standing (fst (run' [Tick 60000] moved)) `shouldBe` PoolSyncing
      -- it has them: the node is read again at once, not ten seconds
      -- after its last reading, and the store is in sync when it answered
      let (back, more) = run' [Synced True] moved
      [p | Sweep p <- more] `shouldBe` [1]
      standing back `shouldBe` PoolSyncing
      standing (fst (run' [Answered 1] back)) `shouldBe` PoolSynced
      -- what the node named while the store was behind is taken in first
      let (busy, _) = run' [Moved, Named 1 [7], Checked 1 [] [7], Synced True, Answered 1] rpc
      standing busy `shouldBe` PoolSyncing
      standing (fst (run' [Body (Just 1) 7 [], Offered 7 Settled] busy)) `shouldBe` PoolSynced
      -- an answer to a reading asked before the move is not whole
      let asked = fst (run' [Tick 60000] rpc)
      standing (fst (run' [Moved, Answered 1, Synced True] asked)) `shouldBe` PoolSyncing
    it "does not stay in sync when its last source goes and no peer is left" $ do
      let synced = fst (run' [Tick 20000] ours)
      standing synced `shouldBe` PoolSynced
      let gone = fst (run' [PeerDown 1] synced)
      standing gone `shouldBe` PoolSyncing
      -- back, it has not read what the node took meanwhile
      standing (fst (run' [PeerUp 1 True, Own 1] gone)) `shouldBe` PoolSyncing
    it "says that it is syncing while the RPC of its node, its only link, is away" $ do
      let rpc = fst (run' [SourceUp 1, Own 1, Synced True, Answered 1] fresh)
      standing rpc `shouldBe` PoolSynced
      -- the node restarts: no source and no peer
      let gone = fst (run' [PeerDown 1] rpc)
      standing gone `shouldBe` PoolSyncing
      standing (fst (run' [Tick 60000] gone)) `shouldBe` PoolSyncing
      -- back, syncing until it read the node again
      let back = fst (run' [SourceUp 3, Own 3] gone)
      standing back `shouldBe` PoolSyncing
      standing (fst (run' [Answered 3] back)) `shouldBe` PoolSynced
    it "does not say that it is in sync before the fleet tip is at its best block" $ do
      -- a store of a fleet: the runner says first that the tip is not there
      let rpc = fst (run' [AtTip False, SourceUp 1, Own 1, Synced True, Answered 1] fresh)
      standing rpc `shouldBe` PoolSyncing
      let there = fst (run' [AtTip True] rpc)
      standing there `shouldBe` PoolSynced
      -- the tip a block behind for a moment: still in sync
      standing (fst (run' [AtTip False] there)) `shouldBe` PoolSynced
      -- the chain moves by more than 'farthest' blocks: the store has the
      -- blocks and its node answered, and the tip is still behind
      let (caught, _) = run' [AtTip False, Moved, Synced True, Answered 1] there
      standing caught `shouldBe` PoolSyncing
      -- the member moves the tip and starts the pool again: the runner
      -- says the emptying first, then that the tip is there
      let (restarted, outs) = run' [Emptied, AtTip True] caught
      standing restarted `shouldBe` PoolSyncing
      outs `shouldBe` []
      -- the node is read again after the gap, and the store is in sync
      -- once it answered
      let (again, more) = run' [Tick 10000] restarted
      [p | Sweep p <- more] `shouldBe` [1]
      standing again `shouldBe` PoolSyncing
      standing (fst (run' [Answered 1] again)) `shouldBe` PoolSynced
  where
    ready :: Ingest Int Int [Int]
    ready = fst (run' [PeerUp 1 True, Synced True] (start defaultConfig 0))
    -- the same, with the peer a node of the operator
    ours :: Ingest Int Int [Int]
    ours = fst (run' [Own 1] ready)
    run = flip run' ready
    fresh :: Ingest Int Int [Int]
    fresh = start defaultConfig 0
    run' inputs s0 = foldl' (\(s, outs) i -> let (s', o) = step id i s in (s', outs <> o)) (s0, []) inputs
    -- the machine after the inputs, and whether it was ever in sync on
    -- the way, as the runner keeps it ('everSynced')
    lived :: [Input Int Int [Int]] -> (Ingest Int Int [Int], Bool) -> (Ingest Int Int [Int], Bool)
    lived inputs start' = foldl' (\(s, ever) i -> let s' = fst (step id i s) in (s', everSynced ever s')) start' inputs

-- | A run of 'large' that ended at rest without a transaction of a source:
-- the pool did not answer the check of what a source named, while the id
-- had a place for another source, which then no longer had it.
lostNamer :: [String]
lostNamer =
  [ "the store is in sync",
    "peer 1 connects",
    "peer 2 connects",
    "the node of peer 1 reads MSweep",
    "the node of peer 2 reads MSweep",
    "the node of peer 1 takes 1",
    "the node of peer 2 takes 1",
    "the store reads MInv [1] of peer 1",
    "the store reads MInv [1] of peer 2",
    "the pool answers the check of [1]",
    "the node of peer 1 drops 1",
    "the pool does not answer the check of [1]"
  ]

-- | A store with an empty pool and one source whose mempool has so many
-- transactions, in chains of 24: what a store goes through when its Redis
-- lost its data, or when it starts with a new pool. Gives how many
-- transactions the pool took, how many offers it refused for lack of what
-- the transaction spends from, and the time that it all took.
--
-- It is the runner in small: it carries out what the machine says, one
-- output at a time, and tells the machine the time once a second. The
-- node names its whole mempool when asked and gives every transaction
-- that it is asked for. The pool takes a transaction when it has all
-- that it spends from. Only an offer takes time, a millisecond: about
-- what one took on a server, and what made the futile ones matter.
--
-- The ids are scattered, as hashes are, so that the order in which the
-- machine asks for transactions says nothing of which spends from which:
-- most come before what they spend from, and wait for it.
refill :: Int -> (Int, Int, Tick)
refill count = go (start defaultConfig 0) IntSet.empty 0 0 0 0 (Seq.fromList [PeerUp 1 True, Synced True])
  where
    -- a prime above the count: multiplying by a number below it scatters
    -- the ids and gives no two the same
    prime = 65537
    idOf k = ((k + 1) * 48271) `mod` prime
    bodies = IntMap.fromList [(idOf k, [idOf (k - 1) | k `mod` 24 /= 0]) | k <- [0 .. count - 1]]
    names = IntMap.keys bodies
    cost = 1
    go ::
      Ingest Int Int [Int] ->
      IntSet.IntSet ->
      Tick ->
      Tick ->
      Int ->
      Int ->
      Seq.Seq (Input Int Int [Int]) ->
      (Int, Int, Tick)
    go s pool now told taken refused queue
      -- all in, or an hour gone: the test says which
      | IntSet.size pool == count || now > 3600000 = (taken, refused, now)
      | otherwise = case Seq.viewl queue of
          -- nothing to do until the next second
          Seq.EmptyL -> let t = told + 1000 in feed (Tick t) s pool t t taken refused Seq.empty
          i Seq.:< rest
            | now - told >= 1000 -> feed (Tick now) s pool now now taken refused queue
            | otherwise -> feed i s pool now told taken refused rest
    feed i s pool now told taken refused queue =
      let (s', outs) = step id i s
          (pool', now', taken', refused', answers) = foldl' perform (pool, now, taken, refused, []) outs
       in go s' pool' now' told taken' refused' (queue <> Seq.fromList (reverse answers))
    perform (pool, now, taken, refused, answers) = \case
      Sweep p -> (pool, now, taken, refused, Named p names : answers)
      Check p hs ->
        let (yes, no) = partition (`IntSet.member` pool) hs
         in (pool, now, taken, refused, Checked p yes no : answers)
      Get p hs -> (pool, now, taken, refused, reverse [Body (Just p) h (bodies IntMap.! h) | h <- hs] <> answers)
      Offer h b -> case filter (`IntSet.notMember` pool) b of
        [] -> (IntSet.insert h pool, now + cost, taken + 1, refused, Offered h Settled : answers)
        lacks -> (pool, now + cost, taken, refused + 1, Offered h (Orphan lacks) : answers)
      Gone _ _ -> (pool, now, taken, refused, answers)
