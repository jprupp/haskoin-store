-- | The decisions of the shared mempool ("Haskoin.Store.Fleet.Pool.Decide"):
-- the floor of a move of the tip in the model of Redis, and in a Redis the
-- move of a full block under traffic and a move carried out late.
module Haskoin.Store.Fleet.DecideSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Monad (forM_, forever, void, when)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Either (isLeft)
import Data.Functor.Identity (runIdentity)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Word (Word32, Word64)
import Database.Redis qualified as Redis
import Haskoin.Store.Fleet.Atomic
  ( Atomic,
    Backend (..),
    Db,
    Op (..),
    Outcome (..),
    Value (..),
    answer,
    emptyDb,
    perform,
    runAtomic,
    runPure,
  )
import Haskoin.Store.Fleet.Atomic.Redis (Planned (..), carry, plan, transact)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Redis
import Haskoin.Store.Fleet.RedisSpec
  ( PoolStep (..),
    address,
    block,
    fleetCommit,
    fleetReport,
    keeperPut,
    keeperTenure,
    number,
    poolSpends,
    withRedis,
  )
import Haskoin.Store.Fleet.XPub (Begun (..), cacheBeat, cacheBegin)
import Haskoin.Store.Fleet.XPub.Decide qualified as X
import Haskoin.Store.Integration.Image (podmanReady)
import Test.Hspec

