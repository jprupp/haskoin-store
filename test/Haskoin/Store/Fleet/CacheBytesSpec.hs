-- | The bound of the cache of extended public keys by bytes
-- ("Haskoin.Store.Fleet.XPub.Decide", @entryBytes@): the count of bytes of
-- the cache is the sum of the sizes of its entries after any history of
-- builds, changes at a block, drops and evictions, in the model of Redis
-- and in a Valkey; an eviction leaves the cache within its bounds; the
-- estimate of an entry is held to what Valkey says that its keys take;
-- and an entry larger than the whole cache is not cached, and its refusal
-- remembered.
module Haskoin.Store.Fleet.CacheBytesSpec (spec) where

import Control.Exception (try)
import Control.Monad (forM, forM_, void)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (fromMaybe, isNothing)
import Data.Text qualified as T
import Database.Redis qualified as Redis
import Haskoin.Network (btcRegTest)
import Haskoin.Store.Api.Errors (ApiError (..), storeErrors)
import Haskoin.Store.Data (Except (..), XPubSpec)
import Haskoin.Store.Fleet.Atomic (Atomic)
import Haskoin.Store.Fleet.Atomic qualified as A
import Haskoin.Store.Fleet.Atomic.Keys (cacheArea, keyName, wipe)
import Haskoin.Store.Fleet.Atomic.Redis (transact)
import Haskoin.Store.Fleet.CacheSpec hiding (spec)
import Haskoin.Store.Fleet.Member
import Haskoin.Store.Fleet.Pool.Decide qualified as P
import Haskoin.Store.Fleet.Redis (FleetKeys (..), fleetKeys)
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.Fleet.XPub (Built (..), cacheBuild, cacheDrop, cacheHave, cacheSized, xpubId)
import Haskoin.Store.Fleet.XPub.Decide qualified as X
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Web.Admission (Aside (..))
import Haskoin.Store.Web.State (askXPubs, unindexed, xpubHad)
import Haskoin.Store.XPub (XPubReads (..))
import Haskoin.Store.XPub.Indexer
  ( Answer (..),
    IndexerStats (..),
    Refusal (..),
    indexerIdle,
    indexerRest,
    indexerStats,
  )
import Haskoin.Store.XPub.Service (Session (..), xpubAsk, xpubDelete)
import Network.HTTP.Types (status400)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
import Warpy (Errors (..))

spec :: Spec
spec = do
  describe "the count of bytes of the cache of xpubs, in the model of Redis" $
    prop "is the sum of the sizes of its entries, and an eviction keeps the cache within its bounds" $
      forAll (listOf1 arbitrary) inModel
  describe "the record of a refusal of the cache of xpubs, in the model of Redis" $ do
    it "is written by a build refused as too large, and goes with a build that adds addresses" builtModel
    it "goes with a drop of the key and with a wipe of the cache" forgottenModel
    it "is not written for a new key past the most kept, and is for one already kept" cappedModel
  usable <- runIO podmanReady
  describe "the count of bytes of the cache of xpubs, in a Valkey" $ case usable of
    Left why -> it "is the sum of the sizes of its entries" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      it "is the sum of the sizes of its entries, and an eviction keeps the cache within its bounds" $
        \(conn, fresh) -> property $ forAll (listOf1 arbitrary) $ \steps -> ioProperty $ do
          keys <- fresh
          inValkey conn keys.prefix steps
      it "estimates an entry at 1.5 to 2.5 times what Valkey says that its keys take" (`withBed` estimateTest)
      it "caches no entry larger than the whole cache, and drops one that grows past it" (`withBed` tooLargeTest)
      it "tells each store's request for a wallet larger than the whole cache that this server does not serve it" $
        \r -> withBedOf btcRegTest 10000 r unservedTest
      it "refuses a wallet refused before at once, by each store's own bound, until the cache forgets it" $
        \r -> withBedOf btcRegTest 10000 r rememberedTest

-------------------------------------------------------------------------------
-- Histories
-------------------------------------------------------------------------------

-- | A step of a history of the cache. Entries are numbered 0 to 3, and
-- the addresses of entry @e@ are @e0@, @e1@ and on, in the order in
-- which builds add them.
data Step
  = -- | a build that adds addresses to an entry, each with so many
    -- transactions and unspent outputs, under a bound of bytes
    Build !Int ![(Int, Int)] !Integer
  | -- | a move of the tip, carried out, that gives the first address of
    -- an entry so many transactions and unspent outputs
    Grow !Int !Int !Int
  | Drop !Int
  | -- | an eviction past so many entries and so many bytes
    Evict !Int !Integer
  deriving (Show)

