{-# OPTIONS_GHC -O1 #-}

-- |
-- Module      : Haskoin.Store.Mirror.Model
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A model checker for "Haskoin.Store.Mirror": the machine itself, put in a
-- small world with a node of either kind, a ZeroMQ connection, an RPC
-- that answers in order, and a store with a durable pool, and taken
-- through __every__ order in which things can happen there.
-- @docs\/mempool-mirror.md@ says what is checked.
--
-- The module is compiled with optimisation whatever the build: the
-- worlds have tens of thousands of states, which take a few times longer
-- without it.
--
-- = The world
--
-- * __The node__ follows a script: it takes, replaces, evicts and expires
--   transactions, mines blocks, takes a block back, crashes, stops cleanly
--   and starts. It publishes what the node of its kind publishes, in that
--   node's order: Bitcoin Core @A@ and @R@ with sequence numbers, blocks
--   without them, nothing for what a block confirms; Bitcoin Cash Node an
--   announcement for each transaction that it takes and for each of a
--   block connected or disconnected, and nothing for what it lets go. A
--   crash loses the mempool; a clean stop keeps it in @mempool.dat@.
--
-- * __The connection__ carries messages in order, and only while it is
--   up. A message can be lost; the next one then says so, unless it is
--   the first that the subscription delivers, whose counter shows nothing
--   before it: that one comes as the first ('M.First'), whatever was lost
--   before it, which is how a node's message lost while the subscription
--   is being made looks to the store.
--
-- * __The RPC__ answers the machine's requests in order. A request is
--   carried out at the node at one moment, and its answer reaches the
--   machine at a later one: anything can happen in between. The store's
--   side of a reading is read when the answer reaches the machine, as the
--   runner reads it then.
--
-- * __The store__ follows the node's chain, a block at a time, and its
--   pool does what the fleet's pool does: a block takes out what it
--   confirms and, with what spends from them, what it conflicts with; a
--   block taken back offers its transactions again; an offer is taken
--   only if what it spends is in the pool or confirmed and nothing of the
--   pool spends it too. The pool and its records are durable; a loss of
--   Redis empties the pool and leaves the records.
--
-- = What is checked
--
-- In every state: the machine holds no more than its 'M.limit'; it takes
-- out as lacking in the node nothing that the node had confirmed when it
-- listed its mempool; and a restore gives nothing back to the node unless
-- something happened since the last restore that may hide a restart of
-- the node (the store started, the connection was cut, a request failed,
-- the node went down): otherwise the node let go itself what it lacks.
-- And the machine never says that it is in sync ('M.isSynced') while the
-- pool lacks a transaction that its last reading named: one that the node
-- listed, that the pool lacked, and that the node has had ever since it
-- listed it ('named' of t'World').
--
-- In every state where nothing but a disturbance can happen (the script
-- is done, every message delivered, every request answered, the store at
-- the node's tip): on Bitcoin Core, the store's pool __is__ the node's
-- mempool, and nothing is left in the records alone; on Bitcoin Cash
-- Node, the pool holds the whole mempool; both short of what the pool lost
-- without a word and nothing touched since ('untouched' of t'World'). On
-- Bitcoin Cash Node, what more the pool holds was let
-- go silently by the node since the last reading was asked for, and since
-- the store last moved its tip: the reading that a block causes sees all
-- that was let go before it.
--
-- And the state graph has no cycle: no order of events makes the machine
-- go round for ever. A machine that asked on its own, or asked again
-- after every answer, would show as a cycle.
module Haskoin.Store.Mirror.Model
  ( Scenario (..),
    Act (..),
    Disturbance (..),
    H,
    Coin,
    Result (..),
    explore,
    wander,
    describeResult,
    scenarios,
    longer,
    apart,
    Traffic (..),
    unceasing,
  )
where

import Data.Foldable (toList)
import Data.List (intercalate, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Sequence (Seq, ViewL (..), viewl, (|>))
import Data.Sequence qualified as Seq
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Store.Mirror qualified as M

-- | A transaction, by its number. 0 stands for the coinbase of every
-- block, which Bitcoin Cash Node announces with the rest of a block, and
-- which is never in a mempool.
type H = Int

-- | What a transaction spends: an output of a transaction, or of 0, which
-- stands for coins that every chain of the world has from the start.
type Coin = (H, Int)

-- | What the node does next.
data Act
  = -- | take a transaction: on Bitcoin Core in place of those that it
    -- conflicts with, and those that spend from them; on Bitcoin Cash Node
    -- only if it conflicts with none
    Accept !H
  | -- | let a transaction go for room, with what spends from it
    Evict !H
  | -- | let it go for age, with what spends from it
    Expire !H
  | -- | mine a block of these transactions, those of them that it can hold
    Mine ![H]
  | -- | take the last block back, and mine these in its place if given
    Reorg !(Maybe [H])
  | -- | stop with no time to write the mempool
    Crash
  | -- | stop cleanly, writing @mempool.dat@
    Stop
  | -- | start, reading @mempool.dat@
    Start
  deriving (Eq, Ord, Show)

-- | What can go wrong, each so many times in a world.
data Disturbance
  = -- | a message of the node is lost
    Lose
  | -- | the connection breaks, and is made again
    Cut
  | -- | a request of the machine fails
    RpcFails
  | -- | the store crashes and starts again: the machine starts over
    StoreRestarts
  | -- | Redis is emptied
    RedisLost
  | -- | a move of the store's tip holds the pool while other steps come,
    -- as the fleet's pool is held while a store moves the tip: the
    -- machine's changes to the pool are refused meanwhile. Other moves
    -- are carried out in one step, so that the worlds stay small
    Held
  | -- | the pool loses a transaction, with what spends from it, and
    -- nothing tells the store, as when its keys are deleted from Redis;
    -- the records keep it. Only a transaction of which the node takes a
    -- child later in the script: a loss that nothing ever touches again
    -- is not seen on Bitcoin Core, by design
    Dropped
  | -- | the store cannot read its own side of a reading, because its tip
    -- moves while it reads the pool (v'Haskoin.Store.Fleet.Redis.TipMoved'
    -- in the runner): only when a move is due, which comes after it
    TipMoves
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | A world to go through.
data Scenario = Scenario
  { name :: String,
    chain :: M.Chain,
    config :: M.Config,
    -- | the transactions that there can be, each with what it spends
    txs :: Map H [Coin],
    script :: [Act],
    -- | the transactions that the node does not take back into its
    -- mempool when a block of them is taken back: on Bitcoin Core a
    -- spend of a coinbase that is no longer mature
    -- (@MaybeUpdateMempoolForReorg@). The node takes back none whose
    -- input the new branch spends either, which the world shows of
    -- itself
    stuck :: Set H,
    disturbances :: Map Disturbance Int,
    -- | the most states to go through before giving up
    limit :: Int
  }

data Node = Node
  { up :: !Bool,
    -- | the blocks above the start, oldest first
    blocks :: ![[H]],
    -- | the mempool, in the order of entry
    pool :: ![H],
    sequenceNo :: !Word64,
    -- | what the last clean stop wrote
    saved :: ![H]
  }
  deriving (Eq, Ord, Show)

-- | What the store keeps of a transaction: when it came, and whether it
-- is in the pool or in the records only.
data Entry = Entry {time :: !Int, pooled :: !Bool}
  deriving (Eq, Ord, Show)

-- | A move of the store's tip, decided and not carried out yet: to take
-- this block, or to take the last block back.
data Pending = PForward ![H] | PBack
  deriving (Eq, Ord, Show)

data Store = Store
  { -- | the blocks that it took above the start, oldest first
    taken :: ![[H]],
    -- | a move of the tip under way, with how many steps of the world
    -- came since it began: it holds the pool, which refuses every other
    -- change until it is done, as the fleet's pool does while a store
    -- moves the tip (@floorHeld@)
    floor :: !(Maybe (Pending, Int)),
    kept :: !(Map H Entry),
    clock :: !Int,
    mirror :: !(M.Mirror H)
  }
  deriving (Eq, Ord, Show)

-- | A message of the node, as published.
data Msg = Msg !(M.Heard H)
  deriving (Eq, Ord, Show)

-- | An answer of the RPC, computed at the node.
data Answer
  = -- | the ids, the sequence number, and the node's chain when it listed;
    -- then those of the ids that left the node's mempool since, for any
    -- reason, kept up while the answer is on its way ('leftN'): one that
    -- left is taken in, whether it came back or not
    AListed !M.Req ![H] !(Maybe Word64) ![[H]] !(Set H)
  | AFetched !M.Req ![(H, Maybe H)]
  | ASent !M.Req ![(H, M.Sent)]
  | AFailed !M.Req
  deriving (Eq, Ord, Show)

data World = World
  { node :: !Node,
    store :: !Store,
    linked :: !Bool,
    msgs :: !(Seq Msg),
    -- | whether a message was lost since the last delivered
    lost :: !Bool,
    -- | whether the subscription delivered a message yet: the counter of
    -- the first shows nothing of what was lost before it
    heard :: !Bool,
    -- | the requests not carried out yet, each reading with what the node
    -- let go silently since it was asked
    requests :: !(Seq (M.Request H, Set H)),
    answers :: !(Seq (Answer, Set H)),
    -- | what the node let go silently since the last reading that the
    -- machine took was asked for
    unseen :: !(Set H),
    -- | what the node let go silently since the store last moved its tip
    sinceMove :: !(Set H),
    -- | what is left of the node's script
    todo :: ![Act],
    budget :: !(Map Disturbance Int),
    -- | whether something happened, since the machine last took a
    -- reading to restore the node's mempool, that may hide a restart of
    -- the node, after which the node may have lost its mempool: the store
    -- started, the connection was cut, a request failed, the node went
    -- down. Without it, a restore has nothing to give back: the node let
    -- go itself what it lacks
    cause :: !Bool,
    -- | what the last reading that the machine took named: what the
    -- node listed and the store's pool lacked, less what the node has let
    -- go since it listed, whether it took it back or not (in the answer
    -- on its way, 'leftN', then here, 'normal'). The machine may not say
    -- that it is in sync while the pool still lacks one of them
    named :: !(Set H),
    -- | what the pool lost without a word ('Dropped'): the machine cannot
    -- know it
    dropped :: !(Set H),
    -- | of that, what nothing has touched since: no reading taken, and no
    -- offer of it or of what spends from it, which the pool refuses and
    -- which owes a reading. Nothing else shows the loss to the machine
    -- before the next block, which reads on Bitcoin Cash Node, so the pool
    -- may lack it at rest, by design ('Dropped'). The precondition of
    -- 'Dropped', a child that the script takes later, does not make sure
    -- of a touch: that child may come and go before its fetch, or be in
    -- the mempool already
    untouched :: !(Set H),
    -- | what the machine did wrong, seen when it did it: a transaction
    -- taken out as one that the node lacks, which the node had confirmed
    -- in a block when it listed its mempool; a transaction given back to
    -- the node with no cause to think that the node lost it
    fault :: !(Maybe String)
  }
  deriving (Eq, Ord, Show)

data Result = Result
  { states :: !Int,
    -- | the states where only disturbances could happen, in which the
    -- pools were compared
    restful :: !Int,
    failure :: !(Maybe (String, [String]))
  }

describeResult :: Result -> String
describeResult r = case r.failure of
  Nothing -> show r.states <> " states, " <> show r.restful <> " at rest"
  Just (what, path) -> what <> "\nafter:\n" <> intercalate "\n" (map ("  " <>) path)

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

coinsOf :: Scenario -> H -> [Coin]
coinsOf sc h = Map.findWithDefault [] h sc.txs

parentsOf :: Scenario -> H -> [H]
parentsOf sc h = [p | (p, _) <- coinsOf sc h, p /= 0]

spentBy :: Scenario -> [H] -> Set Coin
spentBy sc hs = Set.fromList (concatMap (coinsOf sc) hs)

-- | Whether a transaction can join a set, given what is confirmed, what
-- confirmed transactions spend, and the set itself.
canJoin :: Scenario -> Set H -> Set Coin -> Set H -> H -> Bool
canJoin sc confirmed spent others h =
  Set.notMember h confirmed
    && Set.notMember h others
    && all spendable (coinsOf sc h)
  where
    spendable c@(p, _) =
      (p == 0 || Set.member p confirmed || Set.member p others) && Set.notMember c spent

-- | What a transaction spends from, at any depth.
ancestors :: Scenario -> H -> Set H
ancestors sc h = go Set.empty (parentsOf sc h)
  where
    go found [] = found
    go found (p : ps)
      | Set.member p found = go found ps
      | otherwise = go (Set.insert p found) (parentsOf sc p <> ps)

-- | The transactions of a list that spend from these, at any depth, in
-- the order of the list.
descendants :: Scenario -> [H] -> [H] -> [H]
descendants sc roots hs = filter (`Set.member` closure (Set.fromList roots)) hs
  where
    -- whatever the order of the list: after a block is taken back, a
    -- parent comes back into the mempool after a child that stayed, and
    -- one pass in the order of the list missed that child, which then
    -- stayed in the node's mempool without its parent, as no node keeps
    -- one
    closure out =
      let more = Set.union out (Set.fromList [x | x <- hs, any (`Set.member` out) (parentsOf sc x)])
       in if Set.size more == Set.size out then out else closure more

-------------------------------------------------------------------------------
-- The node
-------------------------------------------------------------------------------

confirmedN :: Node -> Set H
confirmedN n = Set.fromList (concat n.blocks)

publish :: M.Heard H -> World -> World
publish h w = if w.linked then w {msgs = w.msgs |> Msg h} else w

-- | Let transactions go silently on Bitcoin Cash Node, and count them as
-- unseen: a store sees that they left only at its next reading. That holds
-- of what a block takes out too, what conflicts with it, or what spends
-- from a transaction that a reorganisation did not bring back: the store's
-- move through that block takes them out, and resets 'sinceMove', but a
-- store that never takes the block, which the node took back first, makes
-- no such move.
silently :: [H] -> World -> World
silently hs w
  | null hs = w
  | otherwise =
      w
        { unseen = Set.union w.unseen (Set.fromList hs),
          sinceMove = Set.union w.sinceMove (Set.fromList hs),
          requests = fmap (\(r, s) -> (r, Set.union s (Set.fromList hs))) w.requests,
          answers = fmap (\(a, s) -> (a, Set.union s (Set.fromList hs))) w.answers
        }

-- | Transactions leave the node's mempool, for any reason: a listing on
-- its way to the store notes those of them that it names. The node may
-- take one back before the listing arrives, as Bitcoin Core does when a
-- replacement is replaced in its turn (@R@ and @A@ again): the store hears
-- of that as of anything that the node takes after a reading, so the
-- reading names it no longer ('named' of t'World').
leftN :: [H] -> World -> World
leftN [] w = w
leftN hs w = w {answers = fmap (\(a, u) -> (mark a, u)) w.answers}
  where
    mark = \case
      AListed r ids s c gone -> AListed r ids s c (Set.union gone (Set.fromList (filter (`elem` ids) hs)))
      a -> a

-- | Take transactions out of the mempool, with what spends from them: on
-- Bitcoin Core with an @R@ each, on Bitcoin Cash Node silently.
removeN :: Scenario -> [H] -> World -> World
removeN sc roots w0 =
  let out = descendants sc roots w0.node.pool
      w = leftN out w0
      n = w.node
      n' = n {pool = filter (`notElem` out) n.pool}
   in case sc.chain of
        M.BitcoinCore ->
          foldl
            ( \acc h ->
                let s = acc.node.sequenceNo
                 in publish (M.Removed h s) acc {node = acc.node {sequenceNo = s + 1}}
            )
            w {node = n'}
            out
        M.BitcoinCashNode -> silently out w {node = n'}

-- | Take a transaction into the mempool. On Bitcoin Core a conflict is
-- replaced if the node may replace; on Bitcoin Cash Node, or when sent
-- back, a conflict is refused. Whether it is in the mempool after.
acceptN :: Scenario -> Bool -> H -> World -> (World, Bool)
acceptN sc mayReplace h w0
  | h `elem` w0.node.pool = (w0, True)
  | otherwise =
      let n0 = w0.node
          conf = confirmedN n0
          spent = spentBy sc (concat n0.blocks)
          rivals = [x | x <- n0.pool, any (`elem` coinsOf sc h) (coinsOf sc x)]
          replacing = mayReplace && sc.chain == M.BitcoinCore
          w1 = if replacing && not (null rivals) then removeN sc rivals w0 else w0
          others = Set.fromList w1.node.pool
          ok = (null rivals || replacing) && canJoin sc conf spent others h
       in if not ok
            then (w0, False)
            else
              let n1 = w1.node
                  w2 = w1 {node = n1 {pool = n1.pool <> [h]}}
               in case sc.chain of
                    M.BitcoinCore ->
                      let s = n1.sequenceNo
                       in (publish (M.Added h s) w2 {node = w2.node {sequenceNo = s + 1}}, True)
                    M.BitcoinCashNode -> (publish (M.Announced h) w2, True)

-- | Connect a block of these transactions, those that it can hold.
connectN :: Scenario -> [H] -> World -> World
connectN sc hs w0 =
  let n0 = w0.node
      conf0 = confirmedN n0
      spent0 = spentBy sc (concat n0.blocks)
      pick (inBlock, acc) h =
        if canJoin sc (Set.union conf0 (Set.fromList acc)) (Set.union spent0 (spentBy sc acc)) Set.empty h
          && Set.notMember h inBlock
          then (Set.insert h inBlock, acc <> [h])
          else (inBlock, acc)
      block = snd (foldl pick (Set.empty, []) hs)
      blockCoins = spentBy sc block
      rivals = [x | x <- n0.pool, x `notElem` block, any (`Set.member` blockCoins) (coinsOf sc x)]
      -- conflicts leave first, with an R each on Bitcoin Core
      w1 = removeN sc rivals w0
      n1 = w1.node
      confirmed = filter (`elem` block) n1.pool
      n2 =
        n1
          { blocks = n1.blocks <> [block],
            pool = filter (`notElem` block) n1.pool,
            sequenceNo = n1.sequenceNo + fromIntegral (length confirmed)
          }
      w2 = leftN confirmed w1 {node = n2}
   in case sc.chain of
        M.BitcoinCore -> publish M.Other w2
        M.BitcoinCashNode -> foldl (flip (publish . M.Announced)) w2 (0 : block)

-- | Take the last block back, mine another in its place if given, and
-- take its transactions back into the mempool, as both nodes do after
-- the new chain is connected; then let go what spends from a
-- transaction that came back to neither.
reorgN :: Scenario -> Maybe [H] -> World -> World
reorgN sc next w0 = case reverse w0.node.blocks of
  [] -> w0
  old : rest ->
    let n0 = w0.node
        w1 = w0 {node = n0 {blocks = reverse rest}}
        w2 = case sc.chain of
          M.BitcoinCore -> publish M.Other w1
          M.BitcoinCashNode -> foldl (flip (publish . M.Announced)) w1 (0 : old)
        w3 = maybe w2 (\hs -> connectN sc hs w2) next
        -- Bitcoin Core takes back what it will not keep, then lets it go
        -- with an R: what the store hears before it moves its own tip
        w4 =
          removeN sc (filter (`Set.member` sc.stuck) old) $
            foldl (\acc h -> fst (acceptN sc False h acc)) w3 old
        n4 = w4.node
        conf = confirmedN n4
        orphans = [x | x <- n4.pool, any (\p -> Set.notMember p conf && p `notElem` n4.pool) (parentsOf sc x)]
     in removeN sc orphans w4

actN :: Scenario -> Act -> World -> World
actN sc act w = case act of
  Accept h -> fst (acceptN sc True h w)
  Evict h -> dropN h
  Expire h -> dropN h
  Mine hs -> connectN sc hs w
  Reorg next -> reorgN sc next w
  Crash -> down (leftN w.node.pool w) {node = w.node {up = False, pool = []}, cause = True}
  Stop -> down (leftN w.node.pool w) {node = w.node {up = False, saved = w.node.pool, pool = []}, cause = True}
  Start ->
    let w1 = w {node = w.node {up = True, pool = [], sequenceNo = 1}}
     in foldl (\acc h -> fst (acceptN sc False h acc)) w1 w.node.saved
  where
    dropN h = if h `elem` w.node.pool then removeN sc [h] w else w
    -- the node's sockets close: the store hears it at once
    down x
      | x.linked = feed sc M.Unlinked x {linked = False, msgs = Seq.empty, lost = False, heard = False}
      | otherwise = x

-- | Carry out a request at the node.
carryOut :: Scenario -> M.Request H -> World -> (World, Answer)
carryOut sc req w
  | not w.node.up = (w, AFailed (reqOf req))
  | otherwise = case req of
      M.ReadPool r ->
        let s = case sc.chain of
              M.BitcoinCore -> Just w.node.sequenceNo
              M.BitcoinCashNode -> Nothing
         in (w, AListed r (topological sc w.node.pool) s w.node.blocks Set.empty)
      M.Fetch r ids -> (w, AFetched r [(i, if i `elem` w.node.pool then Just i else Nothing) | i <- ids])
      M.SendBack r ids ->
        let send (acc, out) i
              | Map.member i acc.store.kept =
                  let (acc', ok) = acceptN sc False i acc
                   in (acc', out <> [(i, if ok then M.Accepted else M.Refused)])
              | otherwise = (acc, out <> [(i, M.Unsent)])
            (w', results) = foldl send (w, []) ids
         in (w', ASent r results)

-- | A mempool in the order in which both nodes list it: each transaction
-- after those that it spends from, and otherwise in the order of entry. A
-- transaction that a block taken back returns enters after those that
-- spend from it, and is listed before them.
topological :: Scenario -> [H] -> [H]
topological sc hs = go Set.empty hs
  where
    inPool = Set.fromList hs
    go _ [] = []
    go done xs = case break (\x -> all (\p -> Set.member p done || Set.notMember p inPool) (parentsOf sc x)) xs of
      (before, x : after) -> x : go (Set.insert x done) (before <> after)
      (_, []) -> xs

reqOf :: M.Request H -> M.Req
reqOf = \case
  M.ReadPool r -> r
  M.Fetch r _ -> r
  M.SendBack r _ -> r

-------------------------------------------------------------------------------
-- The store
-------------------------------------------------------------------------------

confirmedS :: Store -> Set H
confirmedS s = Set.fromList (concat s.taken)

-- | An offer to the pool, as the fleet's pool judges it.
offerS :: Scenario -> H -> Store -> (Store, M.Verdict)
offerS sc h s
  | Set.member h conf = (s, M.InBlock)
  | maybe False (.pooled) (Map.lookup h s.kept) = (s, M.Taken)
  | otherwise =
      let inPool = Map.keysSet (Map.filter (.pooled) s.kept)
          poolCoins = spentBy sc (Set.toList inPool)
          ok =
            canJoin sc conf (spentBy sc (concat s.taken)) inPool h
              && not (any (`Set.member` poolCoins) (coinsOf sc h))
       in if ok
            then
              let t = maybe s.clock (.time) (Map.lookup h s.kept)
               in (s {kept = Map.insert h (Entry t True) s.kept, clock = s.clock + 1}, M.Taken)
            else (s, M.NotTaken)
  where
    conf = confirmedS s

-- | Take a transaction out of the pool and the records, with what spends
-- from it.
removeS :: Scenario -> [H] -> Store -> Store
removeS sc roots s =
  let order = map fst (sortOn (\(h, e) -> (e.time, h)) (Map.toList s.kept))
      out = descendants sc roots order
   in s {kept = foldr Map.delete s.kept out}

-- | The pool loses a transaction, with what spends from it; the records
-- keep them.
dropS :: Scenario -> H -> Store -> Store
dropS sc h s =
  let order = map fst (sortOn (\(x, e) -> (e.time, x)) (Map.toList s.kept))
      out = descendants sc [h] order
   in s {kept = foldr (Map.adjust (\e -> e {pooled = False})) s.kept out}

-- | The move of the tip that the store decides on, if any: to take the
-- node's next block, or to take its own last block back.
nextMove :: World -> Maybe Pending
nextMove w
  | not w.node.up || s.taken == nb = Nothing
  | s.taken == take (length s.taken) nb = case drop (length s.taken) nb of
      b : _ -> Just (PForward b)
      [] -> Nothing
  | null s.taken = Nothing
  | otherwise = Just PBack
  where
    s = w.store
    nb = w.node.blocks

-- | Carry a move out, as the fleet's pool does it. A block taken takes
-- out what it confirms and, with what spends from them, what conflicts
-- with it. A block taken back puts all its transactions back, from the
-- store's own data, judging none: what spends the same in the pool gives
-- way to them (@changed@ of "Haskoin.Store.Fleet.Pool.Decide"). Whether
-- the node took them back too is for a reading to say.
moveS :: Scenario -> Pending -> Store -> (Store, M.Move)
moveS sc p s = case p of
  PForward b ->
    let s1 = s {taken = s.taken <> [b], kept = foldr Map.delete s.kept b}
        coins = spentBy sc b
        rivals = [h | (h, _) <- Map.toList s1.kept, any (`Set.member` coins) (coinsOf sc h)]
     in (removeS sc rivals s1, M.Forward)
  PBack -> case reverse s.taken of
    b : rest -> (foldl putBack s {taken = reverse rest} b, M.Back)
    [] -> (s, M.Back)
  where
    putBack acc h
      | maybe False (.pooled) (Map.lookup h acc.kept) = acc
      | otherwise =
          let rivals =
                [ x
                | (x, e) <- Map.toList acc.kept,
                  e.pooled,
                  x /= h,
                  any (`elem` coinsOf sc h) (coinsOf sc x)
                ]
              acc' = removeS sc rivals acc
           in acc' {kept = Map.insert h (Entry acc'.clock True) acc'.kept, clock = acc'.clock + 1}

-- | What the store keeps, as a reading lists it.
keptList :: Scenario -> Store -> [M.Kept H]
keptList sc s =
  [ M.Kept
      { M.txid = h,
        M.time = fromIntegral e.time,
        M.parents = filter (`Map.member` s.kept) (parentsOf sc h),
        M.pooled = e.pooled
      }
  | (h, e) <- Map.toList s.kept
  ]

-------------------------------------------------------------------------------
-- The machine in the world
-------------------------------------------------------------------------------

-- | Give the machine an input and carry out what it says: changes to the
-- pool at once, with the pool's verdict given back at once, and requests
-- to the RPC's line.
feed :: Scenario -> M.Input H H -> World -> World
feed sc input w =
  let (m', outs) = M.step input w.store.mirror
   in foldl (carry sc) w {store = w.store {mirror = m'}} outs

carry :: Scenario -> World -> M.Output H H -> World
carry sc w0 = \case
  M.Ask r -> w0 {requests = w0.requests |> (r, Set.empty)}
  -- a move under way holds the pool: it refuses, and changes nothing. An
  -- offer touches what the pool lost of it and of what it spends from
  M.Add h _
    | moving -> feed sc (M.Offered h M.NotTaken) (touch h)
    | otherwise ->
        let w = touch h
            (s, v) = offerS sc h w.store
         in feed sc (M.Offered h v) w {store = s}
  M.Remove h _
    | moving -> feed sc (M.NotRemoved h) w0
    | otherwise -> w0 {store = removeS sc [h] w0.store}
  M.Resubscribe -> w0 {linked = False, msgs = Seq.empty, lost = False, heard = False}
  where
    moving = isJust w0.store.floor
    touch h = w0 {untouched = Set.difference w0.untouched (Set.insert h (ancestors sc h))}

-- | Give the requests of the world numbers from 0, in their order, and
-- the store's times too: two states that differ only in those are one.
normal :: World -> World
normal w =
  let reqs =
        Set.toList . Set.fromList $
          M.outstanding w.store.mirror
            <> map (reqOf . fst) (toList w.requests)
            <> map (answerReq . fst) (toList w.answers)
      table = Map.fromList (zip reqs (map M.Req [0 ..]))
      re r = Map.findWithDefault r r table
      times = Map.fromList (zip (Set.toList (Set.fromList [e.time | e <- Map.elems w.store.kept])) [0 ..])
      retime e = e {time = Map.findWithDefault e.time e.time times}
      s = w.store
   in w
        { -- what the node let go is taken in, whether it comes back or not
          named = Set.intersection w.named (Set.fromList w.node.pool),
          store =
            s
              { mirror = M.renumber re (M.Req (fromIntegral (length reqs))) s.mirror,
                kept = fmap retime s.kept,
                clock = Map.size times
              },
          requests = fmap (\(r, u) -> (reRequest re r, u)) w.requests,
          answers = fmap (\(a, u) -> (reAnswer re a, u)) w.answers
        }

answerReq :: Answer -> M.Req
answerReq = \case
  AListed r _ _ _ _ -> r
  AFetched r _ -> r
  ASent r _ -> r
  AFailed r -> r

reRequest :: (M.Req -> M.Req) -> M.Request H -> M.Request H
reRequest f = \case
  M.ReadPool r -> M.ReadPool (f r)
  M.Fetch r ids -> M.Fetch (f r) ids
  M.SendBack r ids -> M.SendBack (f r) ids

reAnswer :: (M.Req -> M.Req) -> Answer -> Answer
reAnswer f = \case
  AListed r ids s b gone -> AListed (f r) ids s b gone
  AFetched r got -> AFetched (f r) got
  ASent r got -> ASent (f r) got
  AFailed r -> AFailed (f r)

initial :: Scenario -> World
initial sc =
  World
    { node = Node {up = True, blocks = [], pool = [], sequenceNo = 1, saved = []},
      store = Store {taken = [], floor = Nothing, kept = Map.empty, clock = 0, mirror = M.start sc.config},
      linked = False,
      msgs = Seq.empty,
      lost = False,
      heard = False,
      requests = Seq.empty,
      answers = Seq.empty,
      unseen = Set.empty,
      sinceMove = Set.empty,
      todo = sc.script,
      budget = sc.disturbances,
      cause = True,
      named = Set.empty,
      dropped = Set.empty,
      untouched = Set.empty,
      fault = Nothing
    }

-- | How many steps of the world a move of the tip may let come before
-- it is done. A move holds the pool for a moment, and ends: a world in
-- which it never ended would have the machine refused for ever, and
-- read again and again a window that the pool cannot take. Three steps
-- let a reading be answered, a message heard and a fetch answered while
-- the pool is held, which is what the races of a real move are made of.
heldFor :: Int
heldFor = 3

-- | The steps that go well: those of 'going', and a move of the store's
-- tip, in one step, or the end of a move that holds the pool ('Held').
-- The move is told to the machine once it is complete.
calm :: Scenario -> World -> [(String, World)]
calm sc w = case w.store.floor of
  Nothing -> going sc w <> [moved p | Just p <- [nextMove w]]
  Just (p, n) -> moved p : (if n < heldFor then map (fmap held) (going sc w) else [])
  where
    moved p =
      let (s, mv) = moveS sc p w.store {floor = Nothing}
       in ("store moves " <> show mv, feed sc (M.StoreMoved mv) w {store = s, sinceMove = Set.empty})

-- | A step taken while a move holds the pool: one more since it began.
held :: World -> World
held w = w {store = w.store {floor = fmap (\(p, n) -> (p, n + 1)) w.store.floor}}

-- | The steps that go well but the store's moves: the node's script, a
-- delivery, an answer, the connection made, and, once the script is
-- done, the next block after a loss that no message showed yet.
going :: Scenario -> World -> [(String, World)]
going sc w =
  concat
    [ case w.todo of
        a : rest | w.node.up || a == Start -> [("node: " <> show a, actN sc a w {todo = rest})]
        _ -> [],
      case viewl w.msgs of
        Msg h :< rest | w.linked ->
          let c
                | not w.heard = M.First
                | w.lost = M.Broken
                | otherwise = M.Unbroken
              w' = w {msgs = rest, lost = False, heard = True}
           in [("hear " <> show c <> " " <> show h, feed sc (M.Heard c h) w')]
        _ -> [],
      case viewl w.requests of
        (r, u) :< rest ->
          let (w', a) = carryOut sc r w {requests = rest}
           in [("node answers " <> show r, w' {answers = w'.answers |> (a, u)})]
        EmptyL -> [],
      case viewl w.answers of
        (a, u) :< rest -> [("store hears " <> show a, deliver sc a u w {answers = rest})]
        EmptyL -> [],
      [("subscribe", feed sc M.Linked w {linked = True}) | not w.linked, w.node.up],
      [ ("node: Mine [] after an unshown loss", actN sc (Mine []) w)
      | null w.todo,
        w.lost,
        Seq.null w.msgs,
        w.node.up,
        w.linked
      ],
      -- what the machine could not apply waits for the next move of the
      -- store's tip: once nothing else can happen, the next block comes,
      -- as on a real chain
      [ ("node: Mine [] after a refusal", actN sc (Mine []) w)
      | null w.todo,
        not w.lost,
        isJust (M.owed w.store.mirror).atMove,
        Seq.null w.msgs,
        Seq.null w.requests,
        Seq.null w.answers,
        w.store.taken == w.node.blocks,
        isNothing w.store.floor,
        w.node.up,
        w.linked
      ]
    ]

-- | An answer reaches the machine. The store's side of a reading is read
-- now; a reading that the machine takes resets what is unseen.
deliver :: Scenario -> Answer -> Set H -> World -> World
deliver sc a u w = case a of
  AListed r ids s chain gone ->
    let taken = fmap fst (M.reading w.store.mirror) == Just r
        -- what the node listed and has had ever since: one that left and
        -- came back is a new arrival, which the store hears of after the
        -- reading, and fetches as it comes
        lacked =
          Set.fromList
            [ h
            | h <- ids,
              Set.notMember h gone,
              not (maybe False (.pooled) (Map.lookup h w.store.kept)),
              Set.notMember h (confirmedS w.store)
            ]
        -- a reading taken lists what the pool lost too, and touches it
        w' = if taken then w {unseen = u, named = lacked, untouched = Set.empty} else w
        -- as the runner: the node's chain when it listed, against the
        -- store's tip that the machine was last told of
        listing = M.Listing ids s (keptList sc w.store) (chain == w.store.taken)
        input = M.Listed r listing
        confirmed = Set.fromList (concat chain)
        said = snd (M.step input w'.store.mirror)
        wrong =
          [ h
          | M.Remove h M.NotInNode <- said,
            Set.member h confirmed
          ]
        given = [i | not w.cause, M.Ask (M.SendBack _ ids') <- said, i <- ids']
        w'' = case wrong of
          []
            | null given -> w'
            | otherwise ->
                w'
                  { fault =
                      Just
                        ( "the machine gives "
                            <> show given
                            <> " back to the node, which let them go itself: nothing happened that may hide a restart"
                        )
                  }
          _ ->
            w'
              { fault =
                  Just
                    ( "the machine takes out "
                        <> show wrong
                        <> " as lacking in the node, which had confirmed them when it listed its mempool"
                    )
              }
        -- a restore carried out answers every cause before it; one put
        -- off to the next move, or made again, still owes it
        restoring = M.reading w.store.mirror == Just (r, M.Restoring)
        after = feed sc input w''
        owed = M.owed after.store.mirror
        still =
          owed.now == Just M.Restoring
            || owed.atMove == Just M.Restoring
            || fmap snd (M.reading after.store.mirror) == Just M.Restoring
     in if restoring && not still then after {cause = False} else after
  AFetched r got -> feed sc (M.Fetched r got) w
  ASent r got -> feed sc (M.SentBack r got) w
  AFailed r -> feed sc (M.Failed r) w

disturbed :: Scenario -> World -> [(String, World)]
disturbed sc w = concatMap one [minBound .. maxBound]
  where
    left d = Map.findWithDefault 0 d w.budget
    spend d x = x {budget = Map.adjust (subtract 1) d x.budget}
    one d
      | left d <= 0 = []
      | otherwise = case d of
          Lose -> case viewl w.msgs of
            m :< rest -> [("lose " <> show m, spend d w {msgs = rest, lost = True})]
            EmptyL -> []
          Cut ->
            [ ( "connection cut",
                feed
                  sc
                  M.Unlinked
                  (spend d w {linked = False, msgs = Seq.empty, lost = False, heard = False, cause = True})
              )
            | w.linked
            ]
          RpcFails -> case viewl w.requests of
            (r, u) :< rest ->
              [ ( "request fails",
                  spend d w {requests = rest, answers = w.answers |> (AFailed (reqOf r), u), cause = True}
                )
              ]
            EmptyL -> []
          StoreRestarts ->
            [ ( "store restarts",
                spend
                  d
                  w
                    { store = w.store {mirror = M.start sc.config, floor = Nothing},
                      linked = False,
                      msgs = Seq.empty,
                      lost = False,
                      heard = False,
                      requests = Seq.empty,
                      answers = Seq.empty,
                      cause = True
                    }
              )
            ]
          RedisLost ->
            [ ( "Redis emptied",
                feed
                  sc
                  M.PoolLost
                  (spend d w {store = w.store {floor = Nothing, kept = fmap (\e -> e {pooled = False}) w.store.kept}})
              )
            | not (Map.null w.store.kept)
            ]
          Held ->
            [ ("store begins to move, holding the pool", spend d w {store = w.store {floor = Just (p, 0)}})
            | Nothing <- [w.store.floor],
              Just p <- [nextMove w]
            ]
          Dropped ->
            [ ( "the pool loses " <> show h,
                spend
                  d
                  w
                    { store = dropS sc h w.store,
                      dropped = Set.union w.dropped (lostWith h),
                      untouched = Set.union w.untouched (lostWith h)
                    }
              )
            | (h, e) <- Map.toList w.store.kept,
              e.pooled,
              any (\c -> h `elem` parentsOf sc c) [c | Accept c <- w.todo]
            ]
            where
              lostWith h = Set.fromList (descendants sc [h] (Map.keys w.store.kept))
          TipMoves -> case viewl w.answers of
            (AListed r _ _ _ _, _) :< rest
              | isJust (nextMove w) ->
                  [ ( "the store's tip moves while it reads its pool",
                      feed sc (M.Unread r) (spend d w {answers = rest})
                    )
                  ]
            _ -> []

-------------------------------------------------------------------------------
-- The checks
-------------------------------------------------------------------------------

-- | What must hold in every state.
safe :: Scenario -> World -> Maybe String
safe sc w
  | Just why <- w.fault = Just why
  | M.held w.store.mirror > M.limit sc.config =
      Just ("the machine holds " <> show (M.held w.store.mirror) <> " ids, over its limit")
  | M.isSynced w.store.mirror, not (null missing) =
      Just ("the machine says that it is in sync while the pool lacks " <> show missing <> " of the last reading")
  | otherwise = Nothing
  where
    missing =
      [ h
      | h <- Set.toList w.named,
        not (maybe False (.pooled) (Map.lookup h w.store.kept)),
        Set.notMember h w.dropped,
        Set.notMember h (confirmedS w.store)
      ]

-- | What must hold at rest.
atRest :: Scenario -> World -> Maybe String
atRest sc w
  | not w.node.up = Just "the world ends with the node down: a world must end with it up"
  | w.store.taken /= w.node.blocks = Just "at rest with the store away from the node's tip"
  | not (Set.null lacking) = Just ("the store lacks " <> show (Set.toList lacking) <> " of the node's mempool")
  | otherwise = case sc.chain of
      M.BitcoinCore
        | not (Set.null extra) -> Just ("the store holds " <> show (Set.toList extra) <> ", which the node lacks")
        | otherwise -> Nothing
      M.BitcoinCashNode
        | not (Set.isSubsetOf extra w.sinceMove) ->
            Just
              ( "the store holds "
                  <> show (Set.toList (Set.difference extra w.sinceMove))
                  <> ", which the node lacks and did not let go silently since the store's last block"
              )
        | not (Set.isSubsetOf extra w.unseen) ->
            Just
              ( "the store holds "
                  <> show (Set.toList (Set.difference extra w.unseen))
                  <> ", which the node lacks and did not let go silently since the last reading"
              )
        | otherwise -> Nothing
  where
    inNode = Set.fromList w.node.pool
    inPool = Map.keysSet (Map.filter (.pooled) w.store.kept)
    -- short of what the pool lost and nothing touched since ('untouched')
    lacking = Set.difference (Set.difference inNode inPool) w.untouched
    extra = Set.difference (Map.keysSet w.store.kept) inNode

moves :: Scenario -> World -> ([(String, World)], Bool)
moves sc w =
  let c = calm sc w
      d = case w.store.floor of
        Nothing -> disturbed sc w
        Just (_, n)
          | n < heldFor -> map (fmap held) (disturbed sc w)
          | otherwise -> []
   in (map (fmap normal) (c <> d), null c)

-- | Go through every state of a world, depth first, and say what went
-- wrong and after which steps, if anything did.
explore :: Scenario -> Result
explore sc = case visit [] (Map.empty, 0) (normal (initial sc)) of
  Left (why, path, n) -> Result n 0 (Just (why, reverse path))
  Right (seen, rest) -> Result (Map.size seen) rest Nothing
  where
    visit path (seen, rest) w = case Map.lookup w seen of
      Just True -> Right (seen, rest)
      Just False -> Left ("goes round for ever: a state comes back", path, Map.size seen)
      Nothing
        | Map.size seen >= sc.limit ->
            Left ("more states than the limit: a smaller world is needed", path, Map.size seen)
        | Just why <- safe sc w -> Left (why, path, Map.size seen)
        | otherwise ->
            let (next, quiet) = moves sc w
                checked = if quiet then atRest sc w else Nothing
             in case checked of
                  Just why -> Left (why, path, Map.size seen)
                  Nothing -> do
                    (seen', rest') <-
                      foldlE
                        (\acc (label, w') -> visit (label : path) acc w')
                        (Map.insert w False seen, if quiet then rest + 1 else rest)
                        next
                    Right (Map.insert w True seen', rest')

foldlE :: (b -> a -> Either e b) -> b -> [a] -> Either e b
foldlE _ b [] = Right b
foldlE f b (x : xs) = f b x >>= \b' -> foldlE f b' xs

-- | One run of a world, the steps chosen by the numbers given, each among
-- every step that can happen; when they run out, the first step that goes
-- well each time, until none can. Checked as 'explore' checks.
wander :: Scenario -> [Int] -> Either (String, [String]) ()
wander sc = go [] (0 :: Int) (normal (initial sc))
  where
    go path n w choices
      | n > 5000 = Left ("goes round for ever: more than 5000 steps", reverse path)
      | Just why <- safe sc w = Left (why, reverse path)
      | otherwise =
          let (next, quiet) = moves sc w
           in case choices of
                k : ks | not (null next) ->
                  let (label, w') = next !! (k `mod` length next)
                   in go (label : path) (n + 1) w' ks
                _ -> case calm sc w of
                  (label, w') : _ -> go (label : path) (n + 1) (normal w') []
                  []
                    | quiet, Just why <- atRest sc w -> Left (why, reverse path)
                    | otherwise -> Right ()

-------------------------------------------------------------------------------
-- The worlds
-------------------------------------------------------------------------------

world :: String -> M.Chain -> Map H [Coin] -> [Act] -> [(Disturbance, Int)] -> Scenario
world name c txs script ds =
  Scenario
    { name,
      chain = c,
      config = cfg c 8 4,
      txs,
      script,
      stuck = Set.empty,
      -- every world has a move that holds the pool, among its orders
      disturbances = Map.insertWith (\_ old -> old) Held 1 (Map.fromList ds),
      limit = 400000
    }

cfg :: M.Chain -> Int -> Int -> M.Config
cfg c r b = either (const (M.defaultConfig c)) id (M.config c r b)

-- | 1 and 3 spend the same coin; 2 spends from 1.
pair :: Map H [Coin]
pair = Map.fromList [(1, [(0, 0)]), (2, [(1, 0)]), (3, [(0, 0)])]

-- | 1, then 2 from 1, then 3 from 2.
line3 :: Map H [Coin]
line3 = Map.fromList [(1, [(0, 0)]), (2, [(1, 0)]), (3, [(2, 0)])]

-- | The small worlds, each on both chains where it means something on
-- both.
scenarios :: [Scenario]
scenarios =
  concat
    [ both "a transaction that comes and is evicted" pair [Accept 1, Evict 1] [(Lose, 1), (Cut, 1)],
      both "a chain of two and a block" pair [Accept 1, Accept 2, Mine [1]] [(Lose, 1), (RpcFails, 1)],
      -- a reading out while the node mines: it lists the mempool after
      -- the block, before the store takes it
      both "a reading in flight while the node mines" pair [Accept 1, Mine [1], Accept 3] [],
      both
        "a chain of two, a block, and the store restarting"
        pair
        [Accept 1, Accept 2, Mine [1]]
        [(StoreRestarts, 1)],
      -- on Bitcoin Cash Node, which announces every transaction of a
      -- block, a move that holds the pool takes these two past the limit:
      -- its races are gone through in the world after them, and in the
      -- larger worlds of 'apart'
      byChain "a block taken back" pair [Accept 1, Mine [1], Accept 2, Reorg Nothing] [(Cut, 1)],
      byChain "a block replaced by one that conflicts" pair [Accept 1, Accept 2, Mine [1], Reorg (Just [3])] [],
      -- a payment and its child around the block that confirms the
      -- payment: offered after the store took that block (the store
      -- lags the node's mempool), and offered again by the node once it
      -- took the block back while the store still holds it (the store
      -- leads the node's chain)
      byChain
        "a payment and its child around the block of the payment"
        pair
        [Accept 1, Accept 2, Mine [1], Reorg Nothing]
        [],
      [ (world ("a payment that the node does not take back, " <> label c) c pair [Accept 1, Mine [1], Reorg (Just [])] [])
          {stuck = Set.singleton 1}
      | c <- [M.BitcoinCore, M.BitcoinCashNode]
      ],
      -- the store reads its pool while its tip moves through the
      -- reorganisation; the node would take the payment if given it,
      -- as Bitcoin Cash Node took one whose coinbase was mature again
      [ ( world
            ("a payment that the node does not take back, read while the tip moves, " <> label c)
            c
            pair
            [Accept 1, Mine [1], Reorg (Just [])]
            [(TipMoves, 1)]
        )
          {stuck = Set.singleton 1}
      | c <- [M.BitcoinCore, M.BitcoinCashNode]
      ],
      both "a node that crashes" pair [Accept 1, Accept 2, Crash, Start] [(RpcFails, 1)],
      both
        "a node that crashes, and a store that restarts"
        pair
        [Accept 1, Accept 2, Crash, Start]
        [(StoreRestarts, 1)],
      both "a clean stop, then a crash" pair [Accept 1, Stop, Start, Accept 2, Crash, Start] [],
      both "Redis emptied" pair [Accept 1, Accept 2, Expire 1] [(RedisLost, 1), (StoreRestarts, 1)],
      both "a block of what the node never had" pair [Mine [1], Accept 2] [(Lose, 1)],
      both "a pool that loses a parent, then a child and a block" pair [Accept 1, Accept 2, Mine []] [(Dropped, 1)],
      [ (world "room for one id, Bitcoin Core" M.BitcoinCore line3 [Accept 1, Accept 2, Accept 3] [(Lose, 1)])
          {config = cfg M.BitcoinCore 1 1},
        (world "room for one id, Bitcoin Cash Node" M.BitcoinCashNode line3 [Accept 1, Accept 2, Accept 3] [(Lose, 1)])
          {config = cfg M.BitcoinCashNode 1 1},
        world "a replacement, Bitcoin Core" M.BitcoinCore pair [Accept 1, Accept 2, Accept 3] [(Lose, 1), (Cut, 1)],
        world
          "a replacement and a crash, Bitcoin Core"
          M.BitcoinCore
          pair
          [Accept 1, Accept 2, Accept 3, Crash, Start]
          [],
        world
          "an eviction seen at the next block, Bitcoin Cash Node"
          M.BitcoinCashNode
          line3
          [Accept 1, Accept 2, Evict 2, Mine []]
          [(Lose, 1)]
      ]
    ]
  where
    both n txs s ds = [world (n <> ", " <> label c) c txs s ds | c <- [M.BitcoinCore, M.BitcoinCashNode]]
    byChain n txs s ds =
      [ world (n <> ", " <> label c) c txs s (ds <> [(Held, 0) | c == M.BitcoinCashNode])
      | c <- [M.BitcoinCore, M.BitcoinCashNode]
      ]
    label = \case
      M.BitcoinCore -> "Bitcoin Core"
      M.BitcoinCashNode -> "Bitcoin Cash Node"

-- | The transactions of the larger worlds: 1 and 3 spend the same coin,
-- 2 spends from 1, 4 from 2 and a coin that 5 spends too.
five :: Map H [Coin]
five = Map.fromList [(1, [(0, 0)]), (2, [(1, 0)]), (3, [(0, 0)]), (4, [(2, 0), (0, 1)]), (5, [(0, 1)])]

-- | A larger world, for runs drawn at random ('wander'), with a script
-- that the runs replace: five transactions, every kind of act, and every
-- disturbance.
longer :: M.Chain -> Scenario
longer c =
  ( world
      ("a longer world, " <> show c)
      c
      five
      [Accept 1, Accept 2, Accept 4, Mine [1], Accept 3, Evict 4, Accept 5, Reorg (Just [3]), Crash, Start, Mine [5]]
      [(d, 1) | d <- [minBound .. maxBound]]
  )
    {limit = 20000000}

-- | Larger worlds gone through whole by @scripts\/check-mirror.sh longer@,
-- in minutes, apart from the test suite: scripts of five to seven acts
-- among five transactions, on each node.
apart :: [Scenario]
apart =
  concat
    [ [ (world ("blocks and a reorganisation among five, " <> show c) c five (traffic c) (lossy c <> [(Held, 0)]))
          {limit = 6000000}
      | c <- [minBound .. maxBound]
      ],
      [ (world ("a crash among five, " <> show c) c five crash [(StoreRestarts, 1), (RedisLost, 1), (Held, 0)])
          {limit = 6000000}
      | c <- [minBound .. maxBound]
      ],
      -- a move that holds the pool takes the two worlds above past
      -- millions of states: its races among five are gone through here
      [ (world ("a reorganisation among five, with a move that holds the pool, " <> show c) c five (holding c) [])
          {limit = 6000000, stuck = Set.singleton 2}
      | c <- [minBound .. maxBound]
      ]
    ]
  where
    holding = \case
      M.BitcoinCore -> [Accept 1, Accept 2, Accept 4, Mine [1, 2], Reorg (Just [3])]
      M.BitcoinCashNode -> [Accept 1, Accept 2, Mine [1, 2], Reorg (Just [3])]
    traffic = \case
      M.BitcoinCore -> [Accept 1, Accept 2, Accept 4, Mine [1], Evict 4, Reorg (Just [3]), Accept 5]
      M.BitcoinCashNode -> [Accept 1, Accept 2, Mine [1], Evict 2, Reorg (Just [3])]
    crash = [Accept 1, Accept 2, Accept 5, Crash, Start, Accept 4, Mine [5]]
    -- Bitcoin Cash Node announces every transaction of a block, and its
    -- worlds are larger: a cut on top of the loss, or the script of Bitcoin
    -- Core, takes it past six million states
    lossy = \case
      M.BitcoinCore -> [(Lose, 1), (Cut, 1)]
      M.BitcoinCashNode -> [(Lose, 1)]

-------------------------------------------------------------------------------
-- Unceasing traffic
-------------------------------------------------------------------------------

-- | What a run of 'unceasing' saw, each as the round in which it first
-- happened, if it did.
data Traffic = Traffic
  { -- | a reading that the machine took
    landed :: !(Maybe Int),
    -- | the machine said that it is in sync ('M.isSynced')
    synced :: !(Maybe Int),
    -- | the machine said so no longer, after it had
    fell :: !(Maybe Int),
    -- | an instant with nothing on its way ('M.isQuiet'): when the rule
    -- that the machine replaced said that it was in sync
    quiet :: !(Maybe Int),
    -- | what went wrong, as 'explore' checks it, with the round
    broken :: !(Maybe (Int, String))
  }
  deriving (Eq, Show)

-- | A store that starts while its node takes transactions, and a node
-- that takes one more at every round, for ever: two chains of payments,
-- each spending the change of the one before, as a busy wallet makes
-- them. The node has a few before the store subscribes.
--
-- Every round is the same: the node takes a transaction, carries out the
-- oldest request, the store hears every message, and then the oldest
-- answer. So the store hears of a new transaction before the answer of
-- the fetch that was out when it came, and once transactions come, a
-- fetch is out at every instant. No step is drawn: the run is one order
-- of events, the busiest that the world has, for so many rounds.
unceasing :: M.Chain -> Int -> Traffic
unceasing c rounds = go 1 False (subscribed (foldl (\w h -> actN sc (Accept h) w) (initial sc) [1 .. early]))
  where
    early = 6
    sc =
      (world ("unceasing traffic, " <> show c) c chains [] [])
        {config = cfg c 64 4}
    chains = Map.fromList [(h, if h <= 2 then [(0, h)] else [(h - 2, 0)]) | h <- [1 .. early + rounds + 1]]
    subscribed w = feed sc M.Linked w {linked = True}
    none = Traffic {landed = Nothing, synced = Nothing, fell = Nothing, quiet = Nothing, broken = Nothing}
    go n was w
      | n > rounds = none
      | otherwise =
          let (w', seen, states) = oneRound n w
              says = map (M.isSynced . (.store.mirror)) states
              -- said so before this round or in it, and not after
              lapsed = or (zipWith (\a b -> a && not b) (was : says) says)
              rest = go (n + 1) (last (was : says)) w'
           in seen
                { landed = maybe rest.landed Just seen.landed,
                  synced = maybe rest.synced Just seen.synced,
                  fell = if lapsed then Just n else rest.fell,
                  quiet = maybe rest.quiet Just seen.quiet,
                  broken = maybe rest.broken Just seen.broken
                }
    -- one round, with what was seen after each of its steps, and the
    -- states after them
    oneRound n w0 =
      let w1 = actN sc (Accept (early + n)) w0
          w2 = case viewl w1.requests of
            (r, u) :< rest ->
              let (w', a) = carryOut sc r w1 {requests = rest}
               in w' {answers = w'.answers |> (a, u)}
            EmptyL -> w1
          hears = take (Seq.length w2.msgs + 1) (iterate hearOne w2)
          w3 = last hears
          (w4, took) = case viewl w3.answers of
            (a, u) :< rest ->
              let took' = case a of
                    AListed r _ _ _ _ -> fmap fst (M.reading w3.store.mirror) == Just r
                    _ -> False
               in (deliver sc a u w3 {answers = rest}, took')
            EmptyL -> (w3, False)
          states = map normal ([w1, w2] <> hears <> [w4])
          at p = if any p states then Just n else Nothing
       in ( w4,
            none
              { landed = if took then Just n else Nothing,
                synced = at (M.isSynced . (.store.mirror)),
                quiet = at (M.isQuiet . (.store.mirror)),
                broken = case [why | Just why <- map (safe sc) states] of
                  why : _ -> Just (n, why)
                  [] -> Nothing
              },
            states
          )
    hearOne w = case viewl w.msgs of
      Msg h :< rest ->
        let k = if w.heard then M.Unbroken else M.First
         in feed sc (M.Heard k h) w {msgs = rest, heard = True}
      EmptyL -> w