spec :: Spec
spec = do
  describe "a move of the tip, in the model of Redis" $ do
    it "has no answer changed by what others decide, for as long as its store says that it is at it" $
      [(during, changed) | during <- othersRuns, let changed = disturbed Kept during, not (null changed)]
        `shouldSatisfy` null
    it "has answers changed by them ten seconds after its store last said so" $
      filter (not . null . disturbed Silent) othersRuns `shouldNotSatisfy` null
    it "has answers changed by them when no store has the floor" $
      filter (not . null . disturbed Free) othersRuns `shouldNotSatisfy` null
  describe "a build of a cached key, in the model of Redis" $ do
    it "has no answer changed by the builds of other keys, nor by one that grows another entry" $
      [(n, changed) | n <- [1 .. 8], let changed = raced n, not (null changed)] `shouldSatisfy` null
    it "has an answer changed by a build of its own key" $
      racedByItself `shouldNotSatisfy` null
  describe "a move over a reorganisation, in the model of Redis" $
    it "publishes what the keeper wrote ahead and empties the cache alone; a way too long empties the pool" $ do
      let k = D.poolKeys ""
          tipped = foldl (flip perform) leased [Set "fleet:tip" (block 999), Set "fx:e:key" "entry"]
          moved how = decide (D.advance k keeper (Just (block 999)) (block 1000) (Just 5000) 4 how [] "") tipped
          ahead = D.Written {D.version = 0, D.events = []}
      Map.lookup "fleet:tip" (moved (D.Reorganising ahead)) `shouldBe` Just (Bytes (block 1000))
      Map.lookup "fx:tip" (moved (D.Reorganising ahead)) `shouldBe` Just (Bytes ("1@" <> block 1000))
      Map.lookup "fx:e:key" (moved (D.Reorganising ahead)) `shouldBe` Nothing
      Map.lookup "fleet:restarts" (moved (D.Reorganising ahead)) `shouldBe` Nothing
      -- a way without blocks abandoned keeps the cache
      Map.lookup "fx:e:key" (moved (D.Changing ahead)) `shouldBe` Just (Bytes "entry")
      -- a way too long empties the pool and counts it
      Map.lookup "fleet:restarts" (moved D.TooLong) `shouldBe` Just (Bytes "1")
  describe "the counts of what the pool lacks, in the model of Redis" $ do
    it "count each move that abandons blocks, and are restored by the keeper alone, never back" $ do
      let k = D.poolKeys ""
          tipped = foldl (flip perform) leased [Set "fleet:tip" (block 999)]
          ahead = D.Written {D.version = 0, D.events = []}
          moved how = decide (D.advance k keeper (Just (block 999)) (block 1000) (Just 5000) 4 how [] "") tipped
          says t n db = either (error . show) id (runPure 5000 (D.sayRestored k t n) db)
          once = moved (D.Reorganising ahead)
      -- the move that abandons blocks counts one, in its own step; the
      -- others count no reorganisation: a pool emptied counts a restart
      Map.lookup "fleet:reorganisations" once `shouldBe` Just (Bytes "1")
      Map.lookup "fleet:reorganisations" (moved (D.Changing ahead)) `shouldBe` Nothing
      Map.lookup "fleet:reorganisations" (moved D.TooLong) `shouldBe` Nothing
      Map.lookup "fleet:reorganisations" (moved D.NotKnowing) `shouldBe` Nothing
      -- another tenure says nothing
      fst (says (Tenure "b:2") (1, 0) once) `shouldBe` False
      Map.lookup "fleet:restored" (snd (says (Tenure "b:2") (1, 0) once)) `shouldBe` Nothing
      Map.lookup "fleet:refilled" (snd (says (Tenure "b:2") (1, 0) once)) `shouldBe` Nothing
      -- the keeper's word restores, says the refills even when there were
      -- none, and a lower count never replaces a higher one
      let (ok, restored) = says keeper (1, 0) once
      ok `shouldBe` True
      Map.lookup "fleet:restored" restored `shouldBe` Just (Bytes "1")
      Map.lookup "fleet:refilled" restored `shouldBe` Just (Bytes "0")
      let again = snd (says keeper (0, 0) (snd (says keeper (1, 2) restored)))
      Map.lookup "fleet:restored" again `shouldBe` Just (Bytes "1")
      Map.lookup "fleet:refilled" again `shouldBe` Just (Bytes "2")
    it "say the pool short while a count is above what the keeper said, or no keeper ever said the refills" $ do
      let counts n r m f = D.Shortfall {D.reorganisations = n, D.restored = r, D.restarts = m, D.refilled = f}
          whole = counts 3 3 1 (Just 1)
      D.shortByReorganisation whole `shouldBe` False
      D.shortByRestart whole `shouldBe` False
      D.shortByReorganisation (counts 4 3 1 (Just 1)) `shouldBe` True
      D.shortByRestart (counts 3 3 2 (Just 1)) `shouldBe` True
      -- a Redis that is new or lost its data: no keeper filled its pool
      D.shortByRestart (counts 0 0 0 Nothing) `shouldBe` True
  usable <- runIO podmanReady
  -- each a group of its own, and so a process of its own: each takes
  -- twelve seconds that no event can shorten, the time of the move
  describe "the floor, in Redis, for a store that says it is at its move" $ case usable of
    Left why -> it "is the store's for as long as it says that it is at its move" (pendingWith why)
    Right () -> aroundAll withRedis $
      it "is the store's for as long as it says that it is at its move: a move is carried out after twelve seconds" $
        \(conn, fresh) -> longMove True conn =<< fresh
  describe "the floor, in Redis, for a store that says nothing" $ case usable of
    Left why -> it "is the store's for ten seconds if it says nothing" (pendingWith why)
    Right () -> aroundAll withRedis $
      it "is the store's for ten seconds if it says nothing: a move is refused after twelve" $
        \(conn, fresh) -> longMove False conn =<< fresh
  describe "the shared mempool in Redis" $ case usable of
    Left why -> it "is decided in Haskell as the script decides it" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      it "moves the tip over a full block while transactions are offered, stores report and keys are built" $
        \(conn, fresh) -> crowded conn =<< fresh
      -- What the new blocks take out of the pool is written ahead of the
      -- readers and published by the move ("Haskoin.Store.Fleet.Pool.Write"):
      -- what they confirm leaves, and what spends what they spend leaves
      -- with all that spends from it; what spends what they confirm stays.
      it "takes out of the pool what a block confirms and what spends what it spends" $ \(conn, fresh) -> do
        let moved n = do
              keys <- fresh
              let txs = map blockTx [1 .. n]
                  -- transactions of the pool, each with a child, that
                  -- spend what a transaction of the block spends, which
                  -- the pool never had
                  rivals = [blockTx c | c <- [9001 .. 9010]]
                  winners = [(encode (8000000 + i :: Word32), o) | (i, r) <- zip [1 ..] rivals, o <- r.inputs]
                  change =
                    PoolChange
                      { confirmed = map (.txid) txs <> map fst winners,
                        spent = [o | tx <- txs, o <- tx.inputs] <> map snd winners,
                        abandons = False
                      }
                  children = [childTx c | c <- [1 .. n], c `mod` 4 == 0]
                  orphans = [childTx (number r.txid) | r <- rivals]
              forM_ (txs <> children <> rivals <> orphans) $ \tx -> keeperPut conn keys 4 tx `shouldReturn` True
              fleetReport conn keys Nothing 60000 "a" [block 77]
              fleetCommit conn keys 4 Nothing Nothing (block 77) (Just change) [] "" `shouldReturn` MovedTo (block 77)
              left <- map fst <$> poolSpends conn keys
              sort left `shouldBe` sort (map (.txid) children)
        mapM_ moved [40, 400]

