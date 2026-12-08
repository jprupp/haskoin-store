module Haskoin.Store.Fleet.AtomicSpec (spec) where

import Control.Concurrent.Async (forConcurrently_)
import Control.Exception (throwIO, try)
import Control.Monad (forM, forM_, replicateM_, void)
import Data.ByteString (ByteString)
import Data.Either (isRight)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Functor.Identity (Identity, runIdentity)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, listToMaybe)
import Data.Set qualified as Set
import Database.Redis qualified as Redis
import Haskoin.Store.Explicit
import Haskoin.Store.Fleet.Atomic
import Haskoin.Store.Fleet.Atomic.Redis
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Valkey (redisContainer, redisURL)
import Haskoin.Store.Startup (redisConnectInfo)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.Podman (withContainer)
import Test.QuickCheck

spec :: Spec
spec = do
  describe "a decision, in the model of Redis" $ do
    -- the edges are two writes of one key, on a key that is there or
    -- not: every pair of 'someOps' after nothing and after 'filled'
    it "sees what it wrote as Redis would say it, or says that it cannot tell, after any two writes" $
      [ (earlier, during, q)
        | earlier <- [[], filled],
          during <- upToTwo,
          q <- everyQuestion,
          not (seesWhatItWrote earlier during q)
      ]
        `shouldBe` []
    prop "sees what it wrote as Redis would say it, or says that it cannot tell" $
      forAll writesAndQuestion $ \(earlier, during, q) -> seesWhatItWrote earlier during q
    it "leaves Redis the same without the writes that a later one undoes, after any three writes" $
      [ (earlier, during)
        | earlier <- [[], filled],
          during <- concatMap (\n -> mapM (const someOps) [1 .. n]) [0 .. 3 :: Int],
          not (tidies earlier during)
      ]
        `shouldBe` []
    prop "leaves Redis the same without the writes that a later one undoes" $
      forAll ((,) <$> listOf anOp <*> listOf anOp) $ \(earlier, during) -> tidies earlier during
    it "tells what it cannot tell, and no more than that" $ do
      let z = "z1"
          full = perform (HSet "h1" "a" "1") emptyDb
          cannot ops q = either (const True) (const False) (runPure 0 (mapM_ write ops >> query q) emptyDb)
      -- a member that may have been there
      cannot [ZAdd z 1 "a"] (ZCard z) `shouldBe` True
      cannot [ZAdd z 1 "a"] (ZRangeByScore z (Just 1)) `shouldBe` True
      -- a key that was there, after a field was taken out of it
      either (const True) (const False) (runPure 0 (write (HDel "h1" "a") >> query (Exists "h1")) full)
        `shouldBe` True
      cannot [HDel "h1" "a"] (Exists "h1") `shouldBe` False
      -- and what it can
      cannot [ZAdd z 1 "a"] (ZRangeByScore z Nothing) `shouldBe` False
      cannot [HDel "h1" "a", HSet "h1" "b" "1"] (Exists "h1") `shouldBe` False
      cannot [Wipe (area "h" "idx:h"), HIncrBy "h1" "c1" 2] (HGet "h1" "c1") `shouldBe` False
    -- Redis is asked three times, and its clock is ten seconds later
    -- each time that it is read
    it "has one clock, however many times Redis is asked" $ do
      let decision :: (Monad m) => Atomic m (Integer, Integer)
          decision = do
            first <- clock
            a <- get "s1"
            b <- get (maybe "s2" (const "s3") a)
            _ <- get (maybe "n1" (const "n2") b)
            second <- clock
            return (first, second)
          ticking =
            Backend
              { fetch = return . map (answer (perform (Set "s1" "x") (perform (Set "s3" "y") emptyDb))),
                time = Explicit (\t -> (t, t + 10000))
              }
      case runExplicit (runAtomic ticking decision) 1000 of
        (Decided times _ _ rounds _, _) -> (times, rounds) `shouldBe` ((1000, 1000), 3)
        (Stuck why, _) -> expectationFailure (show why)
  describe "the monad of a decision" $ do
    -- a decision that asks, writes, reads the clock and may stop, given by a
    -- number: the same number is the same decision in any monad
    let step :: (Monad m) => Int -> Atomic m Int
        step n = case n `mod` 5 of
          0 -> maybe 0 (const 1) <$> get (C.pack ("s" <> show (n `mod` 3)))
          1 -> write (Set (C.pack ("s" <> show (n `mod` 3))) "v") >> return n
          2 -> fromInteger <$> clock
          3 -> write (ZAdd "z1" 1 "a") >> query (ZCard "z1") >> return n
          _ -> return (n + 1)
        runs :: Atomic Identity Int -> String
        runs m = case runIdentity (runAtomic model m) of
          Decided a depends ops rounds _ -> show (a, map fst depends, ops, rounds)
          Stuck why -> show why
        model = Backend {fetch = return . map (answer (perform (Set "s1" "x") emptyDb)), time = return 7}
    prop "has a left and a right identity, and is associative" $ \(a :: Int) (b :: Int) (c :: Int) ->
      let k n = step (n + b)
          h n = step (n + c)
       in runs (pure a >>= k) === runs (k a)
            .&&. runs (step a >>= pure) === runs (step a)
            .&&. runs ((step a >>= k) >>= h) === runs (step a >>= (\x -> k x >>= h))
    prop "applies as it binds, and maps as it binds" $ \(a :: Int) (b :: Int) ->
      runs (((+) <$> step a <*> step b)) === runs (step a >>= \x -> step b >>= \y -> return (x + y))
        .&&. runs (fmap (* 2) (step a)) === runs (step a >>= return . (* 2))
    -- the state of a pass that stops is the state at the stop: what it asked
    -- before the stop is kept, so Redis is asked it before the next pass
    it "keeps the state at a stop" $ do
      let db = perform (Set "s1" "x") emptyDb
          -- a question that cannot be answered stops the decision
          stopping :: (Monad m) => Atomic m ()
          stopping = write (ZAdd "z1" 1 "a") >> void (query (ZCard "z1"))
          decision :: (Monad m) => Atomic m ()
          decision = do
            a <- get "s1"
            case a of
              Nothing -> stopping
              -- the pass that stops, with a question that Redis was not asked
              Just _ -> void (get "s2") >> stopping
            write (Set "s3" "w")
      rounds <- newIORef (0 :: Int)
      let counting =
            Backend
              { fetch = \qs -> atomicModifyIORef' rounds (\n -> (n + 1, ())) >> return (map (answer db) qs),
                time = return 0
              }
      outcome <- runAtomic counting decision
      n <- readIORef rounds
      case outcome of
        Stuck _ -> n `shouldBe` 2
        Decided {} -> expectationFailure "a stopped decision decided"
  usable <- runIO podmanReady
  describe "a decision, in Redis" $ case usable of
    Left why -> it "is carried out in one step" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      -- Redis closes the connection of a command of more than 1,048,576
      -- arguments, which a decision reached as an argument for each word:
      -- the move of the tip over one block had 1,008,352.
      it "is carried out with more words than Redis takes arguments" $ \(conn, fresh) -> do
        p <- fresh
        let n = 280000 :: Int
            field i = C.pack (show (i :: Int))
            key i = p <> "h" <> field (i `mod` 7)
            large :: (Monad m) => Atomic m ()
            large = do
              was <- mapM (\i -> hget (key i) (field i)) [1 .. 2000]
              forM_ [1 .. n] $ \i -> write (HSet (key i) (field i) "v")
              write (Set (p <> "s1") (C.pack (show (length (filter isJust was)))))
        transact conn 1 large `shouldReturn` Just ()
        Right sizes <- Redis.runRedis conn (mapM (\i -> Redis.hlen (key i)) [0 .. 6] >>= return . sequence)
        sum sizes `shouldBe` toInteger n
        -- and again, with what it wrote to ask about
        transact conn 1 large `shouldReturn` Just ()
        Right said <- Redis.runRedis conn (Redis.get (p <> "s1"))
        said `shouldBe` Just "2000"
      -- each write alone and each two writes of one key, and a wipe with
      -- any write: what a key that is emptied, or made, becomes in Redis
      it "finds Redis to say what the model says, after each write and each two writes of a key" $ \(conn, fresh) ->
        forM_ ([[op] | op <- someOps] <> [[a, b] | a <- someOps, b <- someOps, oneKey a b]) $ \during -> do
          wrong <- redisDiffers conn fresh during
          (during, wrong) `shouldBe` (during, [])
      it "finds Redis to say what the model says, after any writes" $ \(conn, fresh) ->
        property . forAll (listOf anOp) $ \during -> ioProperty $ do
          wrong <- redisDiffers conn fresh during
          return (counterexample (unlines wrong) (null wrong))
      it "sees what it wrote as Redis says it afterwards, for each write on a key that is there or not" $
        \(conn, fresh) ->
          forM_
            [ (earlier, [op], q)
              | earlier <- [[], filled],
                op <- someOps,
                q <- everyQuestion,
                asksOf op q
            ]
            $ \(earlier, during, q) -> do
              wrong <- seenInRedis conn fresh earlier during q
              ((earlier, during, q), wrong) `shouldBe` ((earlier, during, q), Nothing)
      it "sees what it wrote as Redis says it afterwards" $ \(conn, fresh) ->
        property . forAll writesAndQuestion $ \(earlier, during, q) -> ioProperty $ do
          wrong <- seenInRedis conn fresh earlier during q
          return (counterexample (show wrong) (wrong == Nothing))
      it "changes nothing when an answer that it depends on is no longer true" $ \(conn, fresh) -> do
        p <- fresh
        let (k, other, out) = (p <> "s1", p <> "s2", p <> "h1")
            decision :: (Monad m) => Atomic m (Maybe ByteString)
            decision = do
              v <- get k
              _ <- get other
              write (HSet out "a" "1")
              write (HSet out "seen" (maybe "nothing" id v))
              return v
        transact conn 1 (write (Set k "one")) `shouldReturn` Just ()
        stale <- plan conn decision
        stale.result `shouldBe` Just "one"
        -- another store changes what it read, before it is carried out
        transact conn 1 (write (Set k "two")) `shouldReturn` Just ()
        isRight <$> carry conn stale `shouldReturn` False
        transact conn 1 (hgetall out) `shouldReturn` Just mempty
        -- made again, it is carried out
        transact conn 3 decision `shouldReturn` Just (Just "two")
        transact conn 1 (hget out "seen") `shouldReturn` Just (Just "two")
        -- and what it did not ask about may change
        fine <- plan conn decision
        transact conn 1 (write (Set (p <> "s3") "x")) `shouldReturn` Just ()
        isRight <$> carry conn fine `shouldReturn` True
      it "notices a set or a hash that changed, in whatever order Redis lists it" $ \(conn, fresh) -> do
        p <- fresh
        let (g, h) = (p <> "g1", p <> "h1")
            members = [C.pack (show n) | n <- [1 .. 200 :: Int]]
            decision :: (Monad m) => Atomic m Int
            decision = do
              s <- smembers g
              m <- hgetall h
              write (Set (p <> "s1") "done")
              return (length s + length m)
        transact conn 1 (forM_ members (\x -> write (SAdd g x) >> write (HSet h x x))) `shouldReturn` Just ()
        same <- plan conn decision
        same.result `shouldBe` 400
        isRight <$> carry conn same `shouldReturn` True
        changed <- plan conn decision
        transact conn 1 (write (HSet h "7" "other")) `shouldReturn` Just ()
        isRight <$> carry conn changed `shouldReturn` False
        gone <- plan conn decision
        transact conn 1 (write (SRem g "200")) `shouldReturn` Just ()
        isRight <$> carry conn gone `shouldReturn` False
      it "loses no change when many decide at once" $ \(conn, fresh) -> do
        p <- fresh
        let k = p <> "n1"
            add :: (Monad m) => Atomic m ()
            add = do
              v <- get k
              write (Set k (C.pack (show (maybe (0 :: Integer) (maybe 0 fst . C.readInteger) v + 1))))
        forConcurrently_ [1 .. 8 :: Int] $ \_ ->
          replicateM_ 50 (transact conn 10000 add >>= (`shouldSatisfy` isJust))
        transact conn 1 (get k) `shouldReturn` Just (Just "400")
      it "reads the clock of Redis, in milliseconds" $ \(conn, _) -> do
        Just t <- transact conn 1 clock
        t `shouldSatisfy` (> 1700000000000)
  where
    -- a decision that asks what cannot be told is no failure of the test
    orStuck f x =
      try f >>= \case
        Right a -> return a
        Left (Faulty _) -> return x
        Left e -> throwIO e
    -- what Redis says otherwise than the model, after the writes: an
    -- answer, or an index of an area, which holds the keys of the model
    -- that are in it, which is what a wipe deletes
    redisDiffers conn fresh during = do
      p <- fresh
      let ops = map (under p) during
          db = foldl (flip perform) emptyDb ops
          qs = map (questionUnder p) everyQuestion
      transact conn 1 (writingTo p ops) `shouldReturn` Just ()
      Just answers <- transact conn 1 (mapM query qs)
      indexed <- forM areaNames $ \n -> do
        let a = areaNamed p n
        Right members <- Redis.runRedis conn (Redis.smembers (areaIndex a))
        return (a, Set.fromList members)
      return $
        [show q <> ": " <> show a | (q, a) <- zip qs answers, a /= answer db q]
          <> ["the index " <> show (areaIndex a) | (a, members) <- indexed, members /= inArea' a db]
    -- what a decision told of its own writes, and Redis said after it was
    -- carried out, when they differ; nothing for a decision that asks what
    -- cannot be told
    seenInRedis conn fresh earlier during q = do
      p <- fresh
      let (old, new, asked') = (map (under p) earlier, map (under p) during, questionUnder p q)
      transact conn 1 (writingTo p old) `shouldReturn` Just ()
      planned <- (Just <$> plan conn (writingTo p new >> query asked')) `orStuck` Nothing
      case planned of
        Nothing -> return Nothing
        Just told' -> do
          isRight <$> carry conn told' `shouldReturn` True
          Just [now] <- transact conn 1 (mapM query [asked'])
          return (if told'.result == now then Nothing else Just (told'.result, now))

-- | Whether a decision that writes after these writes sees, of its own
-- writes, what Redis would say, or says that it cannot tell.
seesWhatItWrote :: [Op] -> [Op] -> Query -> Bool
seesWhatItWrote earlier during q =
  let db = foldl (flip perform) emptyDb (map (under "") earlier)
      ops = map (under "") during
      later = foldl (flip perform) db ops
   in case runPure 0 (mapM_ write ops >> query (questionUnder "" q)) db of
        Left _ -> True
        Right (a, db') -> (a, db') == (answer later (questionUnder "" q), later)

-- | Whether the writes leave Redis as they do without those that a later
-- one undoes ('tidy').
tidies :: [Op] -> [Op] -> Bool
tidies earlier during =
  let db = foldl (flip perform) emptyDb earlier
   in foldl (flip perform) db (tidy during) == foldl (flip perform) db during

-- | Each kind of write of 'anOp', on each kind of key, with the edges of
-- its values: an empty word, bytes that are not text, a score below zero
-- and one of a time, a number taken down past zero; and a wipe of each
-- area.
someOps :: [Op]
someOps =
  [ Set "s1" "a",
    Set "s1" "",
    Del "s1",
    IncrBy "n1" 3,
    IncrBy "n1" (-3),
    Del "n1",
    HSet "h1" "a" "\0\255",
    HSet "h2" "b" "a b",
    HDel "h1" "a",
    HIncrBy "h1" "c1" (-3),
    HDel "h1" "c1",
    Del "h1",
    SAdd "g1" "a",
    SAdd "g1" "",
    SRem "g1" "a",
    Del "g1",
    ZAdd "z1" (-2) "a",
    ZAdd "z1" 1700000000000 "a",
    ZAdd "z2" 2 "b",
    ZRem "z1" "a",
    Del "z1",
    XAdd "x1" 5 [("k", "a")]
  ]
    <> [Wipe (areaNamed "" n) | n <- areaNames]

-- | No write, each of 'someOps', and every two of them.
upToTwo :: [[Op]]
upToTwo = [] : [[a] | a <- someOps] <> [[a, b] | a <- someOps, b <- someOps]

-- | A write to every key of 'anOp' but one of each hash and sorted set:
-- keys that are there before the writes of a decision.
filled :: [Op]
filled =
  [ Set "s1" "b",
    IncrBy "n1" 1,
    HSet "h1" "a" "b",
    HIncrBy "h1" "c1" 2,
    HSet "h2" "a" "c",
    SAdd "g1" "b",
    ZAdd "z1" 1 "b",
    ZAdd "z2" 0 "a",
    XAdd "x1" 5 [("k", "b")]
  ]

-- | Whether two writes meet: on one key, or one of them a wipe.
oneKey :: Op -> Op -> Bool
oneKey a b = case (opKey a, opKey b) of
  (Right x, Right y) -> x == y
  _ -> True

-- | Whether a question asks of what a write changes: of its key, or of a
-- key of the area that it wipes.
asksOf :: Op -> Query -> Bool
asksOf op q = case opKey op of
  Right k -> k == key
  Left prefix -> prefix `B.isPrefixOf` key
  where
    key = case q of
      Get k -> k
      HGet k _ -> k
      HGetAll k -> k
      HKeys k -> k
      HAbove k _ -> k
      SMembers k -> k
      ZCard k -> k
      ZRangeByScore k _ -> k
      Exists k -> k

-- | Writes before a decision, the writes of the decision, and a question:
-- all about a few keys, each of one kind.
writesAndQuestion :: Gen ([Op], [Op], Query)
writesAndQuestion = (,,) <$> listOf anOp <*> listOf anOp <*> elements everyQuestion

-- | A write to one of a few keys, each of the kind that the write is for:
-- a key is of the kind that the first letter of its name says.
anOp :: Gen Op
anOp =
  oneof
    [ Set "s1" <$> word,
      return (Del "s1"),
      IncrBy "n1" <$> choose (-3, 3),
      return (Del "n1"),
      HSet <$> hash <*> field <*> word,
      HDel <$> hash <*> field,
      HIncrBy <$> hash <*> return "c1" <*> choose (-3, 3),
      HDel <$> hash <*> return "c1",
      Del <$> hash,
      SAdd "g1" <$> word,
      SRem "g1" <$> word,
      return (Del "g1"),
      ZAdd <$> sorted <*> aScore <*> word,
      ZRem <$> sorted <*> word,
      Del <$> sorted,
      XAdd "x1" 5 . pure . ("k",) <$> word,
      Wipe . areaNamed "" <$> elements areaNames
    ]
  where
    hash = elements ["h1", "h2"]
    sorted = elements ["z1", "z2"]
    field = elements ["a", "b"]

word :: Gen ByteString
word = elements ["a", "b", "c", "", "\0\255", "a b"]

aScore :: Gen Score
aScore = fromIntegral <$> elements [-2, -1, 0, 1, 2, 1700000000000 :: Integer]

-- | Every question about the keys of 'anOp'.
everyQuestion :: [Query]
everyQuestion =
  [Get "s1", Get "n1", Exists "s1", Exists "x1", Exists "nothing"]
    <> concat
      [ [HGetAll h, HKeys h, HAbove h 0, HAbove h (-2), Exists h, HGet h "c1"]
          <> [HGet h f | f <- ["a", "b"]]
      | h <- ["h1", "h2"]
      ]
    <> [SMembers "g1", Exists "g1"]
    <> concat
      [ [ZCard z, Exists z, ZRangeByScore z Nothing, ZRangeByScore z (Just 2)]
      | z <- ["z1", "z2"]
      ]

-- | The areas of the keys of 'anOp': by the start of the name of a key.
-- The keys of numbers and of the stream are in none.
areaNames :: [ByteString]
areaNames = ["h", "z", "s", "g1"]

-- | The area of a start of names, under a prefix. Its index is a name that
-- no key of 'anOp' has.
areaNamed :: ByteString -> ByteString -> Area
areaNamed p n = area (p <> n) (p <> "idx:" <> n)

-- | The keys of the model that an area holds.
inArea' :: Area -> Db -> Set.Set ByteString
inArea' a db = Set.filter (areaPrefix a `B.isPrefixOf`) (Map.keysSet db)

-- | The writes, each to the area of its key, as the decisions of the
-- fleet write: a key of 'anOp' is in the area that its first letters say.
writingTo :: (Monad m) => ByteString -> [Op] -> Atomic m ()
writingTo p = mapM_ (\op -> writeIn (placeOf op) op)
  where
    placeOf op = case opKey op of
      Right k -> listToMaybe [a | n <- areaNames, let a = areaNamed p n, areaPrefix a `B.isPrefixOf` k]
      Left _ -> Nothing

-- | A write to the same key under a prefix.
under :: ByteString -> Op -> Op
under p = \case
  Set k v -> Set (p <> k) v
  Del k -> Del (p <> k)
  IncrBy k n -> IncrBy (p <> k) n
  HSet k f v -> HSet (p <> k) f v
  HDel k f -> HDel (p <> k) f
  HIncrBy k f n -> HIncrBy (p <> k) f n
  SAdd k x -> SAdd (p <> k) x
  SRem k x -> SRem (p <> k) x
  ZAdd k s x -> ZAdd (p <> k) s x
  ZRem k x -> ZRem (p <> k) x
  XAdd k n fs -> XAdd (p <> k) n fs
  Wipe a -> Wipe (area (p <> areaPrefix a) (p <> areaIndex a))

-- | A question about the same key under a prefix.
questionUnder :: ByteString -> Query -> Query
questionUnder p = \case
  Get k -> Get (p <> k)
  HGet k f -> HGet (p <> k) f
  HGetAll k -> HGetAll (p <> k)
  HKeys k -> HKeys (p <> k)
  HAbove k n -> HAbove (p <> k) n
  SMembers k -> SMembers (p <> k)
  ZCard k -> ZCard (p <> k)
  ZRangeByScore k n -> ZRangeByScore (p <> k) n
  Exists k -> Exists (p <> k)

-- | A Valkey, and prefixes that no test has used.
withRedis :: ((Redis.Connection, IO ByteString) -> IO ()) -> IO ()
withRedis go =
  withContainer redisContainer $ \p -> do
    conn <- Redis.checkedConnect (either error id (redisConnectInfo (redisURL p)))
    counter <- newIORef (0 :: Int)
    go (conn, (\n -> C.pack ("t" <> show n <> ":")) <$> atomicModifyIORef' counter (\n -> (n + 1, n)))
