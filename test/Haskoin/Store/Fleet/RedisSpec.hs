module Haskoin.Store.Fleet.RedisSpec
  ( spec,
    withRedis,
    keeperTenure,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent.Async (Async, async, poll, wait, waitCatch)
import Control.Exception (catch, finally, try)
import Control.Monad (foldM_, forM, forM_, mfilter, unless, void)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (encode, getBE, putBE, runGet, runPut)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (isLeft)
import Data.Functor ((<&>))
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (permutations, sort, sortOn)
import Data.List.NonEmpty qualified as NonEmpty
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    encodeHex,
    txHash,
  )
import Haskoin.Store.Database.Types (CategorySummary (..), MemSummary (..), PoolTokens (..))
import Haskoin.Store.Fleet (Held (..), Time, ballotValue, nextValue)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Atomic.Redis (insist)
import Haskoin.Store.Fleet.Lease (releaseLease)
import Haskoin.Store.Fleet.Member (changeOfWay, randomNumber)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Layout (Names (..), alive, poolNames, readLife, readRecord)
import Haskoin.Store.Fleet.Pool.Layout qualified as L
import Haskoin.Store.Fleet.Pool.Write qualified as W
import Haskoin.Store.Fleet.PoolSums qualified as P
import Haskoin.Store.Fleet.Proofs (writeProofSet)
import Haskoin.Store.Fleet.Redis
import Haskoin.Store.Integration.Backoff (holdsWithin)
import Haskoin.Store.Integration.Valkey (Valkey (..), withValkey)
import Haskoin.Store.Startup (redisConnectInfo)
import System.Timeout (timeout)
import Test.Hspec
import Test.QuickCheck

-- | The tenure of the keeper of the pool under these keys, taken for a
-- long lease by store @a@ if no store keeps: a test that writes the pool
-- writes as the keeper, whose tenure every write names ('D.fenced'), and
-- moves the tip to the newest block that @a@ reported.
keeperTenure :: Redis.Connection -> FleetKeys -> IO Tenure
keeperTenure conn keys =
  Redis.runRedis conn (Redis.get (keys.prefix <> "fleet:tenure")) >>= \case
    Right (Just t) -> return (Tenure t)
    _ ->
      holdLease conn keys "a" Nothing 3600000 Nothing >>= \case
        TakenAnew t -> return t
        other -> fail ("The keeping was not taken: " <> show other)

-- | The keeping of the pool for a store of this name, as its turn takes,
-- renews or gives it up ('D.hold'), for a lease of so many milliseconds,
-- with the tenure that it holds, if any, and its node's best block and
-- where it stands, if its node said one: the store has that block, so its
-- newest one stands there too. A new tenure is drawn at random.
holdLease ::
  Redis.Connection -> FleetKeys -> ByteString -> Maybe Tenure -> Word64 -> Maybe (ByteString, Held) -> IO Lease
holdLease conn keys name mine lease best = do
  fresh <- randomNumber
  insist conn (D.hold (D.poolKeys keys.prefix) name mine fresh (toInteger lease) Nothing keys.size best (snd <$> best))

-- | A store reports its recent blocks, newest first, under a lease of so
-- many milliseconds ('D.report'), with its ballot ('ballotValue'), if it
-- has one. A store of the program reports in its turn ('D.turn').
fleetVote ::
  Redis.Connection -> FleetKeys -> Maybe Time -> Time -> ByteString -> [ByteString] -> Maybe ByteString -> IO ()
fleetVote conn keys clock term store blocks ballot =
  insist conn $
    D.report (D.poolKeys keys.prefix) store (toInteger term) (toInteger <$> clock) (B.concat blocks) ballot

-- | 'fleetVote' with no ballot.
fleetReport :: Redis.Connection -> FleetKeys -> Maybe Time -> Time -> ByteString -> [ByteString] -> IO ()
fleetReport conn keys clock term store blocks = fleetVote conn keys clock term store blocks Nothing

-- | The keeper says which block it holds next, under its tenure
-- ('D.propose'): whether it still keeps.
fleetPropose :: Redis.Connection -> FleetKeys -> Tenure -> ByteString -> Held -> IO Bool
fleetPropose conn keys t b held = insist conn (D.propose (D.poolKeys keys.prefix) t (nextValue b held))

-- | The stores that have a lease, with the time each runs out, in
-- milliseconds. Leases that ran out are in it until the next report.
fleetLive :: Redis.Connection -> FleetKeys -> IO [(ByteString, Time)]
fleetLive conn keys =
  Redis.runRedis conn (Redis.hgetall (keys.prefix <> "fleet:lease")) >>= \case
    Right fields -> return (map (fmap (maybe 0 (fromIntegral . fst) . C.readInteger)) fields)
    Left e -> fail (show e)

-- | Each store's ballot, with its recent blocks, as Redis keeps them
-- (@fleet:votes@ and @fleet:recent@), what the rules of the keeping read
-- ('D.hold'). A ballot that does not read fails.
ballotsIn :: Redis.Connection -> FleetKeys -> IO (Map.Map ByteString (F.Ballot ByteString, [ByteString]))
ballotsIn conn keys = do
  votes <- Redis.runRedis conn (Redis.hgetall keys.votes) >>= either (fail . show) return
  recents <- Redis.runRedis conn (Redis.hgetall keys.recent) >>= either (fail . show) return
  ballots <- maybe (fail "A ballot that does not read") return (traverse (traverse F.readBallot) votes)
  let recent s = maybe [] (chunk keys.size) (lookup s recents)
      chunk n bytes
        | B.null bytes = []
        | otherwise = B.take n bytes : chunk n (B.drop n bytes)
  return (Map.fromList [(s, (b, recent s)) | (s, b) <- ballots])

-- | The tenure of a keeping that was taken anew, or a failure.
taken :: Lease -> IO Tenure
taken = \case
  TakenAnew t -> return t
  other -> fail ("The keeping was not taken anew: " <> show other)

-- | One read of the pool ('poolRead'), as the first read of a request
-- that answers from a tip: its rows, or 'Nothing' when the tip is another.
readPool ::
  Redis.Connection -> FleetKeys -> Int -> Maybe ByteString -> ByteString -> [ByteString] -> IO (Maybe [ByteString])
readPool conn keys tsize tip what args = do
  pin <- newPin (fromMaybe "" tip)
  (Just <$> poolRead conn keys tsize pin what args) `catch` \TipMoved -> return Nothing

-- | 'poolPut' of one transaction as the keeper ('keeperTenure').
keeperPut :: Redis.Connection -> FleetKeys -> Int -> PoolTx -> IO Bool
keeperPut conn keys tsize tx = do
  t <- keeperTenure conn keys
  putAt conn keys tsize t [tx]

-- | 'poolPut' planned at the fleet tip that Redis has now.
putAt :: Redis.Connection -> FleetKeys -> Int -> Tenure -> [PoolTx] -> IO Bool
putAt conn keys tsize t txs = fleetTip conn keys >>= \tip -> poolPut conn keys tsize t tip txs

-- | 'poolWithdraw' as the keeper ('keeperTenure').
keeperWithdraw :: Redis.Connection -> FleetKeys -> Int -> [ByteString] -> IO (Maybe [ByteString])
keeperWithdraw conn keys tsize ts = do
  t <- keeperTenure conn keys
  poolWithdraw conn keys tsize t ts

-- | 'fleetCommitTelling' that tells nothing, as the keeper ('keeperTenure').
fleetCommit ::
  Redis.Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  Maybe ByteString ->
  ByteString ->
  Maybe PoolChange ->
  [ByteString] ->
  IO Moved
fleetCommit conn keys tsize clock seen target known path = do
  t <- keeperTenure conn keys
  fst <$> fleetCommitTelling (\_ -> return ()) conn keys tsize clock t seen target known path

-- | Of these transactions, which the pool has at the published version.
fleetSettled :: Redis.Connection -> FleetKeys -> [ByteString] -> IO [Bool]
fleetSettled conn keys ts = do
  held <- map fst <$> poolLiving conn keys
  return (map (`elem` held) ts)

-- | The transactions of the pool at the version that readers read, each
-- with its record ("Haskoin.Store.Fleet.Pool.Layout"), by their ids.
poolLiving :: Redis.Connection -> FleetKeys -> IO [(ByteString, PoolTx)]
poolLiving conn keys = do
  let n = poolNames keys.prefix
      ok = either (fail . show) return
  v <- Redis.runRedis conn (Redis.get n.published) >>= ok <&> maybe 0 (maybe 0 fst . C.readInteger)
  lives <- Redis.runRedis conn (Redis.hgetall n.life) >>= ok
  fmap concat . forM (sort lives) $ \(t, life) ->
    if maybe False (alive v) (readLife life)
      then
        Redis.runRedis conn (Redis.hget n.tx t) >>= ok >>= \case
          Just r -> either fail (\x -> return [(t, x)]) (readRecord t r)
          Nothing -> fail "A transaction of the pool without its record"
      else return []

-- | The fleet tip, the recent blocks that each store last reported,
-- newest first, and when the lease of each store runs out: the model of
-- what a store's turn step (@turn@ of "Haskoin.Store.Fleet.Pool.Decide")
-- and the move of @fleetCommit@ keep, which the property \"does what the
-- rules say\" compares them with.
data Fleet s b = Fleet {tip :: !(Maybe b), recents :: !(Map.Map s [b]), leases :: !(Map.Map s Time)}

-- | A fleet that no store has joined.
empty :: Fleet s b
empty = Fleet {tip = Nothing, recents = Map.empty, leases = Map.empty}

-- | The stores whose lease has not run out.
live :: Time -> Fleet s b -> Map.Map s Time
live now fleet = Map.filter (> now) fleet.leases

-- | Note the recent blocks of a store, newest first, and its lease.
report :: (Ord s) => Time -> Time -> s -> [b] -> Fleet s b -> Fleet s b
report now lease store blocks fleet =
  fleet
    { recents = Map.insert store blocks fleet.recents,
      leases = Map.insert store (now + lease) fleet.leases
    }

-- | The block that the keeper moves the tip to: its newest, while its
-- lease runs.
newest :: (Ord s) => Time -> s -> Fleet s b -> Maybe b
newest now keeper fleet
  | Map.member keeper (live now fleet) = Map.lookup keeper fleet.recents >>= listToMaybe
  | otherwise = Nothing

-- | What became of an attempt to move the tip.
data Move s b = Moves !(Fleet s b) | Keeps | Beaten

-- | The keeper moves the tip to its newest block, given the tip that it
-- saw.
move :: (Ord s, Eq b) => Time -> s -> Maybe b -> Fleet s b -> Move s b
move now keeper seen fleet
  | seen /= fleet.tip = Beaten
  | otherwise = case newest now keeper fleet of
      Just b | Just b /= fleet.tip -> Moves Fleet {tip = Just b, recents = fleet.recents, leases = fleet.leases}
      _ -> Keeps

