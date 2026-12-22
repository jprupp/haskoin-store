-- | The machine of the keeping of a fleet's pool, and its checker
-- (@docs/keeper.md@).
--
-- A store's turn is the steps of 'Step', in the order of 'nextStep'; its
-- follower imports its node's best block apart from its turns. This model
-- takes those steps with the code of the stores themselves: every step
-- that writes Redis is the decision of "Haskoin.Store.Fleet.Pool.Decide"
-- that the store runs ('D.report', 'D.hold', 'D.release', 'D.propose',
-- 'D.advance'), run against the model of Redis ('runPure'), and every
-- choice in between is the store's own rule ('ailment', 'nextStep'). What
-- the model adds is the world: the blocks, what each store's node has,
-- stores that stop and start, losses of blocks by nodes and stores, and the
-- clock.
--
-- The checker goes through every state that a small world can reach: every
-- interleaving of the stores' steps, of their imports, of the events of
-- the world, and of leases, ballots and tenures running out, which may
-- happen between any two steps. Tenures that differ only in their random
-- word are one ('key'). It checks, in each world:
--
-- * __safety__: a write of the keeper changes Redis only under the tenure
--   that Redis has (the fence);
-- * __health__: a store that is well, has reported what it has, and lacks
--   the tip's block, is one whose node will take the block by the rule of
--   the most work ('stranded');
-- * __no livelock__: no cycle of fair moves (the stores' steps, and what
--   runs out of stores that stopped) changes the keeping;
-- * __liveness__: every run without events ends in states where a store
--   keeps, has imported its node's block, and has moved the tip to it; or
--   where no store may keep, each one outnumbered, outpaced or waiting for
--   its node to have the work that the last keeper had ('settled');
-- * __the fleet only moves forward__: no move takes the state that the
--   fleet agreed on back: the pair of the count of moves of the tip and
--   the published version of the pool, ordered by the first and then by
--   the second ('agreed');
-- * __the tip loses no work__: no move takes the tip to a block of less work
--   ('lowers'), and the block that the last keeper said next never has less
--   work than the tip ('forgetful');
-- * the number of changes of keeper that a run without events can make,
--   at most.
module Haskoin.Store.Fleet.KeepingSpec (spec) where