-- | A move of the tip that is carried out twelve seconds after it was
-- decided, as that of a full block is on a slow machine, while entries of
-- the cache are built at the addresses of the block without a pause, and
-- with leases of ten seconds, as stores have them.
--
-- The store says every two seconds that it is at its move, as a member
-- does (@moveTip@), or says nothing. Saying it, it keeps the floor and
-- the move is carried out. Saying nothing, it has the floor for ten
-- seconds, the entries are built after that, and the move is refused:
-- what happened on a server at every block, the floor lasting ten seconds
-- from when it was taken.
longMove :: Bool -> Redis.Connection -> FleetKeys -> IO ()
longMove saying conn keys = do
  forM_ txs $ \tx -> keeperPut conn keys 4 tx `shouldReturn` True
  fleetReport conn keys Nothing 10000 "a" [target]
  cacheBegin conn keys "token" "" `shouldReturn` Begun
  t <- keeperTenure conn keys
  written <-
    either (error . show) (maybe 0 (read . C.unpack))
      <$> Redis.runRedis conn (Redis.get (keys.prefix <> "pool:ver"))
  planned <- plan conn (move t written)
  planned.result `shouldBe` MovedTo target
  carried <-
    withAsync (forM_ (cycle [1 .. n]) (\c -> built c >> threadDelay 5000)) $ \_ ->
      withAsync (when saying (forever (threadDelay 2000000 >> cacheBeat conn keys "token"))) $ \_ -> do
        threadDelay 12000000
        carry conn planned
  if saying
    then do
      carried `shouldBe` Right ()
      fleetTip conn keys `shouldReturn` Just target
      cacheBeat conn keys "token" `shouldReturn` False
    else do
      carried `shouldSatisfy` isLeft
      fleetTip conn keys `shouldReturn` Nothing
  where
    n = 200 :: Word32
    target = block 77
    txs = map blockTx [1 .. n]
    -- a cached key with one address of the block
    built c = void (transact conn 1 (building c))
    building :: (Monad m) => Word32 -> Atomic m X.Step
    building c =
      X.build
        (X.cacheKeys keys.prefix)
        ""
        (C.pack ("key" <> show c))
        (0, 0)
        1
        (2 ^ (62 :: Int))
        (X.changeStamp (fromIntegral c))
        [X.Addition {address = C.pack ("addr" <> show c), path = "\0\0\0\0\0", balance = "", txs = [], outs = []}]
    move :: (Monad m) => Tenure -> Integer -> Atomic m Moved
    move t written =
      D.advance
        (D.poolKeys keys.prefix)
        t
        Nothing
        target
        Nothing
        keys.size
        (D.Changing D.Written {D.version = written, D.events = []})
        []
        "token"

-- | A transaction that spends the output of one of a block, at its
-- address.
childTx :: Word32 -> PoolTx
childTx c =
  PoolTx
    { txid = encode (5000000 + c),
      time = 1700009000,
      inputs = [encode c <> encode (0 :: Word32)],
      body = B.replicate 250 7,
      entries =
        [ PoolTouches (C.pack ("addr" <> show c)),
          PoolSpends (C.pack ("addr" <> show c)) (encode c <> encode (0 :: Word32)) 1000
        ]
    }