-- | A step of a fleet of three stores with blocks numbered from 0 to 9:
-- @a@, which keeps, @b@ and @c@.
data Step
  = -- | a store reports some blocks
    Reports !Int ![Word32]
  | -- | a store tries to move the tip: from the tip as it is, or from
    -- another block, as one that was beaten to it would
    Shift !(Maybe Word32)
  | -- | milliseconds pass
    Wait !Time
  deriving (Show)

instance Arbitrary Step where
  arbitrary =
    frequency
      [ (5, Reports <$> choose (0, 2) <*> blocks),
        (4, pure (Shift Nothing)),
        (1, Shift . Just <$> choose (0, 9)),
        (2, Wait <$> choose (1, 6))
      ]
    where
      blocks = choose (0, 5) >>= \n -> vectorOf n (choose (0, 9))

-- | Until a client of the Redis waits in a read that blocks, or the
-- reader has ended, which the test then sees: a reader that waits is one
-- that went as far as Redis.
-- Redis lists the client so (@CLIENT LIST@, the flag @b@ among its
-- flags) once the read is blocked.
waiting :: Redis.Connection -> Async a -> IO ()
waiting conn reader = do
  let blocked line = any (maybe False (C.elem 'b') . C.stripPrefix "flags=") (C.words line)
      look = do
        ended <- isJust <$> poll reader
        listed <- Redis.runRedis conn (Redis.sendRequest ["CLIENT", "LIST"])
        return (ended || either (const False) (any blocked . C.lines) listed)
  seen <- holdsWithin 60 look
  unless seen $ do
    listed <- Redis.runRedis conn (Redis.sendRequest ["CLIENT", "LIST"])
    expectationFailure ("The reader does not wait in Redis: " <> show (listed :: Either Redis.Reply ByteString))

