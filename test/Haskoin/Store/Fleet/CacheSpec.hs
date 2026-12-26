-- | Two members on one chain, each with a folder, and a Redis as a plain process: extended
-- public keys answered alike by both, and after a move of the tip; exact
-- reads across a change of the pool and a move of the tip, a start of the
-- pool again, and random histories after which every answer for a key is
-- what the chain at the tip and the pool give. And the web server of a
-- member, which answers from the fleet tip whatever its store imported
-- after it ('aheadTest'), and from one state whole whatever moves between
-- two reads of a request ('everyRouteTest').
--
-- The module is also the test bed of the specs of a fleet:
-- "Haskoin.Store.Fleet.FullSpec", "Haskoin.Store.MempoolSpec" and
-- "Haskoin.Store.JsonSpec" use what it exports under "The test bed".
module Haskoin.Store.Fleet.CacheSpec
  ( spec,

    -- * The test bed, for the specs of a fleet beside this one
    Bed (..),
    withBed,
    withBedOn,
    withBedWeb,
    withBedOf,
    keysOf,
    xpub,
    coins,
    spend,
    onto,
    offer,
    inPool,
    payKey,
    mineBlock,
    settle,
    atTip,
    Standing (..),
    answering,
    seenBy,
    sameAsChain,
    cachedNow,
    expected,
  )
where