-- | A transaction of a block, with an address of its own and one that it
-- shares with the next.
blockTx :: Word32 -> PoolTx
blockTx c =
  PoolTx
    { txid = encode c,
      time = 1700000000 + fromIntegral c,
      inputs = [encode (1000000 + c) <> encode (0 :: Word32)],
      body = B.replicate 250 7,
      entries =
        [ PoolTouches (addr c),
          PoolPays (addr c) (encode c <> encode (0 :: Word32)) 1000 "script",
          PoolTouches (addr (c + 1)),
          PoolSpends (addr (c + 1)) (encode (1000000 + c) <> encode (0 :: Word32)) 1000
        ]
    }
  where
    addr a = C.pack ("addr" <> show a)

-- | What the store that moves the tip does for the floor.
data Floor
  = -- | nothing: it moves the tip without a move of the cache
    Free
  | -- | it takes it, and says nothing after
    Silent
  | -- | it takes it, and says every seven seconds that it is at its move
    Kept

-- | A move of the tip is decided, and before it is carried out other
-- decisions are, seven seconds after each other: entries of the cache
-- built, dropped and evicted, a move of the cache begun and given up,
-- and a store that renews its lease. Every answer that the move depends
-- on must be the same after them: then the script carries the move out,
-- whatever the others did. No transaction is put or withdrawn meanwhile:
-- only the keeper writes the pool, one write after the other (@writing@
-- of "Haskoin.Store.Fleet.Member"), and the move is one of its writes;
-- what the blocks did to the pool was written before, ahead of the
-- readers ("Haskoin.Store.Fleet.Pool.Write").
--
-- With the floor kept ('Haskoin.Store.Fleet.XPub.Decide.beat'), that
-- holds, however long the others go on: all of them give way, and what
-- the store says to keep the floor changes no answer of its own move.
-- With the floor taken and nothing said after, it does not: the others
-- stop giving way after ten seconds, which is how the tip of a server
-- stayed where it was, its move taking longer than that to decide. Nor
-- does it without the floor. The last two properties say so, so that the
-- first is known to see what it is for.
--
-- What the others do depends only on whether a step is a move of the tip
-- and on its count and sum of transactions, so 'othersRuns' goes through
-- every order of up to four of a few such steps, and one long run.
disturbed :: Floor -> [PoolStep] -> [String]
disturbed how during =
  case runIdentity (runAtomic (inModel begun) move) of
    Stuck why -> ["stuck: " <> show why]
    Decided _ depends _ _ _ -> [show q | (q, a) <- depends, answer later q /= a]
  where
    now = 5000
    k = D.poolKeys ""
    kx = X.cacheKeys ""
    target = block 1000
    inModel db = Backend {fetch = return . map (answer db), time = return now}
    held = case how of
      Free -> False
      _ -> True
    -- two live stores that agree on the block, and cached keys at three of
    -- the four addresses
    start =
      foldl
        (flip perform)
        emptyDb
        ( [Set "fleet:tenure" keeper.word]
            <> [HSet "fleet:lease" store "900000" | store <- ["a", "b"]]
            <> [HSet "fleet:recent" store target | store <- ["a", "b"]]
            <> [SAdd ("fx:of:" <> address a) i | (a, ids) <- [(0, ["x1"]), (1, ["x1", "x2"]), (2, ["x2"])], i <- ids]
        )
    begun = if held then decided now (X.begin kx "mover" "") start else start
    move :: (Monad m) => Atomic m Moved
    move =
      D.advance
        k
        keeper
        Nothing
        target
        (Just now)
        4
        (D.Changing D.Written {D.version = 0, D.events = []})
        []
        (if held then "mover" else "")
    -- the other store renews its lease, and the rest decide, each seven
    -- seconds after the one before, the store of the move saying a second
    -- before each that it is at it, if it does
    later = foldl next (perform (HSet "fleet:lease" "b" "950000") begun) (zip [1 ..] during)
    next db (i, step) =
      let at = now + 7000 * i
       in others at step $ case how of
            Kept -> decided (at - 1000) (X.beat kx "mover") db
            _ -> db
    decided :: Integer -> (forall m. (Monad m) => Atomic m a) -> Db -> Db
    decided at decision db = either (error . show) snd (runPure at decision db)
    -- the writes of the other stores, during the move
    others :: Integer -> PoolStep -> Db -> Db
    others at step = case step of
      Give {} -> id
      Take {} -> id
      Go done _ ->
        decided at (X.evict kx (length done) (2 ^ (62 :: Int)))
          . decided at (X.drop kx "x1")
          . decided at (X.refuse kx "x2" 5)
          . decided at (X.build kx "" "x3" (0, 0) 1 (2 ^ (62 :: Int)) (X.changeStamp (fromIntegral (length done))) [added (sum done)])
          . decided at (X.begin kx "other" "")
          . decided at (X.piece kx "other" "" (X.changeStamp 1000) [X.Piece (address (fromIntegral (length done))) "" [] [] []])
          . decided at (X.abort kx "other")
    added a = X.Addition {address = address a, path = "\0\0\0\0\0", balance = "", txs = [], outs = []}

