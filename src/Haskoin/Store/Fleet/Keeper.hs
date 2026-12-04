-- |
-- Module      : Haskoin.Store.Fleet.Keeper
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store of a fleet that keeps the pool: it holds the mempool of the
-- node ("Haskoin.Store.Keeper") in memory, judges every transaction with
-- it, follows the fleet tip block by block, and makes the pool in Redis
-- say what it holds. @docs\/mempool.md@ says why, in plain words.
--
-- = One keeper for a fleet
--
-- Two mempools that judge separately can each take one of two
-- transactions that spend the same coin. So one store of the fleet keeps
-- the mempool, the __keeper__, and the pool in Redis is its view. The
-- keeper is the store that holds the key @fleet:keeper@ in Redis, a lease
-- of as long as the leases of the reports ('holdLease'). It is renewed at
-- every turn of the store's member; a store that stops renewing it loses
-- it, and the next store to ask takes it.
--
-- A store that takes the keeping, at its start or from another, starts
-- from the pool in Redis, which is the last keeper's view, and from its
-- own records of its mempool in its database
-- ("Haskoin.Store.Fleet.Records"): it judges every transaction of either
-- again, the oldest first, at the time it entered (@load@), as Bitcoin
-- Core judges the transactions of its file @mempool.dat@ when it starts,
-- and takes out of both what it refuses. Redis outlives any store, and
-- the records outlive Redis: a new empty Redis, an emptied one, or one put
-- back to an older snapshot.
--
-- = Writing the records
--
-- Each step that changes the mempool (a judgement, a package, a block, a
-- reorganisation, a load) writes what entered and what left to the
-- records in one batch, right after the mempool decided and before the
-- view is told (@record@). While a store keeps the pool, its records are
-- its mempool; a store that does not writes nothing, and its records wait
-- for its next load.
--
-- = Following the tip
--
-- Any live store moves the fleet tip ("Haskoin.Store.Fleet.Member"), and
-- the move already takes out of Redis what the blocks confirmed and what
-- conflicts with them, and gives back what a reorganisation abandoned.
-- The keeper follows: before it judges anything, it brings its mempool
-- to the fleet tip (@catchUp@), with the blocks between the tip it was at
-- and the new one, read from its database. A move up is
-- 'Haskoin.Store.Keeper.connect', and takes out of the mempool what the
-- move took out of Redis. A reorganisation is
-- 'Haskoin.Store.Keeper.reorganise', and then the pool in Redis is made
-- equal to the mempool (@resync@): the node gives back less than Redis
-- does, as it judges again what comes back.
--
-- = Writing the view
--
-- What a judgement changed is written with the decisions of the pool
-- ('Haskoin.Store.Fleet.Redis.poolOffer' with what the transaction
-- replaced, 'Haskoin.Store.Fleet.Redis.poolWithdraw' for what was evicted
-- or expired). A decision may refuse to write now, while a store moves
-- the tip: what was not written is kept, and written at the next turn
-- (@flush@).
module Haskoin.Store.Fleet.Keeper
  ( -- * The keeper of a store
    KeeperEnv (..),
    KeeperH,
    newKeeperH,
    isKeeper,
    keeperTurn,

    -- * Judging
    Judged (..),
    keeperOffer,
    keeperSubmit,
    keeperProofs,
    judgedOf,

    -- * Double-spend proofs in Redis
    ProofEntry (..),
    readProofIds,
    readProof,
    dspIdHex,
    proofValue,

    -- * The inbox of the keeper
    Unjudged (..),
    forward,
    drainInbox,
    encodeVerdict,
    decodeVerdict,

    -- * Pieces
    Path (..),
    Lease (..),
    holdLease,
    keeperKey,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar)
