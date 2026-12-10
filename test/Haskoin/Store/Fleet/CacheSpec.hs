-- | The fleet's cache of extended public keys, with two members on one
-- chain in RocksDB and a Redis in Podman: one build for a burst of
-- requests, the same refusal from every member, a dead holder of the dibs
-- taken over, exact reads across a change of the pool and a move of the
-- tip, a start of the pool again, and random histories after which every
-- cached entry is what the chain at the tip and the pool give. And the web
-- server of a member, which answers from the fleet tip whatever its store
-- imported after it ('aheadTest'), and from one state whole whatever moves
-- between two reads of a request ('everyRouteTest').
module Haskoin.Store.Fleet.CacheSpec
  ( spec,

    -- * The test bed, for the specs of a fleet beside this one
    Bed (..),
    withBed,
    withBedOf,
    xpub,
    coins,
    spend,
    offer,
    inPool,
    payKey,
    mineBlock,
    settle,
    atTip,
    Standing (..),
    answering,
    cachedSeenBy,
    sameAsChain,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, link, mapConcurrently, poll, wait, withAsync)
import Control.Concurrent.STM (atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Concurrent.STM qualified as STM
import Control.Exception (Handler (..), SomeException, catches, handle, try)
import Control.Monad (forM, forM_, join, replicateM, replicateM_, unless, void)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Lazy qualified as BL
import Data.Char (toUpper)
import Data.Int (Int64)
import Data.Text qualified as T
import Data.Time (utctDay)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.HashMap.Strict qualified as HashMap
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sort, sortOn)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe)
import Data.Serialize (encode)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTimeNSec)
import Data.Word (Word32, Word64, Word8)
import Database.Redis qualified as Redis
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    NFToken (..),
    Network,
    OutPoint (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    TxHash,
    XPubKey (..),
    addressToScriptBS,
    bchRegTest,
    blockHashToHex,
    btcRegTest,
    buildMerkleRoot,
    headerHash,
    deriveXPubKey,
    encodeTokenPrefix,
    makeXPrvKey,
    maxTokenAmount,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store (HealthReads (..), Store (..), apiLimits, runWebSocket)
import Haskoin.Store.Api.Addresses qualified as Api
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.Api.Blocks qualified as Api
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Common (Limits (..), Start (..), StoreRead (..), sortTxs)
import Haskoin.Store.Data
  ( BinfoAddr (..),
    BlockData (..),
    BlockRef (..),
    DatabaseHealth (..),
    DeriveType (..),
    NodeHealth (..),
    Prev (..),
    TokenBalance (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    Balance (..),
    XPubBal (..),
    XPubSpec (..),
    XPubUnspent (..),
    confirmed,
    nullBalance,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (PoolReads (..), pooledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs)
import Haskoin.Store.Database.Views (withViewAt)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Atomic.Redis (insist)
import Haskoin.Store.Fleet.Member
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Layout (memoAbove)
import Haskoin.Store.Fleet.Pool.Types (Lease (..))
import Haskoin.Store.Fleet.Lease (releaseLease)
import Haskoin.Store.Fleet.Redis (FleetKeys (..), fleetKeys, newPin, nextValue)
import Haskoin.Store.Fleet.RedisSpec (keeperTenure, withRedis)
import Haskoin.Store.Fleet.XPub
  ( Begun (..),
    Cached (..),
    cacheAbort,
    cacheBegin,
    cachePieces,
    cachedEntry,
    tipMoves,
    xpubId,
  )
import Haskoin.Store.Histories (importWritten, openLayered, revert, startChain)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.IntegrationSpec (Server (..), getJSON, listening, webConfig, withTestLog)
import Haskoin.Store.NodeHealth (MirrorHealth (..))
import Haskoin.Store.TestBlocks (script)
import Haskoin.Store.Web (ProofReads (..), Reads (..), WebConfig (..))
import Haskoin.Store.WebCommon
  ( GetAddrTxs (GetAddrTxs),
    GetBlockTime (GetBlockTime),
    LimitsParam (LimitsParam),
    NoTx (NoTx),
    OffsetParam (OffsetParam),
    StartParam (StartParamTime),
    TimeParam (TimeParam),
  )
import Haskoin.Store.Wire (Ask (..), Probe (..), Samples (..), fetchAsk, mutations, probe, probesOf)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Crypto (arbitraryHash160)
import Haskoin.Util.Arbitrary.Keys (arbitraryKeyPair, arbitraryXPubKey)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx, arbitraryTxHash)
import NQE (withPublisher)
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)
import Haskoin.Store.XPub (EntryMoved (..), XPubReads (..))
import Haskoin.Store.XPub.Indexer (Answer (..), Settings (..), defaultSettings, retryAfter)
import Haskoin.Store.XPub.Lock (Lock (..), LockConfig (..), Taken (..), defaultLockConfig, redisLock)
import Haskoin.Store.XPub.Service (Session (..), xpubAsk, xpubDelete)
import Test.Hspec
import Test.QuickCheck
import System.Timeout (timeout)

spec :: Spec
spec = do
  usable <- runIO podmanReady
  -- in groups, each with a Redis of its own, which run apart
  -- (@slow-specs@): one alone was the longest share of a whole run
  let cache what tests = describe ("xpub cache of a fleet, " <> what) $ case usable of
        Left why -> it "keeps entries equal to the chain and the pool" (pendingWith why)
        Right () -> aroundAll withRedis tests
  cache "on two members, and at a tip that moves" $ do
    it "builds a key once for a burst on two members, and both answer it" (`withBed` burstTest)
    it "refuses on two members with the same Retry-After" (`withBed` retryTest)
    it "takes over the dibs of a holder that died" (`withBed` deadHolderTest)
    it "reads a key at the version of the pool that the request took, whatever the pool does meanwhile" $
      (`withBed` poolChangeTest)
    it "has a request answered again when the tip moves" (`withBed` tipMoveTest)
    it "never answers an entry that a move of the tip is writing, and reads it at the end of the move" $
      (`withBed` markedTest)
  cache "at a move of the tip, and in the pool" $ do
    it
      "from the move of the tip on, returns no transaction that the block confirmed as unconfirmed, \
      \none that lost to the block nor any that spends it, and every child of a confirmed one"
      $ (`withBed` blockReadsTest)
    it "answers a key without what a block confirmed, from the move of the tip on" (`withBed` leavingTest)
    it "answers a key without what a block made invalid, from the move of the tip on" (`withBed` conflictTest)
    it "puts nothing right after a move that the new block made invalid" (`withBed` lateForwardTest)
    it "puts no child of a transaction of an abandoned block right after the move" (`withBed` lateReorgTest)
    it "fills the pool again after it started again" (`withBed` restartTest)
    it "counts a start of the pool again before it notes the tip that the start moved to" (`withBed` farTest)
    it "offers again a transaction that left the pool and is sent again" (`withBed` resendTest)
    it "says which transaction an orphan waits for, and takes it after that one" (`withBed` orphanTest)
    it "puts no child of an orphan of the same put, nor a child listed before its parent" $
      (`withBed` orphanChildTest)
    it "puts no child of a parent that it read for a put and that left the pool since" (`withBed` keptParentTest)
    it "has the tip moved by the keeper of the pool alone" (`withBed` keeperMovesTest)
    it "votes on the block that the keeper holds next, from its own chain" (`withBed` voteTest)
    it "holds a request at a tip that the store has not imported until it has, never answering the tip before" $
      (`withBed` awaitTipTest)
    it "answers no request that began after a move at the tip before, however recently it saw that tip" $
      (`withBed` freshTipTest)
    it "answers the tokens of the chain with what the pool does to them" (\r -> withBedOn bchRegTest r tokenTest)
  cache "by every route" $ do
    it "answers every route from the fleet tip, whatever the store imported after it" (`withBed` aheadTest)
    it "answers every route from one state whole, whatever moves between two of its reads" $
      (\r -> withBedOn bchRegTest r everyRouteTest)
  cache "against its model" $ do
    it "keeps every cached entry equal to the chain at the tip and the pool" $ \r ->
      property $ \steps -> ioProperty (withBed r (\bed -> modelTest bed (take 12 steps)) >> return True)
  -- A request reads the pool at the version that its first read took
  -- (v'Haskoin.Store.Fleet.Redis.Pin'): what the keeper writes meanwhile
  -- is not part of its answer, however many reads it makes.
  describe "a request of a member of a fleet" $ case usable of
    Left why -> it "reads one state of the pool" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      it "reads a balance, the transactions and the unspent outputs of an address of one state" $
        (`withBed` oneStateTest)
      it "reads every body of the list of the pool that it read, whatever leaves the pool meanwhile" $
        (`withBed` bodiesTest)

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

burstTest :: Bed -> IO ()
burstTest bed = do
  let x = xpub 1
  payKey bed x [0, 3] True
  answers <- mapConcurrently (\i -> xpubAsk (if even i then bed.a else bed.b).door x) [1 .. 20 :: Int]
  answers `shouldSatisfy` all (== Indexed)
  -- the requests that waited for the announcement are gone, and nothing of
  -- them is left: the map holds a key only while a request waits for it,
  -- and a request takes its key out before it answers ('awaitBuilt')
  forM_ [bed.a, bed.b] $ \m -> HashMap.null <$> readTVarIO m.built `shouldReturn` True
  forM_ [bed.a, bed.b] $ \m -> sameAsChain bed m x

retryTest :: Bed -> IO ()
retryTest bed = do
  let x = xpub 2
  ghost <- redisLock (defaultLockConfig (bed.prefix <> "fleet:") "ghost") bed.conn xpubId
  -- a job that another store expects to finish in a minute, past the wait
  taken ghost x 60000000
  answers <- forM [bed.a, bed.b] (\m -> xpubAsk m.door x)
  case answers of
    [Refused _ ta, Refused _ tb] -> do
      retryAfter ta `shouldBe` retryAfter tb
      retryAfter ta `shouldSatisfy` (> 10)
    other -> expectationFailure ("Expected two refusals: " <> show other)

deadHolderTest :: Bed -> IO ()
deadHolderTest bed = do
  let x = xpub 3
  payKey bed x [1] True
  ghost <- redisLock (defaultLockConfig (bed.prefix <> "fleet:") "ghost") {ttl = 1000} bed.conn xpubId
  -- its holder expects to be done in half a second, and never renews
  taken ghost x 500000
  xpubAsk bed.a.door x `shouldReturn` Indexed
  sameAsChain bed bed.a x

poolChangeTest :: Bed -> IO ()
poolChangeTest bed = do
  let x = xpub 4
  payKey bed x [0] True
  xpubAsk bed.a.door x `shouldReturn` Indexed
  tip <- fleetTipOf bed
  let listed sess = sess.reads.balances x >>= \b -> (b,) <$> sess.reads.transactions x def
  outcome <- answeringCached bed.a tip $ \_ sess _ -> do
    first <- listed sess
    fst first `shouldSatisfy` (/= Nothing)
    -- a payment to the key enters the pool, to an address that it used
    -- already, so that the entry stays as it is: the request does not
    -- see it
    payKey bed x [0] False
    second <- listed sess
    return (first, second)
  case outcome of
    Just (first, second) -> do
      second `shouldBe` first
      -- the next request sees it
      later <- fleetTipOf bed >>= \t -> answeringCached bed.a t (\_ sess _ -> listed sess)
      fmap (fmap length . snd) later `shouldBe` Just ((+ 1) . length <$> snd first)
    Nothing -> expectationFailure "The request was not answered"
  sameAsChain bed bed.a x

-- | An address, read three ways in one request, and again after a
-- transaction that spends an output of the address and pays another to it
-- entered the pool: the second reads are the first, with neither the
-- output that it spends gone nor the one that it pays listed, and the
-- balance with neither. A request that begins after it sees both.
oneStateTest :: Bed -> IO ()
oneStateTest bed = do
  let coinAddress = either error id (scriptToAddressBS bed.net script)
      look q =
        (,,)
          <$> q.getBalance coinAddress
          <*> q.getAddressTxs coinAddress def
          <*> q.getAddressUnspents coinAddress def
  c <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  tip <- fleetTipOf bed
  -- it spends the coin and pays its change back to the address
  let tx = spend [c] []
  outcome <- answeringAt bed.a tip $ \r pool _ -> do
    first <- look (pooledRead r pool)
    offer bed tx
    second <- look (pooledRead r pool)
    return (first, second)
  case outcome of
    Just (first, second) -> do
      second `shouldBe` first
      later <- atTip bed look
      let (_, txs, outs) = later
      map (.txid) txs `shouldSatisfy` elem (txHash tx)
      map (.outpoint) outs `shouldSatisfy` elem (OutPoint (txHash tx) 0)
      map (.outpoint) outs `shouldSatisfy` notElem c.outpoint
    Nothing -> expectationFailure "The request was not answered"

-- | The list of the pool and then the bodies of its transactions, in one
-- request, with one of them withdrawn between the two reads: every body
-- is there, as the pool was when the request read the list. Before
-- 3.0.0 the withdrawn one was left out, and the answer was shorter with
-- nothing to say so.
bodiesTest :: Bed -> IO ()
bodiesTest bed = do
  cs <- take 2 <$> coins bed
  forM_ cs $ \c -> offer bed (spend [c] [])
  tip <- fleetTipOf bed
  outcome <- answeringAt bed.a tip $ \r pool _ -> do
    let q = pooledRead r pool
    ids <- map snd <$> q.getMempool
    t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
    void (memberWithdraw bed.a t (take 1 ids))
    bodies <- q.getManyTxData ids
    return (ids, bodies)
  case outcome of
    Just (ids, bodies) -> do
      length ids `shouldBe` 2
      map (fmap (txHash . (.tx))) bodies `shouldBe` map Just ids
    Nothing -> expectationFailure "The request was not answered"

tipMoveTest :: Bed -> IO ()
tipMoveTest bed = do
  let x = xpub 5
  payKey bed x [0] True
  xpubAsk bed.a.door x `shouldReturn` Indexed
  tip <- fleetTipOf bed
  outcome <- answeringCached bed.a tip $ \_ sess _ -> do
    first <- sess.reads.balances x
    first `shouldSatisfy` (/= Nothing)
    payKey bed x [2] True
    try (sess.reads.transactions x def) :: IO (Either SomeException (Maybe [TxRef]))
  fmap (either (const True) (const False)) outcome `shouldBe` Just True
  sameAsChain bed bed.a x
  sameAsChain bed bed.b x

markedTest :: Bed -> IO ()
markedTest bed = do
  let x = xpub 6
  payKey bed x [0] True
  xpubAsk bed.a.door x `shouldReturn` Indexed
  tip <- fleetTipOf bed
  h <- best bed
  height <- maybe 0 (.height) <$> Q.getBlock bed.db h
  dest <- addressScript bed x 0
  coin : _ <- coins bed
  let tx = spend [coin] [(dest, 100000)]
      td =
        TxData
          { block = BlockRef (height + 1) 1,
            tx,
            prevs = IntMap.singleton 0 (Prev coin.script coin.value),
            deleted = False,
            rbf = False,
            timestamp = 0,
            spenders = IntMap.empty
          }
      token = "marked-test"
  cacheBegin bed.conn bed.a.keys token tip >>= \case
    Begun -> return ()
    _ -> expectationFailure "The move of the cache did not begin"
  Just moves <- withViewAt bed.a.views h (\r -> tipMoves bed.conn bed.a.keys r [td])
  cachePieces bed.conn bed.a.keys token tip moves `shouldReturn` True
  -- the entry is marked: it is not answered, half written, and the read
  -- waits for the end of the move; a build of another key waits for it too
  pin <- newPin tip
  reading <- async (cachedEntry bed.conn bed.a.keys bed.a.cleared pin bed.db.initGap bed.db.maxGap True x)
  building <- async (xpubAsk bed.b.door (xpub 16))
  threadDelay 300000
  (,) <$> (fmap (const ()) <$> poll reading) <*> (fmap (const ()) <$> poll building) `shouldReturn` (Nothing, Nothing)
  -- the end of the move is announced, and wakes both
  ended <- getMonotonicTimeNSec
  cacheAbort bed.conn bed.a.keys token
  wait reading >>= \case
    Hit _ -> expectationFailure "A marked entry was answered"
    _ -> return ()
  wait building `shouldReturn` Indexed
  woke <- getMonotonicTimeNSec
  (woke - ended) `shouldSatisfy` (< 1500000000)
  xpubAsk bed.a.door x `shouldReturn` Indexed
  sameAsChain bed bed.a x

-- | A transaction that a replacement pushed out of the pool, and that a
-- peer sends again, takes its place back: a member that kept a set of what
-- it had offered refused it as offered already.
resendTest :: Bed -> IO ()
resendTest bed = do
  coin : _ <- coins bed
  let first = spend [coin] [(script, 100000)]
      second = spend [coin] [(script, 200000)]
  offer bed first
  settle bed
  inPool bed first `shouldReturn` True
  offer bed second
  settle bed
  inPool bed second `shouldReturn` True
  inPool bed first `shouldReturn` False
  offer bed first
  settle bed
  inPool bed first `shouldReturn` True
  inPool bed second `shouldReturn` False

-- | A transaction offered before the one that it spends from is an
-- orphan, and the member says which transaction it lacks: what the mirror
-- of the node's mempool waits for before it offers the orphan again
-- ("Haskoin.Store.Mirror.Run").
orphanTest :: Bed -> IO ()
orphanTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000)]
      child = Tx 1 [TxIn (OutPoint (txHash parent) 0) "" maxBound] [TxOut 1000 script] [] 0
  settle bed
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  memberPut bed.a t [(now, child)] `shouldReturn` [Orphaned [txHash parent]]
  memberPut bed.a t [(now, parent)] `shouldReturn` [Pooled]
  memberPut bed.a t [(now, child)] `shouldReturn` [Pooled]
  -- a child after its parent in one put: the store finds what it spends
  -- in the transactions before it
  let sibling = Tx 1 [TxIn (OutPoint (txHash child) 0) "" maxBound] [TxOut 500 script] [] 0
      grandchild = Tx 1 [TxIn (OutPoint (txHash sibling) 0) "" maxBound] [TxOut 400 script] [] 0
  memberPut bed.a t [(now, sibling), (now, grandchild)] `shouldReturn` [Pooled, Pooled]
  inPool bed child `shouldReturn` True