import Control.Monad (forM_, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Graph qualified as G
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.List (permutations, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Sequence (Seq (..))
import Data.Sequence qualified as Seq
import Data.Set qualified as Set
import Data.Word (Word32)
import Haskoin.Store.Fleet
  ( Ballot (..),
    Held (..),
    Step (..),
    ailment,
    close,
    nextBlock,
    nextStep,
    readBallot,
  )
import Haskoin.Store.Fleet.Atomic (Atomic, Db, Value (..), emptyDb, runPure)
import Haskoin.Store.Fleet.Atomic.Keys qualified as K
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Types (Lease (..), Tenure (..))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck

-------------------------------------------------------------------------------
-- The world
-------------------------------------------------------------------------------

-- | A block: the one below it, its height and the work of the chain up to
-- it.
data Blk = Blk {below :: !(Maybe Int), height :: !Word32, work :: !Integer}

-- | A store, as its member and its follower know it.
data Store = Store
  { -- | its node's best block
    node :: !Int,
    -- | its newest imported block
    imported :: !Int,
    -- | the tenure in which the member believes that it keeps
    keeping :: !(Maybe Tenure),
    -- | the step of its turn that it takes next, or none between turns
    step :: !(Maybe Step),
    -- | the newest block of its last report, or none since it started
    reported :: !(Maybe Int),
    -- | whether it holds a view of the tip's block: it had the block while
    -- it was the tip, and keeps the view while it stays the tip, even
    -- when it walks back from the block over a reorganisation, as @prune@
    -- of "Haskoin.Store.Fleet.Member" keeps it
    view :: !Bool,
    -- | whether its last report found it well ('ailment')
    well :: !Bool,
    running :: !Bool
  }
  deriving (Eq, Ord, Show)

-- | What happens in the world.
data Event
  = -- | a store's node takes a block as its best
    Hear !Int !Int
  | -- | a store stops, as if its machine went away
    Stop !Int
  | -- | a store starts again: its member knows nothing
    Start !Int
  | -- | a store's node falls back to a block below its best one, as after
    -- a crash before it flushed its newest blocks. The store takes no
    -- block back for it (@Behind@ of "Haskoin.Store.Follow")
    Forget !Int !Int
  | -- | a store loses power, if it runs, and starts again with its newest
    -- block this one: what it imported above it was not on its disk yet
    Recover !Int !Int
  | -- | Redis loses all that it had
    Wipe
  deriving (Eq, Ord, Show)

-- | A world: its blocks, its stores, Redis, the clock, and the events still
-- to come, as queues: each queue happens in its order, and the queues in
-- any order between them.
data World = World
  { blocks :: !(Map Int Blk),
    stores :: !(Map Int Store),
    db :: !Db,
    now :: !Integer,
    script :: ![[Event]]
  }

-- | What can happen next.
data Move
  = -- | a store takes the next step of its turn
    Act !Int
  | -- | a store's follower imports what it may of its node's chain
    Import !Int
  | -- | a store's ballot and lease run out: it stopped, or hangs
    Lapse !Int
  | -- | the lease of a store's earlier run runs out before the store has
    -- taken a turn since it started again
    LapseLease !Int
  | -- | the keeper's tenure runs out: it stopped, or hangs
    LapseTenure
  | -- | the first event of a queue
    Happen !Int
  deriving (Eq, Ord, Show)

-- | How long a lease and a ballot run. The clock of the model stands
-- still: what runs out does so by a move ('Lapse', 'LapseLease',
-- 'LapseTenure'), at any moment, which allows more orders than a clock
-- would. A time that ran out is 0.
lease :: Integer
lease = 2

-- | The time of the model.
clock :: Integer
clock = 10

-- | How many recent blocks a store reports.
depth :: Int
depth = 6

keys :: D.Keys
keys = D.poolKeys ""

-- | A block as Redis has it: one byte.
enc :: Int -> ByteString
enc = B.singleton . fromIntegral

dec :: ByteString -> Int
dec = fromIntegral . B.head

name :: Int -> ByteString
name s = C.singleton (toEnum (fromEnum 'a' + s))

unname :: ByteString -> Int
unname n = fromEnum (C.head n) - fromEnum 'a'

blk :: World -> Int -> Blk
blk w b = Map.findWithDefault (error ("No block " <> show b)) b w.blocks

held :: World -> Int -> Held
held w b = let k = blk w b in Held {height = k.height, work = k.work}

-- | A block and those below it.
chain :: World -> Int -> [Int]
chain w b = b : maybe [] (chain w) (blk w b).below

store :: World -> Int -> Store
store w s = Map.findWithDefault (error ("No store " <> show s)) s w.stores

with :: World -> Int -> Store -> World
with w s st = w {stores = Map.insert s st w.stores}

-- | A world of blocks, given each with the one below it and the work that
-- it adds, and of so many stores on block 0, with these queues of events.
world :: [(Int, Int, Integer)] -> Int -> [[Event]] -> World
world bs n script =
  World
    { blocks = foldl' add (Map.singleton 0 Blk {below = Nothing, height = 0, work = 1}) bs,
      stores = Map.fromList [(s, fresh) | s <- [0 .. n - 1]],
      db = emptyDb,
      now = clock,
      script
    }
  where
    add m (b, on, more) =
      let k = Map.findWithDefault (error ("No block " <> show on)) on m
       in Map.insert b Blk {below = Just on, height = k.height + 1, work = k.work + more} m
    fresh =
      Store
        { node = 0,
          imported = 0,
          keeping = Nothing,
          step = Nothing,
          reported = Nothing,
          view = False,
          well = True,
          running = True
        }

-- | A world whose stores' nodes have their blocks already, the first
-- store's node the first block, and so on: the stores elect a keeper on
-- nodes that disagree from the start, which keeps the states of a fleet of
-- three few enough to go through.
onNodes :: [Int] -> World -> World
onNodes ns w = w {stores = Map.fromList (zipWith on (Map.toList w.stores) (ns <> repeat 0))}
  where
    on (s, st) n = (s, st {node = n})

-- | A world of two stores that have a keeper and the tip on this block
-- before anything happens. The election goes one way, the first store's: the
-- worlds that elect go through its orders, and the states of the events are
-- few enough here.
settledOn :: Int -> [(Int, Int, Integer)] -> [[Event]] -> World
settledOn b bs script = (calm (calm (onNodes [b, b] (world bs 2 [])))) {script}

-- | Run a decision of the stores against Redis, at the time of the world.
decide :: World -> (forall m. (Monad m) => Atomic m a) -> (a, World)
decide w d = case runPure w.now d w.db of
  Right (a, db) -> (a, w {db})
  Left why -> error ("A decision that the model cannot answer: " <> show why)

-- | What Redis says, changing nothing.
ask :: World -> (forall m. (Monad m) => Atomic m a) -> a
ask w d = fst (decide w d)

tenureOf :: World -> Maybe Tenure
tenureOf w = Tenure <$> ask w (K.get keys.tenure)

tipOf :: World -> Maybe Int
tipOf w = dec <$> ask w (K.get keys.tip)

nextOf :: World -> Maybe (Int, Held)
nextOf w = (\(b, h) -> (dec b, h)) <$> (ask w (K.get keys.next) >>= nextBlock 1)

-- | Each store's ballot and recent blocks, as 'D.hold' reads them.
ballotsOf :: World -> Map ByteString (Ballot ByteString, [ByteString])
ballotsOf w =
  Map.mapMaybeWithKey
    (\s v -> (,maybe [] (map B.singleton . B.unpack) (Map.lookup s recents)) <$> readBallot v)
    votes
  where
    (votes, recents) = ask w ((,) <$> K.hgetall keys.votes <*> K.hgetall keys.recent)

-- | The store that keeps: the one that runs and believes in the tenure
-- that Redis has, while that tenure runs.
keeperOf :: World -> Maybe Int
keeperOf w = case tenureOf w of
  Just t
    | maybe False (> w.now) (ask w (K.getNumber keys.tenureEnds)) ->
        listToMaybe [s | (s, st) <- Map.toList w.stores, st.running, st.keeping == Just t]
  _ -> Nothing

-------------------------------------------------------------------------------
-- The steps of the stores
-------------------------------------------------------------------------------

-- | The next step of a store's turn, as @memberTick@ of
-- "Haskoin.Store.Fleet.Member" takes it. 'StepLook' and 'StepTurn' are
-- taken as one move: the look reads the node's best block, and what the
-- turn reports (the store's newest and recent blocks, the keeper's next
-- block), and writes nothing. A move of another store or of the world
-- between the two is the same as one just after the turn: the node's
-- block and the store's imports are what the look read in both orders,
-- and a next block that changed in between is voted on by the store's
-- recent blocks, in the turn ('D.turn'), which in these worlds, whose
-- chains are shorter than the recent blocks, is what the store's main
-- chain says.
act :: World -> Int -> World
act w0 s =
  let st0 = store w0 s
      (next, w1) = case fromMaybe StepLook st0.step of
        StepMove -> (nextStep StepMove True, moving w0)
        _ -> let (t, w) = turning w0 in (nextStep StepTurn t.moves, w)
   in with w1 s (store w1 s) {step = next}
  where
    turning w =
      let st = store w s
          recent = B.concat (map enc (take depth (chain w st.imported)))
          seen = (\(nb, _) -> (enc nb, nb `elem` chain w st.imported)) <$> nextOf w
          best = Just (enc st.node, held w st.node)
          (t, w') =
            decide w $
              D.turn
                keys
                (name s)
                lease
                (Just w.now)
                1
                recent
                st.keeping
                (fresh w)
                best
                (Just (held w st.imported))
                seen
       in ( t,
            with w' s $
              st
                { keeping = case t.lease of
                    Renewed -> st.keeping
                    TakenAnew x -> Just x
                    _ -> Nothing,
                  reported = Just st.imported,
                  well = isNothing (t.standing >>= \(_, v, near) -> ailment v near)
                }
          )
    -- a word that no tenure of this store has, in Redis or in its member
    fresh w =
      let used = mapMaybe (fmap (.word)) [(store w s).keeping, tenureOf w]
       in fromMaybe "4" (listToMaybe [x | x <- ["1", "2", "3"], name s <> ":" <> x `notElem` used])
    moving w =
      let st = store w s
          seen = ask w (K.get keys.tip)
       in case (st.keeping, st.reported) of
            -- the move waits for the next turn when the reported block
            -- is no longer on the store's main chain (@Unsettled@ of
            -- @moveTip@)
            (Just t, Just r)
              | Just (enc r) /= seen,
                r `elem` chain w st.imported ->
                  snd (decide w (D.advance keys t seen (enc r) (Just w.now) 1 (how w seen r) []))
            _ -> w
    -- the kind of the move, as @moveTip@ has it: over a way that abandons
    -- blocks, or one that does not, each with what the keeper wrote ahead,
    -- which is nothing here but the version
    how w seen r =
      let ahead = D.Written {D.version = fromMaybe 0 (ask w (K.getNumber keys.ver)), D.events = []}
       in case dec <$> seen of
            Just b | b `notElem` chain w r -> D.Reorganising ahead
            _ -> D.Changing ahead

-- | Whether a store's node is behind the store itself: its best block is
-- below the store's newest one, on the same chain ('Forget'). The store
-- waits for its node, and imports nothing.
behind :: World -> Store -> Bool
behind w st = st.node /= st.imported && st.node `elem` chain w st.imported

-- | The block that a store ends on, if no event comes: its node's best
-- block, or its own newest one when its node is 'behind' it.
endsOn :: World -> Store -> Int
endsOn w st = if behind w st then st.imported else st.node

-- | The state that the fleet agreed on, as a pair ordered by its first
-- number and then by its second (the order of a tuple): the count of
-- moves of the tip, and the version of the pool that the last move or
-- write published. A request pins the version and
-- checks the tip in one step of Redis after it began, so a request that
-- began after a state was agreed is answered at it or at a later one as
-- long as this never goes back.
agreed :: World -> (Maybe Integer, Maybe Integer)
agreed w = (ask w (K.getNumber keys.moves), ask w (K.getNumber keys.published))

-- | What can happen in a world, each with whether it is fair. An event of
-- the world is not. What runs out may run out at any moment, but it is
-- fair only for a store that stopped, for the lease of a store that has
-- taken no turn since it started, and for a tenure that no store that runs believes
-- in: a store that runs takes its turns in time.
moves :: World -> [(Move, Bool)]
moves w =
  [(Act s, True) | (s, st) <- Map.toList w.stores, st.running]
    <> [(Import s, True) | (s, st) <- Map.toList w.stores, st.running, st.node /= st.imported, not (behind w st)]
    <> [(Lapse s, not st.running) | (s, st) <- Map.toList w.stores, lives (name s)]
    <> [(LapseLease s, True) | (s, st) <- Map.toList w.stores, st.running, isNothing st.reported, leased (name s)]
    <> [(LapseTenure, isNothing (keeperOf w)) | maybe False (> clock) (ask w (K.getNumber keys.tenureEnds))]
    <> [(Happen i, False) | (i, _ : _) <- zip [0 ..] w.script]
  where
    bs = ballotsOf w
    lives n = maybe False ((> fromInteger clock) . (.expires) . fst) (Map.lookup n bs) || leased n
    leased n = maybe False (> clock) (ask w (K.hgetNumber keys.lease n))

-- | A move.
move :: World -> Move -> World
move w m = views w (move' w m)

-- | The views of the tip that the stores hold after a move: a store that
-- has the tip's block has one, and one that had a view keeps it while the
-- tip stays.
views :: World -> World -> World
views w w' = w' {stores = Map.map see w'.stores}
  where
    see st = st {view = maybe False (`elem` chain w' st.imported) (tipOf w') || (st.view && tipOf w == tipOf w')}

move' :: World -> Move -> World
move' w = \case
  Act s -> act w s
  Import s -> let st = store w s in with w s st {imported = st.node}
  Lapse s -> snd (decide w (lapse (name s)))
  LapseLease s -> snd (decide w (K.hsetNumber keys.lease (name s) 0))
  LapseTenure -> snd (decide w (K.setNumber keys.tenureEnds 0))
  Happen i -> case splitAt i w.script of
    (early, (e : rest) : late) -> happen e w {script = filter (not . null) (early <> (rest : late))}
    _ -> w

-- | A store's ballot and lease run out.
lapse :: (Monad m) => ByteString -> Atomic m ()
lapse n = do
  v <- K.hget keys.votes n
  forM_ v (\b -> K.hset keys.votes n ("0" <> C.dropWhile (/= ':') b))
  l <- K.hgetNumber keys.lease n
  forM_ l (\_ -> K.hsetNumber keys.lease n 0)

happen :: Event -> World -> World
happen e w = case e of
  Hear s b -> let st = store w s in with w s st {node = b}
  Stop s -> let st = store w s in with w s st {running = False, step = Nothing}
  Start s -> let st = store w s in with w s (started st)
  Forget s b -> let st = store w s in with w s st {node = b}
  Recover s b -> let st = store w s in with w s (started st) {imported = b}
  Wipe -> w {db = emptyDb}
  where
    started st =
      st {running = True, keeping = Nothing, step = Nothing, reported = Nothing, view = False, well = True}

-------------------------------------------------------------------------------
-- The checker
-------------------------------------------------------------------------------

-- | What a key of Redis holds.
data Cell = Text !ByteString | Fields ![(ByteString, ByteString)]
  deriving (Eq, Ord, Show)

-- | A state: the keys of Redis that the keeping reads, the stores and the
-- events to come. The other keys (the counts of the
-- moves of the tip, the pool, the cache) grow with each move, and no rule
-- of the keeping reads them.
type StateKey = ([(ByteString, Cell)], Map Int Store, [[Event]])

key :: [Map Int Int] -> World -> StateKey
key rens w = minimum (map under rens)
  where
    under r =
      let to s = Map.findWithDefault s s r
          rename n = name (to (unname n))
          fields = Fields . Map.toList . Map.mapKeys rename
          cell n = \case
            Bytes b
              | n == K.keyName keys.tenure -> Text (rename (C.takeWhile (/= ':') b))
              | otherwise -> Text b
            Hash m
              | n == K.keyName keys.votes -> fields (Map.filter running m)
              | n == K.keyName keys.lease -> fields (Map.filter later m)
              | n == K.keyName keys.recent -> fields (Map.filterWithKey (\f _ -> stays f) m)
              | otherwise -> fields m
            other -> Text (C.pack (show other))
          event = \case
            Hear s b -> Hear (to s) b
            Stop s -> Stop (to s)
            Start s -> Start (to s)
            Forget s b -> Forget (to s) b
            Recover s b -> Recover (to s) b
            Wipe -> Wipe
       in ( [(n, cell n v) | (n, v) <- Map.toList w.db, n `elem` read'],
            Map.fromList [(to s, believes st) | (s, st) <- Map.toList w.stores],
            sort (map (map event) w.script)
          )
    -- a ballot or a lease that ran out is one that is not there, to every
    -- decision ('D.report' takes them away), and so are the recent blocks
    -- of a store with neither
    running v = later (C.takeWhile (/= ':') v)
    later v = maybe False ((> clock) . fst) (C.readInteger v)
    votes = maybe Map.empty (Map.filter running) (hashOf (K.keyName keys.votes))
    leases = maybe Map.empty (Map.filter later) (hashOf (K.keyName keys.lease))
    stays f = Map.member f votes || Map.member f leases
    hashOf k' = case Map.lookup k' w.db of
      Just (Hash m) -> Just m
      _ -> Nothing
    -- what a tenure is, to the rules, is whose it is and who believes in
    -- it: a store's word is the one in Redis or another, and a new one is
    -- never one that the store believes in
    believes st = st {keeping = (\t -> Tenure (if Just t == tenureOf w then "=" else "/")) <$> st.keeping}
    read' =
      map K.keyName [keys.tip, keys.tenure, keys.next]
        <> [K.keyName keys.tenureEnds, K.keyName keys.votes, K.keyName keys.recent, K.keyName keys.lease]

-- | The renamings of the stores under which a new world is the same one:
-- those that take its queues of events to its queues. States that one of
-- them takes to each other are one state ('key'): the rules give no store
-- a part that its name decides.
renamings :: World -> [Map Int Int]
renamings w =
  [ r
  | order <- permutations ss,
    let r = Map.fromList (zip ss order),
    sort (map (map (event r)) w.script) == sort w.script
  ]
  where
    ss = Map.keys w.stores
    event r = \case
      Hear s b -> Hear (r Map.! s) b
      Stop s -> Stop (r Map.! s)
      Start s -> Start (r Map.! s)
      Forget s b -> Forget (r Map.! s) b
      Recover s b -> Recover (r Map.! s) b
      Wipe -> Wipe

-- | A move out of a state: the move, whether it is fair, the state that it
-- leads to, whether it changes the keeping, whether it is a write of
-- the keeper that changed Redis under a tenure that Redis did not have,
-- whether it took the state that the fleet agreed on back ('agreed'), and
-- whether it moved the tip to a block of less work ('lowers').
data Edge = Edge
  { by :: !Move,
    fair :: !Bool,
    to :: !Int,
    changes :: !Bool,
    unfenced :: !Bool,
    backward :: !Bool,
    lowered :: !Bool
  }

-- | What the checker asks of a state.
data Mark = Mark
  { -- | a store breaks the rule of health ('stranded')
    bad :: !Bool,
    -- | a run without events may stay in it ('settled')
    ends :: !Bool,
    -- | the block that the keeper said next has less work than the tip
    -- ('forgetful')
    forgets :: !Bool
  }

-- | Every state that a world reaches, each with what the checker asks of
-- it, the moves out of it, and the move that first reached it.
data Graph = Graph
  { marks :: !(IntMap.IntMap Mark),
    edges :: !(IntMap.IntMap [Edge]),
    parents :: !(IntMap.IntMap (Int, Move))
  }

explore :: World -> Graph
explore start =
  go (Map.singleton (key rs start) 0) (Seq.singleton (0, start)) (Graph IntMap.empty IntMap.empty IntMap.empty)
  where
    rs = renamings start
    go seen Empty g = seen `seq` g
    go seen ((i, w) :<| rest) g =
      let (seen', queue', parents', outs) = foldl' (visit i w) (seen, rest, g.parents, []) (moves w)
          mark = Mark {bad = not (null (stranded w)), ends = settled w, forgets = forgetful w}
       in go seen' queue' $
            g {marks = IntMap.insert i mark g.marks, edges = IntMap.insert i outs g.edges, parents = parents'}
    visit i w (seen, queue, parents, acc) (m, fair) =
      let w' = move w m
          k = key rs w'
          edge j =
            Edge
              { by = m,
                fair,
                to = j,
                changes = changed w w',
                unfenced = unfencedMove w m w',
                -- a Redis that lost its data has nothing agreed any more
                backward = not (wipes w m) && agreed w' < agreed w,
                lowered = lowers w w'
              }
       in case Map.lookup k seen of
            Just j -> (seen, queue, parents, edge j : acc)
            Nothing ->
              let j = Map.size seen
               in (Map.insert k j seen, queue :|> (j, w'), IntMap.insert j (i, m) parents, edge j : acc)

-- | Whether the keeping changed: another tenure runs.
changed :: World -> World -> Bool
changed w w' = tenureOf w /= tenureOf w' && isJust (tenureOf w')

-- | Whether a move is the loss of all that Redis had ('Wipe').
wipes :: World -> Move -> Bool
wipes w = \case
  Happen i | (Wipe : _) : _ <- drop i w.script -> True
  _ -> False

-- | Whether the tip went to a block of less work. No order of these worlds
-- does it. In a store, only a keeper whose node takes back a block that it
-- has (@Shortened@ of "Haskoin.Store.Follow") does, under the tenure that
-- put the tip there; these worlds have no such node.
lowers :: World -> World -> Bool
lowers w w' = case (tipOf w, tipOf w') of
  (Just b, Just b') -> (blk w' b').work < (blk w b).work
  _ -> False

-- | Whether the tip has more work than the block that the last keeper said
-- next, or no keeper said one: the next store to take the keeping is
-- judged by that block ('Haskoin.Store.Fleet.mayTakeAfter'), and could
-- then take the tip back. The keeper may go in any state, so none may be
-- so, with a keeper or without.
forgetful :: World -> Bool
forgetful w = case tipOf w of
  Nothing -> False
  Just b -> maybe True (\(_, h) -> h.work < (blk w b).work) (nextOf w)

-- | Whether a step of a store changed what the keeper writes (the next
-- block, the tip) while the store did not hold the tenure that Redis has
-- after the step, or, for a move of the tip, before it: the turn may take
-- the keeping and then write, the move may not.
unfencedMove :: World -> Move -> World -> Bool
unfencedMove w m w' = case m of
  Act s ->
    let st = store w s
        st' = store w' s
        holds = isJust (tenureOf w') && st'.keeping == tenureOf w'
        held' = st.step /= Just StepMove || st.keeping == tenureOf w
     in (fmap fst (nextOf w) /= fmap fst (nextOf w') || tipOf w /= tipOf w') && not (holds && held')
  _ -> False

-- | The stores that are well, have reported what they have on the
-- keeper's block, and lack the tip's block, and whose node will not take
-- the block by the rule of the most work: there must be none. A store that
-- lacks the tip's block holds its requests until it imports it; one whose
-- node has the block has its import due, and one whose node is one block
-- behind takes the block when its node hears it. A store whose node or
-- next block moved since its report has a turn due. A store may break the
-- rule for a few moves, as when the keeper has taken the keeping and not
-- yet moved the tip: the checker asks that fair moves always end it
-- ('check').
stranded :: World -> [Int]
stranded w = case (tipOf w, nextOf w) of
  (Just t, Just (nb, nh)) ->
    [ s
    | (s, st) <- Map.toList w.stores,
      st.running,
      st.well,
      st.imported == st.node,
      Just (b, _) <- [Map.lookup (name s) ballots],
      b.expires > fromInteger w.now,
      fmap fst b.on == Just (enc nb),
      b.best == held w st.imported,
      not st.view,
      -- behind the next block by one, its node takes the block by the
      -- rule of the most work when it hears it; two or more behind, it
      -- must be unwell
      not ((blk w st.node).work < nh.work && close nh (held w st.node)),
      -- one block behind the tip, its node takes the tip's block by the
      -- rule of the most work when it hears it, and the store holds its
      -- requests until then; that is close, and well
      not ((blk w st.node).work < (blk w t).work && close (held w t) (held w st.node))
    ]
  _ -> []
  where
    ballots = ballotsOf w

-- | Whether a state is one where a run without events may stay: a store
-- keeps, has said its node's block, has imported it, and has moved the tip
-- to it; or no store keeps, and none may: each would step down at once, or
-- waits for its node ('waits').
--
-- A keeper whose node is 'behind' it says nothing new, and moves the tip
-- to its newest block only if what it said before has as much work.
settled :: World -> Bool
settled w = case keeperOf w of
  Just k ->
    let st = store w k
        there = tipOf w == Just st.imported
        covered = maybe False (\(_, h) -> h.work >= (blk w st.imported).work) (nextOf w)
        done
          | behind w st = there || not covered
          | otherwise = there && st.imported == st.node && fmap fst (nextOf w) == Just st.node
     in done && not (mustLeave w k)
  Nothing -> and [mustLeave w s || waits w st | (s, st) <- Map.toList w.stores, st.running]

-- | Whether a store may not take the keeping before its node has more
-- blocks: its node is 'behind' it, or has less work than the block that the
-- last keeper said next. Told from the store's node, so that it ends when
-- the node hears a block of enough work: a store then keeps, or the state
-- is not 'settled'.
waits :: World -> Store -> Bool
waits w st = behind w st || maybe False (\(_, h) -> (blk w st.node).work < h.work) (nextOf w)

-- | Whether a store that keeps on its node's block must leave the keeping,
-- by the owner's words, told from the nodes of the other stores that run
-- and not by the stores' own rules: more of them are on another branch of
-- at least as much work than have the block, counting the keeper; or every
-- one of them is two blocks or more past it, with at least as much work.
mustLeave :: World -> Int -> Bool
mustLeave w k = conflicts > agrees + 1 || (not (null others) && all past others)
  where
    b = blk w (store w k).node
    others = [endsOn w st | (s, st) <- Map.toList w.stores, s /= k, st.running]
    has n = (store w k).node `elem` chain w n
    conflicts = length [n | n <- others, not (has n), (blk w n).work >= b.work]
    agrees = length (filter has others)
    past n = (blk w n).height >= b.height + 2 && (blk w n).work >= b.work

-- | What the checker found in a world: each finding is the shortest way to
-- it, by the moves.
data Found = Found
  { states :: !Int,
    -- | a state with a store that breaks the rule of health ('stranded')
    -- that a fair run need not leave: on a fair cycle of such states, or
    -- where a run without events stays
    unhealthy :: !(Maybe [Move]),
    -- | the components of fair moves with a change of keeper inside, which
    -- a run that is slow on purpose can go round as often as it likes
    churning :: !Int,
    -- | a write of the keeper that changed Redis under another tenure
    unfenced :: !(Maybe [Move]),
    -- | a move that took the state that the fleet agreed on back
    backward :: !(Maybe [Move]),
    -- | a move of the tip to a block of less work
    lowered :: !(Maybe [Move]),
    -- | a state where the last keeper's next block has less work than the
    -- tip ('forgetful')
    forgotten :: !(Maybe [Move]),
    -- | a state on a cycle of fair moves that changes the keeping
    livelock :: !(Maybe [Move]),
    -- | a state where a run without events can stay that is not settled
    stuck :: !(Maybe [Move]),
    -- | the most changes of keeper along any fair run without events
    changes :: !Int,
    -- | a way to a state, then a fair run from it, that makes those changes
    witness :: ![Move]
  }
  deriving (Show)

check :: World -> Found
check start =
  Found
    { states = IntMap.size g.marks,
      unhealthy =
        pathTo
          <$> listToMaybe
            ( [i | i : _ <- fairCycles (IntSet.fromList (filter breaks (IntMap.keys g.marks)))]
                <> [i | c <- bottoms, i <- c, breaks i]
            ),
      churning = length churns,
      unfenced = pathTo <$> listToMaybe [i | (i, es) <- IntMap.toList g.edges, e <- es, e.unfenced],
      backward = pathTo <$> listToMaybe [i | (i, es) <- IntMap.toList g.edges, e <- es, e.backward],
      lowered = pathTo <$> listToMaybe [i | (i, es) <- IntMap.toList g.edges, e <- es, e.lowered],
      forgotten = pathTo <$> listToMaybe [i | (i, m) <- IntMap.toList g.marks, m.forgets],
      livelock =
        pathTo
          <$> listToMaybe
            [ i
            | c <- concatMap (fairCycles . IntSet.fromList) churns,
              let cs = IntSet.fromList c,
              i <- c,
              any (\e -> e.changes && IntSet.member e.to cs) (fair i)
            ],
      stuck = pathTo <$> listToMaybe [i | c <- bottoms, i <- c, not (g.marks IntMap.! i).ends],
      changes = maximum (0 : map fst (IntMap.elems weights)),
      witness = case [c | (c, (n, _)) <- IntMap.toList weights, n == maximum (0 : map fst (IntMap.elems weights))] of
        c : _ | i : _ <- comps !! c -> pathTo i <> follow i c
        _ -> []
    }
  where
    g = explore start
    fair i = filter (.fair) (g.edges IntMap.! i)
    -- the components of the fair moves, each after those it leads to
    comps =
      map (foldr (:) []) . G.scc $
        G.buildG (0, IntMap.size g.marks - 1) [(i, e.to) | i <- IntMap.keys g.edges, e <- fair i]
    compOf = IntMap.fromList [(i, c) | (c, is) <- zip [0 :: Int ..] comps, i <- is]
    component i = compOf IntMap.! i
    same i j = component i == component j
    bottoms = [is | is <- comps, all (\i -> all (same i . (.to)) (fair i)) is]
    -- the most changes of keeper from each component on
    weights = foldl' weigh IntMap.empty (zip [0 :: Int ..] comps)
    weigh acc (c, is) =
      let outs =
            [ (fromEnum e.changes + maybe 0 fst (IntMap.lookup (component e.to) acc), Just (i, e))
            | i <- is,
              e <- fair i,
              component e.to /= c
            ]
       in IntMap.insert c (foldl' (\a o -> if fst o > fst a then o else a) (0, Nothing) outs) acc
    -- the fair moves from a state that make the most changes: within its
    -- component to the state that leaves it the best way, then out
    follow i c = case snd (weights IntMap.! c) of
      Nothing -> []
      Just (j, e) -> wayIn c i j <> [e.by] <> follow e.to (component e.to)
    wayIn c i j = go' (Seq.singleton (i, [])) (IntSet.singleton i)
      where
        go' Empty _ = []
        go' ((k, way) :<| rest) seen
          | k == j = reverse way
          | otherwise =
              let next = [(e.to, e.by : way) | e <- fair k, component e.to == c, not (IntSet.member e.to seen)]
               in go' (foldl' (:|>) rest next) (foldl' (flip IntSet.insert) seen (map fst next))
    breaks i = (g.marks IntMap.! i).bad
    -- the components with a change of keeper inside: only there can a
    -- fair run change the keeping for ever
    churns =
      [ is
      | is <- comps,
        let c = IntSet.fromList is,
        any (\i -> any (\e -> e.changes && IntSet.member e.to c) (fair i)) is
      ]
    -- the fair cycles within a set of states: the components of the fair
    -- moves between them that a fair run can stay in, taking every fair
    -- move that is open to it again and again. A component where some
    -- move that is open in a state always leaves it is left by a fair run,
    -- unless the run keeps away from those states: the component without
    -- them is looked at again.
    fairCycles states =
      concatMap refine
        . filter (cyclic states)
        . map (foldr (:) [])
        . G.scc
        $ G.buildG
          (0, IntMap.size g.marks - 1)
          [(i, e.to) | i <- IntSet.toList states, e <- fair i, IntSet.member e.to states]
    cyclic states = \case
      [i] -> any (\e -> e.to == i) (fair i) && IntSet.member i states
      _ -> True
    refine c =
      let cs = IntSet.fromList c
          inside = Set.fromList [e.by | i <- c, e <- fair i, IntSet.member e.to cs]
          escapes i = any (\e -> Set.notMember e.by inside) (fair i)
       in if any escapes c then fairCycles (IntSet.fromList (filter (not . escapes) c)) else [c]
    -- the way by which the state was first reached
    pathTo i = reverse (unwind i)
    unwind i = case IntMap.lookup i g.parents of
      Just (p, m) -> m : unwind p
      Nothing -> []

-- | A world passes when the checker finds nothing wrong in it.
passes :: World -> Found -> Expectation
passes w f =
  sequence_
    [ expectationFailure (what <> ", by this way:\n" <> explain w path)
    | (what, Just path) <-
        [ ("A write of the keeper under another tenure", f.unfenced),
          ("A move that takes the state that the fleet agreed on back", f.backward),
          ("A move of the tip to a block of less work", f.lowered),
          ("A tip of more work than the block that the last keeper held next", f.forgotten),
          ("A store that breaks the rule of health", f.unhealthy),
          ("A cycle of fair moves that changes the keeping", f.livelock),
          ("A state where a run without events stays, which is not settled", f.stuck)
        ]
    ]

-- | The states along a way, one line for each move: what the stores are,
-- and what Redis says of the keeping.
explain :: World -> [Move] -> String
explain w0 path = unlines (zipWith line' path (drop 1 (scanl move w0 path)))
  where
    line' m w =
      show m
        <> "\t"
        <> unwords [show s <> ":" <> brief st | (s, st) <- Map.toList w.stores]
        <> "\ttip "
        <> show (tipOf w)
        <> " next "
        <> show (fst <$> nextOf w)
        <> " keeper "
        <> show (keeperOf w)
        <> " votes "
        <> show
          [ (n, b.expires > fromInteger w.now, (\(x, v) -> (dec x, v)) <$> b.on)
          | (n, (b, _)) <- Map.toList (ballotsOf w)
          ]
        <> " stranded "
        <> show (stranded w)
    brief st =
      concat
        [ "node " <> show st.node,
          " imp " <> show st.imported,
          if isJust st.keeping then " K" else "",
          maybe "" ((" " <>) . show) st.step,
          maybe " no report" ((" rep " <>) . show) st.reported,
          if st.view then " view" else "",
          if st.well then "" else " UNWELL",
          if st.running then "" else " STOPPED"
        ]

-------------------------------------------------------------------------------
-- The worlds
-------------------------------------------------------------------------------

spec :: Spec
spec = do
  -- a group for each world, so that each runs in a process of its own
  -- (@slow-specs@ of haskell-dev)
  forM_ smallWorlds $ \(title, most, w) ->
    describe ("in every state of a world where " <> title) $
      it ("breaks no rule, and changes the keeper " <> times most <> " at most") $ do
        let f = check w
        passes w f
        f.churning `shouldBe` 0
        when (f.changes > most) . expectationFailure $
          "The keeper changes " <> show f.changes <> " times, by this way:\n" <> explain w f.witness
  properties
  where
    times = \case
      1 -> "once"
      2 -> "twice"
      n -> show n <> " times"

-- | A chain of blocks 1 to n, each of work 1.
line :: Int -> [(Int, Int, Integer)]
line n = [(b, b - 1, 1) | b <- [1 .. n]]

-- | The worlds that the checker goes through, each with its title, and
-- the most changes of keeper that a fair run without events may make in
-- it: the election counts as one.
smallWorlds :: [(String, Int, World)]
smallWorlds =
  [ ("a store alone takes the keeping and a block", 1, world (line 1) 1 [[Hear 0 1]]),
    ("two stores elect a keeper, which takes a block to the tip", 1, world (line 1) 2 (each 2 [1])),
    ("three stores elect a keeper, which takes a block to the tip", 1, world (line 1) 3 (each 3 [1])),
    -- the keeper's node may hear both blocks after the other's: it steps
    -- down, outpaced, and the other takes the keeping; a keeper whose
    -- tenure ran out while it hung takes a new one first, which is a
    -- change too
    ("a burst of two blocks comes, heard in any order and as late as can be", 2, world (line 2) 2 (each 2 [1, 2])),
    ("each node goes over to a branch of more work, one at a time", 1, world fork 2 (each 2 [1, 2])),
    ("a node never goes over to the branch of more work", 1, world fork 2 [[Hear 0 1, Hear 0 2], [Hear 1 1]]),
    -- the store that imports first may be elected on its block before the
    -- others import theirs, which then outnumber it: the election, and one
    -- change
    ( "two of three nodes go over to a branch of more work, and one never does",
      2,
      onNodes [1, 2, 2] (world fork 3 [])
    ),
    ("two nodes take two blocks of the same work", 1, world tie 2 [[Hear 0 1], [Hear 1 2]]),
    ( "a store stops and starts again while a block comes",
      1,
      world (line 1) 2 [[Stop 0, Start 0], [Hear 0 1], [Hear 1 1]]
    ),
    -- the keeper goes for good with a block that the other store's node
    -- hears later: the other waits for the block, and takes the keeping
    ( "a store that has the newest block stops for good before the other hears it",
      1,
      world (line 1) 2 [[Hear 0 1, Stop 0], [Hear 1 1]]
    ),
    -- the keeper's block is abandoned: the other branch takes the keeping
    -- as soon as it has as much work
    ( "a store stops for good on a block that the other's node never takes",
      1,
      world tie 2 [[Hear 0 1, Stop 0], [Hear 1 2]]
    ),
    ( "a store alone goes over a reorganisation of one block, and is stopped and started meanwhile",
      1,
      world [(1, 0, 1), (2, 0, 1), (3, 2, 1)] 1 [[Hear 0 1, Hear 0 3], [Stop 0, Start 0]]
    ),
    ("Redis loses its data while a block comes to a store alone", 1, world (line 1) 1 [[Wipe], [Hear 0 1]]),
    ("Redis loses its data while a block comes to two stores", 1, world (line 1) 2 [[Wipe], [Hear 0 1], [Hear 1 1]]),
    -- the power loss: the store comes back at block 0 and its node at
    -- block 1, below the tip at block 2
    ( "a store alone and its node lose their newest blocks, and the node hears them again",
      1,
      world (line 2) 1 [[Hear 0 2, Stop 0, Forget 0 1, Recover 0 0, Hear 0 2]]
    ),
    ( "a store alone and its node lose their newest blocks, and the node hears another branch of as much work",
      1,
      world (branch 1) 1 [[Hear 0 2, Stop 0, Forget 0 1, Recover 0 0, Hear 0 3]]
    ),
    ( "a store alone and its node lose their newest blocks, and the node hears a branch of more work",
      1,
      world (branch 2) 1 [[Hear 0 2, Stop 0, Forget 0 1, Recover 0 0, Hear 0 3]]
    ),
    ( "two stores and their nodes lose their newest blocks, and come back at different heights",
      1,
      settledOn
        2
        (line 2)
        [[Forget 0 1, Recover 0 0, Hear 0 2], [Forget 1 0, Recover 1 0, Hear 1 2]]
    ),
    ( "the node of a store alone loses its newest blocks, and then the store does",
      1,
      world (line 2) 1 [[Hear 0 2, Forget 0 1, Stop 0, Recover 0 0, Hear 0 2]]
    ),
    ( "the node of one of two stores loses its newest blocks, and then the store does",
      1,
      settledOn 2 (line 2) [[Forget 0 1, Recover 0 0, Hear 0 2]]
    )
  ]
  where
    each n bs = [[Hear s b | b <- bs] | s <- [0 .. n - 1]]
    -- block 2 is on another branch than block 1, with more work
    fork = [(1, 0, 1), (2, 0, 2)]
    tie = [(1, 0, 1), (2, 0, 1)]
    -- block 3 is on block 1 as block 2 is, and adds so much work
    branch more = line 2 <> [(3, 1, more)]

-- | A round of a fleet that nothing happens to. What a stopped store held
-- runs out, as it does within a lease (the tenure that no store that runs
-- holds, the ballots of the stores that stopped); then each store that runs
-- imports what it may, and takes a whole turn. A store that restarts does
-- not know its old tenure, and waits for it to run out as any other store
-- does.
calm :: World -> World
calm w = foldl' round' (expire w) (Map.keys w.stores)
  where
    expire v = foldl' move v [m | (m, True) <- moves v, lapses m]
    lapses = \case
      Lapse _ -> True
      LapseTenure -> True
      _ -> False
    round' v s
      | not (store v s).running = v
      | otherwise = finish (move v (Import s)) s
    finish v s =
      let v' = move v (Act s)
       in if isJust (store v' s).step then finish v' s else v'

properties :: Spec
properties =
  -- a world of five blocks on two branches and up to four stores, too big
  -- for every order: runs of it are the only check beyond the worlds above
  describe "in runs drawn at random" $ modifyMaxSuccess (const 300) $ do
    it
      ( "a store that breaks the rule of health is mended by three rounds of turns, "
          <> "once a stopped store's hold ran out"
      )
      $ forAll runs
      $ \(n, ms) ->
        let ws = scanl move (start n) ms
         in conjoin
              [ counterexample (explain (start n) (take i ms)) (stranded (calm (calm (calm w))) === [])
              | (i, w) <- zip [0 ..] ws,
                not (null (stranded w))
              ]
    it "never takes the state that the fleet agreed on back, nor the tip to a block of less work" $
      forAll runs $ \(n, ms) ->
        let ws = scanl move (start n) ms
         in conjoin
              [ counterexample (explain (start n) (take i ms)) (agreed w' >= agreed w && not (lowers w w'))
              | (i, w, w') <- zip3 [1 ..] ws (drop 1 ws)
              ]
  where
    start n =
      world [(1, 0, 1), (2, 1, 1), (3, 0, 2), (4, 3, 1), (5, 2, 1)] n $
        [[Hear s b | b <- bs] | (s, bs) <- zip [0 .. n - 1] (cycle [[1, 2, 5], [3, 4], [1, 2], [3]])]
          <> [[Stop 1, Start 1]]
    runs = do
      n <- chooseInt (2, 4)
      k <- chooseInt (20, 120)
      ms <- go (start n) (k :: Int)
      return (n, ms)
    go _ 0 = return []
    go w k = do
      m <- elements (map fst (moves w))
      (m :) <$> go (move w m) (k - 1)