-- | The answers of a build of one key that the builds of so many other
-- keys change, each of those written in two steps: none. The builds of a
-- store run at once, and so do those of the stores of a fleet; one whose
-- answers the others changed was refused and made again, and the builds
-- of large keys, of many steps, were given up
-- ('Haskoin.Store.Fleet.Pool.Decide.moveStamp').
--
-- The cache has an entry before, so that it is at its place: the first
-- build of an empty cache writes the place, which the others ask about.
raced :: Int -> [String]
raced n = buildChanged (foldl (flip other) cacheBegun [1 .. n])
  where
    other c =
      modelled (buildOf (keyOf c) (1, 0) (2000 + fromIntegral c) (500 + fromIntegral c))
        . modelled (buildOf (keyOf c) (0, 0) (1000 + fromIntegral c) (100 + fromIntegral c))
    keyOf c = C.pack ("other" <> show c)

-- | The same for a build of the same key: its answers do change, so that
-- 'raced' is known to see a race.
racedByItself :: [String]
racedByItself = buildChanged (modelled (buildOf "mine" (0, 0) 7 50) cacheBegun)

-- | The answers of the first build of the key @mine@, decided in a cache
-- that has one entry, that are others in a later state of it.
buildChanged :: Db -> [String]
buildChanged later =
  case runIdentity (runAtomic inModel (buildOf "mine" (0, 0) 1 50)) of
    Stuck why -> ["stuck: " <> show why]
    Decided _ depends _ _ _ -> [show q | (q, a) <- depends, answer later q /= a]
  where
    inModel = Backend {fetch = return . map (answer cacheBegun), time = return 5000}

-- | A cache with one entry, of a key that no other build is for.
cacheBegun :: Db
cacheBegun = modelled (buildOf "first" (0, 0) 0 1) emptyDb

-- | A decision carried out in the model of Redis.
modelled :: (forall m. (Monad m) => Atomic m a) -> Db -> Db
modelled decision db = either (error . show) snd (runPure 5000 decision db)

-- | A step of the build of a key that has so many addresses, with random
-- bits for its version, which adds the address of a number.
buildOf :: (Monad m) => B.ByteString -> (Integer, Integer) -> Word64 -> Word32 -> Atomic m X.Step
buildOf i expected bits a =
  X.build
    (X.cacheKeys "")
    ""
    i
    expected
    1
    (2 ^ (62 :: Int))
    (X.changeStamp bits)
    [ X.Addition
        { address = C.pack ("addr" <> show a),
          path = "\0\0\0\0\0",
          balance = "",
          txs = [(C.pack ("t" <> show a), 1)],
          outs = [(C.pack ("o" <> show a), 1, "1000", "s")]
        }
    ]