-- | A transaction of a put is a parent for those after it only if it is
-- put: the child of an orphan of the same put is an orphan too, and the
-- pool has neither, as it has no transaction without what it spends from.
-- A child listed before its parent is an orphan: the mirror lists parents
-- first. A store that looked for parents in every transaction of the put
-- would put the child of an orphan without its parent, as can happen after
-- a reorganisation, when a parent of an abandoned block is not back in the
-- pool yet.
orphanChildTest :: Bed -> IO ()
orphanChildTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000)]
      orphan = Tx 1 [TxIn (OutPoint (txHash parent) 0) "" maxBound] [TxOut 1000 script] [] 0
      child = Tx 1 [TxIn (OutPoint (txHash orphan) 0) "" maxBound] [TxOut 500 script] [] 0
  settle bed
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  memberPut bed.a t [(now, orphan), (now, child)]
    `shouldReturn` [Orphaned [txHash parent], Orphaned [txHash orphan]]
  inPool bed child `shouldReturn` False
  memberPut bed.a t [(now, orphan), (now, parent)] `shouldReturn` [Orphaned [txHash parent], Pooled]
  inPool bed orphan `shouldReturn` False
  memberPut bed.a t [(now, orphan), (now, child)] `shouldReturn` [Pooled, Pooled]

-- | The member keeps the parents that its puts read (@parents@ of
-- 'Member'), and asks Redis only whether the pool still has them: a
-- parent that left the pool after a put read it makes the next child an
-- orphan, as if the member had never read it, and is read again when it
-- comes back.
keptParentTest :: Bed -> IO ()
keptParentTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000), (script, 100000)]
      child i = Tx 1 [TxIn (OutPoint (txHash parent) i) "" maxBound] [TxOut 1000 script] [] 0
  settle bed
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  memberPut bed.a t [(now, parent)] `shouldReturn` [Pooled]
  -- the put reads the parent from the pool, and keeps it
  memberPut bed.a t [(now, child 0)] `shouldReturn` [Pooled]
  void (memberWithdraw bed.a t [txHash parent])
  inPool bed (child 0) `shouldReturn` False
  memberPut bed.a t [(now, child 1)] `shouldReturn` [Orphaned [txHash parent]]
  memberPut bed.a t [(now, parent)] `shouldReturn` [Pooled]
  memberPut bed.a t [(now, child 1)] `shouldReturn` [Pooled]