import Conduit (runConduit, sinkList, (.|))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, link, poll, wait, withAsync)
import Control.Concurrent.STM (atomically, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Concurrent.STM qualified as STM
import Control.Exception (SomeException, handle, try)
import Control.Monad (forM, forM_, replicateM, replicateM_, unless, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise (decode, encode, putBE, runPut)
import Data.Bytewise.Json qualified as Aeson
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Char (toUpper)
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.List (maximumBy, nub, sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Ord (comparing)
import Data.Text qualified as T
import Data.Time (utctDay)
import Data.Time.Clock.POSIX (getPOSIXTime, posixSecondsToUTCTime)
import Data.Word (Word32, Word64, Word8)
import Database.Redis qualified as Redis
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
    BlockHeader (..),
    KnownChain,
    KnownNetwork,
    LockTime (..),
    NFToken (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    TokenAmount (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    XPubKey (..),
    addressToScriptBS,
    bchRegTest,
    blockHashToHex,
    btcRegTest,
    buildMerkleRoot,
    deriveXPubKey,
    encodeHex,
    encodeTokenPrefix,
    headerHash,
    makeXPrvKey,
    maxTokenAmount,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store (HealthReads (..), Store (..), apiLimits, defaultWebLimits, runWebSocket)
import Haskoin.Store.Api.Addresses qualified as Api
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.Api.Blocks qualified as Api
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.ChainView (ChainHeader (..))
import Haskoin.Store.Common
  ( Limits (..),
    PagesOf (..),
    RefPages (..),
    Start (..),
    StoreRead (..),
    WalletJoin (..),
    allPages,
    defaultLimits,
    sortTxs,
    xPubSummary,
    xPubTxCount,
  )
import Haskoin.Store.Data
  ( Balance (..),
    BinfoAddr (..),
    BlockData (..),
    DeriveType (..),
    NodeHealth (..),
    TokenBalance (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    XPubSummary (..),
    XPubUnspent (..),
    confirmed,
  )
import Haskoin.Store.Database.Chain (ChainView (..))
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Folder qualified as Folder
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled
  ( From (..),
    Group (..),
    GroupAt (..),
    JoinStart (..),
    PoolReads (..),
    coinSource,
    groupRefs,
    pooledRead,
    withJoin,
  )
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs, withFixed)
import Haskoin.Store.Database.Reader qualified as NR
import Haskoin.Store.Database.RefPage (refPageList)
import Haskoin.Store.Database.Schema (addressesName)
import Haskoin.Store.Fleet qualified as F
import Haskoin.Store.Fleet.Atomic.Redis (insist)
import Haskoin.Store.Fleet.Lease (releaseLease)
import Haskoin.Store.Fleet.Member
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Layout (memoAbove)
import Haskoin.Store.Fleet.Pool.Types (Lease (..))
import Haskoin.Store.Fleet.PoolView (PoolView (..))
import Haskoin.Store.Fleet.Redis (FleetKeys (..), fleetKeys, fleetState)
import Haskoin.Store.Fleet.RedisSpec (keeperTenure, withRedis)
import Haskoin.Store.Histories (importWritten, openLayered, revert, startChain)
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
import Haskoin.Store.XPub.Steps (Base (..), baseOf)
import Haskoin.Store.XPub.Tree (Ranges (..), Root (..), Want (..), Written (..), decodeRoot, layerId, treeKey)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Crypto (arbitraryHash160)
import Haskoin.Util.Arbitrary.Keys (arbitraryKeyPair, arbitraryXPubKey)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx, arbitraryTxHash)
import NQE (withPublisher)
import System.Timeout (timeout)
import Test.Hspec
import Test.QuickCheck
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

spec :: Spec
spec = do
  -- in groups, each with a Redis of its own, which run apart
  -- (@slow-specs@ of haskell-dev)
  let cache what tests = describe ("xpubs of a fleet, " <> what) $ sequential $ aroundAll withRedis tests
  cache "on two members, and at a tip that moves" $ do
    it "answers a key alike on two members, as the chain and the pool give it" (`withBed` alikeTest)
    it "reads a key at the version of the pool that the request took, whatever the pool does meanwhile" $
      (`withBed` poolChangeTest)
    it "answers a key from the new tip after a move of the tip, and one request from its own" (`withBed` tipMoveTest)
    it "makes the layer of a block from that of a block before it, the same as a scan makes it" (`withBed` advanceTest)
    it "answers a key and writes no entry of the cache, with the cache off" (`withBed` cacheOffTest)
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
    it "lists the holders that the pool makes in the order of the bytes of their addresses, as they always were" $
      (\r -> withBedOn bchRegTest r holderOrderTest)
  cache "by every route" $ do
    it "answers every route from the fleet tip, whatever the store imported after it" (`withBed` aheadTest)
    it "answers every route from one state whole, whatever moves between two of its reads" $
      (\r -> withBedOn bchRegTest r everyRouteTest)
  cache "against its model" $ do
    it "answers every key as the chain at the tip and the pool give it" $ \r ->
      property $ \steps -> ioProperty (withBed r (\bed -> modelTest bed (take 12 steps)) >> return True)
  -- A request reads the pool at the version that its first read took
  -- (v'Haskoin.Store.Fleet.Redis.Pin'): what the keeper writes meanwhile
  -- is not part of its answer, however many reads it makes.
  describe "a request of a member of a fleet" $ sequential $ aroundAll withRedis $ do
    it "reads a balance, the transactions and the unspent outputs of an address of one state" $
      (`withBed` oneStateTest)
    it "reads every body of the list of the pool that it read, whatever leaves the pool meanwhile" $
      (`withBed` bodiesTest)
  -- The join of a wallet: the histories of the addresses of its keys and of
  -- its loose addresses, and the postings of the pool, merged in one stream
  -- ('withJoin', 'coinSource'), from two reads of Redis ('walletRead').
  describe "the join of a wallet" $ sequential $ aroundAll withRedis $ do
    it "gives the transactions, coins and totals that the scan of the chain and the pool gives" $
      (`withBed` joinTest)
    it "starts at any of its transactions, whatever the number of pages read at first" $
      (`withBed` joinStartTest)
    it "passes over as many transactions as an offset says, for a wallet and for one address" $
      (`withBed` joinSkipTest)
    it "reads the postings of a page of a busy address and not the others" $
      (`withBed` joinBusyTest)
    it "reads the history of one address and not its balance" $
      (`withBed` joinAloneTest)
    it "answers the native queries of addresses and keys as the scan does" $
      (`withBed` joinQueryTest)
    it
      "passes over the ranges of a key as the scan passes over its transactions, before and after a block, \
      \joining its whole history once"
      $ (`withNarrowBed` joinRangesTest)
    it "makes as many calls to Redis for one key and one address as for three keys and 200" $
      (`withBed` joinCallsTest)
    it "gives the same answer when the trees of the keys leave Redis in the middle of a request" $
      (`withBed` joinGoneTest)
    it "answers from the view of the pool in memory as it answers from Redis, as the pool changes" $
      (`withBed` poolViewTest)
    it "asks Redis what the pool does at an address only if the view of the pool may hold it, or without a view" $
      (`withBed` viewCallsTest)
    it "does not make the reads of the pool for a request that reads the chain alone" $
      (`withBed` chainAloneTest)
    it "answers an address from the view that the request took, whatever the pool and the tip do meanwhile" $
      (`withBed` viewMovesTest)
    it "answers no key from a view whose version the clean-up of the pool has passed" $
      (`withBed` viewPassedTest)

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

-- | A request that takes the view of the pool in memory
-- ("Haskoin.Store.Fleet.PoolView") answers a key as one that reads Redis:
-- with the transactions of the pool, and without a read of Redis for the
-- addresses that the pool does not touch. The view follows the pool as a
-- transaction enters it.
poolViewTest :: Bed 'BtcRegTest -> IO ()
poolViewTest bed = do
  let x = xpub 4
      listed q = do
        bals <- q.xPubBals x
        (bals,) <$> q.xPubTxs x [] defaultLimits
      answer view tip = do
        let ask = \pin r pool _ -> fleetQuery bed.a pin r pool >>= listed
        (,) <$> answeringFrom bed.a (Just view) tip (\_ -> ask) <*> answeringWith bed.a tip ask
  payKey bed x [0] True
  payKey bed x [1] False
  withAsync (memberListen bed.a) $ \listener -> do
    link listener
    v <- viewNow bed
    (viaView, viaRedis) <- answer v v.tip
    viaView `shouldBe` viaRedis
    fmap (length . snd) viaView `shouldBe` Just 2
    -- another payment enters the pool: the view follows
    payKey bed x [2] False
    v' <- viewNow bed
    v'.version `shouldSatisfy` (> v.version)
    (viaView', viaRedis') <- answer v' v'.tip
    viaView' `shouldBe` viaRedis'
    fmap (length . snd) viaView' `shouldBe` Just 3

-- | The view of the pool of the first member, once it holds the state that
-- Redis holds now; a wait of a few milliseconds at a time, a minute at
-- least.
viewNow :: Bed n -> IO PoolView
viewNow bed = do
  (tip, word, version) <- fleetState bed.a.redis bed.a.keys
  let go :: Int -> IO PoolView
      go 0 = fail "The view of the pool did not catch up with Redis"
      go n =
        memberFreshView bed.a >>= \case
          Just v | Just v.tip == tip, v.word == word, v.version >= version -> return v
          _ -> threadDelay 5000 >> go (n - 1)
  go 12000

-- | Two addresses with a transaction in a block: the first is not in the
-- pool, and the second is.
quietAndBusy :: Bed 'BtcRegTest -> IO (Address 'BtcRegTest, Address 'BtcRegTest)
quietAndBusy bed = do
  payKey bed (xpub 4) [0, 1] True
  payKey bed (xpub 4) [1] False
  (,) <$> externalAddress bed (xpub 4) 0 <*> externalAddress bed (xpub 4) 1

-- | The transactions of all the pages of a list.
refsOf :: RefPages -> IO [TxRef]
refsOf = \case
  RefLists pages -> allPages pages
  RefArrays (Pages first more) ->
    (refPageList first <>) . concat <$> mapM (fmap (maybe [] refPageList)) more

-- | The transactions of some addresses, in the pages that the server
-- sends, and their unspent outputs.
listsOf :: StoreRead n -> [Address n] -> IO ([TxRef], [Unspent n])
listsOf q as = do
  refs <- q.addressesTxPages 3 as defaultLimits >>= refsOf
  (refs,) <$> q.getAddressesUnspents as defaultLimits

-- | With a view of the pool, the transactions, the unspent outputs and the
-- balances of addresses that the pool does not touch are read with no call
-- to Redis, and those of others with one call for each list and for each
-- balance read alone; without a view, with as many calls whatever the
-- addresses. The answers are those of the scan.
viewCallsTest :: Bed 'BtcRegTest -> IO ()
viewCallsTest bed = do
  (quiet, busy) <- quietAndBusy bed
  let cases = [[quiet], [busy], [quiet, busy], [busy, quiet, busy, quiet], [quiet, quiet]]
      counted :: IO a -> IO (a, Integer)
      counted act = do
        ran <- commandsRun bed
        got <- act
        done <- commandsRun bed
        return (got, done - ran)
      read' view tip as =
        answeringFrom
          bed.a
          view
          tip
          ( \_ pin r pool _ -> do
              q <- fleetQuery bed.a pin r pool
              (,,) <$> counted (listsOf q as) <*> counted (q.getBalances as) <*> counted (mapM q.getBalance as)
          )
          >>= maybe (fail "No view of the fleet tip") return
  withAsync (memberListen bed.a) $ \listener -> do
    link listener
    v <- viewNow bed
    forM_ cases $ \as -> do
      lists <- atTip bed (\q -> listsOf q (nub as))
      length (fst lists) `shouldBe` (if busy `elem` as then 2 else 1)
      bals <- atTip bed (\q -> q.getBalances as)
      let asked held = ((lists, 2 * min 1 held), (bals, min 1 held), (map Just bals, held))
      read' (Just v) v.tip as `shouldReturn` asked (fromIntegral (length (filter (== busy) as)))
      read' Nothing v.tip as `shouldReturn` asked (fromIntegral (length as))

-- | The reads of the pool are made when a request reads the pool, and not
-- with its queries: a request for the best block is answered where making
-- them is an error.
chainAloneTest :: Bed 'BtcRegTest -> IO ()
chainAloneTest bed = do
  chainTip <- atTip bed (.getBestBlock)
  (Just tip, _, _) <- fleetState bed.a.redis bed.a.keys
  alone <- answeringWith bed.a tip $ \pin r _ _ ->
    fleetQuery bed.a pin r (error "The reads of the pool were made") >>= (.getBestBlock)
  alone `shouldBe` Just chainTip

-- | A request that took a view answers every read at its version and its
-- block. Two addresses, of which the pool touches one in that view, are
-- paid between two reads of the request, in the pool and then in a block:
-- the request does not see it, nor does a later one with the same view,
-- and one that takes the view of after does.
viewMovesTest :: Bed 'BtcRegTest -> IO ()
viewMovesTest bed = do
  (quiet, busy) <- quietAndBusy bed
  withAsync (memberListen bed.a) $ \listener -> do
    link listener
    v <- viewNow bed
    let with :: PoolView -> (StoreRead 'BtcRegTest -> IO a) -> IO a
        with seen act =
          answeringFrom bed.a (Just seen) seen.tip (\_ pin r pool _ -> fleetQuery bed.a pin r pool >>= act)
            >>= maybe (fail "No view of the fleet tip") return
        everything q = (,,) <$> listsOf q [quiet] <*> listsOf q [quiet, busy] <*> q.getBalances [quiet, busy]
        count ((refs, _), _, _) = length refs
    first <- with v everything
    count first `shouldBe` 1
    with v $ \q -> do
      everything q `shouldReturn` first
      payKey bed (xpub 4) [0, 1] False
      paid <- viewNow bed
      paid.version `shouldSatisfy` (> v.version)
      everything q `shouldReturn` first
      with v everything `shouldReturn` first
      (count <$> with paid everything) `shouldReturn` 2
      payKey bed (xpub 4) [0, 1] True
      moved <- viewNow bed
      moved.tip `shouldNotBe` v.tip
      everything q `shouldReturn` first
      (count <$> with moved everything) `shouldReturn` 3

-- | Which addresses of a key the pool touches is asked of Redis, view or
-- not, and the answer is good only while the version of the request can be
-- read. A request with a view reads a key with a payment in the pool, alone
-- and with an address that the pool does not touch, from a tree in the cache
-- and from one made in memory: as blocks come it finds the payment each
-- time, until the tip where its version began is no longer one of the last
-- three. The payment is then gone from what Redis says of the pool, and the
-- request is answered again rather than without it.
viewPassedTest :: Bed 'BtcRegTest -> IO ()
viewPassedTest bed = do
  let x = xpub 4
      off = bed.a {config = (bed.a.config) {xpubCache = False} :: MemberConfig} :: Member 'BtcRegTest
  payKey bed x [0] True
  payKey bed x [1] False
  quiet <- externalAddress bed (xpub 5) 0
  withAsync (memberListen bed.a) $ \listener -> do
    link listener
    v <- viewNow bed
    done <- answeringFrom bed.a (Just v) v.tip $ \_ pin r pool _ -> do
      let count (m, as) = map (.txs) . (.totals) <$> walletRead m pin r pool (Newest 5 Nothing) Nothing [x] as
          reads' = [(m, as) | m <- [bed.a, off], as <- [[quiet], []]]
          found = forM_ reads' $ \c -> count c `shouldReturn` [2]
      found
      poolTxs bed >>= mineBlock bed >> settle bed
      found
      mineBlock bed [] >> settle bed
      found
      mineBlock bed [] >> settle bed
      forM_ reads' $ \c -> count c `shouldThrow` (\TipMoved -> True)
    done `shouldBe` Just ()

-- | Two members answer a key alike, with the layer there or not, and as the
-- chain at the tip and the pool give it. The first read leaves the layer of
-- the key in Redis.
alikeTest :: Bed 'BtcRegTest -> IO ()
alikeTest bed = do
  let x = xpub 1
  payKey bed x [0, 3] True
  payKey bed x [5] False
  cachedNow bed x `shouldReturn` Nothing
  forM_ [bed.a, bed.b, bed.a] $ \m -> sameAsChain bed m x
  cachedNow bed x >>= (`shouldSatisfy` isJust)

-- | A request reads a key at the version of the pool that it took: a
-- payment that enters the pool between two of its reads is not seen by it,
-- and is by the next request.
poolChangeTest :: Bed 'BtcRegTest -> IO ()
poolChangeTest bed = do
  let x = xpub 4
      listed q = do
        bals <- q.xPubBals x
        (bals,) <$> q.xPubTxs x [] defaultLimits
  payKey bed x [0] True
  sameAsChain bed bed.a x
  tip <- fleetTipOf bed
  outcome <- answeringWith bed.a tip $ \pin r pool _ -> do
    q <- fleetQuery bed.a pin r pool
    first <- listed q
    fst first `shouldSatisfy` (not . null)
    -- a payment to the key enters the pool, to an address that it used
    -- already: the request does not see it
    payKey bed x [0] False
    second <- listed q
    return (first, second)
  case outcome of
    Just (first, second) -> do
      second `shouldBe` first
      -- the next request sees it
      Seen _ txs _ _ <- seenBy bed bed.a x
      length txs `shouldBe` length (snd first) + 1
    Nothing -> expectationFailure "The request was not answered"
  sameAsChain bed bed.a x

-- | An address, read three ways in one request, and again after a
-- transaction that spends an output of the address and pays another to it
-- entered the pool: the second reads are the first, with neither the
-- output that it spends gone nor the one that it pays listed, and the
-- balance with neither. A request that begins after it sees both.
oneStateTest :: Bed 'BtcRegTest -> IO ()
oneStateTest bed = do
  let coinAddress = either error id (scriptToAddressBS script)
      look q =
        (,,)
          <$> q.getBalance coinAddress
          <*> q.getAddressTxs coinAddress defaultLimits
          <*> q.getAddressUnspents coinAddress defaultLimits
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
-- is there, as the pool was when the request read the list.
bodiesTest :: Bed 'BtcRegTest -> IO ()
bodiesTest bed = do
  cs <- take 2 <$> coins bed
  forM_ cs $ \c -> offer bed (spend [c] [])
  tip <- fleetTipOf bed
  outcome <- answeringAt bed.a tip $ \r pool _ -> do
    let q = pooledRead r pool
    ids <- allPages =<< q.getMempoolPages (Limits 0 0 Nothing)
    t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
    void (memberWithdraw bed.a t (take 1 ids))
    bodies <- q.getManyTxData ids
    return (ids, bodies)
  case outcome of
    Just (ids, bodies) -> do
      length ids `shouldBe` 2
      map (fmap (txHash . (.tx))) bodies `shouldBe` map Just ids
    Nothing -> expectationFailure "The request was not answered"

-- | A block that pays a key moves the tip while a request reads it: the
-- request keeps the state that it began at, and the next one, on either
-- member, is answered from the new tip, with the new payment.
tipMoveTest :: Bed 'BtcRegTest -> IO ()
tipMoveTest bed = do
  let x = xpub 5
  payKey bed x [0] True
  sameAsChain bed bed.a x
  tip <- fleetTipOf bed
  outcome <- answeringWith bed.a tip $ \pin r pool _ -> do
    q <- fleetQuery bed.a pin r pool
    first <- q.xPubBals x
    first `shouldSatisfy` (not . null)
    payKey bed x [2] True
    second <- q.xPubBals x
    return (first, second)
  case outcome of
    Just (first, second) -> second `shouldBe` first
    Nothing -> expectationFailure "The request was not answered"
  -- the layer of the old tip stays as it was written, and the new tip has
  -- its own, with the payment
  layered <- cachedAt bed x tip
  layered `shouldSatisfy` isJust
  cachedNow bed x `shouldReturn` Nothing
  sameAsChain bed bed.a x
  sameAsChain bed bed.b x
  cachedAt bed x tip `shouldReturn` layered
  rebuilt <- cachedNow bed x
  rebuilt `shouldSatisfy` isJust
  rebuilt `shouldNotBe` layered

-- | Blocks pay a key whose layer the cache has, one of them past the
-- addresses that the layer had: the layer of the new tip is made from the
-- old one and what the blocks between touched, and it is, byte for byte,
-- the layer that a member with nothing of the key makes by a scan. A block
-- that is not before the tip is not one to start from.
advanceTest :: Bed 'BtcRegTest -> IO ()
advanceTest bed = do
  let x = xpub 61
  payKey bed x [0, 2] True
  sameAsChain bed bed.a x
  old <- fleetTipOf bed
  cachedAt bed x old >>= (`shouldSatisfy` isJust)
  payKey bed x [2, 7] True
  payKey bed x [1] True
  tip <- fleetTipOf bed
  found <- answeringWith bed.a tip $ \_ r _ _ -> do
    hash <- either fail return (decode tip)
    height <- maybe (fail "No block of the tip") (return . (.height)) =<< Q.getBlock r hash
    let at = Written {height = height - 2, block = old}
        stranger = Written {height = height - 1, block = B.replicate 32 9}
    here <- baseOf bed.a.steps r hash height [stranger, at]
    none <- baseOf bed.a.steps r hash height [stranger]
    return (fmap (.block) here, fmap (.block) none)
  found `shouldBe` Just (Just old, Nothing)
  sameAsChain bed bed.a x
  advanced <- cachedNow bed x
  advanced `shouldSatisfy` isJust
  cachedAt bed x old >>= (`shouldSatisfy` isJust)

-- | With the cache off, a member answers a key as the chain and the pool
-- give it and writes no entry; a member that uses it leaves one.
cacheOffTest :: Bed 'BtcRegTest -> IO ()
cacheOffTest bed = do
  let x = xpub 43
      off = bed.a {config = (bed.a.config) {xpubCache = False} :: MemberConfig} :: Member 'BtcRegTest
      entries = filter ((bed.prefix <> "xt") `B.isPrefixOf`) <$> keysOf bed
  payKey bed x [0, 2] True
  sameAsChain bed off x
  sameAsChain bed off x
  entries `shouldReturn` []
  -- the same request of a member that uses the cache leaves an entry
  sameAsChain bed bed.a x
  entries >>= (`shouldSatisfy` ((== 1) . length))

-- | A transaction that a replacement pushed out of the pool, and that the
-- node offers again, takes its place back: a member does not refuse it as
-- offered already.
resendTest :: Bed 'BtcRegTest -> IO ()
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
orphanTest :: Bed 'BtcRegTest -> IO ()
orphanTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000)]
      child = onto parent 0 1000 script
  settle bed
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  memberPut bed.a t [(now, child)] `shouldReturn` [Orphaned [txHash parent]]
  memberPut bed.a t [(now, parent)] `shouldReturn` [Pooled]
  memberPut bed.a t [(now, child)] `shouldReturn` [Pooled]
  -- a child after its parent in one put: the store finds what it spends
  -- in the transactions before it
  let sibling = onto child 0 500 script
      grandchild = onto sibling 0 400 script
  memberPut bed.a t [(now, sibling), (now, grandchild)] `shouldReturn` [Pooled, Pooled]
  inPool bed child `shouldReturn` True

-- | A transaction of a put is a parent for those after it only if it is
-- put: the child of an orphan of the same put is an orphan too, and the
-- pool has neither, as it has no transaction without what it spends from.
-- A child listed before its parent is an orphan: the mirror lists parents
-- first. Parents are looked for among the transactions that are put, not
-- among all of them: after a reorganisation a parent of an abandoned block
-- is not back in the pool yet, and its child is not put without it.
orphanChildTest :: Bed 'BtcRegTest -> IO ()
orphanChildTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000)]
      orphan = onto parent 0 1000 script
      child = onto orphan 0 500 script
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
keptParentTest :: Bed 'BtcRegTest -> IO ()
keptParentTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000), (script, 100000)]
      child i = onto parent i 1000 script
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
restartTest :: Bed 'BtcRegTest -> IO ()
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
farTest :: Bed 'BtcRegTest -> IO ()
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
  | -- | read a key, which leaves its layer in the cache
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

