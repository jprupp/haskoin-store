-- |
-- Module      : Haskoin.Store.Fleet.PoolView
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A view of the shared pool in the memory of a store: the fleet tip and
-- the version of the pool that readers read, with sets that hold every
-- address, transaction and spent transaction that the pool may have at
-- that version. A request whose view is fresh takes its state from it,
-- with no read of Redis, and reads Redis only for what the sets say that
-- the pool may hold. The design and its argument are in
-- @docs\/design\/pool-view-cache.md@.
--
-- One thread, the listener ('listen'), follows the news of the pool
-- ("Haskoin.Store.Fleet.Pool.News") and replaces the view whole after
-- each reply of Redis. A gap in the news, a new word of the counter of
-- versions, or a lost connection makes it read the pool again whole.
module Haskoin.Store.Fleet.PoolView
  ( -- * The view
    PoolView (..),
    noView,
    applyNews,
    mayHoldAddress,
    mayHoldTx,
    maySpendFrom,

    -- * The store's view
    Viewing (..),
    newViewing,
    freshView,
    raiseMark,
    freshness,
    listen,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (throwIO)
import Control.Monad (forever, unless)
import Control.Monad.IO.Class (liftIO)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Hashable (hash)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.Word (Word64)
import Database.Redis (Connection, Redis, Reply (..))
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Fleet.Pool.Decide (Shortfall (..))
import Haskoin.Store.Fleet.Pool.Layout (Names (..), poolNames)
import Haskoin.Store.Fleet.Pool.News (Batch (Batch), News (News), Told (..), readNews)

-------------------------------------------------------------------------------
-- The view
-------------------------------------------------------------------------------

-- | What a store knows of the pool, as of one reply of Redis. The sets
-- hold hashes, and may hold more than the pool: what is not in them is
-- not in the pool at the version, and what is may be.
data PoolView = PoolView
  { -- | the word of the counter of versions (@pool:epoch@)
    word :: !ByteString,
    -- | the fleet tip
    tip :: !ByteString,
    -- | the version that readers read
    version :: !Integer,
    -- | the number of the last entry of the news applied
    number :: !Integer,
    -- | the ID in the stream of that entry, where the listener reads on
    from :: !ByteString,
    -- | the addresses with a posting (@pool:addrs@)
    addrs :: !IntSet,
    -- | the transactions with a life (@pool:ids@)
    txs :: !IntSet,
    -- | the transactions whose outputs the pool spends (@pool:spent@)
    spent :: !IntSet,
    -- | how many members the sets held after the last whole read
    fetched :: !Int,
    -- | the counts that say whether the pool is short, and the word that
    -- they were read with
    shortfall :: !Shortfall,
    -- | when the reads of Redis that this view applied were sent, by the
    -- monotonic clock, in nanoseconds
    heard :: !Word64,
    -- | whether the listener has read the pool whole since it last lost
    -- the news
    synced :: !Bool
  }

-- | The view of a store that has not read the pool yet.
noView :: PoolView
noView =
  PoolView
    { word = "",
      tip = "",
      version = 0,
      number = 0,
      from = "0",
      addrs = IntSet.empty,
      txs = IntSet.empty,
      spent = IntSet.empty,
      fetched = 0,
      shortfall = Shortfall Nothing Nothing Nothing Nothing Nothing,
      heard = 0,
      synced = False
    }

-- | A view with an entry of the news applied, given its ID, or 'Nothing'
-- if the entry does not follow the last: a gap, or another word.
--
-- A counter of versions that never counted has no word: the first write
-- of the pool gives it one. So the first word after none, at version zero,
-- is not another word: the pool was empty, and the entry says all that it
-- has now.
applyNews :: PoolView -> ByteString -> News -> Maybe PoolView
applyNews v at (News number word told)
  | not (word == v.word || neverCounted) || number /= v.number + 1 = Nothing
  | otherwise = Just $ case told of
      Wrote (Batch version publishes addresses txids spentTxs) ->
        next
          { addrs = adding addresses v.addrs,
            txs = adding txids v.txs,
            spent = adding spentTxs v.spent,
            version = if publishes then version else v.version
          }
      Published version -> next {version}
      Moved version tip emptied
        | emptied -> next {version, tip, addrs = IntSet.empty, txs = IntSet.empty, spent = IntSet.empty}
        | otherwise -> next {version, tip}
  where
    neverCounted = B.null v.word && v.version == 0
    next = v {word, number, from = at}
    adding xs s = foldr (IntSet.insert . hash) s xs

-- | Whether the pool may have postings of an address, by its bytes.
mayHoldAddress :: PoolView -> ByteString -> Bool
mayHoldAddress v a = v.addrs `mayHold` a

-- | Whether the pool may have a transaction, or spend one of its outputs,
-- by its id.
mayHoldTx :: PoolView -> ByteString -> Bool
mayHoldTx v h = v.txs `mayHold` h || v.spent `mayHold` h

-- | Whether the pool may spend outputs of a transaction, by its id.
maySpendFrom :: PoolView -> ByteString -> Bool
maySpendFrom v h = v.spent `mayHold` h

-- | Whether a set has the hash of some bytes. An empty one is not asked, so
-- that a caller makes no bytes for it.
mayHold :: IntSet -> ByteString -> Bool
mayHold s bytes = not (IntSet.null s) && IntSet.member (hash bytes) s

-- | How many members the sets hold.
viewSize :: PoolView -> Int
viewSize v = IntSet.size v.addrs + IntSet.size v.txs + IntSet.size v.spent

-------------------------------------------------------------------------------
-- The store's view
-------------------------------------------------------------------------------

-- | The view of a store, and its mark: the newest word and version that a
-- read of Redis of one of its requests took. A request takes the view
-- only if it is fresh and not older than the mark, so that no answer of
-- the store is older than one that it gave before.
data Viewing = Viewing
  { current :: !(IORef PoolView),
    mark :: !(IORef (ByteString, Integer))
  }

newViewing :: IO Viewing
newViewing = Viewing <$> newIORef noView <*> newIORef ("", -1)

-- | How long a view stays fresh after the reads of Redis that it applied
-- were sent: one second, in nanoseconds.
freshness :: Word64
freshness = 1000000000

-- | The view, if a request may take it now.
freshView :: Viewing -> IO (Maybe PoolView)
freshView w = do
  v <- readIORef w.current
  if not v.synced
    then return Nothing
    else do
      now <- getMonotonicTimeNSec
      (word, version) <- readIORef w.mark
      return $
        if now - v.heard < freshness && (word == "" || (word == v.word && version <= v.version))
          then Just v
          else Nothing

-- | Note a word and a version that a read of Redis took.
raiseMark :: Viewing -> (ByteString, Integer) -> IO ()
raiseMark w (word, version) = atomicModifyIORef' w.mark $ \(m, v) ->
  if m == word then ((m, max v version), ()) else ((word, version), ())

-------------------------------------------------------------------------------
-- The listener
-------------------------------------------------------------------------------

-- | Follow the news of the pool under a prefix, for as long as the store
-- lives, and keep the view; given a logger of what went wrong.
listen :: Connection -> ByteString -> Int -> (String -> IO ()) -> Viewing -> IO ()
listen conn prefix tsize say w = forever $ do
  -- 'tryAny' lets a cancel through: the listener stops with the store
  tryAny (start >>= follow) >>= \case
    Left e -> do
      atomicModifyIORef' w.current (\v -> (v {synced = False}, ()))
      say ("The view of the pool lost the news, and reads the pool again: " <> show e)
      -- a backstop against a loop on a Redis that is down, or a keeper
      -- that writes without news: requests read Redis meanwhile
      threadDelay 1000000
    Right () -> return ()
  where
    n = poolNames prefix
    shortKeys =
      map (prefix <>) ["fleet:reorganisations", "fleet:restored", "fleet:restarts", "fleet:refilled"] <> [n.epoch]
    -- read the pool whole
    start = do
      sent <- getMonotonicTimeNSec
      (word, published, tip, told, from) <-
        redis $ do
          replies <-
            transaction
              [ ["GET", n.epoch],
                ["GET", n.published],
                ["GET", n.tip],
                ["GET", n.newsCount],
                ["XREVRANGE", n.news, "+", "-", "COUNT", "1"]
              ]
          case replies of
            [e, p, t, c, l] -> return (bulk e, number (bulk p), bulk t, number (bulk c), lastId l)
            _ -> fail "A read of the state of the pool that did not answer five"
      addrs <- scanning "SSCAN" n.addrs id
      txs <- scanning "ZSCAN" n.ids id
      spent <- scanning "ZSCAN" n.spent (B.take tsize)
      let base =
            noView
              { word,
                tip,
                version = published,
                number = told,
                from,
                addrs,
                txs,
                spent,
                fetched = IntSet.size addrs + IntSet.size txs + IntSet.size spent,
                heard = sent
              }
      -- the news that came while the scans ran, until there is none
      caught <- catchUp base
      short <- shortNow
      return caught {shortfall = short, synced = True}
    catchUp v =
      redis (cmd ["XREAD", "COUNT", "1000", "STREAMS", n.news, v.from]) >>= \reply ->
        case entries reply of
          [] -> return v
          es -> applyAll v es >>= catchUp
    applyAll v [] = return v
    applyAll v ((at, fields) : more) =
      case readNews fields >>= \news -> maybe (Left "a gap in the news") Right (applyNews v at news) of
        Right v' -> applyAll v' more
        Left e -> throwIO (userError e)
    shortNow = redis (cmd ("MGET" : shortKeys)) >>= shortOf
    shortOf = \case
      MultiBulk (Just [a, b, c, d, e]) -> return (Shortfall (count a) (count b) (count c) (count d) (present e))
      _ -> throwIO (userError "A read of the shortfall that did not answer five")
    present r = case bulk r of
      "" -> Nothing
      b -> Just b
    count = fmap number . present
    -- each loop: the state of the pool, the count of the news and the
    -- shortfall, then the news. The view after the news counted then must
    -- be that state: a keeper that wrote without news (one of an older
    -- release) is found here, and the view read again.
    follow v = do
      writeIORef w.current v
      sent <- getMonotonicTimeNSec
      (counted, reply) <- redis $ do
        got <- cmd ("MGET" : n.newsCount : n.epoch : n.published : n.tip : shortKeys)
        news <- cmd ["XREAD", "BLOCK", "250", "STREAMS", n.news, v.from]
        return (got, news)
      case counted of
        MultiBulk (Just (c : e : p : t : rest)) -> do
          short <- shortOf (MultiBulk (Just rest))
          views <- applyEach v (entries reply)
          let v' = last views
              told = number (bulk c)
          unless (v'.number >= told) (throwIO (userError "the news lost entries that its count says were written"))
          case [x | x <- views, x.number == told] of
            x : _
              | x.word == bulk e && x.version == number (bulk p) && x.tip == bulk t -> return ()
            _ -> throwIO (userError "the pool changed without news")
          let grown = viewSize v' > 2 * v'.fetched + 10000
          if grown
            then start >>= follow
            else follow v' {shortfall = short, heard = sent}
        _ -> throwIO (userError "A read of the count of the news that did not answer")
    -- the view after each entry, the first the view before them
    applyEach v es = (v :) <$> go v es
      where
        go _ [] = return []
        go x (e : more) = applyAll x [e] >>= \y -> (y :) <$> go y more
    redis :: Redis a -> IO a
    redis = R.runRedis conn
    cmd :: [ByteString] -> Redis Reply
    cmd args =
      R.sendRequest args >>= \case
        Right r -> return r
        Left e -> liftIO (throwIO (userError ("Redis error: " <> show e)))
    transaction cs = do
      _ <- cmd ["MULTI"]
      mapM_ cmd cs
      cmd ["EXEC"] >>= \case
        MultiBulk (Just rs) -> return rs
        other -> liftIO (throwIO (userError ("Redis did not carry out a read: " <> show other)))
    scanning how key f = go "0" IntSet.empty
      where
        step = if how == "ZSCAN" then 2 else 1
        go cursor acc =
          redis (cmd [how, key, cursor, "COUNT", "1000"]) >>= \case
            MultiBulk (Just [Bulk (Just next), MultiBulk (Just items)]) -> do
              let members = [f m | (i, Bulk (Just m)) <- zip [0 :: Int ..] items, i `mod` step == 0]
                  acc' = foldr (IntSet.insert . hash) acc members
              if next == "0" then return acc' else go next acc'
            other -> throwIO (userError ("A scan that did not answer: " <> show other))
    bulk = \case
      Bulk (Just b) -> b
      _ -> ""
    number b = case C.readInteger b of
      Just (x, "") -> x
      _ -> 0
    lastId = \case
      MultiBulk (Just (MultiBulk (Just (Bulk (Just i) : _)) : _)) -> i
      _ -> "0"
    -- the entries of a reply of XREAD of one stream
    entries = \case
      MultiBulk (Just [MultiBulk (Just [_, MultiBulk (Just es)])]) ->
        [(i, pairs fs) | MultiBulk (Just [Bulk (Just i), MultiBulk (Just fs)]) <- es]
      _ -> []
    pairs = \case
      Bulk (Just f) : Bulk (Just x) : more -> (f, x) : pairs more
      _ -> []