instance Arbitrary Step where
  arbitrary =
    frequency
      [ (4, Build <$> entry <*> listOf1 ((,) <$> choose (0, 3) <*> choose (0, 3)) <*> bound),
        (3, Grow <$> entry <*> choose (0, 3) <*> choose (0, 3)),
        (1, Drop <$> entry),
        (2, Evict <$> choose (0, 4) <*> elements [0, 3000, 6000, 12000, 50000, unlimited])
      ]
    where
      entry = choose (0, 3)
      bound = frequency [(4, return unlimited), (1, elements [2000, 4000])]

unlimited :: Integer
unlimited = 2 ^ (62 :: Int)

-- | The decisions of a step, given how many addresses the entry has.
stepDecisions :: X.Keys -> Integer -> Step -> [Decision]
stepDecisions kx have = \case
  Build e adds limit ->
    [ Decision $
        void $
          X.build
            kx
            ""
            (entryId e)
            (have, 0)
            1
            limit
            (X.changeStamp (fromIntegral have))
            [ X.Addition
                { address = addressOf e j,
                  path = "\0\0\0\0\0",
                  balance = "",
                  txs = [(C.pack ("t" <> show e <> "." <> show j <> "." <> show n), 1) | n <- [1 .. t]],
                  outs = [(C.pack ("o" <> show e <> "." <> show j <> "." <> show n), 1, "1000", "s") | n <- [1 .. o]]
                }
            | (j, (t, o)) <- zip [have ..] adds
            ]
    ]
  Grow e t o ->
    [ Decision (void (X.begin kx "mover" "")),
      Decision $
        void $
          X.piece
            kx
            "mover"
            ""
            (X.changeStamp 1000)
            [ X.Piece
                { address = addressOf e 0,
                  balance = "",
                  added = [(C.pack ("g" <> show e <> "." <> show n), 2) | n <- [1 .. t]],
                  gone = [],
                  unspent = [(C.pack ("p" <> show e <> "." <> show n), 2, "1000", "s") | n <- [1 .. o]]
                }
            ]
    ]
  Drop e -> [Decision (X.drop kx (entryId e))]
  Evict most limit -> [Decision (void (X.evict kx most limit))]

-- | A decision whose result is of no account.
newtype Decision = Decision (forall m. (Monad m) => Atomic m ())

entryId :: Int -> ByteString
entryId e = C.pack ("x" <> show e)

addressOf :: Int -> Integer -> ByteString
addressOf e j = C.pack (show e <> "." <> show j)

-- | The end of a move of the tip as its commit ends it: the marks and the
-- token gone, the entries that it wrote kept.
moveEnds :: X.Keys -> [ByteString]
moveEnds kx = [keyName kx.marked, keyName kx.moving, keyName kx.beat]

-- | What a cache must be after a step: its count of bytes the sum of the
-- sizes of its entries, and after an eviction no more entries nor bytes
-- than it allows.
holds :: Step -> Integer -> [Integer] -> Property
holds step bytes sizes =
  counterexample (show (step, bytes, sizes)) $
    bytes === sum sizes .&&. case step of
      Evict most limit -> property (length sizes <= most && bytes <= limit)
      _ -> property True

inModel :: [Step] -> Property
inModel steps = go A.emptyDb steps
  where
    kx = X.cacheKeys ""
    go _ [] = property True
    go db (s : more) =
      let have = fromMaybe 0 (number db (keyName (P.entryMeta kx.pool (entryOf s))) "n0")
          db' = foldl (\d (Decision x) -> decided x d) db (stepDecisions kx have s)
          db'' = case s of
            Grow {} -> foldl (flip A.perform) db' (map A.Del (moveEnds kx))
            _ -> db'
          (bytes, sizes) = measured db''
       in holds s bytes sizes .&&. go db'' more
    decided :: (forall m. (Monad m) => Atomic m ()) -> A.Db -> A.Db
    decided x d = either (error . show) snd (A.runPure 5000 x d)
    number db key field = case A.answer db (A.HGet key field) of
      A.Text (Just v) -> fst <$> C.readInteger v
      _ -> Nothing
    measured db =
      let ids = case A.answer db (A.ZRangeByScore (keyName kx.prio) Nothing) of
            A.Ranked xs -> map fst xs
            _ -> []
          bytes = case A.answer db (A.Get (keyName kx.bytes)) of
            A.Text (Just v) -> maybe 0 fst (C.readInteger v)
            _ -> 0
       in (bytes, [fromMaybe 0 (number db (keyName (P.entryMeta kx.pool i)) "size") | i <- ids])