-- | Each member counts a refill when the pool starts again, which the count
-- of restarts says.
restartTest :: Bed -> IO ()
restartTest bed = do
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 0
  -- what a restart of the pool does to the count
  void (Redis.runRedis bed.conn (Redis.incr (bed.prefix <> "fleet:restarts")))
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 1
  readTVarIO bed.b.refills `shouldReturn` 1

-- | The chain moves by more than 'farthest' blocks, and the member that
-- moves the tip starts the pool again there. It counts the refill in the
-- same turn, before it notes the new tip, so that what reads the tip and
-- then the count never says that the mempool is in sync for a turn in
-- which it saw the tip without the emptying. The other member counts it in its next turn, before it
-- notes the tip too.
farTest :: Bed -> IO ()
farTest bed = do
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 0
  replicateM_ (farthest + 1) (mineBlock bed [])
  h <- best bed
  -- the other member reports the new blocks; this one reports them and
  -- moves the tip, the way too long for a move
  memberTick bed.b
  memberTick bed.a
  memberTip bed.a `shouldReturn` Just (encode h)
  readTVarIO bed.a.tip `shouldReturn` Just h
  readTVarIO bed.a.refills `shouldReturn` 1
  memberTick bed.b
  readTVarIO bed.b.tip `shouldReturn` Just h
  readTVarIO bed.b.refills `shouldReturn` 1
  -- and it is counted once
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 1
  readTVarIO bed.b.refills `shouldReturn` 1

-------------------------------------------------------------------------------
-- The model test
-------------------------------------------------------------------------------

-- | A step of a random history.
data Step
  = -- | pay to an address of a key, in a block or in the pool
    Pay !Int !Word32 !Bool
  | -- | spend an output of a key, in a block or in the pool
    Spend !Int !Bool
  | -- | mine what the pool has
    Mine
  | -- | ask for the entry of a key
    Build !Int
  deriving (Eq, Show)

instance Arbitrary Step where
  arbitrary =
    frequency
      [ (4, Pay <$> choose (0, 1) <*> choose (0, 27) <*> arbitrary),
        (2, Spend <$> choose (0, 1) <*> arbitrary),
        (2, pure Mine),
        (3, Build <$> choose (0, 1))
      ]

-- | After every step of a history, every entry that the cache has, read
-- through the scripts of Redis by each member, is what the chain at the
-- fleet tip and the pool give.
modelTest :: Bed -> [Step] -> IO ()
modelTest bed steps =
  forM_ steps $ \s -> do
    step s
    forM_ keys $ \x -> forM_ [bed.a, bed.b] $ \m ->
      cachedSeen m x >>= \case
        Nothing -> return ()
        Just seen -> expected bed x >>= \e -> (s, seen) `shouldBe` (s, e)
    addressSets bed >>= \sets -> (s, [(i, l) | (i, l, r) <- sets, l /= r]) `shouldBe` (s, [])
  where
    keys = [xpub 101, xpub 102]
    key i = keys !! i
    step = \case
      Pay i n inBlock -> payKey bed (key i) [n] inBlock
      Spend i inBlock -> do
        let x = key i
        outs <-
          atTip bed $ \q -> do
            bals <- q.xPubBals x
            q.xPubUnspents x bals def
        let usable = [u.unspent | u <- outs, not inBlock || confirmed u.unspent.block]
        case usable of
          [] -> return ()
          u : _ -> do
            let tx = spend [u] [(script, 1000)]
            if inBlock then mineBlock bed [tx] else offer bed tx
            settle bed
      Mine -> poolTxs bed >>= mineBlock bed >> settle bed
      Build i -> void (xpubAsk bed.a.door (key i))
    cachedSeen = cachedSeenBy bed

-- | For each entry of the cache, the fields of the hash of its addresses
-- and the members of the set of the same addresses, which the reads
-- intersect with the addresses of the pool: the two must be the same, or a
-- read would miss what the pool does at an address.
addressSets :: Bed -> IO [(ByteString, [ByteString], [ByteString])]
addressSets bed = do
  ids <- either (error . show) id <$> Redis.runRedis bed.conn (Redis.zrange (bed.prefix <> "fx:prio") 0 (-1))
  forM ids $ \i -> do
    let e = bed.prefix <> "fx:e:" <> i
    -- both in one step: a build of the door may extend the entry meanwhile
    both <-
      Redis.runRedis bed.conn . Redis.multiExec $ do
        fields <- Redis.hkeys (e <> ":addrs")
        members <- Redis.smembers (e <> ":aset")
        return ((,) <$> fields <*> members)
    case both of
      Redis.TxSuccess (fields, members) -> return (i, sort fields, sort members)
      other -> error ("Could not read the addresses of an entry: " <> show other)

-- | The token balances, holders, transactions and unspent outputs of a
-- category, from the chain with the pool on top (CashTokens). A block makes
-- a supply of the largest amount and a non-fungible token; in the pool the
-- supply moves twice, which sums that counted it each time would not hold.
-- Once a block confirms the pool, the chain alone gives what the pool did.
tokenTest :: Bed -> IO ()
tokenTest bed = do
  c : _ <- coins bed
  let cat = c.outpoint.hash
      (alice, bob, carol) = (p2pkh 0x11, p2pkh 0x22, p2pkh 0x33)
      p2pkh n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
      holding amount nft lock = fromMaybe (error "Bad tokens") (encodeTokenPrefix (TokenData cat amount nft)) <> lock
      addr lock = either error id (scriptToAddressBS bed.net lock)
      most = maxTokenAmount
      badge = Just (NFToken MutableCapability "x")
      minted = spend [c] [(holding most Nothing alice, 1000000), (holding 0 badge bob, 1000000)]
      -- one input and some outputs
      tx p outs = Tx 1 [TxIn p "" maxBound] [TxOut v lock | (lock, v) <- outs] [] 0
      moved =
        tx
          (OutPoint (txHash minted) 0)
          [(holding 1000 Nothing bob, 400000), (holding (most - 1000) Nothing alice, 400000)]
      onward = tx (OutPoint (txHash moved) 1) [(holding (most - 1000) Nothing carol, 300000)]
  mineBlock bed [minted]
  settle bed
  offer bed moved
  settle bed
  offer bed onward
  settle bed
  poolTxs bed >>= \txs -> map txHash txs `shouldMatchList` map txHash [moved, onward]
  let balance lock inBlocks unconfirmed nfts utxo txs received =
        TokenBalance
          { address = addr lock,
            category = cat,
            confirmedTokens = inBlocks,
            unconfirmedTokens = unconfirmed,
            nfts,
            tokenUtxo = utxo,
            tokenTxs = txs,
            receivedTokens = received
          }
      unsettled =
        [ balance alice 0 0 0 0 3 (most + most - 1000),
          balance bob 0 1000 1 2 2 1000,
          balance carol 0 (most - 1000) 0 1 1 (most - 1000)
        ]
      byAddress = sortOn (encode . (.address))
  -- an address: what the block gave it, with what the pool did
  forM_ unsettled $ \b -> atTip bed (\q -> q.getAddressTokens b.address) `shouldReturn` [b]
  -- the holders, in the order of their addresses, by the page: not
  -- alice, whose every token the pool moves away
  let holders = byAddress (drop 1 unsettled)
  atTip bed (\q -> q.getTokenHolders cat 100 def) `shouldReturn` Just holders
  atTip bed (\q -> q.getTokenHolders cat 100 def {offset = 1, limit = 1})
    `shouldReturn` Just (take 1 (drop 1 holders))
  -- the transactions: the two of the pool, then the block's
  txs <- atTip bed (\q -> q.getTokenTxs cat def)
  map (.txid) (take 2 txs) `shouldMatchList` map txHash [moved, onward]
  map (.txid) (drop 2 txs) `shouldBe` [txHash minted]
  -- from one of the pool: the page starts there
  later <- atTip bed (\q -> q.getTokenTxs cat def {start = Just (AtTx (txs !! 1).txid)})
  map (.txid) later `shouldBe` map (.txid) (drop 1 txs)
  -- the unspent outputs: those that the pool makes and keeps, then the
  -- block's that the pool does not spend
  outs <- atTip bed (\q -> q.getTokenUnspents cat def)
  map (.outpoint) (take 2 outs) `shouldMatchList` [OutPoint (txHash moved) 0, OutPoint (txHash onward) 0]
  map (.outpoint) (drop 2 outs) `shouldBe` [OutPoint (txHash minted) 1]
  map (.address) outs `shouldMatchList` map (Just . addr) [bob, carol, bob]
  -- confirmed, the chain alone gives the same, with what was unconfirmed
  -- now confirmed
  mineBlock bed [moved, onward]
  settle bed
  poolTxs bed `shouldReturn` []
  let settled = [b {confirmedTokens = b.confirmedTokens + b.unconfirmedTokens, unconfirmedTokens = 0} | b <- unsettled]
  forM_ settled $ \b -> atTip bed (\q -> q.getAddressTokens b.address) `shouldReturn` [b]
  atTip bed (\q -> q.getTokenHolders cat 100 def) `shouldReturn` Just (byAddress (drop 1 settled))
  outs' <- atTip bed (\q -> q.getTokenUnspents cat def)
  map (.outpoint) outs' `shouldMatchList` map (.outpoint) outs

-------------------------------------------------------------------------------
-- The test bed
-------------------------------------------------------------------------------

-- | Two members of a fleet on one database and one Redis.
data Bed = Bed
  { net :: !Network,
    conn :: !Redis.Connection,
    prefix :: !ByteString,
    db :: !DatabaseReader,
    a :: !Member,
    b :: !Member,
    salt :: !(IORef Word32)
  }

-- | A new chain with a few blocks of coins, in a new database, and two
-- members on keys of Redis that no other test uses, with their indexers.
withBed :: (Redis.Connection, IO FleetKeys) -> (Bed -> IO x) -> IO x
withBed = withBedOn btcRegTest

-- | 'withBed' on a network.
withBedOn :: Network -> (Redis.Connection, IO FleetKeys) -> (Bed -> IO x) -> IO x
withBedOn net = withBedOf net (2048 * 1048576)