spec :: Spec
spec = do
  -- what a keeper wrote ahead of the readers and never published shows to
  -- no reader, whatever the order of its write, the loss of its tenure,
  -- and the next keeper's discard and first published batch
  describe "a change of keeper with writes ahead" $
    sequential $
      aroundAll withRedis $
        it "never shows what the old keeper wrote ahead, in every order of the steps of both keepers" $
          \(conn, fresh) -> forM_ (permutations [minBound .. maxBound]) $ \order -> do
            keys <- fresh
            wipedAfter conn [keys] (handOver conn keys order)
  -- the stores of a fleet share one Redis, and while a fleet is deployed
  -- they are of two versions: what one writes there the other reads. The
  -- bytes here are worked out by hand from the rules that the store had
  -- when it wrote them with cereal (numbers with the high byte first, a
  -- time upside down in a stamp), not taken from what the program writes
  describe "the bytes of the fleet in Redis" $ do
    it "writes a record as it was" $
      encodeHex (L.record pinnedTx)
        `shouldBe` T.concat
          [ "000000006553f100",
            "00000001" <> "00080707070707070707",
            "00000004" <> "626f6479",
            "00000003",
            "00" <> "000461646472",
            "02" <> "000461646472" <> "00080000000100000000" <> "00000000000002bc" <> "000173",
            "03" <> "01000461646472" <> "00080000000100000009" <> "000463636363" <> "000000000000000a" <> "01",
            "01" <> "0000000000000222" <> "000173"
          ]
    it "writes the posting of an address as it was, behind the stamp of its time upside down" $
      map (fmap encodeHex) (L.addressPostings pinnedTx)
        `shouldBe` [ ( "addr",
                       T.concat
                         [ "000461646472",
                           "ffffffff9aac0eff" <> "00000001",
                           "02" <> "00080000000100000000" <> "00000000000002bc" <> "000173",
                           "03" <> "00080000000100000009" <> "000463636363" <> "000000000000000a" <> "01"
                         ]
                     )
                   ]
    it "writes the posting of a category as it was, behind the stamp of its time upside down" $
      map encodeHex (L.categoryPostings pinnedTx)
        `shouldBe` [ T.concat
                       [ "000463636363",
                         "ffffffff9aac0eff" <> "00000001",
                         "03" <> "01000461646472" <> "00080000000100000009" <> "000000000000000a" <> "01",
                         "01" <> "0000000000000222" <> "000173"
                       ]
                   ]
    it "writes what spends an output as it was" $
      encodeHex (L.spentMember (out 1 0) (block 2) 258) `shouldBe` "0000000100000000" <> "00000002" <> "00000102"
    -- a vote behind a byte that says there is one, its block and its
    -- letter each behind its length in eight bytes; a work that fits 32
    -- bits behind the byte 0, and a larger one behind the byte 1, its
    -- sign and the count of its bytes in eight, lowest byte first
    it "writes the ballot of a store as it was" $ do
      encodeHex (ballotValue (Just ("blok", F.Agrees)) Held {height = 258, work = 5})
        `shouldBe` "01" <> "0000000000000004626c6f6b" <> "000000000000000161" <> "00000102" <> "0000000005"
      encodeHex (ballotValue Nothing Held {height = 258, work = 2 ^ (64 :: Int)})
        `shouldBe` "00" <> "00000102" <> "0101" <> "0000000000000009" <> "000000000000000001"
    it "writes the block that the keeper holds next as it was" $
      encodeHex (nextValue "blok" Held {height = 258, work = 5}) `shouldBe` "626c6f6b" <> "00000102" <> "0000000005"
  -- a fold kept under the version of the last change of its address or
  -- category is the fold that the postings give, at every version that a
  -- request may hold, whatever the keeper did since
  describe "the folds of the pool kept for each change" $ sequential $ aroundAll withRedis $ do
    -- a kept fold is read by every store of the fleet, also by one of
    -- another version while the fleet is deployed. The bytes are worked
    -- out by hand from what the store kept with cereal: a summary behind a byte that
    -- says there is one; the tokens as a list behind how many it has, in
    -- eight bytes, each a name behind its length in eight bytes and eight
    -- numbers of eight bytes; every number with its high byte first
    it "are kept in the bytes that they were kept in" $ \(conn, fresh) -> do
      keys <- fresh
      wipedAfter conn [keys] $ do
        let n = poolNames keys.prefix
            tenure = Tenure "keeper"
        void . Redis.runRedis conn . Redis.mset $
          (keys.prefix <> "fleet:tenure", tenure.word) NonEmpty.:| [(keys.tip, "tip"), (n.tips, "0")]
        W.write conn n 4 tenure W.noChange {W.put = [pinnedTx], W.at = W.AtTip (Just "tip")} >>= \case
          Just _ -> return ()
          Nothing -> expectationFailure "A write of the keeper was refused"
        pin <- newPin "tip"
        void (poolRead conn keys 4 pin "page" ["", "1"])
        let folds = do
              s <- poolFolds conn keys 4 pin 0 "a" "s" L.summarise ["addr"]
              t <- poolFolds conn keys 4 pin 0 "a" "t" (L.tokenTotals (Just . (.category))) ["addr"]
              c <- poolFolds conn keys 4 pin 0 "c" "c" L.categoryTotals ["cccc"]
              h <- poolFolds conn keys 4 pin 0 "c" "h" (L.tokenTotals (.address)) ["cccc"]
              return (s, t, c, h)
            tokens = PoolTokens 1 10 1 1 0 0 0 10
            folded =
              ( [Just (MemSummary 1 700 1 0 0 0 0)],
                [[("cccc", tokens)]],
                [Just (CategorySummary 1 1 0)],
                [[("addr", tokens)]]
              )
            one = "0000000000000001"
            none = "0000000000000000"
            tokensHex = T.concat [one, "000000000000000a", one, one, none, none, none, "000000000000000a"]
        -- folded from the postings, and kept
        folds `shouldReturn` folded
        kept <- Redis.runRedis conn (Redis.hgetall n.memo) >>= either (fail . show) return
        Map.fromList [(field, encodeHex (keptFold value)) | (field, value) <- kept]
          `shouldBe` Map.fromList
            [ ("saaddr", T.concat ["01", one, "00000000000002bc", one, none, none, none, none]),
              ("taaddr", T.concat [one, "0000000000000004" <> "63636363", tokensHex]),
              ("cccccc", T.concat ["01", one, one, none]),
              ("hccccc", T.concat [one, "0000000000000004" <> "61646472", tokensHex])
            ]
        -- read as they are kept
        folds `shouldReturn` folded
    -- every order of three of a put, a withdrawal, a confirmation, a
    -- publication and a clean-up
    it "are the folds of the postings, for a new request and for one that began before, in every order" $
      \(conn, fresh) ->
        once . conjoin $
          map
            ( \steps -> ioProperty $ do
                keys <- fresh
                wipedAfter conn [keys] (keptFolds conn keys steps)
            )
            (upTo 3 foldSteps)
    it "are the folds of the postings, for a new request and for one that began before" $ \(conn, fresh) ->
      property $ \steps -> ioProperty $ do
        keys <- fresh
        wipedAfter conn [keys] (keptFolds conn keys steps)
  -- the read of the events of the fleet waits in Redis without a period:
  -- an event ends it, and so does the death of its Redis, in the thread
  -- that waits ('fleetEventsAfter')
  describe "a read of the events that waits without end" $ do
    it "returns at the next event, and not before" $ withRedis $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys Nothing 60000 "a" [block 1]
      fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
      end <- fleetEventsEnd conn keys
      reader <- async (fleetEventsAfter conn keys end 0)
      waiting conn reader
      early <- poll reader
      keeperPut conn keys 4 (txOf 7 [out 0 0]) `shouldReturn` True
      told <- timeout 60000000 (wait reader)
      (isNothing early, map snd <$> told) `shouldBe` (True, Just [FleetEntered (block 7)])
    it "throws in the thread that waits when its Redis is killed" $ withValkey $ \valkey -> do
      conn <- Redis.checkedConnect (either error id (redisConnectInfo valkey.url))
      let keys = fleetKeys "killed:" 4
      end <- fleetEventsEnd conn keys
      reader <- async (fleetEventsAfter conn keys end 0)
      waiting conn reader
      early <- poll reader
      valkey.kill
      ended <- timeout 60000000 (waitCatch reader)
      (isNothing early, isLeft <$> ended) `shouldBe` (True, Just True)
  -- a move over a reorganisation leaves no transaction in the pool that
  -- spends what is nowhere, that the new blocks confirm, or that conflicts
  -- with them, from the step that publishes it until the mirror has put
  -- back what the node took back ('changeOfWay')
  describe "a move of the tip over a reorganisation" $ sequential $ aroundAll withRedis $ do
    it "leaves only what the chain at the new tip lets be, in each small reorganisation of 'smallReorgs'" $
      \(conn, fresh) ->
        once . conjoin $
          map
            ( \r -> ioProperty $ do
                keys <- fresh
                wipedAfter conn [keys] (reorganising conn keys (reorgWorld r))
            )
            smallReorgs
    it "leaves only what the chain at the new tip lets be, from its step until the mirror puts back the rest" $
      \(conn, fresh) -> property $ \r -> ioProperty $ do
        keys <- fresh
        wipedAfter conn [keys] (reorganising conn keys (reorgWorld r))
  describe "fleet tip in Redis" $ sequential $ aroundAll withRedis $ do
    -- every order of four of two reports, a move from the tip and from
    -- another block, and a wait: two waits make a lease run out, at the
    -- millisecond that it ends
    it "does what the rules say, step by step, in every order of four steps" $ \(conn, fresh) ->
      forM_ (upTo 4 [Reports 0 [1], Reports 1 [2, 1], Shift Nothing, Shift (Just 1), Wait 5]) $ \steps -> do
        keys <- fresh
        wipedAfter conn [keys] $
          foldM_ (check conn keys) (empty :: Fleet ByteString ByteString, 1000) steps
    it "does what the rules say, step by step" $ \(conn, fresh) ->
      property $ \steps -> ioProperty $ do
        keys <- fresh
        wipedAfter conn [keys] $
          foldM_ (check conn keys) (empty :: Fleet ByteString ByteString, 1000) (steps :: [Step])
    it "gives the keeping up only for the store that has it" $ \(conn, fresh) -> do
      keys <- fresh
      a <- holdLease conn keys "a" Nothing 60000 Nothing >>= taken
      holdLease conn keys "b" Nothing 60000 Nothing `shouldReturn` NotHeld
      -- a store that does not keep gives up nothing
      releaseLease conn keys (Tenure "b:1") 60000
      holdLease conn keys "b" Nothing 60000 Nothing `shouldReturn` NotHeld
      holdLease conn keys "a" (Just a) 60000 Nothing `shouldReturn` Renewed
      -- the keeper does, and the next store to ask takes it at once
      releaseLease conn keys a 60000
      void (holdLease conn keys "b" Nothing 60000 Nothing >>= taken)
    it "carries out the writes of the keeper's tenure only" $ \(conn, fresh) -> do
      keys <- fresh
      let k = D.poolKeys keys.prefix
          status =
            KeeperStatus {synced = True, primed = True, dirty = False, known = 0, held = 1, refilling = False}
      a <- insist conn (D.hold k "a" Nothing "1" 10000 (Just 1000) 32 Nothing Nothing) >>= taken
      fleetReport conn keys Nothing 60000 "a" [block 1]
      fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
      putAt conn keys 4 a [(txOf 7 [out 0 0])] `shouldReturn` True
      -- a renews, then stalls past its lease, and b takes the keeping
      insist conn (D.hold k "a" (Just a) "2" 10000 (Just 5000) 32 Nothing Nothing) `shouldReturn` Renewed
      insist conn (D.hold k "b" Nothing "3" 10000 (Just 40000) 32 Nothing Nothing) >>= \case
        TakenAnew b -> do
          -- a wakes: none of its writes is carried out
          putAt conn keys 4 a [(txOf 8 [out 0 1])] `shouldReturn` False
          poolWithdraw conn keys 4 a [block 7] `shouldReturn` Nothing
          keeperSay conn keys a status `shouldReturn` False
          writeProofSet conn keys a [] `shouldReturn` False
          poolSpends conn keys `shouldReturn` [(block 7, out 0 0)]
          -- b writes
          putAt conn keys 4 b [(txOf 8 [out 0 1])] `shouldReturn` True
          poolWithdraw conn keys 4 b [block 7] `shouldReturn` Just [block 7]
          keeperSay conn keys b status `shouldReturn` True
        other -> expectationFailure ("b did not take the keeping: " <> show other)
    it "draws a new tenure at each taking, so that an old one writes nothing" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys Nothing 60000 "a" [block 1]
      old <- holdLease conn keys "a" Nothing 60000 Nothing >>= taken
      releaseLease conn keys old 60000
      new <- holdLease conn keys "a" Nothing 60000 Nothing >>= taken
      new `shouldNotBe` old
      fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
      -- as when a Redis that lost its last writes gives the old one back
      -- to a store that took a new one: the old one is not the keeper's
      putAt conn keys 4 old [(txOf 7 [out 0 0])] `shouldReturn` False
      putAt conn keys 4 new [(txOf 7 [out 0 0])] `shouldReturn` True
    it "takes the keeping anew once Redis is emptied under it, and its old tenure writes nothing" $
      \(conn, fresh) -> do
        keys <- fresh
        fleetReport conn keys Nothing 60000 "a" [block 1]
        a <- holdLease conn keys "a" Nothing 60000 Nothing >>= taken
        fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
        let leaseKeys = keys.prefix <> "fleet:tenure" NonEmpty.:| [keys.prefix <> "fleet:tenure-ends"]
        void (Redis.runRedis conn (Redis.del leaseKeys))
        putAt conn keys 4 a [(txOf 7 [out 0 0])] `shouldReturn` False
        anew <- holdLease conn keys "a" (Just a) 60000 Nothing >>= taken
        anew `shouldNotBe` a
    it "says the keeper's next block under its tenure only, keeps it when the keeping ends, until a new keeper" $
      \(conn, fresh) -> do
        keys <- fresh
        let held n = Held {height = n, work = 1000 * toInteger n + 7}
        fleetNext conn keys `shouldReturn` Nothing
        a <- holdLease conn keys "a" Nothing 60000 Nothing >>= taken
        -- a store that does not keep says nothing
        fleetPropose conn keys (Tenure "b:1") (block 1) (held 1) `shouldReturn` False
        fleetNext conn keys `shouldReturn` Nothing
        fleetPropose conn keys a (block 1) (held 1) `shouldReturn` True
        fleetNext conn keys `shouldReturn` Just (block 1, held 1)
        fleetPropose conn keys a (block 2) (held 2) `shouldReturn` True
        fleetNext conn keys `shouldReturn` Just (block 2, held 2)
        -- the keeper's block stays when it gives the keeping up, so that
        -- the stores go on voting on it while nobody keeps
        releaseLease conn keys a 60000
        fleetNext conn keys `shouldReturn` Just (block 2, held 2)
        -- it stands in the way of a store below it
        holdLease conn keys "b" Nothing 60000 Nothing `shouldReturn` Declined F.BelowLast
        holdLease conn keys "b" Nothing 60000 (Just (block 1, held 1)) `shouldReturn` Declined F.BelowLast
        fleetNext conn keys `shouldReturn` Just (block 2, held 2)
        -- a new keeper says its own: the old one's is gone with its tenure
        b <- holdLease conn keys "b" Nothing 60000 (Just (block 2, held 2)) >>= taken
        fleetPropose conn keys a (block 3) (held 3) `shouldReturn` False
        fleetNext conn keys `shouldReturn` Nothing
        fleetPropose conn keys b (block 3) (held 3) `shouldReturn` True
        fleetNext conn keys `shouldReturn` Just (block 3, held 3)
    it "steps the keeper down when outnumbered, keeps its block, and lets only a store that may keep take" $
      \(conn, fresh) -> do
        keys <- fresh
        let -- a block at a height, of so much work
            at n w = Held {height = n, work = w}
            says name recent b on = fleetVote conn keys Nothing 60000 name recent (Just (ballotValue on b))
            ours = at 1 1007
            theirs = at 1 1007
        a <- holdLease conn keys "a" Nothing 60000 (Just (block 1, ours)) >>= taken
        fleetPropose conn keys a (block 1) ours `shouldReturn` True
        void (says "a" [block 1] ours (Just (block 1, F.Agrees)))
        -- one store in conflict, as many as agree with the keeper: a tie
        void (says "b" [block 9] theirs (Just (block 1, F.Conflicts)))
        holdLease conn keys "a" (Just a) 60000 (Just (block 1, ours)) `shouldReturn` Renewed
        -- two: the keeper is outnumbered, and its block stays
        void (says "c" [block 9] theirs (Just (block 1, F.Conflicts)))
        holdLease conn keys "a" (Just a) 60000 (Just (block 1, ours)) `shouldReturn` SteppedDown F.Outnumbered
        fleetNext conn keys `shouldReturn` Just (block 1, ours)
        -- it may not take the keeping back, which it would give up at once
        holdLease conn keys "a" Nothing 60000 (Just (block 1, ours)) `shouldReturn` Declined F.AtOnce
        -- a store on the other branch may; its first block is its own
        void (holdLease conn keys "b" Nothing 60000 (Just (block 9, theirs)) >>= taken)
        fleetNext conn keys `shouldReturn` Nothing
    it "steps the keeper down when every other store is two blocks past its block, and never one store alone" $
      \(conn, fresh) -> do
        keys <- fresh
        let at n = Held {height = n, work = 1000 * toInteger n}
            -- on the keeper's chain, which their recent blocks show, and
            -- without a vote on its block yet
            says name n =
              let recent = map block [n, n - 1 .. 1]
               in fleetVote conn keys Nothing 60000 name recent (Just (ballotValue Nothing (at n)))
        a <- holdLease conn keys "a" Nothing 60000 (Just (block 1, at 1)) >>= taken
        void (says "b" 3)
        void (says "c" 2)
        -- c is one block ahead: not enough
        holdLease conn keys "a" (Just a) 60000 (Just (block 1, at 1)) `shouldReturn` Renewed
        void (says "c" 3)
        holdLease conn keys "a" (Just a) 60000 (Just (block 1, at 1)) `shouldReturn` SteppedDown F.Outpaced
        -- nor may it take the keeping back while they are
        holdLease conn keys "a" Nothing 60000 (Just (block 1, at 1)) `shouldReturn` Declined F.AtOnce
        void (holdLease conn keys "b" Nothing 60000 (Just (block 3, at 3)) >>= taken)
    it "keeps each store's ballot and recent blocks until the ballot runs out" $
      \(conn, fresh) -> do
        keys <- fresh
        let said = do
              ballots <- ballotsIn conn keys
              return [(s, b.on, b.best.height, b.expires, r) | (s, (b, r)) <- Map.toList ballots]
            ballot on h = Just (ballotValue on (Held h (toInteger h)))
        fleetVote conn keys (Just 0) 10 "a" [block 1] (ballot (Just (block 1, F.Agrees)) 1)
        fleetVote conn keys (Just 0) 10 "b" [block 1] (ballot Nothing 1)
        fleetCommit conn keys 4 (Just 0) Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
        -- c lacks the tip's block, and is live all the same
        fleetVote conn keys (Just 1) 10 "c" [block 2] (ballot (Just (block 1, F.Conflicts)) 1)
        said
          `shouldReturn` [ ("a", Just (block 1, F.Agrees), 1, 10, [block 1]),
                           ("b", Nothing, 1, 10, [block 1]),
                           ("c", Just (block 1, F.Conflicts), 1, 11, [block 2])
                         ]
        map fst <$> fleetLive conn keys `shouldReturn` ["a", "b", "c"]
        -- where the store's newest block stands reads back whole
        (fmap ((.best) . fst) . Map.lookup "c" <$> ballotsIn conn keys) `shouldReturn` Just (Held 1 1)
        -- a store that gives no ballot has its old one taken away
        fleetVote conn keys (Just 5) 10 "b" [block 1] Nothing
        map (\(s, _, _, _, _) -> s) <$> said `shouldReturn` ["a", "c"]
        -- at 11, the ballots of a (to 10) and of c (to 11) ran out, and a's
        -- lease: their blocks go too; b has no ballot, and a lease to 15
        fleetVote conn keys (Just 11) 10 "d" [block 1] (ballot Nothing 1)
        said `shouldReturn` [("d", Nothing, 1, 21, [block 1])]
        (fmap sort <$> Redis.runRedis conn (Redis.hkeys keys.recent)) `shouldReturn` Right ["b", "d"]
    it "counts leases on the clock of Redis when given no other" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys Nothing 60000 "a" [block 2, block 1]
      fleetCommit conn keys 4 Nothing Nothing (block 2) (Just nothing) [] `shouldReturn` MovedTo (block 2)
      fleetTip conn keys `shouldReturn` Just (block 2)
      -- a store without the tip's block is live too
      fleetReport conn keys Nothing 60000 "b" [block 1]
      map fst <$> fleetLive conn keys `shouldReturn` ["a", "b"]
    it "keeps the body of a transaction that the keeper put, and moves the tip only where the stores agree" $
      \(conn, fresh) -> do
        keys <- fresh
        fleetReport conn keys Nothing 60000 "a" [block 1]
        fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
        let seven = (txOf 7 [out 0 0]) {body = "seven"}
        keeperPut conn keys 4 seven `shouldReturn` True
        poolBody conn keys (block 7) `shouldReturn` Just "seven"
        -- the tip does not move to a block that the stores do not agree on
        fleetCommit conn keys 4 Nothing (Just (block 1)) (block 2) (Just nothing) [] `shouldReturn` Raced
        fleetReport conn keys Nothing 60000 "a" [block 2, block 1]
        let confirms = nothing {confirmed = [block 7], spent = [out 0 0]}
        fleetCommit conn keys 4 Nothing (Just (block 1)) (block 2) (Just confirms) []
          `shouldReturn` MovedTo (block 2)
        poolSpends conn keys `shouldReturn` []
        poolBody conn keys (block 7) `shouldReturn` Nothing
    it "takes out a transaction that pays an output of value 0, as an anchor does" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys Nothing 60000 "a" [block 1]
      fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
      let anchor = (txOf 7 [out 0 0]) {entries = [PoolTouches "anchor", PoolPays "anchor" (out 7 0) 0 "script"]}
      keeperPut conn keys 4 anchor `shouldReturn` True
      keeperWithdraw conn keys 4 [block 7] `shouldReturn` Just [block 7]
      poolBody conn keys (block 7) `shouldReturn` Nothing
    it "tells what happens to the pool and to the tip, in the order in which it happens" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys Nothing 60000 "a" [block 1]
      fleetCommit conn keys 4 Nothing Nothing (block 1) (Just nothing) [] `shouldReturn` MovedTo (block 1)
      -- a store that starts to listen hears what comes after
      start <- fleetEventsEnd conn keys
      let seven = txOf 7 [out 0 0]
          eight = txOf 8 [out 7 0]
          nine = txOf 9 [out 0 1]
      forM_ [seven, eight, nine] $ \t ->
        keeperPut conn keys 4 t `shouldReturn` True
      -- what spends a transaction that is withdrawn leaves with it
      _ <- keeperWithdraw conn keys 4 [block 7]
      -- a block confirms the third, which is not an event of the mempool,
      -- and the tip moves through two blocks
      fleetReport conn keys Nothing 60000 "a" [block 3, block 2, block 1]
      let confirms = nothing {confirmed = [block 9], spent = [out 0 1]}
      fleetCommit conn keys 4 Nothing (Just (block 1)) (block 3) (Just confirms) [block 2, block 3]
        `shouldReturn` MovedTo (block 3)
      heard <- map snd <$> fleetEventsAfter conn keys start 10
      take 3 heard `shouldBe` map FleetEntered [block 7, block 8, block 9]
      sort (take 2 (drop 3 heard)) `shouldBe` map FleetLeft [block 7, block 8]
      drop 5 heard `shouldBe` map FleetBlock [block 2, block 3]
      -- and nothing twice: from the last event on there is nothing
      end <- fleetEventsEnd conn keys
      fleetEventsAfter conn keys end 10 `shouldReturn` []
    it "moves the tip for the keeper alone, which empties the pool when it does not know the way" $
      \(conn, fresh) -> do
        keys <- fresh
        fleetReport conn keys (Just 0) 10 "a" [block 1]
        fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
        keeperPut conn keys 4 (txOf 7 [out 0 0]) `shouldReturn` True
        fleetReport conn keys (Just 0) 10 "a" [block 2, block 1]
        fleetReport conn keys (Just 0) 10 "b" [block 2, block 1]
        -- a store that does not keep moves nothing, whatever it knows
        let other = Tenure "b:1"
            nothing' = PoolChange {confirmed = [], spent = [], abandons = False}
        let commit t k p =
              fst <$> fleetCommitTelling (\_ -> return ()) conn keys 4 (Just 0) t (Just (block 1)) (block 2) k p
        commit other (Just nothing') [] `shouldReturn` NotKeeping
        commit other (Just nothing' {abandons = True}) [] `shouldReturn` NotKeeping
        fleetRestart conn keys (Just 0) other (Just (block 1)) (block 2) `shouldReturn` NotKeeping
        fleetTip conn keys `shouldReturn` Just (block 1)
        map fst <$> poolSpends conn keys `shouldReturn` [block 7]
        -- the keeper that does not know the way empties the pool, with
        -- another store live: no other store would say the way instead
        fleetCommit conn keys 4 (Just 0) (Just (block 1)) (block 2) Nothing [] `shouldReturn` MovedTo (block 2)
        poolSpends conn keys `shouldReturn` []
        poolKeysLeft conn keys `shouldReturn` []
        fleetRestarts conn keys `shouldReturn` Just 1
    it "empties the pool when the way is too long, with other stores live" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      keeperPut conn keys 4 (txOf 7 [out 0 0]) `shouldReturn` True
      fleetSettled conn keys [block 7] `shouldReturn` [True]
      fleetRestarts conn keys `shouldReturn` Nothing
      -- two stores that both have a view of the tip, so both are live,
      -- at a block that neither will say the way to
      fleetReport conn keys (Just 0) 10 "a" [block 2]
      fleetReport conn keys (Just 0) 10 "b" [block 2]
      -- the keeper finds the way too long, and empties the pool, or the
      -- tip would never move again
      t <- keeperTenure conn keys
      fleetRestart conn keys (Just 0) t (Just (block 1)) (block 2) `shouldReturn` MovedTo (block 2)
      fleetTip conn keys `shouldReturn` Just (block 2)
      poolSpends conn keys `shouldReturn` []
      poolKeysLeft conn keys `shouldReturn` []
      -- the stores fetch its transactions again, and fill it again
      fleetSettled conn keys [block 7] `shouldReturn` [False]
      fleetRestarts conn keys `shouldReturn` Just 1
      -- still only to the block that the live stores agree on, and only
      -- from the tip that the store saw
      fleetRestart conn keys (Just 0) t (Just (block 2)) (block 3) `shouldReturn` Raced
      fleetRestart conn keys (Just 0) t (Just (block 1)) (block 2) `shouldReturn` Raced
    -- A request names the state that it reads by the version of the pool,
    -- not by the block alone: the tip can leave a block and come back to
    -- it with another pool, and a request that began before must then be
    -- answered again, not from a pool of two moments.
    it "refuses the reads of a request whose tip left and came back to its block" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      keeperPut conn keys 4 (txOf 7 [out 0 0]) `shouldReturn` True
      pin <- newPin (block 1)
      poolRead conn keys 4 pin "ids" [block 7] `shouldReturn` [block 7]
      t <- keeperTenure conn keys
      fleetReport conn keys (Just 0) 10 "a" [block 2]
      fleetRestart conn keys (Just 0) t (Just (block 1)) (block 2) `shouldReturn` MovedTo (block 2)
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetRestart conn keys (Just 0) t (Just (block 2)) (block 1) `shouldReturn` MovedTo (block 1)
      keeperPut conn keys 4 (txOf 8 [out 0 1]) `shouldReturn` True
      fleetTip conn keys `shouldReturn` Just (block 1)
      (poolRead conn keys 4 pin "ids" [block 8] >> return False) `catch` (\TipMoved -> return True)
        `shouldReturn` True
      -- a request that begins now reads the pool of now
      readPool conn keys 4 (Just (block 1)) "ids" [block 8] `shouldReturn` Just [block 8]
    it "reads what the pool does to tokens, by address and by category" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      -- ten transactions: the fifth spends the first output of the first
      -- two, and the tenth an output of the chain that holds tokens
      let tip = Just (block 1)
          postingsOf = postingsAt conn keys tip
          spendsOf t = case t of
            4 -> [out 0 0, out 1 0]
            9 -> [out 21 0]
            _ -> []
          members = [(block t, timeOf t, entriesOf t (spendsOf t)) | t <- [0 .. 9]]
          byToken = P.tokenTotals (B.take 4) members
          byCategory = P.categories (B.take 4) members
          spentInPool = Set.fromList (concatMap spendsOf [0 .. 9 :: Word32])
      forM_ [0 .. 9] $ \t ->
        keeperPut conn keys 4 (txOf t (spendsOf t)) `shouldReturn` True
      [p.spent | p <- Map.elems byCategory] `shouldSatisfy` any (> 0)
      forM_ (map address [0 .. 3]) $ \a -> do
        Just [ps] <- postingsOf "a" [a]
        Map.fromList (map (fmap tokenTotalsOf) (L.tokenTotals (Just . (.category)) ps))
          `shouldBe` Map.fromList [(c, p) | ((c, a'), p) <- Map.toList byToken, a' == a]
      forM_ (map category [0, 1]) $ \c -> do
        let p = byCategory Map.! c
        Just [ps] <- postingsOf "c" [c]
        Map.fromList (map (fmap tokenTotalsOf) (L.tokenTotals (.address) ps))
          `shouldBe` Map.fromList [(a, t) | ((c', a), t) <- Map.toList byToken, c' == c]
        fmap (\x -> (x.txs, x.free, x.spent)) (L.categoryTotals ps)
          `shouldBe` Just (fromIntegral (length p.txs), p.free, p.spent)
        Just txs <- readPool conn keys 4 tip "range" ["c", c, "", "100"]
        [(x.txid, x.time) | Right x <- map (L.readCategoryPosting 4) txs] `shouldBe` [(t, time) | (time, t) <- p.txs]
        [(o, time) | (time, o, _, _, _) <- L.categoryOutputs ps] `shouldBe` [(o, time) | (time, o) <- p.outs]
        -- what spends an output that a category makes, at the version
        Just spenders <- readPool conn keys 4 tip "spenders" [B.concat [o | (_, o) <- p.outs]]
        [not (B.null x) | [x, _] <- chunks 2 spenders] `shouldBe` [Set.member o spentInPool | (_, o) <- p.outs]
      postingsOf "c" ["no category"] `shouldReturn` Just [[]]
    it "reads the pool by the page, as it is at the tip that is asked for" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      let tip = Just (block 1)
          postingsOf = postingsAt conn keys tip
          a = address 1
      -- nine transactions, of which the fifth spends the first output of
      -- the first two
      forM_ [0 .. 8] $ \t ->
        keeperPut conn keys 4 (txOf t [out m 0 | t == 4, m <- [0, 1]]) `shouldReturn` True
      readPool conn keys 4 Nothing "page" ["", "100"] `shouldReturn` Nothing
      -- the list of the pool: newest first, and by id downwards in a second
      let listed = [block t | (_, t) <- sortOn Down [(timeOf t, t) | t <- [0 .. 8]]]
      readPool conn keys 4 tip "page" ["", "100"] `shouldReturn` Just [B.concat listed]
      -- from each place, in pages of every length, and past the last
      forM_ (zip ("" : listed) [0 ..]) $ \(from, i) ->
        forM_ [1 .. 10] $ \n ->
          readPool conn keys 4 tip "page" [from, C.pack (show n)]
            `shouldReturn` Just [B.concat (take n (drop i listed))]
      -- an address: its sums, and its transactions from the top and from
      -- one of them
      let expected = P.addresses [(block t, timeOf t, entriesOf t [out m 0 | t == 4, m <- [0, 1]]) | t <- [0 .. 8]]
          mine = expected Map.! a
          totalled = P.totals mine
      Just [ps, none] <- postingsOf "a" [a, "nobody"]
      fmap (\x -> [x.txs, x.paid, x.paidCount, x.spent, x.spentCount, x.both, x.bothCount]) (L.summarise ps)
        `shouldBe` Just
          [ totalled.txs,
            totalled.paid,
            totalled.paidCount,
            totalled.spent,
            totalled.spentCount,
            totalled.both,
            totalled.bothCount
          ]
      none `shouldBe` []
      totalled.bothCount `shouldSatisfy` (> 0)
      let listed' = map (\x -> (x.txid, x.time)) . postingsIn
          stamp time t = runPut (putBE (complement time)) <> t
      Just txs <- readPool conn keys 4 tip "range" ["a", a, "", "100"]
      listed' txs `shouldBe` [(t, time) | (time, t) <- mine.txs]
      forM_ (zip [0 ..] mine.txs) $ \(i, (time, t)) -> do
        Just from <- readPool conn keys 4 tip "range" ["a", a, stamp time t, "2"]
        listed' from `shouldBe` take 2 (drop i [(t', time') | (time', t') <- mine.txs])
      -- a transaction that is not there: from where it would be
      let (time0, t0) = (fst (last mine.txs), block 99)
      Just later <- readPool conn keys 4 tip "range" ["a", a, stamp time0 t0, "100"]
      listed' later `shouldBe` [(t, time) | (time, t) <- mine.txs, (Down time, t) >= (Down time0, t0)]
      -- its outputs, each with whether the pool spends it
      [(o, time, flag) | (time, o, _, _, flag) <- L.paidOutputs ps]
        `shouldBe` [(o, time, Map.member o mine.spent) | (time, o, _) <- mine.paid]
      -- bodies, spenders with the number of the input, and ids by prefix
      -- bodies come with what spends their outputs: nothing spends from
      -- the fifth, and the second input of the fifth spends the first
      -- output of the second
      readPool conn keys 4 tip "bodies" [block 4 <> block 99 <> block 1]
        `shouldReturn` Just
          [L.record (txOf 4 [out 0 0, out 1 0]), "0", "", "0", L.record (txOf 1 []), "1", out 1 0, block 4, "1"]
      readPool conn keys 4 tip "spenders" [out 1 0 <> out 0 0 <> out 5 0]
        `shouldReturn` Just [block 4, "1", block 4, "0", "", ""]
      readPool conn keys 4 tip "ids" [B.take 3 (block 4)] `shouldReturn` Just (map block [0 .. 8])
      readPool conn keys 4 tip "ids" [block 4] `shouldReturn` Just [block 4]
    -- An address that no posting was put for is answered without a read
    -- of its change or its postings (pool:addrs, "read.lua"): the answer
    -- is the one the full read gives. An address of a transaction that
    -- died and is not cleaned up yet is still read; one put after the
    -- pin of the request has no change at the version of the request.
    it "answers the sums of an address that has no posting as a full read does" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      let pays t a =
            (txOf t [B.replicate 8 (fromIntegral t)])
              { entries = [PoolTouches a, PoolPays a (out t 0) 700 "s"]
              }
          addrs = ["living", "dying", "late", "nobody"]
          sumsAt pin = poolRead conn keys 4 pin "sums" ("a" : "" : addrs)
          -- the reading of the answer: for each address that it answers, its
          -- place, whether it has a change, the number of postings
          summary = \case
            i : l : n : rest ->
              let (c, more) = splitAt (read (C.unpack n)) rest
               in (read (C.unpack i) :: Int, l /= "", length c) : summary more
            _ -> []
      keeperPut conn keys 4 (pays 1 "living") `shouldReturn` True
      keeperPut conn keys 4 (pays 2 "dying") `shouldReturn` True
      -- a request pins the version at its first read
      early <- newPin (block 1)
      void (sumsAt early)
      keeperPut conn keys 4 (pays 3 "late") `shouldReturn` True
      -- the request pinned before the put of the third does not see it,
      -- nor the address that nothing was put for
      earlySums <- sumsAt early
      summary earlySums `shouldBe` [(0, True, 1), (1, True, 1), (2, False, 0)]
      -- a request of now sees the three
      now <- newPin (block 1) >>= sumsAt
      summary now `shouldBe` [(0, True, 1), (1, True, 1), (2, True, 1)]
      -- an address with no posting is not answered
      readPool conn keys 4 (Just (block 1)) "sums" ["a", "", "nobody"] `shouldReturn` Just []
      -- and the fold of the store is the one of no postings, in its place
      newPin (block 1) >>= \p ->
        poolFolds conn keys 4 p 1000 "a" "" (Postings . length) addrs `shouldReturn` map Postings [1, 1, 1, 0]
      -- the only transaction of an address dies, and is not cleaned up: the
      -- address has a change and no posting
      keeperWithdraw conn keys 4 [block 2] >>= (`shouldSatisfy` isJust)
      withdrawn <- newPin (block 1) >>= sumsAt
      summary withdrawn `shouldBe` [(0, True, 1), (1, True, 0), (2, True, 1)]
    -- a long list is read in pages while the keeper writes: the next page
    -- goes on from the last id of the one before even if that one has left
    -- the pool since, and shows nothing that came since
    it "goes on with the list of the pool at the version of its first page" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      forM_ [0 .. 8] $ \t -> keeperPut conn keys 4 (txOf t []) `shouldReturn` True
      let listed = map block . map snd . sortOn Down . map (\t -> (timeOf t, t))
          early = listed [0 .. 8]
          left = early !! 2
      pin <- newPin (block 1)
      poolRead conn keys 4 pin "page" ["", "3"] `shouldReturn` [B.concat (take 3 early)]
      keeperPut conn keys 4 (txOf 9 []) `shouldReturn` True
      keeperWithdraw conn keys 4 [left] `shouldReturn` Just [left]
      poolRead conn keys 4 pin "page" [left, "100"] `shouldReturn` [B.concat (drop 3 early)]
      -- a request of now sees both changes, past the one that died
      readPool conn keys 4 (Just (block 1)) "page" ["", "100"]
        `shouldReturn` Just [B.concat (filter (/= left) (listed [0 .. 9]))]
    -- what the mirror of the keeper reads of its pool at a reading
    -- ("Haskoin.Store.Mirror.Run"): the ids, in short calls, each piece
    -- of the version that the first took, and no record
    it "lists the ids of the pool in pieces of one version, and reads no record" $ \(conn, fresh) -> do
      keys <- fresh
      fleetReport conn keys (Just 0) 10 "a" [block 1]
      fleetCommit conn keys 4 (Just 0) Nothing (block 1) Nothing [] `shouldReturn` MovedTo (block 1)
      forM_ [0 .. 8] $ \t -> keeperPut conn keys 4 (txOf t []) `shouldReturn` True
      pin <- newPin (block 1)
      poolRead conn keys 4 pin "after" ["", "3"] `shouldReturn` map block [0, 1, 2]
      -- the keeper writes between two pieces: the next is of the version
      -- of the first all the same
      keeperPut conn keys 4 (txOf 9 []) `shouldReturn` True
      keeperWithdraw conn keys 4 [block 5] `shouldReturn` Just [block 5]
      poolRead conn keys 4 pin "after" [block 2, "3"] `shouldReturn` map block [3, 4, 5]
      poolRead conn keys 4 pin "after" [block 8, "3"] `shouldReturn` []
      -- the whole pool of now, in pieces of two: five calls of the script,
      -- and not one read of a record (@HGET@ of @pool:tx@)
      Redis.runRedis conn (Redis.sendRequest ["CONFIG", "RESETSTAT"]) `shouldReturn` Right Redis.Ok
      now <- newPin (block 1)
      poolIds conn keys 4 now 2 `shouldReturn` map block [0, 1, 2, 3, 4, 6, 7, 8, 9]
      calls <- commandCalls conn
      (lookup "evalsha" calls, lookup "hget" calls) `shouldBe` (Just 5, Nothing)
  where
    postingsIn = map (either error id . L.readAddressPosting 4)
    -- carry a step out in Redis and in the model, and compare
    check conn keys (model, now) = \case
      Wait ms -> return (model, now + ms)
      Reports s recent -> do
        let name = ["a", "b", "c"] !! s
        fleetReport conn keys (Just now) lease name (map block recent)
        let model' = report now lease name (map block recent) model
        same conn keys now model'
        return (model', now)
      -- the move of the tip as the keeper makes it, over blocks that did
      -- nothing to the pool, to its newest block; or, when its lease ran
      -- out, to the newest block that it reported, as a keeper that has
      -- not seen its lease end would, unless the tip is there (a move to
      -- the tip stays), or else to one that no store reported
      Shift wrong -> do
        let seen = maybe model.tip (Just . block) wrong
            target = newest now "a" model
            lastReported = mfilter ((/= model.tip) . Just) (Map.lookup "a" model.recents >>= listToMaybe)
            (expected, model') = case move now "a" seen model of
              Moves next -> (maybe Stays MovedTo next.tip, next)
              Keeps
                | Just _ <- target -> (Stays, model)
                | otherwise -> (Raced, model)
              Beaten -> (Raced, model)
        fleetCommit conn keys 4 (Just now) seen (fromMaybe (block 99) (target <|> lastReported)) (Just nothing) []
          `shouldReturn` expected
        same conn keys now model'
        return (model', now)
    nothing = PoolChange {confirmed = [], spent = [], abandons = False}
    same conn keys now model = do
      fleetTip conn keys `shouldReturn` (model :: Fleet ByteString ByteString).tip
      leases <- fleetLive conn keys
      Map.keys (Map.filter (> now) (Map.fromList leases)) `shouldBe` Map.keys (live now model)
    lease = 10

-- | How many postings a fold was given: a fold of the tests, which no
-- store keeps.
newtype Postings = Postings Int
  deriving (Eq, Show)

instance KeptFold Postings where
  putFold (Postings n) = putBE @Word64 (fromIntegral n)
  getFold = Postings . fromIntegral <$> getBE @Word64

-- | The sums of the tokens of a category at an address, as the model has
-- them.
tokenTotalsOf :: PoolTokens -> P.TokenTotals
tokenTotalsOf t =
  P.TokenTotals
    { txs = t.txs,
      free = t.free,
      freeNfts = t.freeNfts,
      freeOutputs = t.freeOutputs,
      spent = t.spent,
      spentNfts = t.spentNfts,
      spentOutputs = t.spentOutputs,
      received = t.received
    }

-- | A step of a change of keeper: the old keeper writes deaths ahead of
-- the readers, as a move does; the keeping goes to the new keeper; the new
-- keeper takes back what was written ahead ('W.discardAhead'); the new
-- keeper writes its first published batch, a put and a withdrawal, as a
-- repair would.
data HandOver = OldAhead | Lost | NewDiscards | NewPublishes
  deriving (Eq, Show, Enum, Bounded)

-- | Four transactions put by the old keeper, then the steps of a change of
-- keeper in an order, with a request pinned before them and one after
-- each. After each step, every request that is still readable reads the
-- summary of the address of each transaction, folded and as kept: the two
-- that the old keeper killed ahead are there in every answer, as it never
-- published them; the one that the new keeper withdraws and the one that
-- it puts are as the new keeper's batch left them, for a request pinned
-- after it, and as before it for one pinned before.
handOver :: Redis.Connection -> FleetKeys -> [HandOver] -> IO ()
handOver conn keys order = do
  let n = poolNames keys.prefix
      old = Tenure "old"
      new = Tenure "new"
      addr i = B.pack [0, fromIntegral i, 5, 5]
      txid :: Int -> ByteString
      txid i = block (fromIntegral i)
      tx i =
        PoolTx
          { txid = txid i,
            time = 100 + fromIntegral i,
            inputs = [B.replicate 8 (fromIntegral i)],
            body = "body",
            entries = [PoolTouches (addr i), PoolPays (addr i) (txid i <> block 0) 700 "s"]
          }
      tenure t = void (Redis.runRedis conn (Redis.set (keys.prefix <> "fleet:tenure") t.word))
      -- whether each transaction is in the pool for a request, by both
      -- reads, or 'Nothing' if the request is no longer readable
      seen pin = do
        let as = map addr [0 .. 4 :: Int]
        folded <- try (poolFolds conn keys 4 pin 0 "a" "" L.summarise as)
        kept <- try (poolFolds conn keys 4 pin 0 "a" "s" L.summarise as)
        return $ case (folded, kept) of
          (Right f, Right k) | f == k -> Just (map isJust f)
          (Left TipMoved, Left TipMoved) -> Nothing
          (f, k) -> error ("The two reads differ: " <> show (fmap (map isJust) f, fmap (map isJust) k))
  tenure old
  void (Redis.runRedis conn (Redis.mset ((keys.tip, "tip") NonEmpty.:| [(n.tips, "0")])))
  W.write conn n 4 old W.noChange {W.put = map tx [0 .. 3 :: Int], W.at = W.AtTip (Just "tip")}
    >>= (`shouldSatisfy` isJust)
  first <- newPin "tip"
  seen first `shouldReturn` Just [True, True, True, True, False]
  let go _ [] = return ()
      go pins (step : rest) = do
        published <- case step of
          OldAhead -> do
            void (W.write conn n 4 old W.noChange {W.withdraw = [txid 0, txid 1], W.publish = False})
            return False
          Lost -> False <$ tenure new
          NewDiscards -> False <$ W.discardAhead conn n new
          NewPublishes ->
            isJust
              <$> W.write conn n 4 new W.noChange {W.put = [tx 4], W.withdraw = [txid 2], W.at = W.AtTip (Just "tip")}
        now <- newPin "tip"
        let pins' = pins <> [(now, published || any snd pins)]
        forM_ pins' $ \(pin, past) ->
          seen pin >>= \case
            Nothing -> return ()
            Just [a, b, c, d, e] -> do
              -- what the old keeper killed ahead is there
              (order, step, a, b) `shouldBe` (order, step, True, True)
              -- the new keeper's batch, for a request after it
              (order, step, c, d, e) `shouldBe` (order, step, not past, True, past)
            Just other -> expectationFailure (show other)
        go pins' rest
  go [(first, False)] order

-- | A step of the keeper for the property of the kept folds: put a new
-- transaction that pays some of three addresses, maybe spends an output
-- of an earlier one, maybe makes tokens of one of two categories and uses
-- up those of an earlier one; withdraw one; confirm one ahead of the
-- readers; publish what is ahead, as a move of the tip does; or clean up.
data FoldStep
  = FoldPut ![Int] !(Maybe Int) !(Maybe (Int, Int)) !(Maybe Int)
  | FoldWithdraw !Int
  | FoldConfirm !Int
  | FoldPublish
  | FoldCleanUp
  deriving (Show)

instance Arbitrary FoldStep where
  arbitrary =
    frequency
      [ ( 6,
          FoldPut
            <$> (choose (1, 2) >>= (`vectorOf` choose (0, 2)))
            <*> optional (choose (0, 50))
            <*> optional ((,) <$> choose (0, 1) <*> choose (0, 2))
            <*> optional (choose (0, 50))
        ),
        (2, FoldWithdraw <$> choose (0, 50)),
        (2, FoldConfirm <$> choose (0, 50)),
        (1, pure FoldPublish),
        (1, pure FoldCleanUp)
      ]
    where
      optional g = frequency [(1, pure Nothing), (1, Just <$> g)]

-- | Run the steps, and after each compare every kept fold with the fold of
-- the postings, at the version of a new request and at that of a request
-- that took its version before the step, if the clean-up left it
-- readable. A fold is kept whatever its size here: the property is of
-- what is kept, not of when.
keptFolds :: Redis.Connection -> FleetKeys -> [FoldStep] -> IO Property
keptFolds conn keys steps = do
  let n = poolNames keys.prefix
      tenure = Tenure "keeper"
      addr i = B.pack [0, fromIntegral i, 7, 7]
      categoryOf c = B.replicate 4 (fromIntegral (0xc0 + c))
      txid i = block (fromIntegral i)
  -- a tip began at version 0, as the first move of a fleet's tip begins
  -- one
  void . Redis.runRedis conn . Redis.mset $
    (keys.prefix <> "fleet:tenure", tenure.word) NonEmpty.:| [(keys.tip, "tip"), (n.tips, "0")]
  let both :: (Eq r, KeptFold r) => Pin -> ByteString -> ByteString -> ([L.Posting] -> r) -> [ByteString] -> IO Bool
      both pin kind fold f ks = do
        raw <- poolFolds conn keys 4 pin 0 kind "" f ks
        first <- poolFolds conn keys 4 pin 0 kind fold f ks
        second <- poolFolds conn keys 4 pin 0 kind fold f ks
        return (first == raw && second == raw)
      compareAt pin = do
        let as = map addr [0 .. 2 :: Int]
            cs = map categoryOf [0, 1 :: Int]
        sequence
          [ both pin "a" "s" L.summarise as,
            both pin "a" "t" (L.tokenTotals (Just . (.category))) as,
            both pin "c" "c" L.categoryTotals cs,
            both pin "c" "h" (L.tokenTotals (.address)) cs
          ]
      start pin = void (poolRead conn keys 4 pin "page" ["", "1"])
      go _ _ [] = return []
      go made old (step : rest) = do
        made' <- case step of
          FoldPut pays spend tokens use -> do
            let i = length made
                t = txid i
                pick j = if null made then Nothing else Just (made !! (j `mod` length made))
                spent = [(o, a) | Just (_, Just (o, a), _) <- [spend >>= pick]]
                used = [o | Just (_, _, Just o) <- [use >>= pick]]
                outputs = [(t <> block (fromIntegral k), addr a) | (k, a) <- zip [0 :: Int ..] pays]
                madeTokens =
                  [ PoolTokenOut
                      { address = Just (addr a),
                        output = t <> block 9,
                        category = categoryOf c,
                        amount = 10,
                        nft = a == 1,
                        coins = Just (546, "s")
                      }
                  | Just (c, a) <- [tokens]
                  ]
                tx =
                  PoolTx
                    { txid = t,
                      time = 100 + fromIntegral i,
                      inputs = map fst spent <> map (.output) used,
                      body = "body",
                      entries =
                        map PoolTouches (nubOrd (map snd outputs <> map snd spent))
                          <> [PoolPays a o 700 "s" | (o, a) <- outputs]
                          <> [PoolSpends a o 700 | (o, a) <- spent]
                          <> map PoolMakes madeTokens
                          <> [PoolUses o {coins = Nothing} | o <- used]
                    }
            written =<< W.write conn n 4 tenure W.noChange {W.put = [tx], W.at = W.AtTip (Just "tip")}
            return (made <> [(t, listToMaybe outputs, listToMaybe madeTokens)])
          FoldWithdraw j -> do
            unless (null made) $ do
              let (t, _, _) = made !! (j `mod` length made)
              written =<< W.write conn n 4 tenure W.noChange {W.withdraw = [t]}
            return made
          FoldConfirm j -> do
            unless (null made) $ do
              let (t, _, _) = made !! (j `mod` length made)
              written =<< W.write conn n 4 tenure W.noChange {W.confirm = [t], W.publish = False}
            return made
          -- as a move of the tip publishes ('D.advance'): the version
          -- begins a tip, and the floor rises to the oldest of the last
          -- three
          FoldPublish -> do
            ver <- Redis.runRedis conn (Redis.get n.ver)
            forM_ (either (error . show) id ver) $ \v -> do
              tips <- either (error . show) (maybe [] C.words) <$> Redis.runRedis conn (Redis.get n.tips)
              let kept = take L.readableTips (v : tips)
              void . Redis.runRedis conn . Redis.mset $
                (n.published, v) NonEmpty.:| [(n.tips, C.unwords kept), (n.floor, last kept)]
            return made
          FoldCleanUp -> do
            ver <- Redis.runRedis conn (Redis.get n.published)
            forM_ (either (error . show) id ver) $ \v -> Redis.runRedis conn (Redis.set n.floor v)
            void (W.cleanUp conn n tenure)
            return made
        now <- newPin "tip"
        start now
        fresh' <- compareAt now
        -- a request of before the step, unless the clean-up took its version
        before' <- case (old, step) of
          (_, FoldCleanUp) -> return []
          (Just pin, _) -> compareAt pin
          (Nothing, _) -> return []
        kept <- Redis.runRedis conn (Redis.hlen n.memo)
        ((and fresh' && and before', either (const 0) id kept) :) <$> go made' (Just now) rest
      written = \case
        Just _ -> return ()
        Nothing -> expectationFailure "A write of the keeper was refused"
  results <- go [] Nothing steps
  return $
    cover 30 (any ((> 0) . snd) results) "some folds kept" $
      counterexample (show (map fst results)) (all fst results)

-- | The postings of some addresses (@a@) or categories (@c@), for each of
-- them, as the first read of a request that answers from a tip
-- ("Haskoin.Store.Fleet.Pool.Layout"), or 'Nothing' when the tip is
-- another.
postingsAt ::
  Redis.Connection -> FleetKeys -> Maybe ByteString -> ByteString -> [ByteString] -> IO (Maybe [[L.Posting]])
postingsAt conn keys tip kind ks = fmap (fill 0 ks . each) <$> readPool conn keys 4 tip "sums" (kind : "" : ks)
  where
    -- with no fold to keep: the place, the version of the last change, how
    -- many postings, and the postings
    each = \case
      i : _ : n : rest ->
        let (these, more) = splitAt (read (C.unpack n)) rest
         in (read (C.unpack i) :: Int, map (either error id . readOne) these) : each more
      [] -> []
      other -> error ("Not an answer of the sums of the pool: " <> show other)
    -- an address or category that is not answered has no postings
    fill _ [] _ = []
    fill n (_ : more) ((m, ps) : rest) | m == n = ps : fill (n + 1) more rest
    fill n (_ : more) rest = [] : fill (n + 1) more rest
    readOne = if kind == "a" then L.readAddressPosting 4 else L.readCategoryPosting 4

-- | The transactions of the pool at the published version, each with the
-- outputs that it spends one after the other.
poolSpends :: Redis.Connection -> FleetKeys -> IO [(ByteString, ByteString)]
poolSpends conn keys = map (\(t, x) -> (t, B.concat x.inputs)) <$> poolLiving conn keys

-- | The body of a transaction of the pool at the published version.
poolBody :: Redis.Connection -> FleetKeys -> ByteString -> IO (Maybe ByteString)
poolBody conn keys t = fmap (.body) . lookup t <$> poolLiving conn keys

-- | The items of a list two by two, each second one a number.

-- | The items of a list so many at a time.
chunks :: Int -> [a] -> [[a]]
chunks _ [] = []
chunks n xs = take n xs : chunks n (drop n xs)

-- | A transaction of the pool whose bytes in Redis the tests know: of
-- time 1700000000 (0x6553f100, and 0xffffffff9aac0eff upside down), it
-- spends an output, pays 700 (0x2bc) to the address @addr@, and makes
-- there ten tokens of the category @cccc@ with a non-fungible one, on an
-- output of 546 (0x222).
pinnedTx :: PoolTx
pinnedTx =
  PoolTx
    { txid = block 1,
      time = 1700000000,
      inputs = [B.replicate 8 7],
      body = "body",
      entries =
        [ PoolTouches "addr",
          PoolPays "addr" (out 1 0) 700 "s",
          PoolMakes
            PoolTokenOut
              { address = Just "addr",
                output = out 1 9,
                category = "cccc",
                amount = 10,
                nft = True,
                coins = Just (546, "s")
              }
        ]
    }

-- | The fold of a field of @pool:memo@, which is kept behind the two
-- versions that it is kept under, each followed by a space.
keptFold :: ByteString -> ByteString
keptFold = afterSpace . afterSpace
  where
    afterSpace = B.drop 1 . C.dropWhile (/= ' ')

-- | A block of the tests, or a transaction: four bytes, the number with
-- its high byte first, so that the order of the bytes is that of the
-- numbers.
block :: Word32 -> ByteString
block = runPut . putBE

-- | An output of a transaction of the tests.
out :: Word32 -> Word32 -> ByteString
out t i = block t <> block i

-- | The number of a block or of a transaction of the tests.
number :: ByteString -> Word32
number = either error id . runGet getBE

-- | One of the four addresses of the tests.
address :: Word32 -> ByteString
address n = C.pack ("address " <> show (n `mod` 4))

-- | The address that an output of the tests is paid to, and its amount.
-- Outputs of different transactions go to the same addresses, and a
-- transaction that spends an output does so at the address that it was
-- paid to, so that the pool has addresses with outputs both paid and spent.
paidTo :: ByteString -> (ByteString, Word64)
paidTo o = (address (t + i), fromIntegral (t * 10 + i + 1))
  where
    (t, i) = (number (B.take 4 o), number (B.drop 4 o))

-- | The time at which a transaction of the tests entered a mempool: one of
-- three, so that several have the same.
timeOf :: Word32 -> Word64
timeOf t = fromIntegral (t `mod` 3) + 100

-- | What a transaction of the tests that spends some outputs does at each
-- address: it pays two outputs of its own.
entriesOf :: Word32 -> [ByteString] -> [P.Entry ByteString ByteString ByteString]
entriesOf t spends =
  map P.Touches (nubOrd (map (fst . paidTo) (spends <> made)))
    <> [P.Spends a o v | o <- spends, let (a, v) = paidTo o]
    <> [P.Pays a o v | o <- made, let (a, v) = paidTo o]
    <> [P.Uses k | o <- spends, Just k <- [tokenOf o]]
    <> [P.Makes k | o <- made, Just k <- [tokenOf o]]
  where
    made = [out t 0, out t 1]

-- | The tokens of an output of the tests, if it holds any: two in three
-- do, of one of two categories, some near the largest amount so that the
-- sums of the pool go past what one integer holds, the first output of a
-- transaction with a non-fungible token, and some without an address.
tokenOf :: ByteString -> Maybe (P.TokenOut ByteString ByteString ByteString)
tokenOf o
  | (t + i) `mod` 3 == 2 = Nothing
  | otherwise =
      Just
        P.TokenOut
          { owner = if t `mod` 4 == 1 && i == 1 then Nothing else Just (fst (paidTo o)),
            output = o,
            category = category ((t + i) `mod` 2),
            amount = if even t then 0x7fffffffffffffff - fromIntegral (t * 7 + i) else fromIntegral (t * 1000 + i),
            nft = i == 0
          }
  where
    (t, i) = (number (B.take 4 o), number (B.drop 4 o))

-- | One of the two categories of tokens of the tests.
category :: Word32 -> ByteString
category n = C.pack ("cat " <> show n)

-- | A transaction of the tests as the pool takes it.
txOf :: Word32 -> [ByteString] -> PoolTx
txOf t spends =
  PoolTx
    { txid = block t,
      time = timeOf t,
      inputs = spends,
      body = "body",
      entries = map entry (entriesOf t spends)
    }
  where
    entry = \case
      P.Touches a -> PoolTouches a
      P.Spends a o v -> PoolSpends a o v
      P.Pays a o v -> PoolPays a o v "script"
      P.Makes k -> PoolMakes (tokenOut k) {coins = Just (snd (paidTo k.output), "script")}
      P.Uses k -> PoolUses (tokenOut k)
    tokenOut k =
      PoolTokenOut
        { address = k.owner,
          output = k.output,
          category = k.category,
          amount = k.amount,
          nft = k.nft,
          coins = Nothing
        }

-- | Every list of up to so many of these.
upTo :: Int -> [a] -> [[a]]
upTo n xs = concatMap (\k -> mapM (const xs) [1 .. k]) [0 .. n]

-- | A put of a transaction that touches an address, a category and a
-- payment, and one that touches two others, a withdrawal, a confirmation,
-- a publication and a clean-up: the steps of 'keptFolds' in every order.
foldSteps :: [FoldStep]
foldSteps =
  [ FoldPut [0] (Just 1) (Just (0, 1)) Nothing,
    FoldPut [1, 2] Nothing Nothing (Just 1),
    FoldWithdraw 0,
    FoldConfirm 0,
    FoldPublish,
    FoldCleanUp
  ]

-- | Small reorganisations of every kind ('reorgWorld'): one transaction
-- taken back or two; a pool empty, of one transaction, or of two, the
-- second spending two outputs; and new blocks of nothing, of a transaction
-- taken back, of one of the pool, of one of their own, and of all three,
-- their own first, spending what the others spend.
smallReorgs :: [Reorg]
smallReorgs =
  [ Reorg (abandoned, pool, added)
  | abandoned <- [[[0]], [[0], [1, 2]]],
    pool <- [[], [[0]], [[0], [7, 1]]],
    added <- [[], [(0, [0])], [(1, [0])], [(2, [0])], [(2, [1, 13]), (1, [0]), (0, [1])]]
  ]

-- | A reorganisation of the tests, as the choices that make it
-- ('reorgWorld'): one list of numbers for each transaction of the
-- abandoned blocks and of the pool, saying which outputs it spends, and
-- for each transaction of the new blocks, a kind (one that the abandoned
-- blocks had, one of the pool, or one of its own) and numbers that pick it.
newtype Reorg = Reorg ([[Int]], [[Int]], [(Int, [Int])])
  deriving (Show)

instance Arbitrary Reorg where
  arbitrary = do
    abandoned <- choose (1, 6) >>= (`vectorOf` picks)
    pool <- choose (0, 14) >>= (`vectorOf` picks)
    added <- choose (0, 8) >>= (`vectorOf` ((,) <$> choose (0, 2) <*> picks))
    return (Reorg (abandoned, pool, added))
    where
      picks = choose (1, 2) >>= (`vectorOf` choose (0, 50))
  shrink (Reorg x) = Reorg <$> shrink x

-- | The blocks and the pool of a reorganisation of the tests: outputs
-- below the fork, the transactions of the abandoned blocks, those of the
-- pool before the move, which spend from those blocks, from below the
-- fork and from each other, those of the new blocks, which take some of
-- each and spend some outputs that the others spend, and the outputs that
-- are unspent at the new tip.
data ReorgWorld = ReorgWorld
  { below :: ![Tx 'BtcRegTest],
    abandoned :: ![Tx 'BtcRegTest],
    pool :: ![Tx 'BtcRegTest],
    added :: ![Tx 'BtcRegTest],
    free :: ![OutPoint]
  }
  deriving (Show)

-- | The reorganisation that some choices make.
reorgWorld :: Reorg -> ReorgWorld
reorgWorld (Reorg (as, ps, ns)) = ReorgWorld {below, abandoned, pool, added, free}
  where
    below = [made 0 i [] | i <- [1 .. 6]]
    start = concatMap outsOf below
    abandoned = grow 1 start as
    pool = grow 2 (unspent start abandoned) ps
    (added, free) = adding 1 start [] ns
    -- transactions that spend from what is unspent, each from what those
    -- before it left
    grow tag = go 1
      where
        go _ _ [] = []
        go k left (cs : more)
          | null left = []
          | otherwise = let tx = made tag k (pick left cs) in tx : go (k + 1) (unspent left [tx]) more
    adding _ left _ [] = ([], left)
    adding k left chosen ((kind, cs) : more) =
      let ready = [tx | tx <- if kind == 0 then abandoned else pool, tx `notElem` chosen, all (`elem` left) (insOf tx)]
          next = case kind of
            _ | kind < 2 -> if null ready then Nothing else Just (ready !! (first cs `mod` length ready))
            _ | null left -> Nothing
            _ -> Just (made 3 k (pick left cs))
       in case next of
            Nothing -> adding (k + 1) left chosen more
            Just tx -> let (txs, end) = adding (k + 1) (unspent left [tx]) (tx : chosen) more in (tx : txs, end)
    pick left cs = nubOrd [left !! (c `mod` length left) | c <- if null cs then [0] else take 2 cs]
    first = fromMaybe 0 . listToMaybe
    made tag k ins =
      Tx 1 [TxIn o "" (Sequence 0) | o <- ins] [TxOut (Satoshi 1000) "", TxOut (Satoshi 1000) ""] [] $
        LockTime (tag * 1000 + k)

-- | The outputs that a transaction spends, and those that it makes.
insOf, outsOf :: Tx 'BtcRegTest -> [OutPoint]
insOf (Tx _ ins _ _ _) = [o | TxIn o _ _ <- ins]
outsOf tx = [OutPoint (txHash tx) i | i <- [0, 1]]

-- | What some transactions leave unspent of some outputs, with theirs.
unspent :: [OutPoint] -> [Tx 'BtcRegTest] -> [OutPoint]
unspent = foldl (\left tx -> filter (`notElem` insOf tx) left <> outsOf tx)

-- | A transaction of the tests as the pool keeps it.
pooledTx :: Word64 -> Tx 'BtcRegTest -> PoolTx
pooledTx k tx =
  PoolTx
    { txid = encode (txHash tx),
      time = 1700000000 + k,
      inputs = map encode (insOf tx),
      body = "body",
      entries = []
    }

-- | What is wrong with a pool at the new tip of a reorganisation: a
-- transaction that spends an output that neither the chain at the tip nor
-- the pool has, one that the new blocks confirm, or one that spends what
-- they spend.
reorgFaults :: ReorgWorld -> [(ByteString, [ByteString])] -> [String]
reorgFaults w held =
  ["spends from what is nowhere: " <> show t | (t, ins) <- held, any ((`notElem` had) . B.take 32) ins]
    <> ["confirmed at the tip: " <> show t | (t, _) <- held, t `elem` confirmed]
    <> ["conflicts with the tip: " <> show t | (t, ins) <- held, any (`elem` spentThere) ins]
  where
    confirmed = map (encode . txHash) w.added
    spentThere = map encode (concatMap insOf w.added)
    had = map (encode . txHash) w.below <> confirmed <> map fst held

-- | Move the tip over a reorganisation, with what 'changeOfWay' says
-- that it does to the pool, and check the pool at the step that publishes
-- it and after each put of the mirror, which puts back what the node
-- keeps: the transactions of the abandoned blocks and of the pool that
-- the chain at the new tip lets be, each after what it spends. The pool
-- is then the node's. Between the move and the mirror, a put planned at
-- the old tip of what the move took out is refused.
reorganising :: Redis.Connection -> FleetKeys -> ReorgWorld -> IO Property
reorganising conn keys w = do
  fleetReport conn keys Nothing 60000 "a" [block 2]
  fleetCommit conn keys 32 Nothing Nothing (block 2) Nothing [] `shouldReturn` MovedTo (block 2)
  forM_ (zip [1 ..] w.pool) $ \(k, tx) -> keeperPut conn keys 32 (pooledTx k tx) `shouldReturn` True
  fleetReport conn keys Nothing 60000 "a" [block 3, block 2]
  let change = changeOfWay [txHash tx | tx <- w.abandoned] w.added
  fleetCommit conn keys 32 Nothing (Just (block 2)) (block 3) (Just change) [block 3] `shouldReturn` MovedTo (block 3)
  moved <- held
  -- a put planned at the old tip and made after the move, as by a keeper
  -- that noted the move late: each transaction of the pool that the move
  -- took out, put again; Redis refuses every one ('W.Fence')
  t <- keeperTenure conn keys
  late <- forM (filter ((`notElem` map fst moved) . encode . txHash) w.pool) $ \tx ->
    poolPut conn keys 32 t (Just (block 2)) [pooledTx 50 tx]
  afterLate <- held
  -- the mirror puts back what the node keeps and the pool lacks
  later <- forM (filter ((`notElem` map fst moved) . encode . txHash) kept) $ \tx -> do
    keeperPut conn keys 32 (pooledTx 100 tx) `shouldReturn` True
    held
  let end = fromMaybe moved (listToMaybe (reverse later))
      orphaned = [o | tx <- w.abandoned, tx `notElem` w.added, o <- outsOf tx]
      children = [tx | tx <- w.pool, any (`elem` orphaned) (insOf tx)]
  return $
    cover 30 (not (null children)) "the pool spent from what the new blocks do not confirm" $
      cover 30 (any (`elem` w.added) w.pool) "the new blocks confirm some of the pool" $
        conjoin
          [ counterexample (state <> ": " <> unwords faults) (null faults)
          | (state, faults) <- zip states (map (reorgFaults w) (moved : later))
          ]
          .&&. counterexample "A put planned at the old tip was carried out after the move" (not (or late))
          .&&. sort afterLate === sort moved
          .&&. sort (map fst end) === sort (map (encode . txHash) kept)
  where
    held = map (\(t, x) -> (t, x.inputs)) <$> poolLiving conn keys
    states = "At the move" : ["After put " <> show k <> " of the mirror" | k <- [1 :: Int ..]]
    kept = keeps w.free [] [tx | tx <- w.abandoned <> w.pool, tx `notElem` w.added]
    keeps _ acc [] = reverse acc
    keeps left acc (tx : more)
      | all (`elem` left) (insOf tx) = keeps (unspent left [tx]) (tx : acc) more
      | otherwise = keeps left acc more

-- | How many times Redis ran each command since its counts were last
-- reset, scripts' own calls included (@INFO commandstats@).
commandCalls :: Redis.Connection -> IO [(ByteString, Int)]
commandCalls conn =
  Redis.runRedis conn (Redis.sendRequest ["INFO", "commandstats"]) >>= \case
    Right (info :: ByteString) ->
      return
        [ (name, n)
        | line <- C.lines info,
          Just rest <- [B.stripPrefix "cmdstat_" line],
          let (name, stats) = C.break (== ':') rest,
          Just counted <- [B.stripPrefix ":calls=" stats],
          Just (n, _) <- [C.readInt counted]
        ]
    Left e -> fail (show e)

-- | The keys of the pool that Redis still has, but its versions
-- (@pool:ver@ and those it names) and its news (@pool:news@ and its
-- count), which no emptying deletes.
poolKeysLeft :: Redis.Connection -> FleetKeys -> IO [ByteString]
poolKeysLeft conn keys =
  filter
    ( `notElem`
        map
          (keys.prefix <>)
          ["pool:ver", "pool:published", "pool:floor", "pool:tips", "pool:epoch", "pool:news", "pool:news-n"]
    )
    <$> (Redis.runRedis conn (Redis.keys (keys.prefix <> "pool:*")) >>= either (fail . show) return)

-- | One case of a property against a Redis, on keys of its own, which are
-- deleted after it. A case reads only under its own keys, but Redis finds
-- them ('Redis.keys') by going through all the keys it has, so the keys of
-- a case are deleted after it, which keeps every reading as fast as the
-- one before. It changes nothing that a case sees: no other case writes
-- under its keys.
wipedAfter :: Redis.Connection -> [FleetKeys] -> IO a -> IO a
wipedAfter conn keys act = act `finally` forM_ keys wipe
  where
    wipe (k :: FleetKeys) =
      Redis.runRedis conn (Redis.keys (k.prefix <> "*")) >>= \case
        Left e -> error (show e)
        Right [] -> return ()
        Right ks ->
          Redis.runRedis conn (Redis.del (NonEmpty.fromList ks))
            >>= either (error . show) (const (return ()))

-- | A Valkey of the suite, reached through its Unix socket, and a way to
-- get the keys of a fleet that no test has used.
withRedis :: ((Redis.Connection, IO FleetKeys) -> IO ()) -> IO ()
withRedis go =
  withValkey $ \valkey -> do
    conn <- Redis.checkedConnect (either error id (redisConnectInfo valkey.url))
    counter <- newIORef (0 :: Int)
    go (conn, (\n -> fleetKeys (C.pack ("t" <> show n <> ":")) 4) <$> atomicModifyIORef' counter (\n -> (n + 1, n)))