-- | After every step of a history, every key, read by each member, is what
-- the chain at the fleet tip and the pool give, whatever the cache has of
-- it.
modelTest :: Bed 'BtcRegTest -> [Step] -> IO ()
modelTest bed steps =
  forM_ steps $ \s -> do
    step s
    forM_ keys $ \x -> forM_ [bed.a, bed.b] $ \m ->
      seenBy bed m x >>= \seen -> expected bed x >>= \e -> (s, seen) `shouldBe` (s, e)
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
            (allPages =<< q.xPubUnspents x bals defaultLimits)
        let usable = [u.unspent | u <- outs, not inBlock || confirmed u.unspent.block]
        case usable of
          [] -> return ()
          u : _ -> do
            let tx = spend [u] [(script, 1000)]
            if inBlock then mineBlock bed [tx] else offer bed tx
            settle bed
      Mine -> poolTxs bed >>= mineBlock bed >> settle bed
      Build i -> void (seenBy bed bed.a (key i))

-- | The token balances, holders, transactions and unspent outputs of a
-- category, from the chain with the pool on top (CashTokens). A block makes
-- a supply of the largest amount and a non-fungible token; in the pool the
-- supply moves twice, which sums that counted it each time would not hold.
-- Once a block confirms the pool, the chain alone gives what the pool did.
tokenTest :: Bed 'BchRegTest -> IO ()
tokenTest bed = do
  c : _ <- coins bed
  let cat = c.outpoint.hash
      (alice, bob, carol) = (p2pkh 0x11, p2pkh 0x22, p2pkh 0x33)
      p2pkh n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
      holding amount nft lock =
        fromMaybe (error "Bad tokens") (encodeTokenPrefix (TokenData cat (TokenAmount amount) nft)) <> lock
      addr lock = either error id (scriptToAddressBS lock)
      most = maxTokenAmount.get
      badge = Just (NFToken MutableCapability "x")
      minted = spend [c] [(holding most Nothing alice, 1000000), (holding 0 badge bob, 1000000)]
      -- one input and some outputs
      tx p outs = Tx 1 [TxIn p "" (Sequence maxBound)] [TxOut (Satoshi v) lock | (lock, v) <- outs] [] (LockTime 0)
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
            confirmedTokens = TokenAmount inBlocks,
            unconfirmedTokens = TokenAmount unconfirmed,
            nfts,
            tokenUtxo = utxo,
            tokenTxs = txs,
            receivedTokens = TokenAmount received
          }
      unsettled =
        [ balance alice 0 0 0 0 3 (most + most - 1000),
          balance bob 0 1000 1 2 2 1000,
          balance carol 0 (most - 1000) 0 1 1 (most - 1000)
        ]
      byAddress = sortOn (encode . (.address))
  -- an address: what the block gave it, with what the pool did
  forM_ unsettled $ \b ->
    atTip bed (\q -> allPages =<< q.getAddressTokens b.address) `shouldReturn` [b]
  -- the holders, in the order of their addresses, by the page: not
  -- alice, whose every token the pool moves away
  let holders = byAddress (drop 1 unsettled)
  atTip bed (\q -> q.getTokenHolders cat 100 defaultLimits) `shouldReturn` Just holders
  atTip bed (\q -> q.getTokenHolders cat 100 defaultLimits {offset = 1, limit = 1})
    `shouldReturn` Just (take 1 (drop 1 holders))
  -- the transactions: the two of the pool, then the block's
  txs <- atTip bed (\q -> allPages =<< q.getTokenTxs cat defaultLimits)
  map (.txid) (take 2 txs) `shouldMatchList` map txHash [moved, onward]
  map (.txid) (drop 2 txs) `shouldBe` [txHash minted]
  -- from one of the pool: the page starts there
  let fromSecond = defaultLimits {start = Just (AtTx (txs !! 1).txid)}
  later <- atTip bed (\q -> allPages =<< q.getTokenTxs cat fromSecond)
  map (.txid) later `shouldBe` map (.txid) (drop 1 txs)
  -- the unspent outputs: those that the pool makes and keeps, then the
  -- block's that the pool does not spend
  outs <- atTip bed (\q -> allPages =<< q.getTokenUnspents cat defaultLimits)
  map (.outpoint) (take 2 outs) `shouldMatchList` [OutPoint (txHash moved) 0, OutPoint (txHash onward) 0]
  map (.outpoint) (drop 2 outs) `shouldBe` [OutPoint (txHash minted) 1]
  map (.address) outs `shouldMatchList` map (Just . addr) [bob, carol, bob]
  -- confirmed, the chain alone gives the same, with what was unconfirmed
  -- now confirmed
  mineBlock bed [moved, onward]
  settle bed
  poolTxs bed `shouldReturn` []
  let whole b = b {confirmedTokens = b.confirmedTokens <> b.unconfirmedTokens, unconfirmedTokens = TokenAmount 0}
      settled = map whole unsettled
  forM_ settled $ \b ->
    atTip bed (\q -> allPages =<< q.getAddressTokens b.address) `shouldReturn` [b]
  atTip bed (\q -> q.getTokenHolders cat 100 defaultLimits) `shouldReturn` Just (byAddress (drop 1 settled))
  outs' <- atTip bed (\q -> allPages =<< q.getTokenUnspents cat defaultLimits)
  map (.outpoint) outs' `shouldMatchList` map (.outpoint) outs