-- | 'withBedOn' with stores whose cache of xpubs may take so many bytes.
withBedOf :: Network -> Integer -> (Redis.Connection, IO FleetKeys) -> (Bed -> IO x) -> IO x
withBedOf net bytes (conn, fresh) go = do
  keys <- fresh
  withSystemTempDirectory "haskoin-store-fleet-cache" $ \dir ->
    openLayered net dir $ \db -> do
      startChain db
      a <- newMember (config db keys.prefix "a") conn db
      b <- newMember (config db keys.prefix "b") conn db
      salt <- newIORef 0
      let bed = Bed {net, conn, prefix = keys.prefix, db, a, b, salt}
      withAsync (memberCacheLoop a) $ \_ ->
        withAsync (memberCacheLoop b) $ \_ -> do
          noted bed
          replicateM_ 3 (mineBlock bed [])
          settle bed
          go bed
  where
    -- the two members share one database, which stands in for their
    -- nodes: the work of a block is the database's
    config db p name =
      MemberConfig
        { prefix = p,
          name,
          lease = 60000,
          depth = 10,
          cacheMax = 100,
          cacheBytes = bytes,
          indexer = defaultSettings {workers = 2},
          stats = Nothing,
          note = \_ _ -> return (),
          nodeWork = \h -> fmap held <$> Q.getBlock db h,
          nodeBest =
            Q.getBestBlock db >>= \case
              Nothing -> return Nothing
              Just h -> fmap ((h,) . held) <$> Q.getBlock db h
        }
    held bd = F.Held {height = bd.height, work = bd.work}

-- | A key of the tests.
xpub :: Word8 -> XPubSpec
xpub n = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 n))), deriv = DeriveNormal}

-- | The best block of the database.
best :: Bed -> IO BlockHash
best bed = Q.getBestBlock bed.db >>= maybe (fail "No best block") return

-- | The fleet tip, as Redis has it.
fleetTipOf :: Bed -> IO ByteString
fleetTipOf bed = memberTip bed.a >>= maybe (fail "No fleet tip") return

-- | Both members take a view of the best block, as the block store has
-- them do after each block.
-- | A block confirms a transaction of the pool at an address of a cached
-- key, and the store that moves the tip stops right after the move. The
-- move took the transaction out of the pool in its own step, so the key
-- is answered with it once, from the chain.
--
-- The address is one that the key has used already, so that the entry
-- has the addresses that a scan of the key finds, and is the one read:
-- with a new address the entry is a miss, the key is read address by
-- address, and this would pass without the cache being read.
leavingTest :: Bed -> IO ()
leavingTest bed = do
  let x = xpub 9
  payKey bed x [0] True
  xpubAsk bed.a.door x `shouldReturn` Indexed
  dest <- addressScript bed x 0
  c : other : _ <- filter ((> 101000) . (.value)) <$> coins bed
  -- one that the block confirms, and one that stays in the pool: while
  -- the pool has a transaction at the key, what it keeps for each
  -- address is read
  let tx = spend [c] [(dest, 100000)]
      staying = spend [other] [(dest, 100000)]
  offer bed tx
  offer bed staying
  settle bed
  inPool bed tx `shouldReturn` True
  sameAsChain bed bed.a x
  -- the block, and a move of the tip with nothing after it
  mineBlock bed [tx]
  noted bed
  forM_ [bed.a, bed.b] (\m -> turnOf m)
  keeper <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  moveTip bed.a keeper `shouldReturn` True
  inPool bed tx `shouldReturn` False
  sameAsChain bed bed.a x
  settle bed
  sameAsChain bed bed.b x

-- | A block confirms a transaction that the pool never had, and that
-- spends what a transaction of the pool spends: the one of the pool pays
-- an address of a cached key, and is no longer valid. The store that
-- moves the tip stops right after the move.
--
-- The chain does not have it and never will, so nothing of the chain's
-- side of the entry says that it is gone: the move took it out of the
-- pool in its own step, and the key is answered without the payment.
conflictTest :: Bed -> IO ()
conflictTest bed = do
  let x = xpub 11
  payKey bed x [0] True
  xpubAsk bed.a.door x `shouldReturn` Indexed
  dest <- addressScript bed x 0
  away <- addressScript bed (xpub 12) 0
  c : other : _ <- filter ((> 101000) . (.value)) <$> coins bed
  let loser = spend [c] [(dest, 100000)]
      winner = spend [c] [(away, 90000)]
      staying = spend [other] [(dest, 100000)]
  offer bed loser
  offer bed staying
  settle bed
  inPool bed loser `shouldReturn` True
  sameAsChain bed bed.a x
  earlier <- expected bed x
  -- the block with the other spend of the same coin, and a move of the
  -- tip with nothing after it
  mineBlock bed [winner]
  noted bed
  forM_ [bed.a, bed.b] (\m -> turnOf m)
  keeper <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  moveTip bed.a keeper `shouldReturn` True
  sameAsChain bed bed.a x
  inPool bed loser `shouldReturn` False
  inPool bed staying `shouldReturn` True
  -- and the key no longer has what the transaction paid it
  later <- expected bed x
  later `shouldNotBe` earlier
  settle bed
  sameAsChain bed bed.b x

-- | The mirror puts a transaction right after the keeper moved the tip,
-- before the rest of the keeper's turn: a rival of what the new block
-- spent, whose coin the view of the old tip has unspent. It must not get
-- in: a keeper that noted the new tip only at the end of its turn would
-- let a put between read the view of the old tip, find the coin there,
-- read nothing of the pool, and put the rival at the new tip.
lateForwardTest :: Bed -> IO ()
lateForwardTest bed = do
  c : _ <- filter ((> 101000) . (.value)) <$> coins bed
  away <- addressScript bed (xpub 31) 0
  let winner = spend [c] [(away, 90000)]
      rival = spend [c] [(script, 100000)]
  settle bed
  mineBlock bed [winner]
  forM_ [bed.a, bed.b] turnOf
  keeper <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  moveTip bed.a keeper `shouldReturn` True
  now <- round <$> getPOSIXTime
  memberPut bed.a keeper [(now, rival)] >>= (`shouldNotBe` [Pooled])
  inPool bed rival `shouldReturn` False
  memberTick bed.a
  inPool bed rival `shouldReturn` False

-- | The same over a reorganisation: the pool has a child of a confirmed
-- transaction; the block of the parent is taken back and another found in
-- its place, and the move takes the child out, as its parent is nowhere.
-- The mirror then puts the child right after the move, before the rest of
-- the keeper's turn: the view of the old tip has the parent, and the child
-- must not get in.
lateReorgTest :: Bed -> IO ()
lateReorgTest bed = do
  c : _ <- filter ((> 101000) . (.value)) <$> coins bed
  let parent = spend [c] [(script, 100000)]
      child = Tx 1 [TxIn (OutPoint (txHash parent) 0) "" maxBound] [TxOut 90000 script] [] 0
  settle bed
  mineBlock bed [parent]
  settle bed
  offer bed child
  inPool bed child `shouldReturn` True
  revert bed.db
  mineBlock bed []
  forM_ [bed.a, bed.b] turnOf
  keeper <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  moveTip bed.a keeper `shouldReturn` True
  now <- round <$> getPOSIXTime
  memberPut bed.a keeper [(now, child)] >>= (`shouldNotBe` [Pooled])
  inPool bed child `shouldReturn` False
  memberTick bed.a
  inPool bed child `shouldReturn` False

-- | The owner's rule for reads, through the query layer of a store and a
-- real Redis, and nothing else: no key of Redis and no mark is named, so
-- that the test holds of any way that the pool lies in Redis.
--
-- The pool has a transaction that the block confirms, a child of it, a
-- transaction that loses its coin to another of the block, a child of
-- that one, and one that the block does not touch. Every read that is
-- answered at the block must say: the confirmed transaction is in the
-- block and not in the mempool; the loser and its child are found by no
-- read (404 by id), and the address that only they paid has nothing; the
-- child of the confirmed one, and the one that the block does not touch,
-- are unconfirmed, in the mempool and at their addresses.
--
-- It reads right after the move of the tip, before the keeper does any
-- more of its step; then after the keeper's whole step, on each store. A
-- read that is not answered (the store waits, and has the request
-- answered again) breaks no rule: only what is answered is checked.
blockReadsTest :: Bed -> IO ()
blockReadsTest bed = do
  c1 : c2 : c3 : _ <- filter ((> 101000) . (.value)) <$> coins bed
  lostTo <- addressScript bed (xpub 21) 0
  childTo <- addressScript bed (xpub 22) 0
  away <- addressScript bed (xpub 23) 0
  let confirmedTx = spend [c1] [(script, 100000)]
      child = Tx 1 [TxIn (OutPoint (txHash confirmedTx) 0) "" maxBound] [TxOut 90000 childTo] [] 0
      loser = spend [c2] [(lostTo, 100000)]
      loserChild = Tx 1 [TxIn (OutPoint (txHash loser) 0) "" maxBound] [TxOut 90000 lostTo] [] 0
      winner = spend [c2] [(away, 90000)]
      staying = spend [c3] [(script, 100000)]
      address s = either error id (scriptToAddressBS bed.net s)
  mapM_ (offer bed) [confirmedTx, child, loser, loserChild, staying]
  settle bed
  mapM_ (\tx -> inPool bed tx `shouldReturn` True) [confirmedTx, child, loser, loserChild, staying]
  mineBlock bed [confirmedTx, winner]
  noted bed
  target <- best bed
  forM_ [bed.a, bed.b] (\m -> turnOf m)
  -- a read at the block on a store: what it found, or 'Nothing' if it was
  -- not answered there
  let atBlock m =
        handle (\TipMoved -> return Nothing) $
          answering m (\r pool -> reading (pooledRead r pool)) <&> \case
            Answered x -> x
            _ -> Nothing
      reading q =
        q.getBestBlock >>= \case
          Just b | b == target -> do
            byId <- forM [confirmedTx, child, loser, loserChild, staying] $ \tx ->
              fmap (\td -> confirmed td.block) <$> q.getTxData (txHash tx)
            pool <- map snd <$> q.getMempool
            lost <-
              (,,)
                <$> q.getBalance (address lostTo)
                <*> q.getAddressTxs (address lostTo) def
                <*> q.getAddressUnspents (address lostTo) def
            kept <- (,) <$> q.getBalance (address childTo) <*> q.getAddressTxs (address childTo) def
            return (Just (byId, pool, lost, kept))
          _ -> return Nothing
      check (byId, pool, (lostBalance, lostTxs, lostOuts), (keptBalance, keptTxs)) = do
        byId `shouldBe` [Just True, Just False, Nothing, Nothing, Just False]
        filter (`elem` pool) (map txHash [confirmedTx, child, loser, loserChild, staying])
          `shouldMatchList` [txHash child, txHash staying]
        (maybe 0 (\b -> b.confirmed + b.unconfirmed) lostBalance, lostTxs, lostOuts) `shouldBe` (0, [], [])
        (fmap (.unconfirmed) keptBalance, map (.txid) keptTxs) `shouldBe` (Just 90000, [txHash child])
  -- the move of the tip, and nothing more of the keeper's step yet
  keeper <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  moveTip bed.a keeper `shouldReturn` True
  fleetTipOf bed `shouldReturn` encode target
  forM_ [bed.a, bed.b] (\m -> atBlock m >>= mapM_ check)
  -- the rest of the keeper's step
  memberTick bed.a
  forM_ [bed.a, bed.b] $ \m ->
    atBlock m >>= maybe (expectationFailure "A store does not answer at the block") check