import Control.Exception (handle, throwIO, try)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Functor ((<&>))
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Int (Int64)
import Data.IntMap.Strict qualified as IntMap
import Data.List.NonEmpty (NonEmpty (..), nonEmpty)
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Serialize (decode, encode)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word64)
import Control.Concurrent (threadDelay)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Database.Redis qualified as R
import GHC.Clock (getMonotonicTimeNSec)
import System.Random (randomIO)
import Text.Printf (printf)
import Haskoin
  ( BlockHash,
    Network (..),
    OutPoint (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    blockHashToHex,
    encodeHex,
    nullOutPoint,
    opPushData,
    txHash,
    txHashToHex,
  )
import Haskoin qualified as H
import Haskoin.Store.Log (LogLevel (..))
import Haskoin.Store.Data (BlockData (..), BlockRef (..), Prev (..), TxData (..), Unspent (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..))
import Database.RocksDB qualified as RocksDB
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Views (Views, withViewAt)
import Haskoin.Store.Exception (handleAny)
import Haskoin.Store.Fleet.Pool.Types (Offered (..), PoolTx)
import Haskoin.Store.Fleet.Records (CorruptRecord, Record (..), changeOps, readRecords, reconcileOps, toJudge)
import Haskoin.Store.Fleet.Redis (FleetKeys (..), TipMoved (..), poolOffer, poolWithdraw)
import Haskoin.Store.Fleet.Script (Script, evalScript, script)
import Haskoin.Store.Ingest qualified as I
import Haskoin.Store.Keeper
  ( Admission (..),
    Chain (..),
    Departure (..),
    Keeper,
    KeeperConfig,
    Origin (..),
    Verdict (..),
    Took (..),
    Why (Replaced),
    PackageAdmission (..),
    admit,
    admitPackage,
    connect,
    newKeeper,
    reorganise,
    whyText,
  )
import Haskoin.Store.Keeper qualified as K
import Haskoin.Validation.BitcoinCashNode.Mempool.DoubleSpendProof
  ( DoubleSpendProof (..),
    DspId (..),
    Spender (..),
    decodeProof,
    encodeProof,
  )
import Haskoin.Store.Validate
  ( ChainFacts (..),
    TxClass (..),
    TxRefusal (..),
    Validation (..),
    poolAccepted,
    poolRefused,
    storeCoin,
  )
import Haskoin.Validation (Utxo (..), lockTimeHeights)

-- | What the keeper needs of its store.
data KeeperEnv = KeeperEnv
  { net :: !Network,
    redis :: !R.Connection,
    keys :: !FleetKeys,
    -- | the name of the store in the fleet
    name :: !ByteString,
    -- | how long the keeping lasts without a renewal, in milliseconds
    lease :: !Word64,
    config :: !KeeperConfig,
    db :: !DatabaseReader,
    views :: !(Views BlockHash),
    -- | the validation of the store: what tells where the chain stands
    validation :: !Validation,
    -- | the pool in Redis as it is at a tip ('Haskoin.Store.Fleet.Member.redisPool')
    poolAt :: !(ByteString -> PoolReads),
    -- | a transaction as the pool in Redis keeps it
    -- ('Haskoin.Store.Fleet.Member.poolTx')
    poolTxOf :: !(TxData -> PoolTx),
    note :: !(LogLevel -> Text -> IO ())
  }

-- | The mempool that a keeper holds, and what it owes the view.
data Holding = Holding
  { keeper :: !Keeper,
    -- | the fleet tip that the mempool is on
    at :: !BlockHash,
    -- | transactions of the mempool that the view may lack
    owedIn :: ![TxHash],
    -- | transactions that the view may have and the mempool has not
    owedOut :: ![TxHash],
    -- | the view must be compared with the whole mempool
    dirty :: !Bool,
    -- | transactions refused lately for their fee alone, which a child
    -- may pay for (the filter of reconsiderable refusals of Bitcoin
    -- Core), by id: a thousand at most
    lowFee :: !(HashMap.HashMap TxHash Tx),
    -- | children that lack one parent and nothing else, by that parent:
    -- a thousand at most
    waiting :: !(HashMap.HashMap TxHash Tx),
    -- | children whose package with a parent refused for its fee was
    -- refused too: they are not tried again
    failed :: !(HashSet.HashSet TxHash),
    -- | turns in a row at which the mempool could not be brought to the
    -- fleet tip
    stuck :: !Int,
    -- | the double-spend proofs last written to Redis; 'Nothing' before
    -- the first writing, which replaces what an earlier keeper left
    proofsWritten :: !(Maybe (HashSet.HashSet DspId))
  }

-- | The keeper of a store: the mempool while the store keeps the pool.
data KeeperH = KeeperH
  { env :: !KeeperEnv,
    holding :: !(MVar (Maybe Holding))
  }

-- | A store that does not keep the pool yet.
newKeeperH :: KeeperEnv -> IO KeeperH
newKeeperH env = KeeperH env <$> newMVar Nothing

-- | Whether the store keeps the pool now.
isKeeper :: KeeperH -> IO Bool
isKeeper h = isJust <$> readMVar h.holding

-- | The key of the keeping in Redis.
keeperKey :: FleetKeys -> ByteString
keeperKey keys = keys.prefix <> "fleet:keeper"

-- | Take the keeping, or renew it, in one call: it is taken if nobody has
-- it (2), and renewed if this store has it (1).
leaseScript :: Script
leaseScript =
  script
    "local h = redis.call('GET', KEYS[1]) \
    \if h == false then \
    \redis.call('SET', KEYS[1], ARGV[1], 'PX', ARGV[2]) return 2 end \
    \if h == ARGV[1] then \
    \redis.call('SET', KEYS[1], ARGV[1], 'PX', ARGV[2]) return 1 end \
    \return 0"

-- | What a store has of the keeping, having asked for it.
data Lease
  = -- | another store has it, or Redis does not answer
    NotHeld
  | -- | this store had it, and has it for the next lease
    Renewed
  | -- | nobody had it, and this store has it now
    TakenAnew
  deriving (Eq, Show)

-- | Whether this store keeps the pool for the next lease, having asked,
-- and whether it had it before. 'NotHeld' if Redis does not answer.
--
-- A keeper that finds the keeping taken anew lost it since its last turn
-- without seeing it: Redis lost its data (emptied, or started again
-- without it), or the lease ran out and nobody took it. Either way the
-- pool in Redis may no longer be its view, and another keeper may have
-- judged meanwhile, so it starts from the pool again ('keeperTurn').
holdLease :: KeeperEnv -> IO Lease
holdLease env =
  handleAny (\_ -> return NotHeld) $
    R.runRedis env.redis (evalScript leaseScript [keeperKey env.keys] [env.name, C.pack (show env.lease)]) <&> \case
      Right (2 :: Integer) -> TakenAnew
      Right 1 -> Renewed
      _ -> NotHeld

-- | The store that keeps the pool, as Redis says. 'Nothing' if none does,
-- or Redis does not answer.
keeperOf :: KeeperEnv -> IO (Maybe ByteString)
keeperOf env =
  handleAny (\_ -> return Nothing) $
    R.runRedis env.redis (R.get (keeperKey env.keys)) <&> either (const Nothing) id

-- | The way from the tip that the mempool is on to the fleet tip, as the
-- store's database has it.
data Path
  = -- | the transactions of the blocks taken off, in their order, and those
    -- of the blocks of the new chain, in their order
    Path ![Tx] ![Tx]
  | -- | not now: the store cannot read the way yet, and may later
    NotYet
  | -- | never: the pool in Redis was started again
    Lost

-- | One turn of the keeper of a store, given the fleet tip: take or renew
-- the keeping, or let it go; start from the pool in Redis when it was
-- just taken, or taken anew after it was lost unseen ('holdLease'); follow
-- the tip; write what the view is owed.
keeperTurn :: KeeperH -> (BlockHash -> BlockHash -> IO Path) -> Maybe BlockHash -> IO ()
keeperTurn h wayTo tip = do
  mine <- holdLease h.env
  modifyMVar_' h.holding $ \cur -> case (mine, cur, tip) of
    (NotHeld, Just _, _) -> do
      h.env.note LevelInfo "This store no longer keeps the pool"
      return Nothing
    (NotHeld, Nothing, _) -> return Nothing
    (_, Nothing, Just t) -> do
      h.env.note LevelInfo ("This store keeps the pool now, at " <> blockHashToHex t)
      Just <$> load h.env t
    (TakenAnew, Just _, _) -> do
      h.env.note LevelInfo $
        "The keeping of the pool was lost unseen and taken anew (Redis emptied, or the lease ran out): \
        \the keeper starts from the pool again at its next turn"
      -- let go of the mempool now, so that a load that fails does not
      -- leave it held: the next turn finds the keeping renewed, holds
      -- nothing, and loads
      return Nothing
    (Renewed, Just hd, Just t) -> do
      hd' <- catchUp h.env wayTo t hd
      if hd'.at == t
        then Just <$> (flush h.env hd' {stuck = 0} >>= writeProofs h.env)
        else
          -- a keeper that cannot follow the tip for a few turns judges
          -- nothing meanwhile, and writes nothing that the pool takes:
          -- it starts again from the pool at the tip
          if hd'.stuck >= 5
            then do
              h.env.note LevelInfo "The keeper could not follow the tip: it starts from the pool again"
              Just <$> load h.env t
            else return (Just hd' {stuck = hd'.stuck + 1})
    (_, held, Nothing) -> return held
  where
    -- a turn that fails changes nothing, and the next one tries again. A
    -- tip that moved under the turn is no failure: it moves at every
    -- reorganisation, and the next turn follows it. A record of the
    -- mempool in the database that cannot be read is no failure of a
    -- turn: the database is damaged, and the store stops
    modifyMVar_' v f = modifyMVar v $ \cur -> do
      new <-
        handleAny (\e -> Right cur <$ h.env.note LevelWarn ("The keeper of the pool: " <> T.pack (show e)))
          . handle (\TipMoved -> Right cur <$ h.env.note LevelDebug "The tip moved under the turn of the keeper")
          $ try (f cur)
      case new of
        Left (e :: CorruptRecord) -> throwIO e
        Right held -> return (held, ())

-- | Bring the mempool to the fleet tip.
catchUp :: KeeperEnv -> (BlockHash -> BlockHash -> IO Path) -> BlockHash -> Holding -> IO Holding
catchUp env wayTo tip hd
  | hd.at == tip = return hd
  | otherwise =
      wayTo hd.at tip >>= \case
        NotYet -> do
          env.note LevelDebug $
            "The keeper cannot follow the tip yet, from " <> blockHashToHex hd.at <> " to " <> blockHashToHex tip
          return hd
        Lost -> do
          env.note LevelInfo "The pool started again: the keeper starts from it"
          load env tip
        Path [] on -> do
          now <- seconds
          let (gone, k) = connect now [on] hd.keeper
          record env [] [d.txid | d <- gone]
          -- the move of the tip took out of Redis what left the mempool
          return hd {keeper = k, at = tip}
        Path off on -> do
          now <- seconds
          chainFor env tip hd.keeper (off <> on <> map fst (K.transactions hd.keeper)) now >>= \case
            Nothing -> return hd
            Just chain -> do
              let (gone, back, k) = reorganise chain [off] [on] hd.keeper
                  backSet = HashSet.fromList back
              record env [e | e@(t, _) <- K.transactions k, HashSet.member (txHash t) backSet] [d.txid | d <- gone]
              env.note LevelInfo $
                T.unwords
                  [ "A reorganisation gave back",
                    T.pack (show (length back)),
                    "transactions to the pool, and took",
                    T.pack (show (length gone)),
                    "out"
                  ]
              return hd {keeper = k, at = tip, dirty = True}

-- | What the rules read of the chain at a tip, for some transactions
-- judged on top of a mempool: the coins that they spend and their own
-- outputs, the next block, and the hashes of the blocks of the coins.
-- 'Nothing' if the store has no view of the tip, or its headers cannot
-- say where the chain stands.
chainFor :: KeeperEnv -> BlockHash -> Keeper -> [Tx] -> Int64 -> IO (Maybe Chain)
chainFor env tip k txs now = fmap join' . withViewAt env.views tip $ \at ->
  Q.getBlock at tip >>= \case
    Nothing -> return Nothing
    Just bd -> do
      let height = bd.height
          ins = HashSet.toList (HashSet.fromList [i.outpoint | t <- txs, i <- t.inputs, i.outpoint /= nullOutPoint])
          outs = [OutPoint (txHash t) n | t <- txs, n <- [0 .. fromIntegral (length t.outputs) - 1]]
      found <- forM (ins <> outs) $ \op -> (op,) . (>>= storeCoin env.net) <$> Q.getUnspent at op
      let table = HashMap.fromList [(op, c) | (op, Just c) <- found]
          chainView op = HashMap.lookup op table
          batch = HashMap.fromList [(txHash t, t) | t <- txs]
          poolOut op = do
            t <- maybe (HashMap.lookup op.hash batch) Just (K.lookupTx op.hash k)
            o <- case drop (fromIntegral op.index) t.outputs of
              o : _ -> Just o
              [] -> Nothing
            Just Utxo {output = o, height = height + 1, coinbase = False}
          lockView op = maybe (poolOut op) Just (chainView op)
          heights = HashSet.toList (HashSet.fromList [c.height | c <- HashMap.elems table])
      hashes <- fmap catMaybes . forM heights $ \hh -> do
        main <- filterMain at =<< Q.getBlocksAtHeight at hh
        return ((fromIntegral hh,) <$> main)
      env.validation.headers.contextAfter tip (lockTimeHeights (height + 1) lockView txs) <&> \case
        Left _ -> Nothing
        Right next -> Just Chain {next, coins = chainView, hashes = IntMap.fromList hashes, now}
  where
    join' = fromMaybe Nothing
    filterMain at hs = do
      bds <- forM hs (Q.getBlock at)
      return $ case [b | (b, Just bd) <- zip hs bds, bd.main] of
        b : _ -> Just b
        [] -> Nothing

-- | The time, in seconds.
seconds :: IO Int64
seconds = round <$> getPOSIXTime

-- | Write a step of the mempool to its records in the database
-- ("Haskoin.Store.Fleet.Records"): what entered, with the time it
-- entered, and what left, in one batch. Called right after the mempool
-- took the step, before the view is told, so that the records never lack
-- what the view was told.
record :: KeeperEnv -> [(Tx, Int64)] -> [TxHash] -> IO ()
record _ [] [] = return ()
record env entered left = RocksDB.write env.db.db (changeOps entered left)

-- | What came of writing one transaction to the view.
data Written
  = -- | the view has it
    Written
  | -- | not now: written at the next turn
    Owed
  | -- | the view and the mempool differ more than the transaction says
    Differs

-- | Write a transaction of the mempool to the view, at a time, with what
-- it replaced. A transaction of the view that spends what it spends and
-- that the mempool does not have leaves the view: the view follows the
-- mempool, whatever made the two differ.
offerOne :: KeeperEnv -> BlockHash -> Keeper -> Tx -> Int64 -> [TxHash] -> IO Written
offerOne env tip k tx time replaced = fmap (fromMaybe Owed) . withViewAt env.views tip $ \at -> do
  prevs <- forM (zip [0 :: Int ..] tx.inputs) $ \(n, i) ->
    if i.outpoint == nullOutPoint
      then return Nothing
      else
        Q.getUnspent at i.outpoint <&> \case
          Just u -> Just (n, Prev u.script u.value)
          Nothing -> do
            parent <- K.lookupTx i.outpoint.hash k
            o <- case drop (fromIntegral i.outpoint.index) parent.outputs of
              o : _ -> Just o
              [] -> Nothing
            Just (n, Prev o.script o.value)
  unspent <- forM [i.outpoint | i <- tx.inputs, i.outpoint /= nullOutPoint] $ \p -> isJust <$> Q.getUnspent at p
  let stamp = fromIntegral (max 1 time)
      td =
        TxData
          { block = MemRef stamp,
            tx,
            prevs = IntMap.fromList (catMaybes prevs),
            deleted = False,
            rbf = False,
            timestamp = stamp,
            spenders = IntMap.empty
          }
      go second rs =
        poolOffer env.redis env.keys 32 (Just (encode tip)) (env.poolTxOf td) unspent (map encode rs) >>= \case
          Taken -> return Written
          Known -> return Written
          Late -> return Owed
          Conflict rivals
            | not second -> go True (rs <> [r | Right r <- map decode rivals, not (K.member r k)])
            | otherwise -> return Differs
          Orphan _ -> return Differs
  go False replaced

-- | Take transactions out of the view, with what spends them. Those that
-- are still in the view after are owed: a decision does not write while
-- a store moves the tip.
withdrawSome :: KeeperEnv -> BlockHash -> [TxHash] -> IO [TxHash]
withdrawSome _ _ [] = return []
withdrawSome env tip ts = do
  forM_ (chunks ts) $ \c -> poolWithdraw env.redis env.keys 32 (map encode c)
  stays <- concat <$> forM (chunks ts) (\c -> (env.poolAt (encode tip)).bodies c)
  return [t | (t, (Just _, _)) <- zip ts stays]

-- | Pieces of a thousand.
chunks :: [a] -> [[a]]
chunks [] = []
chunks xs = let (a, b) = splitAt 1000 xs in a : chunks b

-- | Write to the view what it is owed: the whole mempool if the two may
-- differ in more than what is noted, else what was not written.
flush :: KeeperEnv -> Holding -> IO Holding
flush env hd
  | hd.dirty = resync env hd
  | null hd.owedIn && null hd.owedOut = return hd
  | otherwise = do
      out <- withdrawSome env hd.at [t | t <- hd.owedOut, not (K.member t hd.keeper)]
      let owed = HashSet.fromList hd.owedIn
          ins = [(t, time) | (t, time) <- K.transactions hd.keeper, HashSet.member (txHash t) owed]
      written <- forM ins $ \(t, time) -> (txHash t,) <$> offerOne env hd.at hd.keeper t time []
      return
        hd
          { owedIn = [t | (t, Owed) <- written],
            owedOut = out,
            dirty = or [True | (_, Differs) <- written]
          }

-- | Make the view equal to the mempool: what the view has and the
-- mempool has not leaves it, and what the mempool has and the view has
-- not enters it, parents first.
resync :: KeeperEnv -> Holding -> IO Holding
resync env hd = do
  inView <- map snd <$> (env.poolAt (encode hd.at)).page 0 0
  let mine = K.transactions hd.keeper
      mineSet = HashSet.fromList (map (txHash . fst) mine)
      viewSet = HashSet.fromList inView
      extra = [t | t <- inView, not (HashSet.member t mineSet)]
      lacking = [(t, time) | (t, time) <- mine, not (HashSet.member (txHash t) viewSet)]
  out <- withdrawSome env hd.at extra
  written <- forM lacking $ \(t, time) -> (txHash t,) <$> offerOne env hd.at hd.keeper t time []
  unless (null extra && null lacking) . env.note LevelInfo $
    T.unwords
      [ "The pool in Redis followed the mempool of the keeper:",
        T.pack (show (length extra)),
        "out,",
        T.pack (show (length lacking)),
        "in"
      ]
  return
    hd
      { owedIn = [t | (t, Owed) <- written],
        owedOut = out,
        dirty = or [True | (_, Differs) <- written]
      }

-- | How many transactions a load judges between two lines of its progress
-- in the log: a few seconds of judging.
progressEvery :: Int
progressEvery = 10000

-- | Start keeping the pool at a tip, from what the pool in Redis holds and
-- what the records of the database hold ("Haskoin.Store.Fleet.Records"):
-- every transaction of either is judged again, the oldest first, at the
-- time it entered, and what is refused leaves both. The records are then
-- the mempool, and the view is made equal to it.
--
-- The records are what bring the pool back when Redis lost it: a view
-- that is empty, or older than the mempool was. A transaction that both
-- have is read from the records, and not fetched from Redis.
load :: KeeperEnv -> BlockHash -> IO Holding
load env tip = do
  -- without a view of the tip nothing could be judged, and the view in
  -- Redis would be emptied: the turn fails, and the next tries again
  viewed <- withViewAt env.views tip (\_ -> return ())
  when (viewed == Nothing) $ fail ("no view of the database at " <> show (blockHashToHex tip))
  now <- seconds
  records <- readRecords env.db.db
  let pool = env.poolAt (encode tip)
      recorded = HashSet.fromList [txHash r.tx | r <- records]
  ids <- map snd <$> pool.page 0 0
  found <- concat <$> mapM pool.bodies (chunks [i | i <- ids, not (HashSet.member i recorded)])
  let held = toJudge [(td.tx, entered td) | (Just td, _) <- found] records
  -- a load of a full mempool takes minutes, during which the keeper
  -- judges nothing else: the log says that it runs, and how far it is
  env.note LevelInfo $
    T.unwords
      [ "The keeper loads the pool at",
        blockHashToHex tip <> ":",
        T.pack (show (length held)),
        "transactions to judge again,",
        T.pack (show (length records)),
        "from its records and",
        T.pack (show (length found)),
        "from Redis only"
      ]
  done <- newIORef (0 :: Int)
  (k, unread) <- passes done (length held) (newKeeper env.net env.config now, HashSet.empty) held
  -- a record that could not be judged, for want of what the chain says,
  -- is left as it is, for the next load: only a refusal deletes one
  mapM_
    (RocksDB.write env.db.db)
    (chunks (reconcileOps (recorded `HashSet.difference` unread) (K.transactions k)))
  env.note LevelInfo $
    T.unwords
      [ "The keeper took",
        T.pack (show (K.size k)),
        "of the",
        T.pack (show (length held)),
        "transactions of the pool in Redis and of its records,",
        T.pack (show (length found)),
        "of them from Redis only and",
        T.pack (show (length records)),
        "recorded, at",
        blockHashToHex tip
      ]
  resync
    env
    Holding
      { keeper = k,
        at = tip,
        owedIn = [],
        owedOut = [],
        dirty = True,
        lowFee = HashMap.empty,
        waiting = HashMap.empty,
        failed = HashSet.empty,
        stuck = 0,
        proofsWritten = Nothing
      }
  where
    entered td = case td.block of
      MemRef t -> fromIntegral t
      BlockRef {} -> fromIntegral td.timestamp :: Int64
    -- a child that came before its parent is judged again after it, as
    -- long as each pass takes one more. Gives the mempool, and the
    -- transactions that could not be judged for want of what the chain
    -- says (no view of the tip, or headers that cannot say where the
    -- chain stands)
    passes _ _ k [] = return k
    passes done total k todo = do
      ((k', unread), missing) <- foldM (one done total) (k, []) todo
      if null missing || length missing == length todo
        then return (k', unread)
        else passes done total (k', unread) (reverse missing)
    one done total ((k, unread), missing) (time, tx) = do
      n <- atomicModifyIORef' done (\d -> (d + 1, d + 1))
      when (n `mod` progressEvery == 0) . env.note LevelInfo $
        T.unwords
          [ "The keeper judged again",
            T.pack (show n),
            "of the",
            T.pack (show total),
            "transactions of its load, and holds",
            T.pack (show (K.size k))
          ]
      chainFor env tip k [tx] time >>= \case
        Nothing -> return ((k, HashSet.insert (txHash tx) unread), missing)
        Just chain -> case admit chain FromPeer tx k of
          (Admission {verdict = Missing _ _}, k') -> return ((k', unread), (time, tx) : missing)
          (_, k') -> return ((k', unread), missing)

-- | What the keeper said of a transaction that a peer sent, for the path
-- into the pool, with the refusal if it refused it.
data Judged = Judged
  { verdict :: !(I.Verdict TxHash),
    refusal :: !(Maybe TxRefusal)
  }

-- | Judge a transaction that a peer sent ('FromPeer'), or that the node of
-- the operator gave through its RPC ('FromNode'), if this store keeps the
-- pool: 'Nothing' if it does not. The mempool is brought to the tip first.
keeperOffer :: KeeperH -> (BlockHash -> BlockHash -> IO Path) -> BlockHash -> Origin -> Tx -> IO (Maybe Judged)
keeperOffer h wayTo tip origin tx =
  judge h wayTo tip origin tx <&> fmap (maybe (Judged I.Again Nothing) (judgedOf . (.verdict)))

-- | What the path into the pool is told of a verdict of the mempool.
judgedOf :: Verdict -> Judged
judgedOf = \case
  Entered _ -> Judged I.Settled Nothing
  Present -> Judged I.Settled Nothing
  Confirmed -> Judged I.Settled Nothing
  Refused refusal _
    | refusal.kind == TxNotJudged -> Judged I.Again (Just refusal)
    -- refused for its fee alone: the path into the pool is told that it
    -- is settled, so that it offers the children that wait for it, which
    -- may pay for it as a package (the reconsiderable refusals of Bitcoin
    -- Core)
    | refusal.reason `elem` feeOnly -> Judged I.Settled (Just refusal)
    | otherwise -> Judged I.Forged (Just refusal)
  Missing parents _ -> Judged (I.Orphan parents) Nothing

-- | Why a store that does not keep the pool has no verdict of the keeper.
data Unjudged
  = -- | no store of the fleet holds the lease of the keeper
    NoKeeper
  | -- | the keeper did not answer in time, or could not judge now
    NoAnswer
  deriving (Eq, Show, Enum, Bounded)

-- | The list in Redis of what the stores that do not keep the pool ask the
-- keeper to judge.
inboxKey :: FleetKeys -> ByteString
inboxKey keys = keys.prefix <> "fleet:inbox"

-- | The list in Redis where the keeper answers one request.
answerKey :: FleetKeys -> ByteString -> ByteString
answerKey keys rid = keys.prefix <> "fleet:answer:" <> rid

-- | The most requests that the inbox keeps: the oldest go first.
inboxMost :: Integer
inboxMost = 100000

-- | How long a store waits for the keeper to answer, in seconds.
answerWait :: Integer
answerWait = 10

-- | Ask the keeper to judge a transaction, from a store that does not
-- keep the pool, and wait for its verdict: the request goes to the inbox
-- in Redis, and the keeper answers it in a list of its own, which
-- expires half a minute after.
forward :: KeeperH -> Origin -> Tx -> IO (Either Unjudged Verdict)
forward h origin tx = getMonotonicTimeNSec >>= \start -> ask (start + fromIntegral answerWait * 1000000000)
  where
    env = h.env
    -- a keeper that could not judge yet, as while it follows the tip,
    -- is asked again until the time is up
    ask deadline =
      keeperOf env >>= \case
        Nothing -> return (Left NoKeeper)
        Just _ ->
          once deadline >>= \case
            Just (Just v) -> return (Right v)
            Just Nothing -> do
              now <- getMonotonicTimeNSec
              if now + 500000000 < deadline
                then threadDelay 500000 >> ask deadline
                else return (Left NoAnswer)
            Nothing -> return (Left NoAnswer)
    -- one request: 'Nothing' without an answer, @Just Nothing@ for a
    -- keeper that could not judge
    once deadline = handleAny (\_ -> return Nothing) $ do
      now <- getMonotonicTimeNSec
      rid <- C.pack . printf "%016x" <$> (randomIO :: IO Word64)
      let request = B.concat [originByte origin, rid, encode tx]
          wait = max 1 (fromIntegral ((deadline - min deadline now) `div` 1000000000))
      _ <- R.runRedis env.redis $ do
        _ <- R.rpush (inboxKey env.keys) (pure request)
        R.ltrim (inboxKey env.keys) (negate inboxMost) (-1)
      R.runRedis env.redis (R.blpop (pure (answerKey env.keys rid)) wait) <&> \case
        Right (Just (_, answer)) -> Just (decodeVerdict answer)
        _ -> Nothing

-- | The byte of an origin in a request.
originByte :: Origin -> ByteString
originByte = \case
  FromPeer -> "p"
  FromClient -> "c"
  FromNode -> "n"

-- | Judge what the stores that do not keep the pool asked, if this store
-- keeps it: wait a second for a request, then take a hundred at most,
-- and answer each.
drainInbox :: KeeperH -> (BlockHash -> BlockHash -> IO Path) -> Maybe BlockHash -> IO ()
drainInbox h wayTo tip =
  R.runRedis env.redis (R.blpop (pure (inboxKey env.keys)) 1) >>= \case
    Right (Just (_, first)) -> do
      rest <-
        R.runRedis env.redis (R.sendRequest ["LPOP", inboxKey env.keys, "99"]) <&> \case
          Right (R.MultiBulk (Just items)) -> [b | R.Bulk (Just b) <- items]
          _ -> []
      mapM_ serve (first : rest)
    _ -> return ()
  where
    env = h.env
    serve request = case parseRequest request of
      Nothing -> return ()
      Just (origin, rid, tx) -> do
        said <- case tip of
          Nothing -> return Nothing
          Just t -> join' <$> judge h wayTo t origin tx
        let answer = maybe "A" (encodeVerdict . (.verdict)) said
        void . R.runRedis env.redis $ do
          _ <- R.rpush (answerKey env.keys rid) (pure answer)
          R.pexpire (answerKey env.keys rid) 30000
    join' = fromMaybe Nothing
    parseRequest request = do
      (o, more) <- B.uncons request
      origin <- case o of
        112 -> Just FromPeer
        99 -> Just FromClient
        110 -> Just FromNode
        _ -> Nothing
      let (rid, body) = B.splitAt 16 more
      tx <- either (const Nothing) Just (decode body)
      Just (origin, rid, tx)

-- | A verdict as the keeper answers it in Redis. The other stores need
-- its class and its words, not the details of what entered.
encodeVerdict :: Verdict -> ByteString
encodeVerdict = \case
  Entered _ -> "E"
  Present -> "P"
  Confirmed -> "C"
  Refused r message ->
    B.concat
      [ "R",
        B.singleton (fromIntegral (fromEnum r.kind)),
        if r.punish then "1" else "0",
        TE.encodeUtf8 r.reason,
        "\n",
        TE.encodeUtf8 message
      ]
  Missing parents message ->
    let ps = take 255 parents
     in B.concat (["M", B.singleton (fromIntegral (length ps))] <> map encode ps <> [TE.encodeUtf8 message])

-- | A verdict from its answer in Redis. 'Nothing' for the answer of a
-- keeper that could not judge.
decodeVerdict :: ByteString -> Maybe Verdict
decodeVerdict answer = case B.uncons answer of
  Just (69, _) -> Just (Entered Took {replaced = [], fee = 0, vsize = 0, sigChecks = 0})
  Just (80, _) -> Just Present
  Just (67, _) -> Just Confirmed
  Just (82, more) -> do
    (k, more') <- B.uncons more
    (p, rest) <- B.uncons more'
    kind <- if fromIntegral k <= fromEnum (maxBound :: TxClass) then Just (toEnum (fromIntegral k)) else Nothing
    let (reason, message) = B.break (== 10) rest
    Just
      ( Refused
          TxRefusal {kind, reason = TE.decodeUtf8Lenient reason, punish = p == 49}
          (TE.decodeUtf8Lenient (B.drop 1 message))
      )
  Just (77, more) -> do
    (n, rest) <- B.uncons more
    let (hashes, message) = B.splitAt (32 * fromIntegral n) rest
    parents <- mapM (either (const Nothing) Just . decode) (pieces hashes)
    Just (Missing parents (TE.decodeUtf8Lenient message))
  _ -> Nothing
  where
    pieces b
      | B.null b = []
      | otherwise = let (x, y) = B.splitAt 32 b in x : pieces y

-- | The reasons of a refusal for the fee alone, which a child that pays
-- for the transaction can lift.
feeOnly :: [Text]
feeOnly = ["min relay fee not met", "mempool min fee not met"]

-- | Judge a transaction that a client of the web server submits, if this
-- store keeps the pool: the verdict of @sendrawtransaction@. 'Nothing'
-- if this store does not keep the pool, and @Just Nothing@ if it could
-- not judge now.
keeperSubmit :: KeeperH -> (BlockHash -> BlockHash -> IO Path) -> BlockHash -> Tx -> IO (Maybe (Maybe Verdict))
keeperSubmit h wayTo tip tx = fmap (fmap (.verdict)) <$> judge h wayTo tip FromClient tx

-- | The double-spend proofs of the mempool, each with the transaction
-- that it is attached to, while this store keeps the pool: none on
-- Bitcoin.
keeperProofs :: KeeperH -> IO [(DoubleSpendProof, TxHash)]
keeperProofs h = maybe [] (K.proofs . (.keeper)) <$> readMVar h.holding

-- | A double-spend proof as the pool in Redis keeps it: the proof, and the
-- transaction of the mempool that it is attached to.
data ProofEntry = ProofEntry
  { proof :: !DoubleSpendProof,
    txid :: !TxHash
  }
  deriving (Eq, Show)

-- | The hash of the proofs of the pool in Redis: the id of each proof in
-- hexadecimal to its transaction (32 bytes) and the proof as the network
-- sends it. Only the keeper writes it, whole, when its proofs change.
proofsKey :: FleetKeys -> ByteString
proofsKey keys = keys.prefix <> "fleet:dsproofs"

-- | The hash from the id of a transaction of the pool, in hexadecimal, to
-- the id of the proof attached to it.
proofTxKey :: FleetKeys -> ByteString
proofTxKey keys = keys.prefix <> "fleet:dsproof-tx"

-- | The id of a proof in hexadecimal, its bytes reversed as Bitcoin Cash
-- Node shows a @uint256@ (@GetHex@), like the id of a transaction.
dspIdHex :: DspId -> Text
dspIdHex i = txHashToHex (TxHash i.get)

-- | Write the double-spend proofs of the mempool to Redis, if they changed
-- since the last writing: the two hashes are replaced in one
-- transaction of Redis, so that a reader sees the old set or the new one.
-- A proof is small and a mempool holds few, so the whole set is written.
writeProofs :: KeeperEnv -> Holding -> IO Holding
writeProofs env hd
  | hd.proofsWritten == Just ids = return hd
  | otherwise = do
      let entries = [(TE.encodeUtf8 (dspIdHex d.dspId), encode h <> encodeProof d) | (d, h) <- ps]
          byTx = [(TE.encodeUtf8 (txHashToHex h), TE.encodeUtf8 (dspIdHex d.dspId)) | (d, h) <- ps]
      r <- R.runRedis env.redis . R.multiExec $ do
        _ <- R.del (proofsKey env.keys :| [proofTxKey env.keys])
        forM_ (nonEmpty entries) (void . R.hmset (proofsKey env.keys))
        forM_ (nonEmpty byTx) (void . R.hmset (proofTxKey env.keys))
        return (pure ())
      case r of
        R.TxSuccess () -> return hd {proofsWritten = Just ids}
        _ -> return hd
  where
    ps = K.proofs hd.keeper
    ids = HashSet.fromList [d.dspId | (d, _) <- ps]

-- | A proof as @getdsproof@ of Bitcoin Cash Node shows it: the fields of
-- its verbosity 1 and 3 that the pool of a store has. @hex@ is the proof
-- as the network sends it; @dspid@, @txid@ and @outpoint@ are as in the
-- node; each spender has the fields of the signature hash and its pushes
-- as a script in hexadecimal (@pushdata.hex@). Left out: @descendants@,
-- which the pool does not keep, and @pushdata.asm@.
proofValue :: ProofEntry -> A.Value
proofValue e =
  A.object
    [ "hex" .= encodeHex (encodeProof d),
      "dspid" .= dspIdHex d.dspId,
      "txid" .= e.txid,
      "outpoint" .= A.object ["txid" .= d.outPoint.hash, "vout" .= d.outPoint.index],
      "spenders" .= map spender [d.spender1, d.spender2]
    ]
  where
    d = e.proof
    hash256 h = txHashToHex (TxHash h)
    spender (sp :: Spender) =
      A.object
        [ "txversion" .= sp.txVersion,
          "sequence" .= sp.outSequence,
          "locktime" .= sp.lockTime,
          "hashprevoutputs" .= hash256 sp.hashPrevOutputs,
          "hashsequence" .= hash256 sp.hashSequence,
          "hashoutputs" .= hash256 sp.hashOutputs,
          "pushdata" .= A.object ["hex" .= encodeHex (encode (H.Script (map opPushData sp.pushData)))]
        ]

-- | The ids of the double-spend proofs of the pool in Redis, in
-- hexadecimal (@getdsprooflist@ of Bitcoin Cash Node).
readProofIds :: R.Connection -> FleetKeys -> IO [Text]
readProofIds conn keys =
  R.runRedis conn (R.hkeys (proofsKey keys)) <&> \case
    Right ids -> map TE.decodeUtf8Lenient ids
    Left _ -> []

-- | A double-spend proof of the pool in Redis by its id, or by the id of
-- the transaction that it is attached to (@getdsproof@ of Bitcoin Cash
-- Node), both in hexadecimal.
readProof :: R.Connection -> FleetKeys -> Text -> IO (Maybe ProofEntry)
readProof conn keys i = R.runRedis conn $ do
  byTx <- R.hget (proofTxKey keys) (TE.encodeUtf8 i)
  let dsp = case byTx of
        Right (Just d) -> d
        _ -> TE.encodeUtf8 i
  R.hget (proofsKey keys) dsp <&> \case
    Right (Just bytes) | B.length bytes > 32 -> do
      h <- either (const Nothing) Just (decode (B.take 32 bytes))
      d <- either (const Nothing) Just (decodeProof (B.drop 32 bytes))
      Just ProofEntry {proof = d, txid = h}
    _ -> Nothing

-- | Judge a transaction with the mempool, and write to the view what it
-- changed.
judge :: KeeperH -> (BlockHash -> BlockHash -> IO Path) -> BlockHash -> Origin -> Tx -> IO (Maybe (Maybe Admission))
judge h wayTo tip origin tx = modifyMVar h.holding $ \case
  Nothing ->
    -- no store keeps the pool yet, or this one is about to: ask again,
    -- so that nothing enters the pool unjudged
    keeperOf env <&> \case
      Just other | other /= env.name -> (Nothing, Nothing)
      _ -> (Nothing, Just Nothing)
  -- the fleet tip moved while the keeper read the pool: it cannot say
  -- now, and is asked again; it keeps the mempool that it had, as for any
  -- turn that fails
  Just hd0 -> handle (\TipMoved -> return (Just hd0, Just Nothing)) $ do
    hd <- catchUp env wayTo tip hd0
    if hd.at /= tip
      then return (Just hd, Just Nothing)
      else do
        now <- seconds
        chainFor env tip hd.keeper [tx] now >>= \case
          Nothing -> return (Just hd, Just Nothing)
          Just chain -> do
            let (adm0, k) = admit chain origin tx hd.keeper
            record env [(tx, now) | Entered _ <- [adm0.verdict]] [d.txid | d <- adm0.departed]
            counted tx adm0
            hd1 <- remember adm0 <$> written now tx adm0 hd {keeper = k}
            (adm, hd2) <- case pairOf adm0 hd1 of
              Just (parent, child)
                | origin == FromPeer && HashSet.member (txHash child) hd1.failed ->
                    return (adm0 `saying` packageRefused, hd1)
                | origin == FromPeer -> package now parent child adm0 hd1
              _ -> return (adm0, hd1)
            return (Just hd2, Just (Just adm))
  where
    env = h.env
    counted t adm = case adm.verdict of
      Entered took -> poolAccepted env.validation t took.sigChecks
      Refused {} -> poolRefused env.validation
      _ -> return ()
    -- what Bitcoin Core keeps to try a package of one parent and one
    -- child: a parent refused for its fee alone, a child that lacks one
    -- parent
    remember adm hd = case adm.verdict of
      Refused r _ | r.reason `elem` feeReasons -> hd {lowFee = bounded (txHash tx) tx hd.lowFee}
      Missing [p] _ -> hd {waiting = bounded p tx hd.waiting}
      _ -> hd
    bounded key v m
      | HashMap.size m >= 1000 = HashMap.singleton key v
      | otherwise = HashMap.insert key v m
    feeReasons = feeOnly
    pairOf adm hd = case adm.verdict of
      Refused r _ | r.reason `elem` feeReasons -> (tx,) <$> HashMap.lookup (txHash tx) hd.waiting
      Missing [p] _ -> (,tx) <$> HashMap.lookup p hd.lowFee
      _ -> Nothing
    -- the parent and the child judged together, at the fee rate of both;
    -- the verdict on the transaction that came is the one of the package
    -- if the child entered
    package now parent child adm0 hd =
      chainFor env tip hd.keeper [parent, child] now >>= \case
        Nothing -> return (adm0, hd)
        Just chain -> do
          let (pkg, k) = admitPackage chain [parent, child] hd.keeper
              verdictOf t = lookup (txHash t) pkg.results
          record env [(t, now) | t <- [parent, child], Just (Entered _) <- [verdictOf t]] [d.txid | d <- pkg.departed]
          let cleared =
                hd
                  { keeper = k,
                    lowFee = HashMap.delete (txHash parent) hd.lowFee,
                    waiting = HashMap.delete (txHash parent) hd.waiting
                  }
          case verdictOf child of
            Just (Entered _) -> do
              env.note LevelDebug ("A package of " <> txHashToHex (txHash parent) <> " and its child entered the pool")
              hd' <- foldM (\acc t -> maybe (return acc) (writeOne now t acc) (verdictOf t)) cleared [parent, child]
              out <- withdrawSome env tip [d.txid | d <- pkg.departed, d.why /= Replaced]
              forM_ [(t, v) | t <- [parent, child], Just v <- [verdictOf t]] (uncurry countedV)
              let v = fromMaybe adm0.verdict (verdictOf tx)
              let adm = Admission {verdict = v, departed = pkg.departed, madeProofs = []}
              return (adm, hd' {owedOut = out <> hd'.owedOut})
            childSaid -> do
              let failed
                    | HashSet.size hd.failed >= 1000 = HashSet.singleton (txHash child)
                    | otherwise = HashSet.insert (txHash child) hd.failed
                  v
                    | txHash tx == txHash child = case childSaid of
                        Just r@(Refused {}) -> r
                        _ -> packageRefused
                    | otherwise = adm0.verdict
              return (adm0 `saying` v, hd {keeper = k, failed})
    saying adm v = Admission {verdict = v, departed = adm.departed, madeProofs = adm.madeProofs}
    packageRefused =
      Refused
        TxRefusal {kind = TxNotRelayed, reason = "package-not-accepted", punish = False}
        "the package of this transaction and its parent was refused"
    countedV t v = counted t Admission {verdict = v, departed = [], madeProofs = []}
    writeOne now t hd = \case
      Entered Took {replaced} ->
        offerOne env tip hd.keeper t now replaced <&> \case
          Written -> hd
          Owed -> hd {owedIn = txHash t : hd.owedIn}
          Differs -> hd {dirty = True}
      _ -> return hd
    written now t adm hd = do
      let others = [d.txid | d <- adm.departed, d.why /= Replaced || notEntered adm]
      unless (null adm.departed) . env.note LevelDebug $
        T.unwords
          ( txHashToHex (txHash t)
              : "made leave the pool:"
              : [txHashToHex d.txid <> " (" <> whyText d.why <> ")" | d <- adm.departed]
          )
      forM_ adm.madeProofs $ \(_, on) ->
        env.note LevelInfo ("A double-spend proof of " <> txHashToHex on <> " was made or claimed")
      hd1 <- writeOne now t hd adm.verdict
      out <- withdrawSome env tip others
      return hd1 {owedOut = out <> hd1.owedOut}
    notEntered adm = case adm.verdict of
      Entered _ -> False
      _ -> True