-- | The holders that the pool makes come in the order of the bytes that the
-- store always wrote for an address: a byte for its kind, 0 for the hash of
-- a public key and 1 for the hash of a script, and then the hash. So an
-- address of a public key comes before one of a script, whose hash is the
-- lower one here: the order is not that of the hashes, nor that of the
-- addresses as text. Stores of two versions on one pool page through the
-- holders alike only when both sort them so.
holderOrderTest :: Bed 'BchRegTest -> IO ()
holderOrderTest bed = do
  c : _ <- coins bed
  let cat = c.outpoint.hash
      key = "\x76\xa9\x14" <> B.replicate 20 0x99 <> "\x88\xac"
      scripted = "\xa9\x14" <> B.replicate 20 0x05 <> "\x87"
      holding amount lock =
        fromMaybe (error "Bad tokens") (encodeTokenPrefix (TokenData cat (TokenAmount amount) Nothing)) <> lock
      addr :: ByteString -> Address 'BchRegTest
      addr lock = either error id (scriptToAddressBS lock)
      minted = spend [c] [(holding 3000 script, 1000000)]
      moved =
        Tx
          1
          [TxIn (OutPoint (txHash minted) 0) "" (Sequence maxBound)]
          [TxOut (Satoshi 400000) (holding 1000 scripted), TxOut (Satoshi 400000) (holding 2000 key)]
          []
          (LockTime 0)
  map (encodeHex . encode . addr) [key, scripted]
    `shouldBe` ["00" <> T.replicate 20 "99", "01" <> T.replicate 20 "05"]
  mineBlock bed [minted]
  settle bed
  offer bed moved
  settle bed
  atTip bed (\q -> fmap (map (.address)) <$> q.getTokenHolders cat 100 defaultLimits)
    `shouldReturn` Just [addr key, addr scripted]

-------------------------------------------------------------------------------
-- The test bed
-------------------------------------------------------------------------------

-- | Two members of a fleet on one database and one Redis.
data Bed (n :: Net) = Bed
  { net :: !(Network n),
    conn :: !Redis.Connection,
    prefix :: !ByteString,
    db :: !(DatabaseReader n),
    a :: !(Member n),
    b :: !(Member n),
    salt :: !(IORef Word32)
  }

-- | A new chain with a few blocks of coins, in a new database, and two
-- members on keys of Redis that no other test uses.
withBed :: (Redis.Connection, IO FleetKeys) -> (Bed 'BtcRegTest -> IO x) -> IO x
withBed = withBedOn btcRegTest

-- | 'withBed' on a network.
withBedOn :: (KnownNetwork n) => Network n -> (Redis.Connection, IO FleetKeys) -> (Bed n -> IO x) -> IO x
withBedOn net = withBedOf net id

-- | 'withBed' whose database rows hold 8 numbers each, so that the ranges
-- of a key are 8 numbers wide ("Haskoin.Store.XPub.Tree").
withNarrowBed :: (Redis.Connection, IO FleetKeys) -> (Bed 'BtcRegTest -> IO x) -> IO x
withNarrowBed = withBedOf btcRegTest (\db -> db {spanBits = 3})

-- | 'withBed' on a network, with a change to its database.
withBedOf ::
  (KnownNetwork n) =>
  Network n ->
  (DatabaseReader n -> DatabaseReader n) ->
  (Redis.Connection, IO FleetKeys) ->
  (Bed n -> IO x) ->
  IO x
withBedOf net change (conn, fresh) go = do
  keys <- fresh
  withSystemTempDirectory "haskoin-store-fleet-cache" $ \dir ->
    openLayered net dir $ \db0 -> do
      let db = change db0
      startChain db
      a <- newMember (config db keys.prefix "a") conn db
      b <- newMember (config db keys.prefix "b") conn db
      salt <- newIORef 0
      let bed = Bed {net, conn, prefix = keys.prefix, db, a, b, salt}
      noted bed
      replicateM_ 3 (mineBlock bed [])
      settle bed
      done <- go bed
      onlyEntriesExpire bed
      return done
  where
    -- the two members share one database, which stands in for their
    -- nodes: the work of a block is the database's
    config db p name =
      MemberConfig
        { prefix = p,
          name,
          lease = 60000,
          depth = 10,
          xpubCache = True,
          stats = Nothing,
          note = \_ _ -> return (),
          nodeWork = \h -> fmap held <$> Q.getBlock db h,
          nodeBest =
            Q.getBestBlock db >>= \case
              Nothing -> return Nothing
              Just h -> fmap ((h,) . held) <$> Q.getBlock db h
        }
    held bd = F.Held {height = bd.height, work = bd.work}

-- | The keys under the prefix of the bed: the pool, the tip, the events,
-- the proofs and the entries of the xpub cache.
keysOf :: Bed n -> IO [ByteString]
keysOf bed = either (fail . show) id <$> Redis.runRedis bed.conn (Redis.keys (bed.prefix <> "*"))

-- | The mark that tells Valkey that a key may be evicted is on the entries
-- of the xpub cache and on no other key. Under a @volatile-@ policy it
-- keeps the pool and the fleet's keys from being evicted, whatever the
-- store wrote: so each test that uses a bed checks, at its end, every key
-- that it left.
onlyEntriesExpire :: Bed n -> IO ()
onlyEntriesExpire bed = do
  ks <- keysOf bed
  marked <- forM ks $ \k -> do
    ttl <- Redis.runRedis bed.conn (Redis.pttl k) >>= either (fail . show) pure
    -- -2: the key went since; -1: no expiry
    return (k, ttl >= 0)
  let entry k = any (`B.isPrefixOf` k) [bed.prefix <> "xl:", bed.prefix <> "xt"]
  [k | (k, m) <- marked, m /= entry k] `shouldBe` []

-- | A key of the tests.
xpub :: Word8 -> XPubSpec
xpub n = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 n))), deriv = DeriveNormal}

-- | The best block of the database.
best :: Bed n -> IO BlockHash
best bed = Q.getBestBlock bed.db >>= maybe (fail "No best block") return

-- | The fleet tip, as Redis has it.
fleetTipOf :: Bed n -> IO ByteString
fleetTipOf bed = memberTip bed.a >>= maybe (fail "No fleet tip") return

-- | The tree of a key that the cache has for a block
-- ("Haskoin.Store.XPub.Tree"): the name of its root, which its content gives.
cachedAt :: Bed n -> XPubSpec -> ByteString -> IO (Maybe ByteString)
cachedAt bed x block =
  Redis.runRedis bed.conn (Redis.hget (treeKey bed.a.keys.prefix (layerId bed.a.db.initGap bed.a.db.maxGap x)) block)
    >>= either (fail . show) return

-- | The tree of a key that the cache has for the fleet tip.
cachedNow :: Bed n -> XPubSpec -> IO (Maybe ByteString)
cachedNow bed x = fleetTipOf bed >>= cachedAt bed x

-- | A block confirms a transaction of the pool at an address of a cached
-- key, and the store that moves the tip stops right after the move. The
-- move took the transaction out of the pool in its own step, so the key
-- is answered with it once, from the chain.
--
-- The address is one that the key has used already, so that the entry
-- has the addresses that a scan of the key finds, and is the one read:
-- with a new address the entry is a miss, the key is read address by
-- address, and this would pass without the cache being read.
leavingTest :: Bed 'BtcRegTest -> IO ()
leavingTest bed = do
  let x = xpub 9
  payKey bed x [0] True
  sameAsChain bed bed.a x
  dest <- addressScript bed x 0
  c : other : _ <- filter ((> 101000) . (.value.get)) <$> coins bed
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
conflictTest :: Bed 'BtcRegTest -> IO ()
conflictTest bed = do
  let x = xpub 11
  payKey bed x [0] True
  sameAsChain bed bed.a x
  dest <- addressScript bed x 0
  away <- addressScript bed (xpub 12) 0
  c : other : _ <- filter ((> 101000) . (.value.get)) <$> coins bed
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
-- in: the keeper notes the new tip at once, not at the end of its turn, so
-- that a put between does not read the view of the old tip, find the coin
-- there, read nothing of the pool, and put the rival at the new tip.
lateForwardTest :: Bed 'BtcRegTest -> IO ()
lateForwardTest bed = do
  c : _ <- filter ((> 101000) . (.value.get)) <$> coins bed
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
lateReorgTest :: Bed 'BtcRegTest -> IO ()
lateReorgTest bed = do
  c : _ <- filter ((> 101000) . (.value.get)) <$> coins bed
  let parent = spend [c] [(script, 100000)]
      child = onto parent 0 90000 script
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
blockReadsTest :: Bed 'BtcRegTest -> IO ()
blockReadsTest bed = do
  c1 : c2 : c3 : _ <- filter ((> 101000) . (.value.get)) <$> coins bed
  lostTo <- addressScript bed (xpub 21) 0
  childTo <- addressScript bed (xpub 22) 0
  away <- addressScript bed (xpub 23) 0
  let confirmedTx = spend [c1] [(script, 100000)]
      child = onto confirmedTx 0 90000 childTo
      loser = spend [c2] [(lostTo, 100000)]
      loserChild = onto loser 0 90000 lostTo
      winner = spend [c2] [(away, 90000)]
      staying = spend [c3] [(script, 100000)]
      address s = either error id (scriptToAddressBS s)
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
            pool <- allPages =<< q.getMempoolPages (Limits 0 0 Nothing)
            lost <-
              (,,)
                <$> q.getBalance (address lostTo)
                <*> q.getAddressTxs (address lostTo) defaultLimits
                <*> q.getAddressUnspents (address lostTo) defaultLimits
            kept <- (,) <$> q.getBalance (address childTo) <*> q.getAddressTxs (address childTo) defaultLimits
            return (Just (byId, pool, lost, kept))
          _ -> return Nothing
      check (byId, pool, (lostBalance, lostTxs, lostOuts), (keptBalance, keptTxs)) = do
        byId `shouldBe` [Just True, Just False, Nothing, Nothing, Just False]
        filter (`elem` pool) (map txHash [confirmedTx, child, loser, loserChild, staying])
          `shouldMatchList` [txHash child, txHash staying]
        (maybe 0 (\b -> b.confirmed.get + b.unconfirmed.get) lostBalance, lostTxs, lostOuts) `shouldBe` (0, [], [])
        (fmap (.unconfirmed) keptBalance, map (.txid) keptTxs) `shouldBe` (Just (Satoshi 90000), [txHash child])
  -- the move of the tip, and nothing more of the keeper's step yet
  keeper <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  moveTip bed.a keeper `shouldReturn` True
  fleetTipOf bed `shouldReturn` encode target
  forM_ [bed.a, bed.b] (\m -> atBlock m >>= mapM_ check)
  -- the rest of the keeper's step
  memberTick bed.a
  forM_ [bed.a, bed.b] $ \m ->
    atBlock m >>= maybe (expectationFailure "A store does not answer at the block") check