noted :: Bed -> IO ()
noted bed = best bed >>= \h -> mapM_ (`noteBest` h) [bed.a, bed.b]

-- | Turns of both members until the fleet tip is the best block and both
-- know it.
-- | A turn of a store in Redis, without its node's best block, so that it
-- says no block next: whether its report was taken.
turnOf :: Member -> IO ()
turnOf m = void (memberTurn m Nothing)

settle :: Bed -> IO ()
settle bed = go (10 :: Int)
  where
    go n = do
      memberTick bed.a
      memberTick bed.b
      h <- best bed
      tip <- memberTip bed.a
      ta <- readTVarIO bed.a.tip
      tb <- readTVarIO bed.b.tip
      unless (tip == Just (encode h) && ta == Just h && tb == Just h) $
        if n > 0 then go (n - 1) else expectationFailure "The fleet tip did not reach the best block"

-- | Import a block with these transactions on the best block, with a
-- coinbase of its own, so that a block mined again at a height is another.
mineBlock :: Bed -> [Tx] -> IO ()
mineBlock bed txs = mineQuiet bed txs >> noted bed

-- | Import a block as 'mineBlock' does, without telling either member.
mineQuiet :: Bed -> [Tx] -> IO ()
mineQuiet bed txs = do
  n <- atomicModifyIORef' bed.salt (\s -> (s + 1, s))
  h <- best bed
  parent <- Q.getBlock bed.db h >>= maybe (fail "No data for the best block") return
  let height = parent.height + 1
      coinbase = Tx 1 [TxIn nullOutPoint (encode height <> encode n) maxBound] [TxOut 5000000000 script] [] 0
      included = coinbase : map snd (sortTxs txs)
      merkle = either error id (buildMerkleRoot (map txHash included))
      candidate = BlockHeader 0x20000000 h merkle (parent.header.timestamp + 600) parent.header.bits
      header = mineHeader candidate
  importWritten bed.net bed.db (Block header included) (BlockNode header height 0)
    >>= either (fail . show) return

-- | Where a store stands when a request comes.
data Standing a
  = -- | the request was answered from the view at the fleet tip
    Answered !a
  | -- | there is no fleet tip yet: the store answers by itself
    Alone
  | -- | the store has no view of the fleet tip, so any answer of its own
    -- would differ from those of the other stores
    Behind

-- | Answer a request as a member of a fleet: read the fleet tip, and run
-- an action with the database as it was at that block and the pool as it is
-- at that tip. The action must do all its reading before it returns.
answering :: Member -> (DatabaseReader -> PoolReads -> IO a) -> IO (Standing a)
answering m action =
  memberTip m >>= \case
    Nothing -> return Alone
    Just tip -> maybe Behind Answered <$> answeringAt m tip (\r pool _ -> action r pool)

-- | 'answeringAt' with the queries ready: those of
-- "Haskoin.Store.Database.Query.Pooled" for the view and the pool, and
-- the same with the cache of extended public keys in front
-- ('fleetSession'), as a request reads them
-- ('Haskoin.Store.Web.withPinned').
answeringCached :: Member -> ByteString -> (StoreRead -> Session -> IO () -> IO a) -> IO (Maybe a)
answeringCached m tip action = answeringWith m tip $ \pin r pool found confirm -> do
  sess <- fleetSession m pin r pool found
  action (pooledRead r pool) sess confirm

-- | Read with the queries of the view at the fleet tip and the pool.
atTip :: Bed -> (StoreRead -> IO x) -> IO x
atTip bed f =
  answering bed.a (\r pool -> f (pooledRead r pool)) >>= \case
    Answered x -> return x
    _ -> fail "No view of the fleet tip"

-- | Confirmed outputs to the script of the coinbases that the pool does
-- not spend.
coins :: Bed -> IO [Unspent]
coins bed = do
  let coinAddress = either error id (scriptToAddressBS bed.net script)
  filter (confirmed . (.block)) <$> atTip bed (\q -> q.getAddressUnspents coinAddress def)

-- | The output script of an address of the external chain of a key.
addressScript :: Bed -> XPubSpec -> Word32 -> IO ByteString
addressScript bed x i = do
  Derived ext _ <- derivedAddrs bed.db x
  maybe (fail "No address") return (lookup i ext >>= addressToScriptBS)

-- | A transaction that spends outputs and pays amounts to scripts, with
-- the change to the script of the coinbases.
spend :: [Unspent] -> [(ByteString, Word64)] -> Tx
spend us outs =
  Tx 1 [TxIn u.outpoint "" maxBound | u <- us] ([TxOut v s | (s, v) <- outs] <> [TxOut change script]) [] 0
  where
    change = sum (map (.value) us) - sum (map snd outs) - 1000

-- | Pay to addresses of a key from a coin, in a block or in the pool, and
-- move the tip.
payKey :: Bed -> XPubSpec -> [Word32] -> Bool -> IO ()
payKey bed x ns inBlock = do
  dests <- mapM (addressScript bed x) ns
  -- a coin that pays for all of it, not the change of a small spend
  filter ((> 100000 * fromIntegral (length ns) + 1000) . (.value)) <$> coins bed >>= \case
    [] -> return ()
    c : _ -> do
      let tx = spend [c] [(d, 100000) | d <- dests]
      if inBlock then mineBlock bed [tx] else offer bed tx
      settle bed

-- | Two members at the fleet tip: one keeps the pool, and only its turn
-- moves the tip to a new block that both have. A member whose report is
-- without the tip's block keeps the keeping all the same.
keeperMovesTest :: Bed -> IO ()
keeperMovesTest bed = do
  settle bed
  ka <- readTVarIO bed.a.keeping
  kb <- readTVarIO bed.b.keeping
  let (keeper, other) = if isJust ka then (bed.a, bed.b) else (bed.b, bed.a)
  (isJust ka, isJust kb) `shouldSatisfy` \(x, y) -> x /= y
  was <- memberTip bed.a
  mineBlock bed []
  noted bed
  h <- best bed
  -- the other store's turns move nothing, however many
  replicateM_ 3 (memberTick other)
  memberTip bed.a `shouldReturn` was
  readTVarIO other.keeping `shouldReturn` Nothing
  memberTick keeper
  memberTip bed.a `shouldReturn` Just (encode h)
  -- a turn of the keeper that reports no block, as one without the tip's
  -- block would, renews the keeping all the same, and the other store
  -- still may not take it
  t <- readTVarIO keeper.keeping
  bare <-
    insist bed.conn $
      D.turn (D.poolKeys bed.prefix) keeper.config.name (toInteger keeper.config.lease) Nothing 32 "" t "x"
        Nothing Nothing Nothing
  bare.lease `shouldBe` Renewed
  memberTick other
  readTVarIO other.keeping `shouldReturn` Nothing

