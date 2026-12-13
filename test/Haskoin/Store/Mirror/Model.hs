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
-- that answers in order, and a store with a pool in Redis, and taken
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
-- * __The store__ follows the node's chain, and its pool does what the
--   fleet's pool does. A block takes out what it confirms and, with what
--   spends from them, what it conflicts with. A move that takes blocks
--   back, alone or with blocks of the node's new branch, takes out, with
--   all that spends from it, what spends a transaction of the abandoned
--   blocks that no new block confirms, and keeps the rest of the pool
--   (@changeOfWay@ of "Haskoin.Store.Fleet.Member"); the reading that the
--   move owes puts back what the node took back. A move after a fork may
--   stop at the fork or at any block of the new branch, as the keeper's
--   database takes them one at a time. An offer is taken only if what it
--   spends is in the pool or confirmed and nothing of the pool spends it
--   too. The pool is emptied only when it starts again, and at a move over
--   a way that the keeper cannot work out ('WayUnknown'), as the fleet's
--   pool empties it; nothing else keeps it.
--
-- = What is checked
--
-- In every state: the machine takes out as lacking in the node nothing
-- that the node had confirmed when it listed its mempool. And the machine
-- never says that it is in sync ('M.isSynced') while the
-- pool lacks a transaction that its last reading named: one that the node
-- listed, that the pool lacked, and that the node has had ever since it
-- listed it ('named' of t'World').
--
-- In every state where nothing but a disturbance can happen (the script
-- is done, every message delivered, every request answered, the store at
-- the node's tip): on Bitcoin Core, the store's pool __is__ the node's
-- mempool, after a crash of the node too, which loses it; on Bitcoin Cash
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
import Data.List (intercalate)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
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
  | -- | the pool starts again ('Haskoin.Store.Fleet.Redis.fleetRestart'),
    -- emptied
    PoolRestarts
  | -- | the pool loses a transaction, with what spends from it, and
    -- nothing tells the store, as when its keys are deleted from Redis.
    -- Only a transaction of which the node takes a
    -- child later in the script: a loss that nothing ever touches again
    -- is not seen on Bitcoin Core, by design
    Dropped
  | -- | the store cannot read its own side of a reading, because its tip
    -- moves while it reads the pool (v'Haskoin.Store.Fleet.Redis.TipMoved'
    -- in the runner): only when a move is due, which comes after it
    TipMoves
  | -- | a move that is due is made over a way that the keeper cannot work
    -- out, which empties the pool ('emptyingS'): a keeper that lacks the
    -- old tip, as one that takes the keeping from a store on another
    -- branch, or a way longer than a store goes through
    WayUnknown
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

-- | A move of the store's tip, decided and not carried out yet: to take
-- the node's next block, or to leave so many of its own last blocks, which
-- the node's chain no longer has, for these blocks of the node's chain
-- above the fork, none or some or all of them.
data Pending = PForward ![H] | PWay !Int ![[H]]
  deriving (Eq, Ord, Show)

data Store = Store
  { -- | the blocks that it took above the start, oldest first
    taken :: ![[H]],
    -- | the pool in Redis
    pooled :: !(Set H),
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
    -- in a block when it listed its mempool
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
    -- the closure holds whatever the order of the list: after a block is
    -- taken back, a parent comes back into the mempool after a child that
    -- stayed, and no node keeps a child without its parent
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
-- replaced if the node may replace; on Bitcoin Cash Node, or when taken
-- back from a block or from @mempool.dat@, a conflict is refused. Gives the
-- world after, and whether the transaction is in the mempool.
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
  Crash -> down (leftN w.node.pool w) {node = w.node {up = False, pool = []}}
  Stop -> down (leftN w.node.pool w) {node = w.node {up = False, saved = w.node.pool, pool = []}}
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

-------------------------------------------------------------------------------
-- The store
-------------------------------------------------------------------------------

confirmedS :: Store -> Set H
confirmedS s = Set.fromList (concat s.taken)

-- | An offer to the pool, as the fleet's pool judges it.
offerS :: Scenario -> H -> Store -> (Store, M.Verdict)
offerS sc h s
  | Set.member h conf = (s, M.InBlock)
  | Set.member h s.pooled = (s, M.Taken)
  | otherwise =
      let poolCoins = spentBy sc (Set.toList s.pooled)
          ok =
            canJoin sc conf (spentBy sc (concat s.taken)) s.pooled h
              && not (any (`Set.member` poolCoins) (coinsOf sc h))
       in if ok then (s {pooled = Set.insert h s.pooled}, M.Taken) else (s, M.NotTaken)
  where
    conf = confirmedS s

-- | Take transactions out of the pool, with what spends from them: as
-- the mirror does, or as the pool loses them without a word ('Dropped').
removeS :: Scenario -> [H] -> Store -> Store
removeS sc roots s =
  s {pooled = Set.difference s.pooled (Set.fromList (descendants sc roots (Set.toList s.pooled)))}

-- | The moves of the tip that the store may make: to take the node's next
-- block, or, when its chain left the node's, to go back to the fork and up
-- the node's chain to any of its blocks above it, the fork itself
-- included. The keeper moves the fleet's tip to the newest block of its
-- own database, which takes the node's blocks one at a time after it went
-- back to the fork: the move can stop anywhere on that way.
nextMoves :: World -> [Pending]
nextMoves w
  | not w.node.up || s.taken == nb = []
  | fork == length s.taken = case drop fork nb of
      b : _ -> [PForward b]
      [] -> []
  | otherwise = [PWay (length s.taken - fork) (take k above) | k <- [0 .. length above]]
  where
    s = w.store
    nb = w.node.blocks
    fork = length (takeWhile id (zipWith (==) s.taken nb))
    above = drop fork nb

-- | Carry a move out, as the fleet's pool does it over a way that the
-- keeper works out (@changeOfWay@ of "Haskoin.Store.Fleet.Member"). What
-- the new blocks confirm leaves quietly. What spends an output that they
-- spend, or an output of a transaction of the abandoned blocks that they
-- do not confirm, leaves with all that spends from it. The rest of the
-- pool stays. The machine hears a move that abandons blocks as 'M.Back',
-- and the reading that it owes puts back what the node took back.
moveS :: Scenario -> Pending -> Store -> (Store, M.Move)
moveS sc p s =
  let (kept, abandoned, added, mv) = case p of
        PForward b -> (s.taken, [], [b], M.Forward)
        PWay n bs ->
          let (here, gone) = splitAt (length s.taken - n) s.taken
           in (here, concat gone, bs, M.Back)
      new = concat added
      s1 = s {taken = kept <> added, pooled = foldr Set.delete s.pooled new}
      coins = spentBy sc new
      unconfirmed = Set.difference (Set.fromList abandoned) (Set.fromList new)
      dying (c@(q, _)) = Set.member c coins || Set.member q unconfirmed
      roots = [h | h <- Set.toList s1.pooled, any dying (coinsOf sc h)]
   in (removeS sc roots s1, mv)

-- | Carry a move out over a way that the keeper cannot work out: it does
-- not have the old tip, the blocks between do not connect in its
-- database, or the way is longer than a store goes through
-- (@NotKnowing@ and @TooLong@ of "Haskoin.Store.Fleet.Pool.Decide"). The
-- pool is emptied, and the machine hears a move back, which owes the
-- reading that fills it again.
emptyingS :: Scenario -> Pending -> Store -> Store
emptyingS sc p s = (fst (moveS sc p s)) {pooled = Set.empty}

-- | Withdraw transactions from the pool, with what spends from them, as
-- the keeper does: what left beyond them, parents first, as the
-- withdrawal answers it.
withdrawS :: Scenario -> [H] -> Store -> (Store, [H])
withdrawS sc roots s =
  let s' = removeS sc roots s
      left = Set.difference s.pooled s'.pooled
      inOrder = topological sc (Set.toList s.pooled)
   in (s', [h | h <- inOrder, Set.member h left, h `notElem` roots])

-------------------------------------------------------------------------------
-- The machine in the world
-------------------------------------------------------------------------------

-- | Give the machine an input and carry out what it says: changes to the
-- pool at once, with the pool's verdict given back at once, and requests
-- to the RPC's line.
feed :: Scenario -> M.Input H H -> World -> World
feed sc input w =
  let (m', outs) = M.step input w.store.mirror
   in carry sc w {store = w.store {mirror = m'}} outs

-- | Carry out outputs in their order. The keeper makes its writes one
-- after the other: a put or a removal of the mirror is before a move of
-- the tip or after it, never during it, and nothing refuses it. A put
-- touches what the pool lost of it and of what it spends from. The
-- removals that follow one another are one withdrawal, as the runner
-- makes them, and what left beyond them is told to the machine at once.
carry :: Scenario -> World -> [M.Output H H] -> World
carry sc w0 = \case
  [] -> w0
  outs@(M.Remove _ _ : _) ->
    let roots = [h | M.Remove h _ <- takeWhile isRemove outs]
        (s, dragged) = withdrawS sc roots w0.store
     in carry sc (feed sc (M.Dragged dragged) w0 {store = s}) (dropWhile isRemove outs)
  o : rest -> carry sc (one o) rest
  where
    isRemove = \case
      M.Remove _ _ -> True
      _ -> False
    one = \case
      M.Ask r -> w0 {requests = w0.requests |> (r, Set.empty)}
      M.Add h _ ->
        let w = touch h
            (s, v) = offerS sc h w.store
         in feed sc (M.Offered h v) w {store = s}
      M.Remove {} -> error "a removal is carried out with those that follow it, above"
      M.Resubscribe -> w0 {linked = False, msgs = Seq.empty, lost = False, heard = False}
    touch h = w0 {untouched = Set.difference w0.untouched (Set.insert h (ancestors sc h))}

-- | Give the requests of the world numbers from 0, in their order: two
-- states that differ only in those are one.
normal :: World -> World
normal w =
  let reqs =
        Set.toList . Set.fromList $
          M.outstanding w.store.mirror
            <> map (reqOf . fst) (toList w.requests)
            <> map (answerReq . fst) (toList w.answers)
      table = Map.fromList (zip reqs (map M.Req [0 ..]))
      re r = Map.findWithDefault r r table
      s = w.store
   in w
        { -- what the node let go is taken in, whether it comes back or not
          named = Set.intersection w.named (Set.fromList w.node.pool),
          store =
            s
              { mirror = M.renumber re (M.Req (fromIntegral (length reqs))) s.mirror
              },
          requests = fmap (\(r, u) -> (reRequest re r, u)) w.requests,
          answers = fmap (\(a, u) -> (reAnswer re a, u)) w.answers
        }

answerReq :: Answer -> M.Req
answerReq = \case
  AListed r _ _ _ _ -> r
  AFetched r _ -> r
  AFailed r -> r

reRequest :: (M.Req -> M.Req) -> M.Request H -> M.Request H
reRequest f = \case
  M.ReadPool r -> M.ReadPool (f r)
  M.Fetch r ids -> M.Fetch (f r) ids

reAnswer :: (M.Req -> M.Req) -> Answer -> Answer
reAnswer f = \case
  AListed r ids s b gone -> AListed (f r) ids s b gone
  AFetched r got -> AFetched (f r) got
  AFailed r -> AFailed (f r)

initial :: Scenario -> World
initial sc =
  World
    { node = Node {up = True, blocks = [], pool = [], sequenceNo = 1, saved = []},
      store = Store {taken = [], pooled = Set.empty, mirror = M.start sc.config},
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
      named = Set.empty,
      dropped = Set.empty,
      untouched = Set.empty,
      fault = Nothing
    }

-- | The steps that go well: those of 'going', and a move of the store's
-- tip, in one step: the keeper makes it one write, between two of the
-- mirror ('Haskoin.Store.Fleet.Member.memberWriting'). The move is told
-- to the machine once it is complete.
calm :: Scenario -> World -> [(String, World)]
calm sc w = going sc w <> map moved (nextMoves w)
  where
    moved p =
      let (s, mv) = moveS sc p w.store
       in ( "store moves " <> show mv <> " (" <> show p <> ")",
            feed sc (M.StoreMoved mv) w {store = s, sinceMove = Set.empty}
          )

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
        Msg h :< rest
          | w.linked ->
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
        M.owesAtMove w.store.mirror,
        Seq.null w.msgs,
        Seq.null w.requests,
        Seq.null w.answers,
        w.store.taken == w.node.blocks,
        w.node.up,
        w.linked
      ]
    ]

-- | An answer reaches the machine. The store's side of a reading is read
-- now; a reading that the machine takes resets what is unseen.
deliver :: Scenario -> Answer -> Set H -> World -> World
deliver sc a u w = case a of
  AListed r ids s chain gone ->
    let taken = M.reading w.store.mirror == Just r
        -- a sweep takes out what the node let go silently, on the tip,
        -- and names nothing
        sweep = taken && M.sweeping w.store.mirror
        -- what the node listed and has had ever since: one that left and
        -- came back is a new arrival, which the store hears of after the
        -- reading, and fetches as it comes
        lacked =
          Set.fromList
            [ h
            | h <- ids,
              Set.notMember h gone,
              Set.notMember h w.store.pooled,
              Set.notMember h (confirmedS w.store)
            ]
        -- a reading taken lists what the pool lost too, and touches it
        w'
          | sweep = if chain == w.store.taken then w {unseen = u} else w
          | taken = w {unseen = u, named = lacked, untouched = Set.empty}
          | otherwise = w
        -- as the runner: the node's chain when it listed, against the
        -- store's tip that the machine was last told of
        listing = M.Listing ids s (Set.toList w.store.pooled) (chain == w.store.taken)
        input = M.Listed r listing
        confirmed = Set.fromList (concat chain)
        said = snd (M.step input w'.store.mirror)
        wrong =
          [ h
          | M.Remove h M.NotInNode <- said,
            Set.member h confirmed
          ]
        w'' = case wrong of
          [] -> w'
          _ ->
            w'
              { fault =
                  Just
                    ( "the machine takes out "
                        <> show wrong
                        <> " as lacking in the node, which had confirmed them when it listed its mempool"
                    )
              }
     in feed sc input w''
  AFetched r got -> feed sc (M.Fetched r got) w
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
                  (spend d w {linked = False, msgs = Seq.empty, lost = False, heard = False})
              )
            | w.linked
            ]
          RpcFails -> case viewl w.requests of
            (r, u) :< rest ->
              [ ( "request fails",
                  spend d w {requests = rest, answers = w.answers |> (AFailed (reqOf r), u)}
                )
              ]
            EmptyL -> []
          StoreRestarts ->
            [ ( "store restarts",
                spend
                  d
                  w
                    { store = w.store {mirror = M.start sc.config},
                      linked = False,
                      msgs = Seq.empty,
                      lost = False,
                      heard = False,
                      requests = Seq.empty,
                      answers = Seq.empty
                    }
              )
            ]
          PoolRestarts ->
            [ ( "the pool starts again",
                feed
                  sc
                  M.PoolLost
                  (spend d w {store = w.store {pooled = Set.empty}})
              )
            | not (Set.null w.store.pooled)
            ]
          Dropped ->
            [ ( "the pool loses " <> show h,
                spend
                  d
                  w
                    { store = removeS sc [h] w.store,
                      dropped = Set.union w.dropped (lostWith h),
                      untouched = Set.union w.untouched (lostWith h)
                    }
              )
            | h <- Set.toList w.store.pooled,
              any (\c -> h `elem` parentsOf sc c) [c | Accept c <- w.todo]
            ]
            where
              lostWith h = Set.fromList (descendants sc [h] (Set.toList w.store.pooled))
          TipMoves -> case viewl w.answers of
            (AListed r _ _ _ _, _) :< rest
              | not (null (nextMoves w)) ->
                  [ ( "the store's tip moves while it reads its pool",
                      feed sc (M.Unread r) (spend d w {answers = rest})
                    )
                  ]
            _ -> []
          WayUnknown ->
            [ ( "the store moves (" <> show p <> ") over a way that it cannot work out, emptying the pool",
                feed sc (M.StoreMoved M.Back) (spend d w {store = emptyingS sc p w.store, sinceMove = Set.empty})
              )
            | p <- nextMoves w
            ]

-------------------------------------------------------------------------------
-- The checks
-------------------------------------------------------------------------------

-- | What must hold in every state.
safe :: Scenario -> World -> Maybe String
safe _ w
  | Just why <- w.fault = Just why
  | Just why <- countsOff w.store.mirror = Just why
  | M.isSynced w.store.mirror,
    not (null missing) =
      Just ("the machine says that it is in sync while the pool lacks " <> show missing <> " of the last reading")
  | otherwise = Nothing
  where
    missing =
      [ h
      | h <- Set.toList w.named,
        Set.notMember h w.store.pooled,
        Set.notMember h w.dropped,
        Set.notMember h (confirmedS w.store)
      ]

-- | @known@ of the health is the number of distinct ids to fetch, in the
-- fetch out or refused, and @held@ is at most @known@.
countsOff :: (Ord i, Show i) => M.Mirror i -> Maybe String
countsOff m
  | known /= Set.size distinct = Just ("known is " <> show known <> ", not " <> show (Set.toList distinct))
  | held > known = Just ("held " <> show held <> " is more than known " <> show known)
  | otherwise = Nothing
  where
    (known, held) = M.counts m
    distinct = Set.fromList (M.wanted m <> maybe [] snd (M.fetching m) <> M.refusedIds m)

-- | What must hold at rest.
atRest :: Scenario -> World -> Maybe String
atRest sc w
  | not w.node.up = Just "the world ends with the node down: a world must end with it up"
  | w.store.taken /= w.node.blocks = Just "at rest with the store away from the node's tip"
  | not (Set.null lacking) = Just ("the store lacks " <> show (Set.toList lacking) <> " of the node's mempool")
  -- dirty with nothing left to happen, it would say for ever that the
  -- pool is not in sync
  | M.isDirty w.store.mirror = Just "at rest and still dirty: it owes a reading that nothing will bring"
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
    -- short of what the pool lost and nothing touched since ('untouched')
    lacking = Set.difference (Set.difference inNode w.store.pooled) w.untouched
    extra = Set.difference w.store.pooled inNode

moves :: Scenario -> World -> ([(String, World)], Bool)
moves sc w =
  let c = calm sc w
      d = disturbed sc w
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
                k : ks
                  | not (null next) ->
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
      config = cfg c 4,
      txs,
      script,
      stuck = Set.empty,
      disturbances = Map.fromList ds,
      limit = 400000
    }

-- | A machine that fetches so many ids at most.
cfg :: M.Chain -> Int -> M.Config
cfg c b = either error id (M.config c b)

-- | 1 and 3 spend the same coin; 2 spends from 1.
pair :: Map H [Coin]
pair = Map.fromList [(1, [(0, 0)]), (2, [(1, 0)]), (3, [(0, 0)])]

-- | 1, then 2 from 1, then 3 from 2.
line3 :: Map H [Coin]
line3 = Map.fromList [(1, [(0, 0)]), (2, [(1, 0)]), (3, [(2, 0)])]

-- | 1 and 3 spend the same coin, 2 spends from 1, and 4 spends another
-- coin: a payment that no block taken back touches.
beside :: Map H [Coin]
beside = Map.fromList [(1, [(0, 0)]), (2, [(1, 0)]), (3, [(0, 0)]), (4, [(0, 1)])]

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
      -- the pool keeps across a move back what no abandoned block touches
      -- (4), and loses what spends from a transaction of the abandoned
      -- block that no new block confirms (2), until a reading puts it back
      -- if the node took it back; the move may be over a way that the
      -- keeper cannot work out, which empties the pool
      both
        "a block taken back, beside a payment that it does not touch"
        beside
        [Accept 4, Accept 1, Mine [1], Accept 2, Reorg Nothing]
        [(WayUnknown, 1)],
      -- the node does not take 1 back, which conflicts with the new
      -- branch, and lets 2 go; the store's move stops at the fork, or
      -- goes up the new branch in one
      both
        "a block replaced by one that conflicts, beside a payment"
        beside
        [Accept 4, Accept 1, Accept 2, Mine [1], Reorg (Just [3])]
        [],
      -- the node takes 1 back, and the new branch, an empty block and then
      -- one of 1 again, confirms 1 at its second block: a move up to the
      -- first keeps 2 out until a reading, one over the whole way keeps it
      both
        "a block taken back, then two blocks on another branch"
        pair
        [Accept 1, Mine [1], Accept 2, Reorg (Just []), Mine [1]]
        [],
      -- the new branch confirms 1 again: a move over the whole way keeps
      -- 2, which spends from it; a move that stops at the fork lets 2 go,
      -- and the reading puts it back
      both
        "a block replaced by one that confirms its transaction again"
        beside
        [Accept 1, Accept 4, Mine [1], Accept 2, Reorg (Just [1, 4])]
        [],
      [ ( world
            ("a payment that the node does not take back, " <> label c)
            c
            pair
            [Accept 1, Mine [1], Reorg (Just [])]
            []
        )
          { stuck = Set.singleton 1
          }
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
          { stuck = Set.singleton 1
          }
      | c <- [M.BitcoinCore, M.BitcoinCashNode]
      ],
      -- the node loses its mempool, and the store's pool loses it too
      both "a node that crashes" pair [Accept 1, Accept 2, Crash, Start] [(RpcFails, 1)],
      both "a clean stop, then a crash" pair [Accept 1, Stop, Start, Accept 2, Crash, Start] [],
      both "the pool started again" pair [Accept 1, Accept 2, Expire 1] [(PoolRestarts, 1), (StoreRestarts, 1)],
      both "a block of what the node never had" pair [Mine [1], Accept 2] [(Lose, 1)],
      both "a pool that loses a parent, then a child and a block" pair [Accept 1, Accept 2, Mine []] [(Dropped, 1)],
      -- what leaves the pool takes what spends from it along: the
      -- withdrawal says what that was, and the machine wants it again,
      -- while the node takes the parent and the child back
      both
        "a parent evicted with its child, and both taken back"
        line3
        [Accept 1, Accept 2, Evict 1, Accept 1, Accept 2, Mine []]
        [],
      [ (world "one id a fetch, Bitcoin Core" M.BitcoinCore line3 [Accept 1, Accept 2, Accept 3] [(Lose, 1)])
          { config = cfg M.BitcoinCore 1
          },
        (world "one id a fetch, Bitcoin Cash Node" M.BitcoinCashNode line3 [Accept 1, Accept 2, Accept 3] [(Lose, 1)])
          { config = cfg M.BitcoinCashNode 1
          },
        world "a replacement, Bitcoin Core" M.BitcoinCore pair [Accept 1, Accept 2, Accept 3] [(Lose, 1), (Cut, 1)],
        world
          "an eviction seen at the next block, Bitcoin Cash Node"
          M.BitcoinCashNode
          line3
          [Accept 1, Accept 2, Evict 2, Mine []]
          [(Lose, 1)],
        -- the sweep that a block owes may be carried out after the node
        -- took the next block, which the store has not
        world
          "a sweep made after the next block, Bitcoin Cash Node"
          M.BitcoinCashNode
          line3
          [Accept 1, Accept 2, Mine [], Mine [1]]
          []
      ]
    ]
  where
    both n txs s ds = [world (n <> ", " <> label c) c txs s ds | c <- [M.BitcoinCore, M.BitcoinCashNode]]
    byChain n txs s ds =
      [ world (n <> ", " <> label c) c txs s ds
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
    { limit = 20000000
    }

-- | Larger worlds gone through whole by @scripts\/check-mirror.sh longer@,
-- in minutes, apart from the test suite: scripts of five to seven acts
-- among five transactions, on each node.
apart :: [Scenario]
apart =
  concat
    [ [ (world ("blocks and a reorganisation among five, " <> show c) c five (traffic c) (lossy c))
          { limit = 6000000
          }
      | c <- [minBound .. maxBound]
      ],
      [ ( world
            ("a crash, a restart and the pool started again among five, " <> show c)
            c
            five
            crash
            [(StoreRestarts, 1), (PoolRestarts, 1)]
        )
          { limit = 6000000
          }
      | c <- [minBound .. maxBound]
      ],
      -- a block of two replaced by one that conflicts with the first, and
      -- a node that does not take the second back
      [ ( world
            ("a reorganisation among five, with a payment that the node does not take back, " <> show c)
            c
            five
            (holding c)
            []
        )
          { limit = 6000000,
            stuck = Set.singleton 2
          }
      | c <- [minBound .. maxBound]
      ],
      -- the worlds of 'scenarios' with a payment beside the block taken
      -- back, with one more block on the new branch and a move over a way
      -- that the keeper cannot work out
      [ ( world
            ("a block replaced by one that conflicts, beside a payment, and one more block, " <> show c)
            c
            beside
            [Accept 4, Accept 1, Accept 2, Mine [1], Reorg (Just [3]), Mine [4]]
            [(WayUnknown, 1)]
        )
          { limit = 6000000
          }
      | c <- [minBound .. maxBound]
      ],
      [ ( world
            ("a block taken back beside a payment, then two blocks on another branch, " <> show c)
            c
            beside
            [Accept 1, Accept 4, Mine [1], Accept 2, Reorg (Just []), Mine [4]]
            [(WayUnknown, 1)]
        )
          { limit = 6000000
          }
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
    -- | the machine said that it is no longer in sync, after it had
    fell :: !(Maybe Int),
    -- | an instant with nothing on its way ('M.isQuiet'), which a rule of
    -- sync that waited for it would need, and traffic may never give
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
        { config = cfg c 4
        }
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
                    AListed r _ _ _ _ -> M.reading w3.store.mirror == Just r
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