-- | Both members take a view of the best block, as the block store has
-- them do after each block.
noted :: Bed n -> IO ()
noted bed = best bed >>= \h -> mapM_ (`noteBest` h) [bed.a, bed.b]

-- | A turn of a store in Redis, without its node's best block, so that it
-- says no block next: whether its report was taken.
turnOf :: Member n -> IO ()
turnOf m = void (memberTurn m Nothing)

-- | Turns of both members until the fleet tip is the best block and both
-- know it.
settle :: (KnownNetwork n) => Bed n -> IO ()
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
mineBlock :: (KnownNetwork n) => Bed n -> [Tx n] -> IO ()
mineBlock bed txs = mineQuiet bed txs >> noted bed

-- | Import a block as 'mineBlock' does, without telling either member.
mineQuiet :: (KnownNetwork n) => Bed n -> [Tx n] -> IO ()
mineQuiet bed txs = do
  n <- atomicModifyIORef' bed.salt (\s -> (s + 1, s))
  h <- best bed
  parent <- Q.getBlock bed.db h >>= maybe (fail "No data for the best block") return
  let height = parent.height + 1
      -- the height and the salt in four bytes each, most significant first
      salted = runPut (putBE height >> putBE n)
      reward = TxOut (Satoshi 5000000000) script
      coinbase = Tx 1 [TxIn nullOutPoint salted (Sequence maxBound)] [reward] [] (LockTime 0)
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
answering :: (KnownNetwork n) => Member n -> (DatabaseReader n -> PoolReads n -> IO a) -> IO (Standing a)
answering m action =
  memberTip m >>= \case
    Nothing -> return Alone
    Just tip -> maybe Behind Answered <$> answeringAt m tip (\r pool _ -> action r pool)

-- | Read with the queries of the view at the fleet tip and the pool.
atTip :: (KnownNetwork n) => Bed n -> (StoreRead n -> IO x) -> IO x
atTip bed f =
  answering bed.a (\r pool -> f (pooledRead r pool)) >>= \case
    Answered x -> return x
    _ -> fail "No view of the fleet tip"

-- | Confirmed outputs to the script of the coinbases that the pool does
-- not spend.
coins :: (KnownNetwork n) => Bed n -> IO [Unspent n]
coins bed = do
  let coinAddress = either error id (scriptToAddressBS script)
  filter (confirmed . (.block)) <$> atTip bed (\q -> q.getAddressUnspents coinAddress defaultLimits)

-- | The output script of an address of the external chain of a key.
addressScript :: (KnownChain n) => Bed n -> XPubSpec -> Word32 -> IO ByteString
addressScript bed x i = do
  Derived ext _ <- derivedAddrs bed.db x
  maybe (fail "No address") return (lookup i ext >>= addressToScriptBS)

-- | A transaction that spends outputs and pays amounts to scripts, with
-- the change to the script of the coinbases.
spend :: [Unspent n] -> [(ByteString, Word64)] -> Tx n
spend us outs =
  Tx 1 [TxIn u.outpoint "" (Sequence maxBound) | u <- us] (map paid outs <> [paid (script, change)]) [] (LockTime 0)
  where
    paid (s, v) = TxOut (Satoshi v) s
    change = sum (map (.value.get) us) - sum (map snd outs) - 1000

-- | A transaction that spends one output of another and pays an amount to a
-- script.
onto :: Tx n -> Word32 -> Word64 -> ByteString -> Tx n
onto parent i v s =
  Tx 1 [TxIn (OutPoint (txHash parent) i) "" (Sequence maxBound)] [TxOut (Satoshi v) s] [] (LockTime 0)

-- | Pay to addresses of a key from a coin, in a block or in the pool, and
-- move the tip.
payKey :: (KnownNetwork n) => Bed n -> XPubSpec -> [Word32] -> Bool -> IO ()
payKey bed x ns inBlock = do
  dests <- mapM (addressScript bed x) ns
  -- a coin that pays for all of it, not the change of a small spend
  filter ((> 100000 * fromIntegral (length ns) + 1000) . (.value.get)) <$> coins bed >>= \case
    [] -> return ()
    c : _ -> do
      let tx = spend [c] [(d, 100000) | d <- dests]
      if inBlock then mineBlock bed [tx] else offer bed tx
      settle bed

-- | Two members at the fleet tip: one keeps the pool, and only its turn
-- moves the tip to a new block that both have. A member whose report is
-- without the tip's block keeps the keeping all the same.
keeperMovesTest :: Bed 'BtcRegTest -> IO ()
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
      D.turn
        (D.poolKeys bed.prefix)
        keeper.config.name
        (toInteger keeper.config.lease)
        Nothing
        32
        ""
        t
        "x"
        Nothing
        Nothing
        Nothing
  bare.lease `shouldBe` Renewed
  memberTick other
  readTVarIO other.keeping `shouldReturn` Nothing

-- | A member votes on the block that the keeper says it holds next, from
-- its own database, and is unwell by the rule that its vote and its height
-- break ('F.ailment'). Both members of the bed share one database, so the
-- next block is written into Redis by hand here, as a keeper on another
-- chain would say it.
voteTest :: Bed 'BtcRegTest -> IO ()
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
        void (Redis.runRedis bed.conn (Redis.set (bed.prefix <> "fleet:next") (F.nextValue block h)))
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
awaitTipTest :: Bed 'BtcRegTest -> IO ()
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
  -- its follower was not in sync since it started: it does not wait, and
  -- another store answers the request
  atomically (writeTVar bed.a.synced False)
  memberAwaitTip bed.a (encode h) `shouldReturn` False
  atomically (noteSynced bed.a)
  withBedWeb bed $ \server _ -> do
    asked <- async (getJSON server "/block/best")
    timeout 60000000 (atomically (memberAwaiting bed.a >>= STM.check))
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
-- in hand, is not answered there ('answeringAt'): a tip found in Redis a
-- moment ago is not taken for the tip without asking. The move is written
-- straight into Redis, as the step of a move writes the tip, so that the
-- request comes within that moment; nothing else here is timed.
freshTipTest :: Bed 'BtcRegTest -> IO ()
freshTipTest bed = do
  settle bed
  old <- best bed
  -- a block that both stores have, which the tip has not moved to yet
  mineBlock bed []
  h <- best bed
  -- a request that reads the pool: its read finds the tip in Redis
  void (answeringAt bed.a (encode old) (\_ pool _ -> pool.page Nothing 1))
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
offer :: (KnownNetwork n) => Bed n -> Tx n -> IO ()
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
inPool :: (KnownNetwork n) => Bed n -> Tx n -> IO Bool
inPool bed tx = atTip bed $ \q -> do
  found <- q.getTxData (txHash tx)
  return (maybe False (not . confirmed . (.block)) found)

-- | The transactions of the pool.
poolTxs :: (KnownNetwork n) => Bed n -> IO [Tx n]
poolTxs bed = atTip bed $ \q -> do
  hs <- allPages =<< q.getMempoolPages (Limits 0 0 Nothing)
  map (.tx) . catMaybes <$> q.getManyTxData hs

-- | What a request reads of a key: balances, transactions, unspent outputs
-- and count.
data Seen (n :: Net) = Seen ![XPubBal n] ![TxRef] ![XPubUnspent n] !Word64
  deriving (Eq, Show)

-- | What one request reads of a key through a member ('fleetQuery'),
-- answered again, as the server answers it again, when the fleet tip moves
-- under it.
seenBy :: (KnownNetwork n) => Bed n -> Member n -> XPubSpec -> IO (Seen n)
seenBy bed m x = go (50 :: Int)
  where
    go 0 = expectationFailure "The fleet tip moved under fifty requests in a row" >> fail "No answer"
    go n = do
      tip <- fleetTipOf bed
      handle
        (\TipMoved -> return Nothing)
        ( answeringWith m tip $ \pin r pool _ -> do
            q <- fleetQuery m pin r pool
            bals <- q.xPubBals x
            Seen bals
              <$> q.xPubTxs x [] defaultLimits
              <*> (allPages =<< q.xPubUnspents x [] defaultLimits)
              <*> pure (xPubTxCount bals)
        )
        >>= maybe (go (n - 1)) return

-- | What the chain at the fleet tip and the pool give for a key.
expected :: (KnownNetwork n) => Bed n -> XPubSpec -> IO (Seen n)
expected bed x = atTip bed $ \q -> do
  bals <- q.xPubBals x
  Seen bals
    <$> q.xPubTxs x bals defaultLimits
    <*> (allPages =<< q.xPubUnspents x bals defaultLimits)
    <*> pure (xPubTxCount bals)