-- | A member votes on the block that the keeper says it holds next, from
-- its own database, and is unwell by the rule that its vote and its height
-- break ('F.ailment'). Both members of the bed share one database, so the
-- next block is written into Redis by hand here, as a keeper on another
-- chain would say it.
voteTest :: Bed -> IO ()
voteTest bed = do
  settle bed
  let held h =
        Q.getBlock bed.db h
          >>= maybe (fail "No data for the best block") (\bd -> return (F.Held bd.height bd.work))
  top <- held =<< best bed
  -- the keeper holds its newest block, which both have
  standing bed.a `shouldReturn` (Just (F.Agrees, True), Nothing)
  standing bed.b `shouldReturn` (Just (F.Agrees, True), Nothing)
  let unknown = B.replicate 32 0xab
      says block h = do
        void (Redis.runRedis bed.conn (Redis.set (bed.prefix <> "fleet:next") (nextValue block h)))
        turnOf bed.b
      above n = F.Held (top.height + n) (top.work + toInteger n)
  -- a block that the store does not have yet, of more work: one above its
  -- newest, it is behind, and close; two above, it lags
  says unknown (above 1)
  standing bed.b `shouldReturn` (Just (F.Behind, True), Nothing)
  says unknown (above 2)
  standing bed.b `shouldReturn` (Just (F.Behind, False), Just F.Lagging)
  -- the store's chain grows by a block: another block of no more work
  -- than its own is a branch that its node keeps away from
  mineBlock bed []
  mine <- held =<< best bed
  says unknown mine
  standing bed.b `shouldReturn` (Just (F.Conflicts, True), Just F.InConflict)
  -- the work decides, not the height: a higher block of less work
  -- conflicts, and a lower one of more work is ahead of the store
  says unknown mine {F.height = mine.height + 1, F.work = mine.work - 1}
  standing bed.b `shouldReturn` (Just (F.Conflicts, True), Just F.InConflict)
  says unknown mine {F.work = mine.work + 1}
  standing bed.b `shouldReturn` (Just (F.Behind, True), Nothing)
  -- the store's own block there: it agrees again
  h' <- best bed
  says (encode h') mine
  standing bed.b `shouldReturn` (Just (F.Agrees, True), Nothing)
  -- the keeper agrees with any block, its own store's or not
  says unknown (above 5)
  turnOf bed.a
  standing bed.a `shouldReturn` (Just (F.Agrees, True), Nothing)
  -- no keeper says a block: no vote, and no rule broken
  void (Redis.runRedis bed.conn (Redis.del (pure (bed.prefix <> "fleet:next"))))
  turnOf bed.b
  standing bed.b `shouldReturn` (Nothing, Nothing)
  where
    standing m = atomically ((,) <$> readTVar m.standing <*> memberAilment m)

-- | The keeper imports a block and moves the fleet tip there before the
-- other store has imported it, as at every block: a request to the other
-- store that begins after the move waits until that store has the block
-- ('memberAwaitTip'), and is answered at the new tip, never at the tip
-- before ("The fleet only moves forward" in @docs\/one-fleet.md@). The
-- request goes through the web server of member a, so b keeps here. No
-- member takes a turn of its own: nothing but the import ends the wait.
awaitTipTest :: Bed -> IO ()
awaitTipTest bed = do
  settle bed
  let keys = fleetKeys bed.prefix 32
  -- b takes the keeping, and a learns that it no longer keeps
  readTVarIO bed.a.keeping >>= mapM_ (\t -> releaseLease bed.conn keys t bed.a.config.lease)
  memberTick bed.b
  memberTick bed.a
  readTVarIO bed.b.keeping >>= (`shouldSatisfy` isJust)
  readTVarIO bed.a.keeping `shouldReturn` Nothing
  old <- best bed
  -- the block, imported by the keeper alone, which moves the tip to it
  mineQuiet bed []
  h <- best bed
  noteBest bed.b h
  let moved n = do
        memberTick bed.b
        tip <- memberTip bed.b
        unless (tip == Just (encode h)) $
          if n > 0 then moved (n - 1 :: Int) else expectationFailure "The keeper did not move the tip"
  moved 10
  -- a still holds the tip before, as its last turn read it
  readTVarIO bed.a.tip `shouldReturn` Just old
  answering bed.a (\_ _ -> return ()) >>= \case
    Behind -> return ()
    _ -> expectationFailure "The other store answered from a block that it has no view of"
  withBedWeb bed $ \server _ -> do
    asked <- async (getJSON server "/block/best")
    timeout 10000000 (atomically (memberAwaiting bed.a >>= STM.check))
      >>= maybe (expectationFailure "The request did not wait for the tip") return
    -- nothing but the import ends the wait: no turn, no timer
    poll asked >>= (`shouldSatisfy` isNothing) . fmap (const ())
    noteBest bed.a h
    (code, answer) <- wait asked
    code `shouldBe` 200
    hashOf answer `shouldBe` Just (Aeson.String (blockHashToHex h))
  atomically (memberAwaiting bed.a) `shouldReturn` False
  where
    hashOf = \case
      Aeson.Object o -> KeyMap.lookup "hash" o
      _ -> Nothing

-- | A store that confirmed the fleet tip in Redis a moment ago, by a read
-- of the pool, and then a move of the tip: a request that begins after
-- the move and reads nothing of Redis, the store's view of the tip before
-- in hand, is not answered there ('answeringAt'). A check that took a tip
-- that a request had found in Redis less than five milliseconds before for
-- the tip, without asking, would answer it at the tip before. The move is
-- written straight into Redis, as the step of a
-- move writes the tip, so that the request comes within those five
-- milliseconds; nothing else here is timed.
freshTipTest :: Bed -> IO ()
freshTipTest bed = do
  settle bed
  old <- best bed
  -- a block that both stores have, which the tip has not moved to yet
  mineBlock bed []
  h <- best bed
  -- a request that reads the pool: its read finds the tip in Redis
  void (answeringAt bed.a (encode old) (\_ pool _ -> pool.page 0 1))
  -- the fleet moves on
  void (Redis.runRedis bed.conn (Redis.set (bed.prefix <> "fleet:tip") (encode h)))
  -- a request that begins now, at the tip that a's last turn read
  late <- try (answeringAt bed.a (encode old) (\_ _ confirm -> confirm))
  case late of
    Left TipMoved -> return ()
    Right r -> expectationFailure ("A request that began after the move was answered at the tip before: " <> show r)
  -- at the new tip it is answered
  answeringAt bed.a (encode h) (\_ _ confirm -> confirm) `shouldReturn` Just ()

-- | Put a transaction in the pool through member a, as the mirror does
-- with what the node took: the pool has it, unless it is an orphan. A
-- member that has no view of the fleet tip yet takes a turn first.
offer :: Bed -> Tx -> IO ()
offer bed tx = go (5 :: Int)
  where
    go n = do
      now <- round <$> getPOSIXTime
      t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
      memberPut bed.a t [(now, tx)] >>= \case
        [Again] | n > 0 -> settle bed >> go (n - 1)
        [Again] -> expectationFailure "The member could not put a transaction"
        _ -> return ()

-- | Whether the pool has a transaction.
inPool :: Bed -> Tx -> IO Bool
inPool bed tx = atTip bed $ \q -> do
  found <- q.getTxData (txHash tx)
  return (maybe False (not . confirmed . (.block)) found)

-- | The transactions of the pool.
poolTxs :: Bed -> IO [Tx]
poolTxs bed = atTip bed $ \q -> do
  hs <- map snd <$> q.getMempool
  map (.tx) . catMaybes <$> q.getManyTxData hs

-- | Take the dibs of a key for a store that is not a member.
taken :: Lock XPubSpec -> XPubSpec -> Int -> IO ()
taken lock x eta =
  lock.acquire x eta >>= \case
    Took -> return ()
    _ -> expectationFailure "The ghost did not take the dibs"

-- | What a request reads of a key: balances, transactions, unspent outputs
-- and count.
data Seen = Seen ![XPubBal] ![TxRef] ![XPubUnspent] !Word32
  deriving (Eq, Show)

-- | What the cache has of a key, read in one session.
seenIn :: Session -> XPubSpec -> IO (Maybe Seen)
seenIn sess x =
  sess.reads.balances x >>= \case
    Nothing -> return Nothing
    Just bals -> do
      -- what the script of the cache relies on to tell a used address
      -- (@xpub.lua@, 'bals'): a balance that is not null has a transaction
      bals `shouldSatisfy` all (\b -> nullBalance b.balance || b.balance.txs > 0)
      txs <- sess.reads.transactions x def
      outs <- sess.reads.unspents x def
      n <- sess.reads.count x
      return (Seen bals <$> txs <*> outs <*> n)

-- | What one request reads of a key through the cache of a member
-- ('seenIn'), answered again, as the server answers it again, when its
-- state moved under it: when a build extends the entry between two of its
-- reads (the door's, or one that a read of an entry short of addresses
-- starts, @fleetSession@), or the fleet tip moves. That is no miss, and
-- fifty in a row fail the test.
cachedSeenBy :: Bed -> Member -> XPubSpec -> IO (Maybe Seen)
cachedSeenBy bed m x = go (50 :: Int)
  where
    go 0 = expectationFailure "The cache moved under fifty requests in a row" >> return Nothing
    go n = do
      tip <- fleetTipOf bed
      (Right <$> answeringCached m tip (\_ sess _ -> seenIn sess x))
        `catches` [Handler (\TipMoved -> return (Left ())), Handler (\EntryMoved -> return (Left ()))]
        >>= \case
          Left () -> go (n - 1)
          Right seen -> return (join seen)

-- | What the chain at the fleet tip and the pool give for a key.
expected :: Bed -> XPubSpec -> IO Seen
expected bed x = atTip bed $ \q -> do
  bals <- q.xPubBals x
  Seen bals <$> q.xPubTxs x bals def <*> q.xPubUnspents x bals def <*> q.xPubTxCount x bals

-- | The cache answers for a key, through a member, what the chain at the
-- fleet tip and the pool give.
sameAsChain :: Bed -> Member -> XPubSpec -> IO ()
sameAsChain bed m x = do
  seen <- cachedSeenBy bed m x
  e <- expected bed x
  seen `shouldBe` Just e

-------------------------------------------------------------------------------
-- The web server ahead of the fleet tip
-------------------------------------------------------------------------------

-- | Every route of the API answers a request from the state that the
-- request is pinned to, the fleet tip, and from nothing else: after the
-- store imported a block that the fleet has not reached, and its node's
-- best header moved there, every answer is the same as before, byte for
-- byte. A store whose node runs ahead of the fleet answers as one whose
-- node does not.
--
-- The requests are the corpus of the endpoint values of haskoin-core
-- ('probesOf'), as it is, with a few beside it whose times are after the
-- block that the store is ahead with ('afterTip'). The routes that the
-- server documents ('Haskoin.Store.Api', in @\/openapi.json@) must each
-- have a request of the corpus, so that a new endpoint is covered without
-- anybody remembering. The writes (@POST \/transactions@, @DELETE
-- \/xpub@) and the reports (@\/health@, @\/dbstats@, the stream of events)
-- are not asked: they are no answer from the fleet tip.
--
-- The members take no turn but those that the test takes, so the fleet
-- tip stays where it is while the store imports the block. The keys that
-- the corpus names are in the cache before it is asked, so that the first
-- answers are not those of a key that the indexer is reading.
aheadTest :: Bed -> IO ()
aheadTest bed = do
  (tipData, samples) <- corpusBed bed
  let tip = headerHash tipData.header
  withBedWeb bed $ \server heard -> do
    let asked = corpusAsks bed.net samples tipData
        corpus = filter (not . aside) (map fst asked)
        fetch = fetchAsk server.manager (server.url <> "/")
    -- every route documented has a request, a route also answered under
    -- POST included
    (_, docs) <- getJSON server "/openapi.json"
    let documented = routesOf docs
        missing = [r | r@(m, path) <- documented, not (any (matches m path) asked)]
    length documented `shouldSatisfy` (> 50)
    missing `shouldBe` []
    earlier <- mapM fetch corpus
    -- the store imports a block, and its node's best header is that
    -- block, but no member takes a turn: the fleet tip stays
    mineQuiet bed []
    ahead <- best bed
    aheadData <- Q.getBlock bed.db ahead >>= maybe (fail "No data for the new block") return
    now <- round <$> getPOSIXTime
    atomically (writeTVar heard (Just (ChainHeader aheadData.header aheadData.height, now)))
    fleetTipOf bed `shouldReturn` encode tip
    later <- mapM fetch corpus
    fleetTipOf bed `shouldReturn` encode tip
    -- what changed, briefly: the request, and the status and the start
    -- of the body before and after
    let brief (code, _, body) = (code, BL.take 80 body)
    [ (T.unpack (T.intercalate "/" a.route) <> concat ["?" <> T.unpack k | (k, _) <- a.params], brief b, brief c)
      | (a, b, c) <- zip3 corpus earlier later,
        b /= c
      ]
      `shouldBe` []
  where
    -- the writes and the reports
    aside a = a.verb `elem` ["POST", "DELETE"] || ownReport a
    -- the methods and paths of the routes that the server documents
    routesOf :: Aeson.Value -> [(B.ByteString, [T.Text])]
    routesOf = \case
      Aeson.Object o
        | Just (Aeson.Object paths) <- KeyMap.lookup "paths" o ->
            [ (C8.pack (map toUpper (Key.toString m)), T.splitOn "/" (T.drop 1 (Key.toText p)))
            | (p, Aeson.Object ms) <- KeyMap.toList paths,
              m <- KeyMap.keys ms,
              Key.toText m `elem` ["get", "post", "delete", "put"]
            ]
      _ -> []
    matches m path (a, posted) =
      (a.verb == m || (posted && m == "POST"))
        && length path == length a.route
        && and (zipWith segment path a.route)
    segment p s = "{" `T.isPrefixOf` p || p == s

-- | Every route of the API answers from one state whole, the one that its
-- request is pinned to, whatever moves between two of its reads.
--
-- The server's reads that can see the state move ('Reads': the pool, the
-- cache of extended keys, the double-spend proofs) are wrapped for one
-- request at a time ('wrapReads'), so that after each of them the state
-- moves, by turns: a transaction enters the pool and pays the address of
-- the coins, one enters it and pays an address of a cached key, the newest
-- of them leaves it, the entry of the key that the request read last is
-- built again, and the fleet tip moves to a new block, with the clean-up
-- of the pool. The request's view of the database is a snapshot of
-- RocksDB at its block, which nothing moves.
--
-- Its answer must be, byte for byte, the answer of the state that it was
-- pinned to, asked before the moves; or, if it was answered again (its
-- reads were wrapped once, so a second pinned state is a replay), the
-- answer of the state after the moves, asked after them. Never a mixture
-- of the two, and never an answer shorter than either. And exactly:
--
-- * a request that saw only writes of the pool between its reads is not
--   answered again: an entry holds the chain at the tip alone, which no
--   write of the pool changes;
-- * a request about a key is answered again if and only if, after a build
--   of the entry of a key or a move of the tip, it read that entry or any
--   entry again, or it read the pool after the third move of the tip,
--   when its pin is no longer one of the three tips that stay readable.
--
-- The requests are the corpus of 'aheadTest', the writes included, but
-- for the reports.
everyRouteTest :: Bed -> IO ()
everyRouteTest bed = do
  (tipData, samples) <- corpusBed bed
  coin <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  keyScript <- addressScript bed (xpub 31) 0
  mode <- newIORef Off
  turn <- newIORef (0 :: Int)
  chain <- newIORef [(coin.outpoint, coin.value, Nothing)]
  steps <- newIORef []
  let moving = move bed turn chain steps keyScript
      note point = modifyIORef' steps (Read point :)
  withBedWebWith (\c -> c {wrapReads = wrapAt mode note moving}) bed $ \server _ -> do
    let fetch = try @SomeException . fetchAsk server.manager (server.url <> "/")
        -- a delete of a key's entry last, as the others read the entries
        corpus =
          sortOn ((== "DELETE") . (.verb)) $
            filter (not . ownReport) (map fst (corpusAsks bed.net samples tipData))
    outcomes <- forM corpus $ \a -> do
      earlier <- fetch a
      writeIORef steps []
      writeIORef mode Armed
      wrapped <- fetch a
      pins <- atomicModifyIORef' mode (Off,)
      done <- reverse <$> readIORef steps
      later <- fetch a
      -- the answer of the state that the request answered from: the one
      -- before the moves, or the one after them if it was answered again
      let owed = case pins of
            Pinned' 1 -> earlier
            _ -> later
      return (a, pins, done, owed, wrapped)
    let named a = T.unpack (T.intercalate "/" a.route) <> concat ["?" <> T.unpack k | (k, _) <- a.params]
        replays = [() | (_, Pinned' n, _, _, _) <- outcomes, n > 1]
        aboutKeys = [() | (_, _, done, _, _) <- outcomes, or [keyPoint p | Read p <- done]]
        moved = concat [[m | Then m <- done] | (_, _, done, _, _) <- outcomes]
        wrong =
          [ (named a, pins, done, differ owed wrapped)
          | (a, pins, done, owed, wrapped) <- outcomes,
            not (same pins owed wrapped) || not (rightly pins done)
          ]
    -- every kind of move was made, and both a request answered once and
    -- one answered again were seen, among them requests about keys
    [k | k <- ["coin", "key", "out", "build", "tip"], k `notElem` map kind moved] `shouldBe` []
    (null replays, length replays == length outcomes, null aboutKeys) `shouldBe` (False, False, False)
    wrong `shouldBe` []
    -- the busy address and category were read through folds that the
    -- requests kept: of the summary of the address, and of the summary,
    -- the holders and the tokens of the category
    kept <-
      either (error . show) (map (B.take 2))
        <$> Redis.runRedis bed.conn (Redis.hkeys (bed.prefix <> "pool:memo"))
    [f | f <- ["sa", "ta", "cc", "hc"], f `notElem` kept] `shouldBe` []
  where
    same pins owed wrapped = case (pins, owed, wrapped) of
      (Pinned' _, Right e, Right w) -> e == w
      _ -> False
    -- answered again exactly when it should be
    rightly pins done =
      let replayed = case pins of
            Pinned' n -> n > 1
            _ -> False
          poolOnly = and [pooled m | Then m <- done]
          keys = or [keyPoint p | Read p <- done]
          broken =
            or [breaks m p | (i, Then m) <- zip [0 :: Int ..] done, Read p <- drop (i + 1) done]
              || AtPool `elem` [p | Read p <- drop 1 (dropWhile (/= Then Tip) (thirdTip done))]
          -- from the third move of the tip on: the tip of the pin is no
          -- longer one of the three that stay readable
          thirdTip = foldr (.) id (replicate 2 (drop 1 . dropWhile (/= Then Tip)))
       in (not poolOnly || not replayed) && (not keys || replayed == broken)
    pooled = \case
      PutCoin -> True
      PutKey -> True
      Withdraw -> True
      _ -> False
    breaks m p = case (m, p) of
      (Tip, AtKey _) -> True
      (Rebuild s, AtKey s') -> s == s'
      _ -> False
    kind = \case
      PutCoin -> "coin"
      PutKey -> "key"
      Withdraw -> "out"
      Rebuild _ -> "build"
      Tip -> "tip" :: String
    -- the status of each, and both bodies from a little before where they
    -- part
    differ = curry $ \case
      (Right (c, _, e), Right (d, _, w)) ->
        let n = length (takeWhile id (BL.zipWith (==) e w))
            from = BL.take 100 . BL.drop (fromIntegral (max 0 (n - 20)))
         in show (c, d, n, from e, from w)
      (e, w) -> show (void e, void w)

-- | A read of a request that can see the state move.
data Point
  = -- | of the pool
    AtPool
  | -- | of the entry of a key in the cache
    AtKey !XPubSpec
  | -- | of the double-spend proofs
    AtProof
  deriving (Eq, Show)

-- | What a request did, in order: a read begun, or a move after a read.
data Trace = Read !Point | Then !Move
  deriving (Eq, Show)

-- | Whether a read is of the entry of a key.
keyPoint :: Point -> Bool
keyPoint = \case
  AtKey _ -> True
  _ -> False

-- | A move of the state after a read.
data Move
  = -- | a transaction that pays the address of the coins enters the pool
    PutCoin
  | -- | one that pays an address of a cached key enters it
    PutKey
  | -- | the newest of them leaves it
    Withdraw
  | -- | the entry of a key is dropped and built again
    Rebuild !XPubSpec
  | -- | the fleet tip moves to a new block, with the clean-up of the pool
    Tip
  deriving (Eq, Show)

-- | Where the wrapping of a request's reads is ('wrapAt').
data Wrapping
  = -- | wrapping nothing
    Off
  | -- | to wrap the reads of the next pinned state
    Armed
  | -- | the reads of a pinned state wrapped, and so many pinned states
    -- made in the request
    Pinned' !Int
  deriving (Eq, Show)

-- | The hook of 'everyRouteTest': the reads of the first pinned state made
-- once armed are noted, and move the state after each of them; the next pinned states
-- of the request, which are replays, are counted and left alone.
wrapAt :: IORef Wrapping -> (Point -> IO ()) -> (Point -> IO ()) -> Reads -> IO Reads
wrapAt mode note moving given =
  atomicModifyIORef' mode $ \case
    Off -> (Off, given)
    Armed -> (Pinned' 1, wrapReadsWith note moving given)
    Pinned' n -> (Pinned' (n + 1), given)

-- | Every read of a request's reads, noted before it is made, whether it
-- answers or throws, and followed by an action: what the action does to
-- the state comes after the read, and before the next.
-- The first read takes the pin, so the state that the request is pinned
-- to is the one before the first action.
wrapReadsWith :: (Point -> IO ()) -> (Point -> IO ()) -> Reads -> Reads
wrapReadsWith note mv given =
  Reads
    { pool =
        PoolReads
          { summaries = \x -> at AtPool (p.summaries x),
            addressTxs = \x y z -> at AtPool (p.addressTxs x y z),
            addressOuts = \x y z -> at AtPool (p.addressOuts x y z),
            spentOutputs = \x y -> at AtPool (p.spentOutputs x y),
            bodies = \x -> at AtPool (p.bodies x),
            spenders = \x -> at AtPool (p.spenders x),
            page = \x y -> at AtPool (p.page x y),
            startingWith = \x -> at AtPool (p.startingWith x),
            addressTokens = \x -> at AtPool (p.addressTokens x),
            categoryHolders = \x -> at AtPool (p.categoryHolders x),
            categorySummary = \x -> at AtPool (p.categorySummary x),
            categoryTxs = \x y z -> at AtPool (p.categoryTxs x y z),
            categoryOuts = \x y z -> at AtPool (p.categoryOuts x y z)
          },
      session =
        Session
          { reads =
              XPubReads
                { balances = \x -> at (AtKey x) (r.balances x),
                  had = \x -> at (AtKey x) (r.had x),
                  transactions = \x y -> at (AtKey x) (r.transactions x y),
                  count = \x -> at (AtKey x) (r.count x),
                  unspents = \x y -> at (AtKey x) (r.unspents x y),
                  -- the bodies and the wallets of the fleet's session
                  -- read nothing ('fleetSession'): no state can move
                  -- between them and the next read, and a move after
                  -- one would come before the request's first read
                  bodies = r.bodies,
                  wallet = r.wallet
                },
            settle = given.session.settle
          },
      proofs =
        ProofReads
          { ids = at AtProof given.proofs.ids,
            proof = \x -> at AtProof (given.proofs.proof x)
          }
    }
  where
    p = given.pool
    r = given.session.reads
    at :: Point -> IO a -> IO a
    at point act = note point >> act <* mv point

-- | One move of the state after a read, by turns, noted:
-- a transaction that pays the address of the coins enters the pool, then
-- one that pays an address of a cached key, then the newest of them
-- leaves it, then the entry of the key that the request read last is
-- dropped and built again (a payment, if it read none yet), then the
-- fleet tip moves to a new block, empty, with the clean-up of the pool.
-- The transactions are a chain, each spending the change of the one
-- before, from a coin of the chain.
move ::
  Bed ->
  IORef Int ->
  IORef [(OutPoint, Word64, Maybe TxHash)] ->
  IORef [Trace] ->
  ByteString ->
  Point ->
  IO ()
move bed turn chain steps keyScript _ = do
  n <- atomicModifyIORef' turn (\t -> (t + 1, t))
  lastKey <- listToMaybe . (\done -> [s | Read (AtKey s) <- done]) <$> readIORef steps
  done <- case n `mod` 5 of
    0 -> put script PutCoin
    1 -> put keyScript PutKey
    2 ->
      readIORef chain >>= \case
        (_, _, Just h) : rest -> do
          t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
          void (memberWithdraw bed.a t [h])
          writeIORef chain rest
          return Withdraw
        _ -> put script PutCoin
    3 -> case lastKey of
      Just s -> do
        void (xpubDelete bed.a.door s)
        xpubAsk bed.a.door s `shouldReturn` Indexed
        return (Rebuild s)
      Nothing -> put script PutCoin
    _ -> mineBlock bed [] >> settle bed >> return Tip
  modifyIORef' steps (Then done :)
  where
    put dest done =
      readIORef chain >>= \case
        (op, value, _) : _ -> do
          let tx = Tx 1 [TxIn op "" maxBound] [TxOut 10000 dest, TxOut (value - 11000) script] [] 0
          offer bed tx
          modifyIORef' chain ((OutPoint (txHash tx) 1, value - 11000, Just (txHash tx)) :)
          return done
        [] -> fail "No coin to spend"

-- | The bed made ready for the corpus of the routes: payments to a key in
-- a block and in the pool, and the keys that the corpus names in the
-- cache, so that no answer is that of a key that the indexer is reading.
-- The block of the fleet tip, and what the corpus asks about.
--
-- The address of the coins is a busy one, and so is a category of tokens
-- on Bitcoin Cash: more transactions of the pool touch them than a fold of
-- the pool must read to be kept ('Haskoin.Store.Fleet.Pool.Layout.memoAbove'),
-- so that the requests about them read a fold that a request before them
-- kept. One makes the category, with an output for each of the others,
-- which each spend one and pay its tokens to the address again.
corpusBed :: Bed -> IO (BlockData, Samples)
corpusBed bed = do
  let x = xpub 31
  payKey bed x [0, 1] True
  payKey bed x [2] False
  hot <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  let category = hot.outpoint.hash
      lock = case encodeTokenPrefix (TokenData category 1000 Nothing) of
        Just prefix | bed.net == bchRegTest -> prefix <> script
        _ -> script
  let fan = spend [hot] (replicate memoAbove (lock, 1000))
      onward i = Tx 1 [TxIn (OutPoint (txHash fan) i) "" maxBound] [TxOut 500 lock] [] 0
  now <- round <$> getPOSIXTime
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  put <- memberPut bed.a t [(now, tx) | tx <- fan : map onward [0 .. fromIntegral memoAbove - 1]]
  filter (/= Pooled) put `shouldBe` []
  settle bed
  tip <- best bed
  tipData <- Q.getBlock bed.db tip >>= maybe (fail "No data for the best block") return
  samples <- (\s -> s {categories = category : s.categories}) <$> bedSamples bed x tipData
  forM_ [XPubSpec k d | k <- samples.xpubs, d <- [minBound .. maxBound]] $ \s ->
    xpubAsk bed.a.door s `shouldReturn` Indexed
  return (tipData, samples)

-- | The requests of the corpus of the routes: the endpoint values of
-- haskoin-core ('probesOf') with those whose times are after the tip
-- ('afterTip'), and the other paths of the address of Blockchain.info as
-- the store names them; each with whether its route is also answered
-- under POST.
corpusAsks :: Network -> Samples -> BlockData -> [(Ask, Bool)]
corpusAsks net samples tipData = asked <> renamed
  where
    probes = concat (probesOf net (apiLimits def) samples <> afterTip net samples tipData)
    asked = [(a, p.posted) | p <- probes, a <- take 1 (mutations p)]
    renamed =
      [ (a {route = map (\seg -> if seg == "rawaddr" then other else seg) a.route}, posted)
      | (a, posted) <- asked,
        take 2 a.route == ["blockchain", "rawaddr"],
        other <- ["address", "xpub"]
      ]

-- | The reports of the store's own state, which are no answer from the
-- fleet tip: @\/health@, @\/dbstats@ and the stream of events.
ownReport :: Ask -> Bool
ownReport a = a.route `elem` [["health"], ["dbstats"], ["events"]]

-- | Requests beside the corpus whose times are after the block of the fleet
-- tip: within the block that the store imports next ('mineQuiet' makes it
-- ten minutes later), and now. A search by time from the store's newest
-- block finds that one, which the fleet tip does not have; from the fleet
-- tip it finds the tip. The day of the tip, for a history of
-- Blockchain.info, and a start at a time of a paged list.
afterTip :: Network -> Samples -> BlockData -> [[Probe]]
afterTip net s tipData =
  [ probe (Api.getBlockTime net) [GetBlockTime (TimeParam t) (NoTx True) | t <- times],
    probe (Api.getBinfoBlocksDay net) [Api.BinfoBlocksDayRequest (t * 1000) | t <- times],
    probe (Api.getBinfoHistory net) [Api.BinfoHistoryRequest wallet day day Nothing],
    probe
      (Api.getAddrTxs net lims)
      [GetAddrTxs a (LimitsParam Nothing (OffsetParam 0) (Just (StartParamTime t))) | a <- s.addresses, t <- times]
  ]
  where
    lims = apiLimits def
    times = [fromIntegral tipData.header.timestamp + 601, last s.times]
    wallet = Api.BinfoActive (map BinfoAddr s.addresses) [] []
    day = utctDay (posixSecondsToUTCTime (fromIntegral tipData.header.timestamp))

-- | What the bed has to ask about, and what it does not have: the tip and
-- the first block, a time of each and one after the tip, the coinbase of
-- the tip and a payment of the pool, the address of the coins and one of
-- the key, and the key; beside each, one drawn at random.
bedSamples :: Bed -> XPubSpec -> BlockData -> IO Samples
bedSamples bed x tipData = do
  first <- Q.getBlocksAtHeight bed.db 1 >>= maybe (fail "No block at height 1") return . listToMaybe
  pool <- atTip bed (\q -> map snd <$> q.getMempool)
  keyAddress <- addressScript bed x 0 >>= either fail return . scriptToAddressBS bed.net
  now <- round <$> getPOSIXTime
  let drawn g = unGen g (mkQCGen 2026) 30
      (randomBlock, randomTx, randomAddr, randomKey, pubs, h160, refused) =
        drawn $
          (,,,,,,)
            <$> arbitraryBlockHash
            <*> arbitraryTxHash
            <*> arbitraryAddress bed.net
            <*> (arbitraryXPubKey `suchThat` \k -> k.depth < 254)
            <*> replicateM 2 (snd <$> arbitraryKeyPair)
            <*> arbitraryHash160
            <*> ((\t -> t {witness = []}) <$> arbitraryTx bed.net)
      tipTime = fromIntegral tipData.header.timestamp
  return
    Samples
      { blocks = [headerHash tipData.header, first, randomBlock],
        heights = [1, fromIntegral tipData.height, fromIntegral tipData.height + 1],
        times = [tipTime, tipTime - 600, now],
        txids = take 1 tipData.txs <> take 1 pool <> [randomTx],
        addresses = [either error id (scriptToAddressBS bed.net script), keyAddress, randomAddr],
        xpubs = [x.key, randomKey],
        categories = [randomTx],
        pubKeys = pubs,
        hashes = [h160],
        refused
      }

-- | A web server of a store made of the bed: its database and member a,
-- with a node that is always well, whose best header the test sets
-- ('HealthReads'). Its members take no turn of their own: the fleet tip
-- moves only when the test moves it.
withBedWeb :: Bed -> (Server -> STM.TVar (Maybe (ChainHeader, Int64)) -> IO a) -> IO a
withBedWeb = withBedWebWith id

-- | 'withBedWeb', with a change to the configuration of the server.
withBedWebWith :: (WebConfig -> WebConfig) -> Bed -> (Server -> STM.TVar (Maybe (ChainHeader, Int64)) -> IO a) -> IO a
withBedWebWith change bed go = withTestLog $ \logger _ -> do
  heard <- newTVarIO Nothing
  writes <- newTVarIO (DatabaseHealth Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing)
  withPublisher $ \pub -> do
    let store =
          Store
            { db = bed.db,
              fleet = Just bed.a,
              events = pub,
              pub = pub,
              net = bed.net,
              writes,
              nodeHealth = wellNode heard,
              mirror = Nothing
            }
    listening $ \(sock, server) ->
      withAsync (runWebSocket (change (webConfig logger store)) sock) $ \a -> link a >> go server heard
  where
    wellNode heard =
      HealthReads
        { node =
            return
              NodeHealth
                { rpc = True,
                  zmq = True,
                  synced = True,
                  stop = Nothing,
                  checking = Nothing,
                  reorganising = False
                },
          mempool =
            return
              MirrorHealth
                {dirty = False, known = 0, held = 0, synced = True, primed = True, refilling = False},
          pending = return 0,
          asked = return (),
          nodeBest = readTVar heard,
          reorganising = return False,
          walkedFrom = return Nothing
        }