-- | The entry that a step names.
entryOf :: Step -> ByteString
entryOf = \case
  Build e _ _ -> entryId e
  Grow e _ _ -> entryId e
  Drop e -> entryId e
  Evict {} -> ""

inValkey :: Redis.Connection -> ByteString -> [Step] -> IO Property
inValkey conn prefix steps = conjoin <$> forM steps one
  where
    kx = X.cacheKeys prefix
    one s = do
      have <-
        Redis.runRedis conn (Redis.hget (keyName (P.entryMeta kx.pool (entryOf s))) "n0")
          <&&> maybe 0 (maybe 0 fst . C.readInteger)
      forM_ (stepDecisions kx have s) $ \(Decision x) -> void (transact conn 5 x)
      case s of
        Grow {} -> void (Redis.runRedis conn (Redis.del (moveEnds' kx)))
        _ -> return ()
      (bytes, sizes) <- cacheBytes conn (fleetKeys prefix 32)
      return (holds s bytes (map snd sizes))
    moveEnds' k = case moveEnds k of
      x : xs -> x :| xs
      [] -> error "No keys"
    f <&&> g = either (error . show) g <$> f

-------------------------------------------------------------------------------
-- The estimate against Valkey
-------------------------------------------------------------------------------

-- | Five shapes of entries: for each, the size that the build gave the
-- entry against the sum of what @MEMORY USAGE@ says of every key that
-- the build made or grew. The size is meant as memory of Redis, which
-- holds some half more than its keys, so it is at least 1.5 times that
-- sum, and it errs above by a transaction counted at each of its
-- addresses: at most 2.5 times.
estimateTest :: Bed -> IO ()
estimateTest bed = do
  let keys = fleetKeys bed.prefix 32
  forM_ shapes $ \(n, x, pays) -> do
    mapM_ (\ns -> payKey bed x ns True) pays
    was <- usages keys
    xpubAsk bed.a.door x `shouldReturn` Indexed
    now <- usages keys
    let grown = sum [b - fromMaybe 0 (lookup k was) | (k, b) <- now]
    sizes <- snd <$> cacheBytes bed.conn keys
    case lookup (xpubId x) sizes of
      Nothing -> expectationFailure ("No size for the shape " <> show n)
      Just size -> do
        let ratio = fromIntegral size / fromIntegral grown :: Double
        (n :: Int, ratio >= 1.5 && ratio <= 2.5) `shouldBe` (n, True)
  where
    shapes =
      [ (1, xpub 51, [[0 .. 19]]),
        (2, xpub 52, replicate 5 [0 .. 19]),
        (3, xpub 53, [[0 .. 99]]),
        (4, xpub 54, replicate 10 [0 .. 99]),
        (5, xpub 55, replicate 20 [0 .. 19])
      ]
    usages keys = do
      ks <- scanned keys.prefix "0" []
      forM ks $ \k -> do
        r <- Redis.runRedis bed.conn (Redis.sendRequest ["MEMORY", "USAGE", k, "SAMPLES", "0"])
        return (k, either (const 0) id (r :: Either Redis.Reply Integer))
    scanned prefix cur acc =
      Redis.runRedis bed.conn (Redis.sendRequest ["SCAN", cur, "MATCH", prefix <> "*", "COUNT", "1000"]) >>= \case
        Right (Redis.MultiBulk (Just [Redis.Bulk (Just next), Redis.MultiBulk (Just ks)])) -> do
          let acc' = acc <> [k | Redis.Bulk (Just k) <- ks]
          if next == "0" then return acc' else scanned prefix next acc'
        other -> fail ("Not an answer of SCAN: " <> show other)

-- | A key whose entry alone would take more than the whole cache may is
-- not written, and nothing is counted; a cached key that grows past the
-- bound is dropped by the build that would grow it.
tooLargeTest :: Bed -> IO ()
tooLargeTest bed = do
  let keys = fleetKeys bed.prefix 32
      x = xpub 61
      y = xpub 62
  payKey bed x [0, 1, 2] True
  built bed keys 10000 x >>= (`shouldSatisfy` isTooLarge)
  cacheHave bed.conn keys x `shouldReturn` (0, 0)
  fst <$> cacheBytes bed.conn keys `shouldReturn` 0
  payKey bed y [0] True
  built bed keys unlimited y >>= (`shouldSatisfy` isBuilt)
  size <- fromMaybe 0 . lookup (xpubId y) . snd <$> cacheBytes bed.conn keys
  -- a payment within the gap of the key moves its window: its next build
  -- adds addresses
  payKey bed y [20] True
  built bed keys (size + 100) y >>= (`shouldSatisfy` isTooLarge)
  cacheHave bed.conn keys y `shouldReturn` (0, 0)
  fst <$> cacheBytes bed.conn keys `shouldReturn` 0
  where
    isTooLarge = \case
      Just (TooLarge _) -> True
      _ -> False
    isBuilt = \case
      Just (Built _) -> True
      _ -> False

-- | A request for a wallet that would take more than the whole cache is
-- told, on either store, that this server does not serve it, in words that
-- name the setting; the web server answers that 400, as a limit of the
-- request, where a failure would be 503.
unservedTest :: Bed -> IO ()
unservedTest bed = do
  let x = xpub 71
  payKey bed x [0, 1, 2] True
  forM_ [bed.a, bed.b] $ \m -> do
    a <- xpubAsk m.door x
    a `shouldSatisfy` \case
      Unserved why -> "--redis-max-xpub-mb" `T.isInfixOf` why
      _ -> False
    try (unindexed [Indexed, Refused QueueFull 5000000, a]) >>= \case
      Left e@(UserError _) -> do
        let (st, _, _) = storeErrors.encode (ApiExcept e)
        st `shouldBe` status400
      other -> expectationFailure ("Not a user error: " <> show other)
  cacheHave bed.conn (fleetKeys bed.prefix 32) x `shouldReturn` (0, 0)

-- | A build of a key at the fleet tip under a bound of bytes, as the
-- indexer makes it.
built :: Bed -> FleetKeys -> Integer -> XPubSpec -> IO (Maybe Built)
built bed keys limit x =
  memberTip bed.a >>= \case
    Nothing -> fail "No fleet tip"
    Just tip -> answeringAt bed.a tip (\r pool _ -> cacheBuild bed.conn keys limit tip r pool (\_ -> return ()) x)

-- | The bytes that the entries of the cache take between them, as
-- 'Haskoin.Store.Fleet.XPub.Decide.entryBytes' estimates them, and the
-- size of each entry, by the id of its key.
cacheBytes :: Redis.Connection -> FleetKeys -> IO (Integer, [(ByteString, Integer)])
cacheBytes conn keys = do
  let k = X.cacheKeys keys.prefix
      entry i = keyName (P.entryMeta k.pool i)
      ask :: Redis.Redis (Either Redis.Reply a) -> IO a
      ask r = Redis.runRedis conn r >>= either (fail . show) return
      number = maybe 0 fst . C.readInteger
  bytes <- ask (Redis.get (keyName k.bytes))
  ids <- ask (Redis.zrange (keyName k.prio) 0 (-1))
  sizes <- forM ids $ \i -> (i,) . maybe 0 number <$> ask (Redis.hget (entry i) "size")
  return (maybe 0 number bytes, sizes)

-------------------------------------------------------------------------------
-- The record of a refusal
-------------------------------------------------------------------------------

-- | A decision in the model of Redis, with the cache under the prefix "".
modelled :: (forall m. (Monad m) => Atomic m a) -> A.Db -> A.Db
modelled x d = either (error . show) snd (A.runPure 5000 x d)

-- | The bytes at which the model remembers that a key was refused.
refusedIn :: A.Db -> ByteString -> Maybe Integer
refusedIn db i = case A.answer db (A.HGet (keyName (X.cacheKeys "").refused) i) of
  A.Text (Just v) -> fst <$> C.readInteger v
  _ -> Nothing

-- | A build of one address with nothing at it, under a bound of bytes.
buildOne :: Integer -> Integer -> (forall m. (Monad m) => Atomic m ())
buildOne have limit =
  void $
    X.build
      (X.cacheKeys "")
      ""
      "x1"
      (have, 0)
      1
      limit
      (X.changeStamp (fromIntegral have))
      [X.Addition {address = addressOf 1 have, path = "\0\0\0\0\0", balance = "", txs = [], outs = []}]

builtModel :: Expectation
builtModel = do
  let refused = modelled (buildOne 0 100) A.emptyDb
  -- the keys of an entry and one address: what the build compared with the bound
  refusedIn refused "x1" `shouldBe` Just (1000 + X.entryBytes 1 0 0)
  let cached = modelled (buildOne 0 unlimited) refused
  refusedIn cached "x1" `shouldBe` Nothing
  -- an entry that a build would grow past the bound is refused at its whole size
  refusedIn (modelled (buildOne 1 1500) cached) "x1" `shouldBe` Just (1000 + X.entryBytes 2 0 0)

forgottenModel :: Expectation
forgottenModel = do
  let kx = X.cacheKeys ""
      refused = modelled (X.refuse kx "x1" 7) A.emptyDb
  refusedIn refused "x1" `shouldBe` Just 7
  refusedIn (modelled (X.drop kx "x1") refused) "x1" `shouldBe` Nothing
  refusedIn (modelled (wipe (cacheArea "")) refused) "x1" `shouldBe` Nothing

cappedModel :: Expectation
cappedModel = do
  let kx = X.cacheKeys ""
      full =
        foldl (flip A.perform) A.emptyDb $
          [A.HSet (keyName kx.refused) (C.pack (show n)) "1" | n <- [1 .. X.mostRefused]]
  refusedIn (modelled (X.refuse kx "new" 9) full) "new" `shouldBe` Nothing
  refusedIn (modelled (X.refuse kx "1" 9) full) "1" `shouldBe` Just 9

-- | A wallet larger than the cache of both stores is refused by a build,
-- and the refusal is remembered: each store then refuses it at once, in
-- the same words, with no job of its indexer. A store whose own bound is
-- above the record asks its indexer, and a build that caches the wallet
-- forgets the refusal; a new refusal writes it again; a @DELETE@ and an
-- emptying of the cache forget it.
rememberedTest :: Bed -> IO ()
rememberedTest bed = do
  let x = xpub 73
      keys = fleetKeys bed.prefix 32
      kx = X.cacheKeys bed.prefix
      record =
        Redis.runRedis bed.conn (Redis.hget (keyName kx.refused) (xpubId x))
          >>= either (fail . show) (return . fmap (maybe 0 fst . C.readInteger))
      overBound = record >>= (`shouldSatisfy` maybe False (> 10000))
  payKey bed x [0, 1, 2] True
  xpubAsk bed.a.door x >>= (`shouldSatisfy` \case Unserved _ -> True; _ -> False)
  overBound
  forM_ [bed.a, bed.b] $ \m -> do
    let door = Just m.door
        none = Aside id
    -- the build that was refused answered before its job let go of its
    -- lock: the count is taken once the indexer is at rest
    indexerRest m.indexer
    counted <- (.counts) <$> indexerStats m.indexer
    -- the balances and a page, as a request asks for them
    forM_ [\r -> void (askXPubs door none r [x]), \r -> void (xpubHad door none r x)] $ \reading ->
      session m (\s -> try (reading s.reads)) >>= \case
        Left (UserError why) -> why `shouldSatisfy` T.isInfixOf "--redis-max-xpub-mb" . T.pack
        other -> expectationFailure ("Not refused at once: " <> show other)
    (.counts) <$> indexerStats m.indexer `shouldReturn` counted
    indexerIdle m.indexer `shouldReturn` True
  -- a store whose cache may take more tries again, and its build forgets
  let larger = bed.b {config = bed.b.config {cacheBytes = unlimited}}
  session larger (\s -> isNothing <$> s.reads.balances x) `shouldReturn` True
  built bed keys unlimited x >>= (`shouldSatisfy` \case Just (Built _) -> True; _ -> False)
  record `shouldReturn` Nothing
  -- a record under the bound is no refusal; a new refusal writes the size
  cacheDrop bed.conn keys x
  void (transact bed.conn 5 (X.refuse kx (xpubId x) 1))
  session bed.a (\s -> isNothing <$> s.reads.balances x) `shouldReturn` True
  built bed keys 10000 x >>= (`shouldSatisfy` \case Just (TooLarge _) -> True; _ -> False)
  overBound
  xpubDelete bed.a.door x `shouldReturn` True
  record `shouldReturn` Nothing
  -- a cache whose count of bytes is missing is emptied as a store starts
  -- ('cacheSized'), as a reorganisation empties it
  built bed keys 10000 x >>= (`shouldSatisfy` \case Just (TooLarge _) -> True; _ -> False)
  built bed keys unlimited (xpub 74) >>= (`shouldSatisfy` \case Just (Built _) -> True; _ -> False)
  void (Redis.runRedis bed.conn (Redis.del (keyName kx.bytes :| [])))
  cacheSized bed.conn keys `shouldReturn` True
  record `shouldReturn` Nothing

-- | Read with the reads of the cache of a member at the fleet tip, as a
-- request reads them ('fleetSession').
session :: Member -> (Session -> IO a) -> IO a
session m f =
  memberTip m >>= \case
    Nothing -> fail "No fleet tip"
    Just tip ->
      answeringWith m tip (\pin r pool found _ -> fleetSession m pin r pool found >>= f)
        >>= maybe (fail "No view of the fleet tip") return