-- | A member answers for a key, through its cache, what the chain at the
-- fleet tip and the pool give: the scan of the database and the pool.
sameAsChain :: (KnownNetwork n) => Bed n -> Member n -> XPubSpec -> IO ()
sameAsChain bed m x = do
  seen <- seenBy bed m x
  e <- expected bed x
  seen `shouldBe` e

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
-- server documents ('Haskoin.Store.Web', in @\/openapi.json@) must each
-- have a request of the corpus, so that a new endpoint is covered without
-- anybody remembering. The writes (@POST \/transactions@, @DELETE
-- \/xpub@) and the reports (@\/health@, @\/dbstats@, the stream of events)
-- are not asked: they are no answer from the fleet tip.
--
-- The members take no turn but those that the test takes, so the fleet
-- tip stays where it is while the store imports the block. The keys that
-- the corpus names are in the cache before it is asked, so that the first
-- answers are not those of a key that the indexer is reading.
aheadTest :: Bed 'BtcRegTest -> IO ()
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
            [ (C8.pack (map toUpper (T.unpack m)), T.splitOn "/" (T.drop 1 (p)))
            | (p, Aeson.Object ms) <- KeyMap.toList paths,
              m <- KeyMap.keys ms,
              m `elem` ["get", "post", "delete", "put"]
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
-- The server's reads that can see the state move ('Reads': the pool and the
-- double-spend proofs) are wrapped for one request at a time
-- ('wrapReads'), so that after each of them the state moves, by turns: a
-- transaction enters the pool and pays the address of the coins, one enters
-- it and pays an address of a key, the newest of them leaves it, and the
-- fleet tip moves to a new block, with the clean-up of the pool. The
-- request's view of the database is that of the folder at its block,
-- which nothing moves. The reads about a key go through the pool and the
-- cache of layers, which hold the request's state too.
--
-- Its answer must be, byte for byte, the answer of the state that it was
-- pinned to, asked before the moves; or, if it was answered again (its
-- reads were wrapped once, so a second pinned state is a replay), the
-- answer of the state after the moves, asked after them. Never a mixture
-- of the two, and never an answer shorter than either. And a request that
-- saw only writes of the pool between its reads, and no move of the tip,
-- is not answered again.
--
-- The requests are the corpus of 'aheadTest', the writes included, but
-- for the reports.
everyRouteTest :: Bed 'BchRegTest -> IO ()
everyRouteTest bed = do
  (tipData, samples) <- corpusBed bed
  coin <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  keyScript <- addressScript bed (xpub 31) 0
  mode <- newIORef Off
  turn <- newIORef (0 :: Int)
  chain <- newIORef [(coin.outpoint, coin.value.get, Nothing)]
  steps <- newIORef []
  let moving = move bed turn chain steps keyScript
      note point = modifyIORef' steps (Read point :)
  withBedWebWith (\c -> c {wrapReads = wrapAt mode note moving}) bed $ \server _ -> do
    let fetch = try @SomeException . fetchAsk server.manager (server.url <> "/")
        -- a delete of a key's layer last, as the others read the layers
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
        moved = concat [[m | Then m <- done] | (_, _, done, _, _) <- outcomes]
        wrong =
          [ (named a, pins, done, differ owed wrapped)
          | (a, pins, done, owed, wrapped) <- outcomes,
            not (same pins owed wrapped) || not (rightly pins done)
          ]
    -- every kind of move was made, and both a request answered once and
    -- one answered again were seen
    [k | k <- ["coin", "key", "out", "tip"], k `notElem` map kind moved] `shouldBe` []
    (null replays, length replays == length outcomes) `shouldBe` (False, False)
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
    -- a request is answered again only after a move of the tip: the writes
    -- of the pool alone never take its pin away
    rightly pins done =
      let replayed = case pins of
            Pinned' n -> n > 1
            _ -> False
          poolOnly = and [pooled m | Then m <- done]
       in (not poolOnly || not replayed) && (not replayed || Then Tip `elem` done)
    pooled = \case
      PutCoin -> True
      PutKey -> True
      Withdraw -> True
      _ -> False
    kind = \case
      PutCoin -> "coin"
      PutKey -> "key"
      Withdraw -> "out"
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
  | -- | of the double-spend proofs
    AtProof
  deriving (Eq, Show)

-- | What a request did, in order: a read begun, or a move after a read.
data Trace = Read !Point | Then !Move
  deriving (Eq, Show)

