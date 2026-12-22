{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Fleet.Pool.Write
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The keeper's writes to the shared mempool, laid out as
-- "Haskoin.Store.Fleet.Pool.Layout" says: what it puts, what it
-- withdraws, what a block confirmed, and the clean-up of what died.
--
-- = One batch, one version, fenced by Redis
--
-- A batch of the keeper is read, planned in Haskell (@plan@), and written
-- in one @MULTI@ with one variadic command for each key, after a @WATCH@
-- of the keeper's tenure and of the counter of versions. Redis carries
-- the batch out only if neither changed since the keeper read them: a
-- keeper that paused past its lease, and the store that took the keeping
-- meanwhile, never both write. Nothing of it is in Lua: there is nothing
-- to decide in Redis, and Redis needs no help to fence a batch.
--
-- The batch takes the next version. A batch that publishes it
-- (@Change@ with @publish@) also makes it the version that readers read,
-- and appends its events to the stream, in the same step. One that does
-- not is written ahead of what readers see, and is published later, as a
-- move of the tip does with what its blocks confirmed
-- ("Haskoin.Store.Fleet.Pool.Decide".@advance@). What was written ahead
-- and never published, as by a move that did not happen or a keeper that
-- stopped half way, is taken back before anything is published again
-- ('discardAhead'): it never shows. The counter never goes back, so a
-- version names one state of the pool, and the word of the tenure of the
-- keeper that made the counter (@pool:epoch@) tells a pool from the one
-- that a Redis that lost its data starts again.
--
-- = Nothing deleted between two blocks
--
-- A transaction that leaves dies: its life gets the version of the batch,
-- and the transaction is listed in @pool:died@ by that version. Its record
-- and postings stay, so that a reader of an older version still sees it.
-- They go in the clean-up ('cleanUp'), once no reader can ask for a
-- version at which the transaction was alive.
--
-- = What changed where
--
-- Each batch that publishes also writes, in the same step, its version for
-- each address and category that a transaction born or dying in it
-- touches (@pool:changed@: those of the new ones from the postings that it
-- writes, those of the others from their records), so that the readers
-- keep a fold of a busy one for as long as nothing changes there
-- ("Haskoin.Store.Fleet.Pool.Layout", "Folds kept once for each change").
-- A batch ahead of the readers writes none: its version begins a tip when
-- it is published, and the readers keep a fold for each tip. The clean-up
-- deletes the fields, and the folds, of what is left with no posting.
module Haskoin.Store.Fleet.Pool.Write
  ( Change (..),
    Fence (..),
    noChange,
    Wrote (..),
    batchSize,
    write,
    writeAll,
    discardAhead,
    cleanUp,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM, void)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Either (rights)
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Functor ((<&>))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Database.Redis (Connection, Redis, RedisResult, Reply (..))
import Database.Redis qualified as R
import Haskoin.Store.Fleet.Pool.Layout
import Haskoin.Store.Fleet.Pool.News (News (..), newsFields, newsKeep)
import Haskoin.Store.Fleet.Pool.News qualified as N
import Haskoin.Store.Fleet.Pool.Types
import Haskoin.Store.Fleet.Script (Script, evalScript, script)

-- | What one batch of the keeper changes in the pool.
data Change = Change
  { -- | transactions of the node's mempool, in the order in which they are
    -- put: one that the pool has is left as it is, and one that spends
    -- what a transaction of the pool spends takes its place, with all that
    -- spends from that one
    put :: ![PoolTx],
    -- | transactions that leave with all that spends from them, each with
    -- an event: what the node let go
    withdraw :: ![ByteString],
    -- | transactions that leave alone and quietly: what a block confirmed,
    -- whose children stay
    confirm :: ![ByteString],
    -- | outputs that a block spent: a transaction of the pool that spends
    -- one leaves with all that spends from it, each with an event
    spent :: ![ByteString],
    -- | whether readers read the batch's version from its step on, with
    -- its events. A batch that does not is ahead of what readers read, and
    -- may not put anything: what it kills is all that a move of the tip
    -- needs, and what it writes is taken back whole if the move does not
    -- happen ('discardAhead')
    publish :: !Bool,
    -- | the fleet tip that the batch was planned at, if it depends on one
    at :: !Fence
  }

-- | What a batch says of the fleet tip that it was planned at.
--
-- A put is planned at a tip: the keeper found what each transaction
-- spends in its view of the database at that block, or in the pool. Put
-- at another tip, it would be wrong there: a child of a transaction of a
-- block that the new tip abandoned, which the chain no longer has, or a
-- rival of what a new block spent. So a batch that puts names its tip,
-- and Redis carries it out only if the fleet tip is still that one, in
-- the same @WATCH@ as the tenure. The keeper makes its puts and its
-- moves one after the other, and notes a move's tip before the move's
-- write ends ("Haskoin.Store.Fleet.Member".@memberWriting@), so the fence
-- is the second guard, and the one that holds whatever path the tip took
-- in Redis: a Redis that lost its data, or a keeper whose turn noted the
-- tip late, and would put a transaction planned at the old tip after the
-- move. A refused batch writes nothing, and the
-- mirror reads the node's mempool again at the move.
data Fence
  = -- | the batch does not depend on the tip: a withdrawal takes out what
    -- the node let go at any tip, and what a move writes ahead is checked
    -- by the move itself ("Haskoin.Store.Fleet.Pool.Decide".@advance@)
    Unfenced
  | -- | planned at this tip, or at none when Redis has no tip
    AtTip !(Maybe ByteString)
  deriving (Eq, Show)

-- | A batch that changes nothing, and publishes. A batch that puts must
-- name its tip ('Fence').
noChange :: Change
noChange = Change {put = [], withdraw = [], confirm = [], spent = [], publish = True, at = Unfenced}

-- | How many transactions one batch names at most, of each kind: small,
-- so that the reads of the stores wait only briefly behind a batch of
-- puts, which costs little more than a large one.
batchSize :: Int
batchSize = 200

-- | What a batch wrote.
data Wrote = Wrote
  { -- | its version, or the last one if it wrote nothing
    version :: !Version,
    -- | the events of what it did, in their order: @t@ and a transaction
    -- that entered, @d@ and one that left unconfirmed. Appended to the
    -- stream already if the batch published.
    events :: ![(ByteString, ByteString)],
    -- | the transactions to put that it did not get to, for the next
    -- batch: a transaction that would be born and die in one batch ends
    -- it (@plan@)
    rest :: ![PoolTx]
  }
  deriving (Eq, Show)

-- | Write a batch under the keeper's tenure, given the size of a
-- transaction id: what it wrote, or 'Nothing' when the tenure is not the
-- keeper's in Redis, another keeper wrote meanwhile, or the fleet tip is
-- not the one that the batch was planned at ('Fence'), and nothing was
-- written.
--
-- A batch that publishes first takes back what was written ahead and not
-- published ('discardAhead'), so that it does not publish it with its own.
write :: Connection -> Names -> Int -> Tenure -> Change -> IO (Maybe Wrote)
write conn n tsize t change
  | not change.publish && not (null change.put) = throwIO (userError "A batch ahead of the readers may not put")
  | change.at == Unfenced && not (null change.put) = throwIO (userError "A batch that puts names its tip")
  | otherwise = do
      clear <- if change.publish then discardAhead conn n t else return True
      if not clear then return Nothing else R.runRedis conn batch
  where
    fenced = case change.at of
      Unfenced -> []
      AtTip _ -> [n.tip]
    -- the tip in Redis, if the batch named one, is the one it was planned at
    atTip = \case
      [] -> change.at == Unfenced
      [tip] -> change.at == AtTip tip
      _ -> False
    batch = do
      cmdOk (["WATCH", n.tenure, n.ver, n.newsCount] <> fenced)
      cmd (["MGET", n.tenure, n.ver, n.newsCount, n.epoch] <> fenced) >>= \case
        ten : ver : told : epoch : tip
          | ten == Just t.word,
            atTip tip -> do
              last' <- versionOf ver
              told' <- versionOf told
              let v = last' + 1
              known <- learn n tsize change
              let p = plan known change
                  wrote = Wrote {version = v, events = p.events, rest = p.rest}
              if null p.born && null p.died
                then do
                  cmdOk ["UNWATCH"]
                  return (Just wrote {version = last', events = []})
                else do
                  -- what those that die in a published batch touched, from
                  -- their records; a batch ahead of the readers marks nothing,
                  -- as its version becomes the start of a tip when it is
                  -- published ("Haskoin.Store.Fleet.Pool.Layout")
                  dying <- if change.publish then recordsOf n (map fst p.died) else return []
                  let others = concatMap changedFields ([tx | (tx, False) <- p.born] <> dying)
                  let news = News {number = told' + 1, word = fromMaybe t.word epoch, told = N.Published v}
                  transaction (writes n t v known p others change.publish news) <&> \case
                    True -> Just wrote
                    False -> Nothing
        _ -> Nothing <$ cmdOk ["UNWATCH"]

-- | Write a change in batches of 'batchSize' of each kind, in the order of
-- @plan@: what was confirmed, what blocks spent, what is withdrawn, and
-- the puts, each batch put again from its rest. What it wrote: the last
-- version and every event, or 'Nothing' as soon as a batch finds that the
-- tenure is not the keeper's.
writeAll :: Connection -> Names -> Int -> Tenure -> Change -> IO (Maybe Wrote)
writeAll conn n tsize t change = go [] Nothing (if null batches then [none] else batches)
  where
    -- a change of nothing still answers the version, and publishes it if
    -- it is to
    none = noChange {publish = change.publish, at = change.at}
    batches =
      [noChange {confirm = c, publish = change.publish, at = change.at} | c <- pieces batchSize change.confirm]
        <> [noChange {spent = o, publish = change.publish, at = change.at} | o <- pieces batchSize change.spent]
        <> [noChange {withdraw = w, publish = change.publish, at = change.at} | w <- pieces batchSize change.withdraw]
        <> [noChange {put = p, publish = change.publish, at = change.at} | p <- pieces batchSize change.put]
    go events (Just version) [] = return (Just Wrote {version, events, rest = []})
    -- there is always a batch, if only of nothing
    go _ Nothing [] = throwIO (userError "writeAll: no batch was written")
    go events _ (b : more) =
      write conn n tsize t b >>= \case
        Nothing -> return Nothing
        Just w ->
          let rest = noChange {put = w.rest, publish = change.publish, at = change.at}
              more' = if null w.rest then more else rest : more
           in go (events <> w.events) (Just w.version) more'

-- | Take back what was written ahead of the version that readers read
-- and never published, under the keeper's tenure: whether the tenure was
-- the keeper's. Only deaths are ever written ahead (@Change@): each
-- transaction that died above the published version loses those deaths
-- from its life, and is listed in @pool:died@ by the death it has left,
-- or not at all. The counter stays where it is: a version that was taken
-- back is never used again.
discardAhead :: Connection -> Names -> Tenure -> IO Bool
discardAhead conn n t = R.runRedis conn $ do
  cmdOk ["WATCH", n.tenure, n.ver, n.newsCount]
  cmd ["MGET", n.tenure, n.ver, n.published, n.newsCount, n.epoch] >>= \case
    [ten, ver, pub, told, epoch] | ten == Just t.word -> do
      v <- versionOf ver
      p <- versionOf pub
      told' <- versionOf told
      if v <= p
        then True <$ cmdOk ["UNWATCH"]
        else do
          ahead <- cmd ["ZRANGEBYSCORE", n.died, "(" <> num p, "+inf"]
          lives <- livesOf n ahead
          let kept = [(x, filter (<= p) (Map.findWithDefault [] x lives)) | x <- ahead]
          transaction
            ( concat
                [ variadic ["HSET", n.life] (concat [[x, lifeText l] | (x, l) <- kept]),
                  variadic ["ZREM", n.died] [x | (x, l) <- kept, maybe True fst (lifeEnd l)],
                  variadic ["ZADD", n.died] (concat [[num d, x] | (x, l) <- kept, Just (False, d) <- [lifeEnd l]]),
                  -- what is published is everything up to the counter now
                  [["SET", n.published, num v]],
                  tell n News {number = told' + 1, word = fromMaybe t.word epoch, told = N.Published v}
                ]
            )
    _ -> False <$ cmdOk ["UNWATCH"]

-------------------------------------------------------------------------------
-- Reading what a batch needs
-------------------------------------------------------------------------------

-- | What Redis said that a batch needs: the lives of the transactions that
-- it names and of all that it may kill, which transactions spend each
-- output that a transaction put spends or that a block spent, and the
-- transactions in the pool that spend from each that may die.
data Known = Known
  { lives :: !(Map ByteString Life),
    spentBy :: !(Map ByteString [ByteString]),
    kids :: !(Map ByteString [ByteString])
  }

-- | Ask Redis what a batch needs, a round trip for each generation of
-- descendants of what it kills.
learn :: Names -> Int -> Change -> Redis Known
learn n tsize change = do
  first <- livesOf n (map (.txid) change.put <> change.withdraw <> change.confirm)
  let fresh = [tx | tx <- change.put, not (now first tx.txid)]
      inputs = distinct (concatMap (.inputs) fresh <> change.spent)
  spending <- spendersOf n tsize inputs
  second <- livesOf n (concat (Map.elems spending))
  let lives0 = first <> second
      roots = [s | ss <- Map.elems spending, s <- ss, now lives0 s] <> filter (now lives0) change.withdraw
  (kids, lives) <- descend Map.empty lives0 (distinct roots)
  return Known {lives, spentBy = spending, kids}
  where
    descend kids lives [] = return (kids, lives)
    -- the spenders of an output and of every output of a transaction are
    -- both found by the start of their members
    descend kids lives frontier = do
      found <- spendersOf n tsize frontier
      more <- livesOf n (concat (Map.elems found))
      let lives' = lives <> more
          children = Map.map (filter (now lives')) found
          next = [c | cs <- Map.elems children, c <- cs, not (Map.member c kids)]
      descend (kids <> children) lives' (distinct next)

-- | Whether a transaction is in the pool now, by its life.
now :: Map ByteString Life -> ByteString -> Bool
now lives t = odd (length (Map.findWithDefault [] t lives))

-- | The transactions of some ids, from their records, which every
-- transaction of the pool has until the clean-up: one that has none is a
-- broken pool, and fails the batch.
recordsOf :: Names -> [ByteString] -> Redis [PoolTx]
recordsOf _ [] = return []
recordsOf n ts = do
  rows <- concat <$> mapM (\part -> cmd ("HMGET" : n.tx : part)) (pieces 500 ts)
  mapM read' (zip ts rows)
  where
    read' (t, Just bytes) | Right tx <- readRecord t bytes = return tx
    read' (t, _) = liftIO (throwIO (userError ("A transaction of the pool without a record: " <> show t)))

-- | The lives of some transactions that have one.
livesOf :: Names -> [ByteString] -> Redis (Map ByteString Life)
livesOf _ [] = return Map.empty
livesOf n ts = do
  rows <- concat <$> mapM (\part -> cmd ("HMGET" : n.life : part)) (pieces 1000 (distinct ts))
  return (Map.fromList [(t, l) | (t, Just bytes) <- zip (distinct ts) rows, Just l <- [readLife bytes]])

-- | The transactions that spend each of some outputs, or each output of
-- some transactions: the members of @pool:spent@ that start with each.
spendersOf :: Names -> Int -> [ByteString] -> Redis (Map ByteString [ByteString])
spendersOf _ _ [] = return Map.empty
spendersOf n tsize starts = do
  rows <- concat <$> mapM (\part -> evalScript spentScript [] (n.prefix : part) >>= answer) (pieces 1000 starts)
  Map.fromList <$> grouped starts rows
  where
    answer = either (liftIO . throwIO . userError . ("Redis error: " <>) . show) return
    grouped [] [] = return []
    grouped (s : ss) (count : rest)
      | Just (k, "") <- C.readInt count,
        k >= 0 = do
          let (members, more) = splitAt k rest
          ((s, distinct [t | (_, t, _) <- rights (map (readSpentMember tsize) members)]) :) <$> grouped ss more
    grouped _ _ = liftIO (throwIO (userError "Not an answer of spent.lua"))

-- | The script that reads, for the keeper, what spends some outputs
-- (@spent.lua@).
spentScript :: Script
spentScript = script (poolLua <> $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/spent.lua" >>= embedFile))
{-# NOINLINE spentScript #-}

-------------------------------------------------------------------------------
-- The plan
-------------------------------------------------------------------------------

-- | What a batch does: the transactions that are born, each with whether
-- it is new to Redis, those that die, each with whether quietly, the
-- events, and the puts left for the next batch.
data Plan = Plan
  { born :: ![(PoolTx, Bool)],
    died :: ![(ByteString, Bool)],
    events :: ![(ByteString, ByteString)],
    rest :: ![PoolTx]
  }

-- | Plan a batch from what Redis said. What a block confirmed dies first,
-- quietly; then what spends what a block spent, and what is withdrawn,
-- each with all that spends from it; then the puts, in their order, each
-- with what it replaces and all that spends from that.
--
-- No transaction is born and dies in one batch, nor dies twice, nor is
-- born twice: its life would get one version twice, and say nothing. A
-- put that would do so ends the batch, and it and the puts after it are
-- left for the next (@rest@), which reads Redis again.
plan :: Known -> Change -> Plan
plan known change =
  let s0 = State {born = [], bornSet = Set.empty, died = [], diedSet = Set.empty, events = []}
      s1 = foldl' confirmOne s0 change.confirm
      s2 = foldl' withdrawOne s1 [r | o <- change.spent, r <- Map.findWithDefault [] o known.spentBy]
      s3 = foldl' withdrawOne s2 change.withdraw
      (s4, rest) = puts s3 change.put
   in Plan
        { born = reverse s4.born,
          died = reverse s4.died,
          events = reverse s4.events,
          rest
        }
  where
    alive' s t = now known.lives t && not (Set.member t s.diedSet)
    confirmOne s c
      | alive' s c = kill True s c
      | otherwise = s
    withdrawOne s r
      | alive' s r = foldl' (kill False) s (closure s [r])
      | otherwise = s
    kill quiet s t =
      s
        { died = (t, quiet) : s.died,
          diedSet = Set.insert t s.diedSet,
          events = if quiet then s.events else ("d", t) : s.events
        }
    -- the transactions among these that are in the pool, and all that
    -- spends from them, each once, none before one that it spends from
    closure s roots = go Set.empty [] (filter (alive' s) roots)
      where
        go _ order [] = reverse order
        go seen order (t : todo)
          | Set.member t seen = go seen order todo
          | otherwise =
              let children = filter (alive' s) (Map.findWithDefault [] t known.kids)
               in go (Set.insert t seen) (t : order) (todo <> children)
    puts s [] = (s, [])
    puts s (tx : more)
      | Set.member tx.txid s.diedSet || Set.member tx.txid s.bornSet = (s, tx : more)
      | now known.lives tx.txid = puts s more
      | clash = (s, tx : more)
      | otherwise =
          let s' = foldl' (kill False) s gone
           in puts
                s'
                  { born = (tx, null (Map.findWithDefault [] tx.txid known.lives)) : s'.born,
                    bornSet = Set.insert tx.txid s'.bornSet,
                    events = ("t", tx.txid) : s'.events
                  }
                more
      where
        rivals =
          distinct
            [ r
            | o <- tx.inputs,
              r <- Map.findWithDefault [] o known.spentBy,
              r /= tx.txid,
              alive' s r
            ]
        gone = closure s rivals
        goneSet = Set.fromList gone
        -- what this batch puts would die with them, or spends from them
        clash =
          not (null gone)
            && ( any (`Set.member` s.bornSet) gone
                   || any (\o -> Set.member (B.take (B.length tx.txid) o) goneSet) tx.inputs
               )

-- | Where a plan stands while it is made.
data State = State
  { born :: ![(PoolTx, Bool)],
    bornSet :: !(Set ByteString),
    died :: ![(ByteString, Bool)],
    diedSet :: !(Set ByteString),
    events :: ![(ByteString, ByteString)]
  }

-------------------------------------------------------------------------------
-- The writes
-------------------------------------------------------------------------------

-- | The commands of a batch of a version, by a tenure, given the fields of
-- @pool:changed@ that its deaths and its births of transactions that were
-- in the pool before change (those of the new ones are read from their
-- postings, here): one variadic command for each key that it writes, in
-- pieces of two thousand arguments at most, then the counter and, if it
-- publishes, the version that readers read and the events. The first batch ever names the counter after the tenure
-- that made it (@pool:epoch@).
writes :: Names -> Tenure -> Version -> Known -> Plan -> [ByteString] -> Bool -> News -> [[ByteString]]
writes n t v known p others publish news =
  concat
    [ variadic ["HSET", n.life] (concat [[x, lifeText (lifeOf x <> [v])] | x <- changed]),
      variadic ["HSET", n.tx] (concat [[tx.txid, record tx] | tx <- fresh]),
      variadic ["ZADD", n.addr] (concat [["0", m] | (_, m) <- postings]),
      variadic ["ZADD", n.cat] (concat [["0", m] | tx <- fresh, m <- categoryPostings tx]),
      variadic ["ZADD", n.time] (concat [[num tx.time, tx.txid] | tx <- fresh]),
      variadic ["ZADD", n.ids] (concat [["0", tx.txid] | tx <- fresh]),
      variadic ["ZADD", n.spent] (concat [["0", spent] | tx <- fresh, spent <- spends tx]),
      variadic ["SADD", n.addrs] addresses,
      variadic ["ZADD", n.died] (concat [[num v, x] | (x, _) <- p.died]),
      variadic ["HSET", n.changed] (concat [[f, version] | f <- fields]),
      [["INCR", n.ver], ["SET", n.epoch, t.word, "NX"]],
      if publish
        then [["SET", n.published, num v]] <> [event e | e <- p.events]
        else [],
      -- the news of the batch, for the views of the stores
      -- ("Haskoin.Store.Fleet.Pool.News")
      tell
        n
        news
          { told =
              N.Wrote
                N.Batch
                  { version = v,
                    publishes = publish,
                    addresses,
                    txids = map ((.txid) . fst) p.born,
                    spentTxs = distinct [B.take (B.length tx.txid) o | (tx, _) <- p.born, o <- tx.inputs]
                  }
          }
    ]
  where
    changed = map ((.txid) . fst) p.born <> map fst p.died
    fresh = [tx | (tx, True) <- p.born]
    postings = concatMap addressPostings fresh
    addresses = distinct (map fst postings)
    -- a field written twice in one command is written once
    fields =
      map ("a" <>) addresses
        <> map ("c" <>) (distinct (concatMap categoriesOf fresh))
        <> others
    version = num v
    lifeOf x = Map.findWithDefault [] x known.lives
    event (kind, x) = ["XADD", n.events, "MAXLEN", "~", "10000", "*", "k", kind, "h", x]

-- | The members of @pool:spent@ of a transaction: one for each input.
spends :: PoolTx -> [ByteString]
spends tx = [spentMember o tx.txid i | (i, o) <- zip [0 ..] tx.inputs]

-- | The commands that append an entry to the news of the pool and count
-- it ("Haskoin.Store.Fleet.Pool.News").
tell :: Names -> News -> [[ByteString]]
tell n news =
  [ ["XADD", n.news, "MAXLEN", "~", C.pack (show newsKeep), "*"] <> concat [[f, x] | (f, x) <- newsFields news],
    ["SET", n.newsCount, C.pack (show news.number)]
  ]

-- | A command for each two thousand of its arguments, none for none.
variadic :: [ByteString] -> [ByteString] -> [[ByteString]]
variadic _ [] = []
variadic start args = map (start <>) (pieces 2000 args)

-------------------------------------------------------------------------------
-- The clean-up
-------------------------------------------------------------------------------

-- | Remove for good, a few hundred at a time, what died at or before the
-- floor, the lowest version that a reader may read: the record of each such
-- transaction, its postings, its spends, its life, and the addresses
-- left with no posting. A transaction that died and was put again since
-- keeps everything, and only leaves @pool:died@. Under the keeper's
-- tenure: how many it removed. It stops when the tenure is not the
-- keeper's, and the next keeper removes the rest.
--
-- Nothing that a reader can see is removed, so the clean-up needs no
-- version of its own and publishes nothing.
cleanUp :: Connection -> Names -> Tenure -> IO Int
cleanUp conn n t = go 0
  where
    go total =
      R.runRedis conn piece >>= \case
        Nothing -> return total
        Just 0 -> return total
        Just k -> go (total + k)
    piece = do
      cmdOk ["WATCH", n.tenure, n.floor]
      [ten, floor'] <- cmd ["MGET", n.tenure, n.floor]
      if ten /= Just t.word
        then Nothing <$ cmdOk ["UNWATCH"]
        else do
          bottom <- versionOf floor'
          candidates <- cmd ["ZRANGEBYSCORE", n.died, "-inf", num bottom, "LIMIT", "0", "500"]
          if null candidates
            then Just 0 <$ cmdOk ["UNWATCH"]
            else do
              lives <- livesOf n candidates
              let gone = [c | c <- candidates, Just (False, _) <- [lifeEnd (Map.findWithDefault [] c lives)]]
                  back = [c | c <- candidates, Just (True, _) <- [lifeEnd (Map.findWithDefault [] c lives)]]
              records <- forM (pieces 500 gone) $ \part -> cmd ("HMGET" : n.tx : part)
              let txs = [tx | (c, Just bytes) <- zip gone (concat records), Right tx <- [readRecord c bytes]]
                  addresses = distinct [a | tx <- txs, (a, _) <- addressPostings tx]
                  categories = distinct (concatMap categoriesOf txs)
                  commands =
                    concat
                      [ variadic ["HDEL", n.tx] gone,
                        variadic ["HDEL", n.life] gone,
                        variadic ["ZREM", n.addr] [m | tx <- txs, (_, m) <- addressPostings tx],
                        variadic ["ZREM", n.cat] (concatMap categoryPostings txs),
                        variadic ["ZREM", n.time] gone,
                        variadic ["ZREM", n.ids] gone,
                        variadic ["ZREM", n.spent] (concatMap spends txs),
                        -- a transaction put again keeps its life from its
                        -- last birth: what came before is below every
                        -- version that a reader reads
                        variadic
                          ["HSET", n.life]
                          (concat [[c, lifeText (lastBirth (Map.findWithDefault [] c lives))] | c <- back]),
                        variadic ["ZREM", n.died] candidates
                      ]
              transaction commands >>= \case
                True -> Just (length candidates) <$ unlisted addresses categories
                False -> return Nothing
    lastBirth life = case reverse life of
      v : _ | odd (length life) -> [v]
      _ -> life
    -- the addresses that kept no posting leave the set of addresses,
    -- which a reader of an extended key asks first, and they and the
    -- categories that kept none leave the versions of the last changes
    -- and the memos of folds. One that a batch of the keeper gives a
    -- posting meanwhile must stay, so the step is fenced by the counter; a
    -- step that loses the race leaves a few too many, which is harmless.
    unlisted addresses categories = do
      cmdOk ["WATCH", n.tenure, n.ver]
      heads <- many [["ZRANGEBYLEX", n.addr, "[" <> start a, upTo (start a), "LIMIT", "0", "1"] | a <- addresses]
      kept <- many [["ZRANGEBYLEX", n.cat, "[" <> start c, upTo (start c), "LIMIT", "0", "1"] | c <- categories]
      let empty = [a | (a, [] :: [ByteString]) <- zip addresses heads]
          fields =
            map ("a" <>) empty <> ["c" <> c | (c, [] :: [ByteString]) <- zip categories kept]
      if null fields
        then cmdOk ["UNWATCH"]
        else
          void . transaction $
            variadic ["SREM", n.addrs] empty
              <> variadic ["HDEL", n.changed] fields
              <> variadic ["HDEL", n.memo] [l <> f | f <- fields, l <- memoFolds]
    start = addressPrefix

-------------------------------------------------------------------------------
-- Redis
-------------------------------------------------------------------------------

-- | The bound of @ZRANGEBYLEX@ below which are all the members that start
-- with some bytes, and none after them.
upTo :: ByteString -> ByteString
upTo p = case B.unsnoc (B.dropWhileEnd (== 0xff) p) of
  Nothing -> "+"
  Just (q, b) -> "(" <> B.snoc q (b + 1)

-- | Commands in one @MULTI@, after a @WATCH@: whether Redis carried them
-- out, or 'False' if a key that the @WATCH@ named changed meanwhile and it
-- carried out none. It throws on the first command that Redis refuses, by
-- its answer when queued, which the @MULTI@ of hedis does not show.
transaction :: [[ByteString]] -> Redis Bool
transaction commands = do
  cmdOk ["MULTI"]
  -- a reply decodes to itself: an error is a 'Right' too
  queued <- mapM (\c -> R.sendRequest c :: Redis (Either Reply Reply)) commands
  exec <- R.sendRequest ["EXEC"]
  case [(take 2 c, e) | (c, Right e@(Error _)) <- zip commands queued] of
    (c, e) : _ -> liftIO (throwIO (userError ("Redis refused " <> show c <> ": " <> show (e :: Reply))))
    [] -> case exec of
      Right (MultiBulk (Just _)) -> return True
      Right (MultiBulk Nothing) -> return False
      other -> liftIO (throwIO (userError ("Redis did not carry out a batch: " <> show (other :: Either Reply Reply))))

-- | A command, throwing if Redis answers with an error.
cmd :: (RedisResult a) => [ByteString] -> Redis a
cmd args = R.sendRequest args >>= either (liftIO . throwIO . userError . ("Redis error: " <>) . show) return

-- | A command that answers a status.
cmdOk :: [ByteString] -> Redis ()
cmdOk args = (cmd args :: Redis R.Status) >> return ()

-- | Commands sent one after the other before any answer is read: Redis
-- answers them in one go.
many :: (RedisResult a) => [[ByteString]] -> Redis [a]
many commands = do
  replies <- mapM R.sendRequest commands
  mapM (either (liftIO . throwIO . userError . ("Redis error: " <>) . show) return) replies

-- | Each element once, in the order in which it first comes.
distinct :: (Ord a) => [a] -> [a]
distinct = go Set.empty
  where
    go _ [] = []
    go seen (x : xs)
      | Set.member x seen = go seen xs
      | otherwise = x : go (Set.insert x seen) xs

pieces :: Int -> [a] -> [[a]]
pieces _ [] = []
pieces k xs = let (a, b) = splitAt k xs in a : pieces k b

num :: (Show a) => a -> ByteString
num = C.pack . show

-- | A version as Redis keeps it: none before the first write, and a
-- number. Anything else is not a pool of this store, and stops it.
versionOf :: Maybe ByteString -> Redis Version
versionOf = \case
  Nothing -> return 0
  Just bytes -> case C.readInteger bytes of
    Just (v, rest) | C.null rest, v >= 0 -> return v
    _ -> liftIO (throwIO (userError ("Not a version of the pool: " <> show bytes)))