-- | The decisions of the others during a move ('disturbed'): every list of
-- up to four steps, and a run of thirty moves, seven seconds apart, which
-- outlasts many a renewal of the floor. A step writes nothing, or makes
-- the writes of 'disturbed' for a move of the tip: of no, one, two or three
-- transactions, so that its builds and pieces fall on each of the four
-- addresses, the three of cached keys and one of none, and past them.
othersRuns :: [[PoolStep]]
othersRuns =
  concatMap (\n -> mapM (const steps) [1 .. n]) [0 .. 4 :: Int]
    <> [take 30 (cycle (drop 1 steps))]
  where
    steps = [Take [], Go [] [], Go [1] [], Go [2] [], Go [1, 2] [], Go [3, 5, 11] []]

-- | A move of the tip that takes eight hundred transactions out of the
-- pool, while two others write without a pause: another store renews its
-- lease, and entries of the cache are built at the addresses of the
-- block. The move is one decision that is carried out only if nothing
-- that it read has changed, so each alone had it refused, every time: on
-- a server the tip stopped at the first block that confirmed a few
-- thousand transactions of the pool. The store that moves the tip has
-- the floor now, and the others give way. Nothing is put in the pool
-- meanwhile: only the keeper writes it, one write after the other.
crowded :: Redis.Connection -> FleetKeys -> IO ()
crowded conn keys = do
  forM_ txs $ \tx -> keeperPut conn keys 4 tx `shouldReturn` True
  forM_ ["a", "b"] $ \store -> fleetReport conn keys Nothing 60000 store [target]
  -- some of the addresses are those of cached keys already
  forM_ [1 .. 20] built
  withAsync (forever (fleetReport conn keys Nothing 60000 "b" [target] >> threadDelay 5000)) $ \_ ->
    withAsync (forM_ (cycle [21 .. n]) (\c -> built c >> threadDelay 5000)) $ \_ -> do
      threadDelay 300000
      cacheBegin conn keys "token" "" `shouldReturn` Begun
      fleetCommit conn keys 4 Nothing Nothing target (Just change) [] "token" `shouldReturn` MovedTo target
  fleetTip conn keys `shouldReturn` Just target
  left <- map fst <$> poolSpends conn keys
  filter (`elem` map (.txid) txs) left `shouldBe` []
  where
    n = 800 :: Word32
    target = block 77
    txs = map one [1 .. n]
    change = PoolChange (map (.txid) txs) [] False
    addr c = C.pack ("addr" <> show c)
    one c =
      PoolTx
        { txid = encode c,
          time = 1700000000 + fromIntegral c,
          inputs = [encode (1000000 + c) <> encode (0 :: Word32)],
          body = B.replicate 250 7,
          entries =
            [ PoolTouches (addr c),
              PoolPays (addr c) (encode c <> encode (0 :: Word32)) 1000 "script",
              PoolTouches (addr (c + 1)),
              PoolSpends (addr (c + 1)) (encode (1000000 + c) <> encode (0 :: Word32)) 1000
            ]
        }
    -- a cached key with one address of the block
    built c = void (transact conn 1 (building c))
    building :: (Monad m) => Word32 -> Atomic m X.Step
    building c =
      X.build
        (X.cacheKeys keys.prefix)
        ""
        (C.pack ("key" <> show c))
        (0, 0)
        1
        (2 ^ (62 :: Int))
        (X.changeStamp (fromIntegral c))
        [X.Addition {address = addr c, path = "\0\0\0\0\0", balance = "", txs = [], outs = []}]

-- | A store that is live, and reports block 1000.
leased :: Db
leased =
  foldl
    (flip perform)
    emptyDb
    [HSet "fleet:lease" "a" "900000", HSet "fleet:recent" "a" (block 1000), Set "fleet:tenure" keeper.word]

-- | The tenure of the keeper of the pool in the model, which every write of
-- the keeper names ('D.fenced').
keeper :: Tenure
keeper = Tenure "a:1"

decide :: (forall m. (Monad m) => Atomic m a) -> Db -> Db
decide decision db = either (error . show) snd (runPure 5000 decision db)