-- | A move of the state after a read.
data Move
  = -- | a transaction that pays the address of the coins enters the pool
    PutCoin
  | -- | one that pays an address of a cached key enters it
    PutKey
  | -- | the newest of them leaves it
    Withdraw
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
-- once armed are noted, and move the state after each of them; the next
-- pinned states of the request, which are replays, are counted and left
-- alone.
wrapAt :: IORef Wrapping -> (Point -> IO ()) -> (Point -> IO ()) -> Reads n -> IO (Reads n)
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
wrapReadsWith :: (Point -> IO ()) -> (Point -> IO ()) -> Reads n -> Reads n
wrapReadsWith note mv given =
  Reads
    { pool =
        PoolReads
          { summaries = \x -> at AtPool (p.summaries x),
            postings = \x y -> at AtPool (p.postings x y),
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
      proofs =
        ProofReads
          { ids = at AtProof given.proofs.ids,
            proof = \x -> at AtProof (given.proofs.proof x)
          }
    }
  where
    p = given.pool
    at :: Point -> IO a -> IO a
    at point act = note point >> act <* mv point

-- | One move of the state after a read, by turns, noted:
-- a transaction that pays the address of the coins enters the pool, then
-- one that pays an address of a key, then the fleet tip moves to a new
-- block, empty, with the clean-up of the pool, then the newest of the
-- transactions leaves the pool, then the tip moves again.
-- The transactions are a chain, each spending the change of the one
-- before, from a coin of the chain.
move ::
  (KnownNetwork n) =>
  Bed n ->
  IORef Int ->
  IORef [(OutPoint, Word64, Maybe TxHash)] ->
  IORef [Trace] ->
  ByteString ->
  Point ->
  IO ()
move bed turn chain steps keyScript _ = do
  n <- atomicModifyIORef' turn (\t -> (t + 1, t))
  done <- case n `mod` 5 of
    0 -> put script PutCoin
    1 -> put keyScript PutKey
    2 -> mineBlock bed [] >> settle bed >> return Tip
    3 ->
      readIORef chain >>= \case
        (_, _, Just h) : rest -> do
          t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
          void (memberWithdraw bed.a t [h])
          writeIORef chain rest
          return Withdraw
        _ -> put script PutCoin
    _ -> mineBlock bed [] >> settle bed >> return Tip
  modifyIORef' steps (Then done :)
  where
    put dest done =
      readIORef chain >>= \case
        (op, value, _) : _ -> do
          let outs = [TxOut (Satoshi 10000) dest, TxOut (Satoshi (value - 11000)) script]
              tx = Tx 1 [TxIn op "" (Sequence maxBound)] outs [] (LockTime 0)
          offer bed tx
          modifyIORef' chain ((OutPoint (txHash tx) 1, value - 11000, Just (txHash tx)) :)
          return done
        [] -> fail "No coin to spend"

-- | The bed made ready for the corpus of the routes: payments to a key in
-- a block and in the pool. The block of the fleet tip, and what the corpus
-- asks about.
--
-- The address of the coins is a busy one, and so is a category of tokens
-- on Bitcoin Cash: more transactions of the pool touch them than a fold of
-- the pool must read to be kept ('Haskoin.Store.Fleet.Pool.Layout.memoAbove'),
-- so that the requests about them read a fold that a request before them
-- kept. One makes the category, with an output for each of the others,
-- which each spend one and pay its tokens to the address again.
corpusBed :: (KnownNetwork n) => Bed n -> IO (BlockData n, Samples n)
corpusBed bed = do
  let x = xpub 31
  payKey bed x [0, 1] True
  payKey bed x [2] False
  hot <- coins bed >>= maybe (fail "No coin") return . listToMaybe
  let category = hot.outpoint.hash
      lock = case encodeTokenPrefix (TokenData category (TokenAmount 1000) Nothing) of
        Just prefix | bed.net.name == bchRegTest.name -> prefix <> script
        _ -> script
  let fan = spend [hot] (replicate memoAbove (lock, 1000))
      onward i = onto fan i 500 lock
  now <- round <$> getPOSIXTime
  t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
  put <- memberPut bed.a t [(now, tx) | tx <- fan : map onward [0 .. fromIntegral memoAbove - 1]]
  filter (/= Pooled) put `shouldBe` []
  settle bed
  tip <- best bed
  tipData <- Q.getBlock bed.db tip >>= maybe (fail "No data for the best block") return
  samples <- (\s -> s {categories = category : s.categories}) <$> bedSamples bed x tipData
  return (tipData, samples)

-- | The requests of the corpus of the routes: the endpoint values of
-- haskoin-core ('probesOf') with those whose times are after the tip
-- ('afterTip'), and the other paths of the address of Blockchain.info as
-- the store names them; each with whether its route is also answered
-- under POST.
corpusAsks :: (KnownNetwork n) => Network n -> Samples n -> BlockData n -> [(Ask, Bool)]
corpusAsks net samples tipData = asked <> renamed
  where
    probes = concat (probesOf net (apiLimits defaultWebLimits) samples <> afterTip net samples tipData)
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
afterTip :: forall n. (KnownNetwork n) => Network n -> Samples n -> BlockData n -> [[Probe]]
afterTip net s tipData =
  [ probe (Api.getBlockTime @n) [GetBlockTime (TimeParam t) (NoTx True) | t <- times],
    probe (Api.getBinfoBlocksDay net) [Api.BinfoBlocksDayRequest (t * 1000) | t <- times],
    probe (Api.getBinfoHistory @n) [Api.BinfoHistoryRequest wallet day day Nothing],
    probe
      (Api.getAddrTxs @n lims)
      [GetAddrTxs a (LimitsParam Nothing (OffsetParam 0) (Just (StartParamTime t))) | a <- s.addresses, t <- times]
  ]
  where
    lims = apiLimits defaultWebLimits
    times = [fromIntegral tipData.header.timestamp + 601, last s.times]
    wallet = Api.BinfoActive (map BinfoAddr s.addresses) [] []
    day = utctDay (posixSecondsToUTCTime (fromIntegral tipData.header.timestamp))

-- | What the bed has to ask about, and what it does not have: the tip and
-- the first block, a time of each and one after the tip, the coinbase of
-- the tip and a payment of the pool, the address of the coins and one of
-- the key, and the key; beside each, one drawn at random.
bedSamples :: forall n. (KnownNetwork n) => Bed n -> XPubSpec -> BlockData n -> IO (Samples n)
bedSamples bed x tipData = do
  first <- Q.getBlocksAtHeight bed.db 1 >>= maybe (fail "No block at height 1") return . listToMaybe
  pool <- atTip bed (\q -> allPages =<< q.getMempoolPages (Limits 0 0 Nothing))
  keyAddress <- addressScript bed x 0 >>= either fail return . scriptToAddressBS
  now <- round <$> getPOSIXTime
  let drawn g = unGen g (mkQCGen 2026) 30
      (randomBlock, randomTx, randomAddr, randomKey, pubs, h160, refused) =
        drawn $
          (,,,,,,)
            <$> arbitraryBlockHash
            <*> arbitraryTxHash
            <*> arbitraryAddress
            <*> (arbitraryXPubKey `suchThat` \k -> k.depth < 254)
            <*> replicateM 2 (snd <$> arbitraryKeyPair)
            <*> arbitraryHash160
            <*> ((\t -> t {witness = []}) <$> arbitraryTx @n)
      tipTime = fromIntegral tipData.header.timestamp
  return
    Samples
      { blocks = [headerHash tipData.header, first, randomBlock],
        heights = [1, fromIntegral tipData.height, fromIntegral tipData.height + 1],
        times = [tipTime, tipTime - 600, now],
        txids = take 1 tipData.txs <> take 1 pool <> [randomTx],
        addresses = [either error id (scriptToAddressBS script), keyAddress, randomAddr],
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
withBedWeb :: (KnownNetwork n) => Bed n -> (Server -> STM.TVar (Maybe (ChainHeader, Int64)) -> IO a) -> IO a
withBedWeb = withBedWebWith id

-- | 'withBedWeb', with a change to the configuration of the server.
withBedWebWith ::
  (KnownNetwork n) =>
  (WebConfig n -> WebConfig n) ->
  Bed n ->
  (Server -> STM.TVar (Maybe (ChainHeader, Int64)) -> IO a) ->
  IO a
withBedWebWith change bed go = withTestLog $ \logger _ -> do
  heard <- newTVarIO Nothing
  withPublisher $ \pub -> do
    let store =
          Store
            { db = bed.db,
              fleet = Just bed.a,
              events = pub,
              pub = pub,
              net = bed.net,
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
                { dirty = False,
                  known = 0,
                  held = 0,
                  synced = True,
                  primed = True,
                  refilling = False
                },
          pending = return 0,
          asked = return (),
          nodeBest = readTVar heard,
          reorganising = return False,
          walkedFrom = return Nothing
        }

-------------------------------------------------------------------------------
-- The join of a wallet
-------------------------------------------------------------------------------

-- | What a wallet gives: its transactions, its coins and the totals of its
-- keys, with their counts of transactions.
data Joined (n :: Net) = Joined {refs :: ![TxRef], outs :: ![Unspent n], sums :: ![(XPubSummary, Word64)]}
  deriving (Eq, Show)

-- | Keys and loose addresses with history in blocks and in the pool: two
-- addresses of a key paid in one transaction, a transaction that pays two
-- keys and a loose address, a payment in the pool and a spend in the pool of
-- an output of a key. The loose addresses are one of nobody's and one of the
-- first key's.
joinWallet :: (KnownNetwork n) => Bed n -> IO ([XPubSpec], [Address n])
joinWallet bed = do
  let k1 = xpub 61
      k2 = xpub 62
      k3 = xpub 63
  payKey bed k1 [0, 3] True
  payKey bed k2 [0] True
  payKey bed k3 [2] True
  nobody <- externalAddress bed (xpub 64) 0
  shared <- mapM (\(x, i) -> addressScript bed x i) [(k1, 2), (k2, 1)]
  loose <- maybe (fail "No script") return (addressToScriptBS nobody)
  coins bed >>= \case
    [] -> fail "No coin"
    c : _ -> mineBlock bed [spend [c] [(d, 100000) | d <- loose : shared]] >> settle bed
  payKey bed k1 [1] False
  payKey bed k2 [5] False
  outs <- atTip bed $ \q ->
    q.xPubBals k1 >>= \bals -> (allPages =<< q.xPubUnspents k1 bals defaultLimits)
  case [u.unspent | u <- outs, confirmed u.unspent.block] of
    [] -> fail "No coin of the key"
    u : _ -> offer bed (spend [u] [(script, 1000)]) >> settle bed
  own <- externalAddress bed k1 0
  return ([k1, k2, k3], [nobody, own])

-- | An address of the external chain of a key.
externalAddress :: (KnownChain n) => Bed n -> XPubSpec -> Word32 -> IO (Address n)
externalAddress bed x i = do
  Derived ext _ <- derivedAddrs bed.db x
  maybe (fail "No address") return (lookup i ext)

-- | Read a wallet at the fleet tip with read one giving the pages wanted, do
-- something between, then read with the reader of the request.
withWallet ::
  (KnownNetwork n) =>
  Bed n ->
  Want ->
  [XPubSpec] ->
  [Address n] ->
  IO () ->
  (DatabaseReader n -> Wallet n -> IO a) ->
  IO a
withWallet bed p = withPostings bed p Nothing

-- | 'withWallet' with at most so many postings of the pool of each address
-- read at first.
withPostings ::
  (KnownNetwork n) =>
  Bed n ->
  Want ->
  Maybe Int ->
  [XPubSpec] ->
  [Address n] ->
  IO () ->
  (DatabaseReader n -> Wallet n -> IO a) ->
  IO a
withPostings bed p most xs loose between k = do
  tip <- fleetTipOf bed
  answeringWith bed.a tip (\pin r pool _ -> walletRead bed.a pin r pool p most xs loose >>= \w -> between >> k r w)
    >>= maybe (fail "No view of the fleet tip") return

-- | The groups of a join from a start, after so many.
groupsOf :: (KnownNetwork n) => DatabaseReader n -> JoinStart -> Int -> Wallet n -> IO [Group n]
groupsOf r start skip w = withJoin r start skip w.parts w.more (\c -> runConduit (c .| sinkList))

-- | What the join gives of a wallet.
joined :: (KnownNetwork n) => DatabaseReader n -> Wallet n -> IO (Joined n)
joined r w = do
  txs <- groupsOf r FromTop 0 w >>= groupRefs r
  us <- coinSource r Top 0 w.coinParts >>= \c -> runConduit (c .| sinkList)
  return (Joined txs (map snd us) [(t.summary, t.txs) | t <- w.totals])

-- | What the scan of the chain at the fleet tip and of the pool gives of a
-- wallet: master's answer.
scanned :: (KnownNetwork n) => Bed n -> [XPubSpec] -> [Address n] -> IO (Joined n)
scanned bed xs loose = atTip bed $ \q -> do
  bals <- mapM q.xPubBals xs
  let addrs = nub (concatMap (map (.balance.address)) bals <> loose)
  Joined
    <$> q.getAddressesTxs addrs defaultLimits
    <*> q.getAddressesUnspents addrs defaultLimits
    <*> pure [(xPubSummary b, xPubTxCount b) | b <- bals]

-- | The join gives what the scan gives, for keys alone, addresses alone and
-- both, with read one giving every page or one; the coins of a read of the
-- funded addresses are those of the scan, and every page gives the balances
-- of the scan.
joinTest :: Bed 'BtcRegTest -> IO ()
joinTest bed = do
  (xs, loose) <- joinWallet bed
  forM_ [(xs, loose), (xs, []), ([], loose), (take 1 xs, drop 1 loose)] $ \(ks, as) -> do
    want <- scanned bed ks as
    want.refs `shouldSatisfy` (\t -> null ks && null as || not (null t))
    -- every page, or one page at first, whose rest come as the join
    -- reaches them; the coins are read when they are what is wanted
    forM_ [100000, 1] $ \n -> do
      got <- withWallet bed (Newest n Nothing) ks as (return ()) joined
      (got.refs, got.sums) `shouldBe` (want.refs, want.sums)
    funded <- withWallet bed Funded ks as (return ()) joined
    funded.outs `shouldBe` want.outs
    bals <- atTip bed (\q -> mapM q.xPubBals ks)
    withWallet bed EveryPage ks as (return ()) (\_ w -> return w.balances) `shouldReturn` bals

-- | A join from the place of any of its groups gives the groups from there.
joinStartTest :: Bed 'BtcRegTest -> IO ()
joinStartTest bed = do
  (xs, loose) <- joinWallet bed
  let reads' = [(p, most) | p <- [1, 100000], most <- [Nothing, Just 1]]
  forM_ reads' $ \(p, most) -> withPostings bed (Newest p Nothing) most xs loose (return ()) $ \r w -> do
    gs <- groupsOf r FromTop 0 w
    length gs `shouldSatisfy` (> 3)
    whole <- groupRefs r gs
    forM_ (zip [0 ..] gs) $ \(n, g) -> do
      let start = case g.at of
            PoolAt t h -> FromPool t h
            ChainAt i -> FromNumber i
      from <- groupsOf r start 0 w >>= groupRefs r
      from `shouldBe` drop n whole
      -- read one from the number: the pages with a number at or below it
      case g.at of
        ChainAt i -> do
          at <- withWallet bed (Newest p (Just i)) xs loose (return ()) $ \r' w' ->
            groupsOf r' start 0 w' >>= groupRefs r'
          at `shouldBe` drop n whole
        PoolAt _ _ -> return ()

-- | An offset passes over as many groups as it says, for keys and loose
-- addresses, and for one address alone, whose rows it passes over by their
-- counts.
joinSkipTest :: Bed 'BtcRegTest -> IO ()
joinSkipTest bed = do
  (xs, loose) <- joinWallet bed
  busy <- atTip bed $ \q -> do
    bals <- concat <$> mapM q.xPubBals (take 1 xs)
    return [b.balance.address | b <- bals, b.balance.txs > 0]
  let wallets = [(xs, loose), ([], take 1 busy), ([], loose)]
  forM_ [(ks, as, most) | (ks, as) <- wallets, most <- [Nothing, Just 1, Just 2]] $ \(ks, as, most) ->
    withPostings bed (Newest 100000 Nothing) most ks as (return ()) $ \r w -> do
      whole <- groupsOf r FromTop 0 w >>= groupRefs r
      forM_ [0 .. length whole + 1] $ \k ->
        (groupsOf r FromTop k w >>= groupRefs r) `shouldReturn` drop k whole

-- | A page of an address with many transactions in the pool, alone and
-- beside others, is that of the scan, and its reads of the pool ask for no
-- more postings than it needs; a page past the postings read has the others.
joinBusyTest :: Bed 'BtcRegTest -> IO ()
joinBusyTest bed = do
  (_, samples) <- corpusBed bed
  (_, loose) <- joinWallet bed
  tip <- fleetTipOf bed
  answeringWith
    bed.a
    tip
    ( \pin r pool _ -> do
        let scan = pooledRead r pool
        sizes <- forM samples.addresses $ \a -> (a,) . length <$> scan.getAddressTxs a defaultLimits
        let (busy, n) = maximumBy (comparing snd) sizes
        n `shouldSatisfy` (> memoAbove)
        asked <- newIORef []
        q <- fleetQuery bed.a pin r pool {postings = \most as -> modifyIORef' asked (most :) >> pool.postings most as}
        forM_ [(0, 1), (0, 10), (5, 10), (n - 2, 1), (n - 1, 5), (n, 5), (0, 0), (3, 0)] $ \(offset, limit) ->
          forM_ [[busy], busy : loose] $ \as -> do
            let limits = defaultLimits {limit, offset = fromIntegral offset}
            writeIORef asked []
            got <- q.getAddressesTxs as limits
            want <- scan.getAddressesTxs as limits
            got `shouldBe` want
            readIORef asked `shouldReturn` [if limit == 0 then Nothing else Just (offset + fromIntegral limit + 2)]
        -- a join that goes on past what it was read for
        whole <- scan.getAddressTxs busy defaultLimits
        writeIORef asked []
        q.walletJoin [] [busy] Nothing Nothing 3 $ \w -> do
          gs <- runConduit (w.groups .| sinkList)
          w.refs gs `shouldReturn` whole
        readIORef asked `shouldReturn` [Nothing, Just 5]
    )
    >>= maybe (fail "No view of the fleet tip") return

-- | The transactions of one address are read from its history alone: with a
-- view that has no single record of @addresses@ to give, the answer is that
-- of the scan, in one list and in pages.
joinAloneTest :: Bed 'BtcRegTest -> IO ()
joinAloneTest bed = do
  (_, loose) <- joinWallet bed
  tip <- fleetTipOf bed
  answeringWith
    bed.a
    tip
    ( \pin r pool _ -> withFixed r $ \fixed -> case fixed.db of
        NR.Live _ -> expectationFailure "A live reader for one view"
        NR.Fixed held -> do
          let view = held.chain.view
              find name key
                | name == addressesName = fail "A balance was read"
                | otherwise = view.find name key
              alone = fixed {NR.db = NR.Fixed held {Folder.chain = held.chain {C.view = view {find}}}}
          q <- fleetQuery bed.a pin alone pool
          forM_ loose $ \a -> do
            want <- (pooledRead r pool).getAddressTxs a defaultLimits
            want `shouldSatisfy` (not . null)
            q.getAddressTxs a defaultLimits `shouldReturn` want
            q.addressesTxPages 3 [a] defaultLimits >>= \case
              RefArrays (Pages first more) -> do
                rest <- mapM (fmap (maybe [] refPageList)) more
                refPageList first <> concat rest `shouldBe` want
              RefLists _ -> expectationFailure "The history of one address came in lists"
    )
    >>= maybe (fail "No view of the fleet tip") return

-- | The native queries of addresses and keys that the join answers
-- ('fleetQuery') give what the scan gives ('pooledRead'), with offsets,
-- limits and starts.
joinQueryTest :: Bed 'BtcRegTest -> IO ()
joinQueryTest bed = do
  (xs, loose) <- joinWallet bed
  tip <- fleetTipOf bed
  answeringWith
    bed.a
    tip
    ( \pin r pool _ -> forM_ (zip xs loose) $ \(k, a) -> do
        let plain = pooledRead r pool
            same got want = (,) <$> got <*> want >>= uncurry shouldBe
        q <- fleetQuery bed.a pin r pool
        bals <- plain.xPubBals k
        q.xPubBals k `shouldReturn` bals
        q.xPubTotals k `shouldReturn` (xPubSummary bals, xPubTxCount bals)
        let addrs = nub (map (.balance.address) bals <> loose)
        whole <- plain.getAddressesTxs addrs defaultLimits
        let limits =
              [defaultLimits {limit = l, offset = o} | l <- [0, 1, 2], o <- [0, 1, 3]]
                <> [defaultLimits {limit = 2, start = Just (AtTx t.txid)} | t <- whole]
        forM_ limits $ \l -> do
          same (q.getAddressesTxs addrs l) (plain.getAddressesTxs addrs l)
          same (q.getAddressTxs a l) (plain.getAddressTxs a l)
          same (q.xPubTxs k bals l) (plain.xPubTxs k bals l)
          same (refsOf =<< q.xPubTxPages 3 k bals l) (plain.xPubTxs k bals l)
          same (q.getAddressesUnspents addrs l) (plain.getAddressesUnspents addrs l)
          same (q.getAddressUnspents a l) (plain.getAddressUnspents a l)
          same (allPages =<< q.xPubUnspents k bals l) (allPages =<< plain.xPubUnspents k bals l)
    )
    >>= maybe (fail "No view of the fleet tip") return

-- | The transactions of a key after offsets across the edges of its
-- ranges, 8 numbers wide, are those of the scan, with the pool and
-- without: the first request past the pool builds the ranges, which the
-- cache then has, the next use them, and a block advances them.
joinRangesTest :: Bed 'BtcRegTest -> IO ()
joinRangesTest bed = do
  let k = xpub 65
  -- a block for each, two numbers each with its coinbase: one address,
  -- two, and one paid again
  forM_ [0 .. 11] $ \n -> payKey bed k ([n] <> [n + 1 | even n] <> [0 | n `mod` 3 == 0]) True
  let check = do
        tip <- fleetTipOf bed
        answeringWith
          bed.a
          tip
          ( \pin r pool _ -> do
              let plain = pooledRead r pool
              q <- fleetQuery bed.a pin r pool
              bals <- plain.xPubBals k
              whole <- plain.xPubTxs k bals defaultLimits
              length whole `shouldSatisfy` (>= 12)
              let pass = forM_ [(l, o) | o <- [1 .. fromIntegral (length whole) + 1], l <- [0, 1, 3]] $ \(l, o) -> do
                    let limits = defaultLimits {limit = l, offset = o}
                    want <- plain.xPubTxs k bals limits
                    q.xPubTxs k bals limits `shouldReturn` want
                    (refsOf =<< q.xPubTxPages 3 k bals limits) `shouldReturn` want
              pass
              -- with the ranges built, the same offsets again: no join of
              -- the whole history
              joins <- readIORef bed.a.wholeJoins
              pass
              readIORef bed.a.wholeJoins `shouldReturn` joins
          )
          >>= maybe (fail "No view of the fleet tip") return
        root <- cachedNow bed k >>= maybe (fail "No tree of the key") return
        let tree = treeKey bed.a.keys.prefix (layerId bed.a.db.initGap bed.a.db.maxGap k)
        bytes <-
          Redis.runRedis bed.conn (Redis.hget tree ("n" <> root))
            >>= either (fail . show) (maybe (fail "No root of the key") return)
        fmap (.ranges) (decodeRoot bytes) `shouldSatisfy` either (const False) (/= NotBuilt)
  check
  payKey bed k [3] False
  payKey bed k [13] False
  check
  payKey bed k [2, 14] True
  check
  -- the ranges, built once, move on with the blocks
  readIORef bed.a.wholeJoins `shouldReturn` 1

-- | The calls of scripts that Redis has run: what a read of the store
-- costs in round trips, as its reads are scripts ('INFO' counts the
-- commands that scripts call too, so the other counts are no measure).
commandsRun :: Bed n -> IO Integer
commandsRun bed = do
  info <- Redis.runRedis bed.conn (Redis.sendRequest ["INFO", "commandstats"]) >>= either (fail . show) return
  let calls l = case C8.break (== ':') l of
        (name, rest)
          | name `elem` ["cmdstat_evalsha", "cmdstat_eval", "cmdstat_evalsha_ro", "cmdstat_eval_ro"] ->
              read . C8.unpack . C8.takeWhile (/= ',') <$> B.stripPrefix ":calls=" rest
        _ -> Nothing
  return (sum (mapMaybe calls (C8.lines info)))

-- | A wallet read of keys whose trees are in Redis takes two calls of
-- Redis whatever the number of keys and of loose addresses: read one and read
-- two (Test 7).
joinCallsTest :: Bed 'BtcRegTest -> IO ()
joinCallsTest bed = do
  (xs, loose) <- joinWallet bed
  let many = unGen (vectorOf 200 (arbitraryAddress)) (mkQCGen 7) 30
      calls ks as = do
        -- the first read builds the trees
        _ <- withWallet bed (Newest 100000 Nothing) ks as (return ()) (\_ _ -> return ())
        tip <- fleetTipOf bed
        answeringWith
          bed.a
          tip
          ( \pin r pool _ -> do
              ran <- commandsRun bed
              _ <- walletRead bed.a pin r pool (Newest 100000 Nothing) Nothing ks as
              done <- commandsRun bed
              return (done - ran)
          )
          >>= maybe (fail "No view of the fleet tip") return
  one <- calls (take 1 xs) (take 1 loose)
  others <- mapM (uncurry calls) [(xs, take 1 loose), (take 1 xs, take 200 many), (xs, many)]
  others `shouldBe` map (const one) others
  one `shouldBe` 2

-- | The trees of the keys leave Redis after read one: the pages that the
-- join reads next are built in memory, and the answer is the same.
joinGoneTest :: Bed 'BtcRegTest -> IO ()
joinGoneTest bed = do
  (xs, loose) <- joinWallet bed
  want <- scanned bed xs loose
  let gone = do
        ks <- Redis.runRedis bed.conn (Redis.keys (bed.a.keys.prefix <> "xt*")) >>= either (fail . show) return
        case ks of
          [] -> expectationFailure "No tree in Redis"
          k : rest -> void (Redis.runRedis bed.conn (Redis.del (k :| rest)))
  got <- withWallet bed (Newest 1 Nothing) xs loose gone joined
  (got.refs, got.sums) `shouldBe` (want.refs, want.sums)
