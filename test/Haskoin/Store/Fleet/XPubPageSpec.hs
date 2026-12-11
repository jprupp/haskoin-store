-- | The scan of an entry that the script of the cache runs in Redis, for
-- both reads of an entry ('cachedEntry' and 'cachedOutline'), against
-- 'window', the scan in Haskell that it replaced, run over the addresses
-- of the entry and what the pool has at them; over random entries and
-- pools in a Valkey. And the paths of the unspent outputs of a page, which
-- the script gives now, against those of the balances, and each page of
-- the lists against the slice of the whole list that it names.
module Haskoin.Store.Fleet.XPubPageSpec (spec) where

import Control.Monad (foldM_, forM, forM_, unless, void)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Default (def)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Word (Word32, Word8)
import Database.Redis qualified as Redis
import Haskoin (Address (..), addressHash, deriveXPubKey, makeXPrvKey)
import Haskoin.Store.Common (Limits (..))
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef (..),
    DeriveType (..),
    TxRef (..),
    Unspent (..),
    XPubBal (..),
    XPubSpec (..),
    XPubUnspent (..),
    zeroBalance,
  )
import Haskoin.Store.Database.Query.Pooled (From (..))
import Haskoin.Store.Fleet.Atomic.Redis (transact)
import Haskoin.Store.Fleet.Pool.Types (PoolEntry (..), PoolTx (..))
import Haskoin.Store.Fleet.Redis (FleetKeys (..), fleetKeys, newCleared, newPin)
import Haskoin.Store.Fleet.RedisSpec (keeperPut, keeperWithdraw, wipedAfter, withRedis)
import Haskoin.Store.Fleet.XPub
import Haskoin.Store.Fleet.XPub.Decide qualified as X
import Haskoin.Store.Fleet.XPubSpec (window)
import Haskoin.Store.Integration.Image (podmanReady)
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = do
  usable <- runIO podmanReady
  describe "what a page reads of an entry" $ case usable of
    Left why -> it "is what the balances of the entry say" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      it "is what the balances of the entry say, and the paths of its outputs too, in each case of 'edgeCases'" $
        \(conn, fresh) -> do
          seen <- forM edgeCases $ \c -> do
            k <- fresh
            let keys = fleetKeys k.prefix 32
            wipedAfter conn [keys] (agree conn keys c)
          -- every answer comes up among them
          let hits = [o | Hit o <- seen]
          [() | Miss <- seen] `shouldNotBe` []
          map (.short) hits `shouldContain` [True]
          map (.short) hits `shouldContain` [False]
          map (.had) hits `shouldContain` [True]
          map (.had) hits `shouldContain` [False]
      it "is what the balances of the entry say, and the paths of its outputs too" $ \(conn, fresh) ->
        property $ \c -> ioProperty $ do
          k <- fresh
          let keys = fleetKeys k.prefix 32
          void (wipedAfter conn [keys] (agree conn keys c))
  describe "a page read in two calls" $ case usable of
    Left why -> it "is moved by a build between them" (pendingWith why)
    Right () -> aroundAll withRedis $
      it "is moved by a build between them, and is the page without one, of outputs and of transactions" $
        \(conn, fresh) -> do
          k <- fresh
          let keys = fleetKeys k.prefix 32
          void . wipedAfter conn [keys] $ do
            let x =
                  XPubSpec
                    { key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 3))),
                      deriv = DeriveNormal
                    }
            cleared <- newCleared
            ran <- newIORef (0 :: Int)
            void (Redis.runRedis conn (Redis.set keys.tip tip))
            -- addresses 0 to 5 of the first chain, 0 to 2 used; the pool pays
            -- address 1, and spends its output of the chain
            let addition n =
                  let a = addressOf 0 n
                      o = encode n <> B.replicate 28 0
                      u = n < 3
                   in X.Addition
                        { address = encode a,
                          path = B.singleton 0 <> encode n,
                          balance = if u then encode (usedBalance a) else "",
                          txs = [(o, at) | u],
                          outs = [(o <> encode (0 :: Word32), at, "700", "script") | u]
                        }
                  where
                    at = fromIntegral (score BlockRef {height = 10 + n, position = 0})
                build n0 ns =
                  transact conn 5 $
                    X.build (X.cacheKeys keys.prefix) tip (xpubId x) (n0, 0) 1 unlimited (X.changeStamp (fromIntegral n0)) (map addition ns)
                a1 = encode (addressOf 0 1)
                t = B.replicate 32 7
                tx =
                  PoolTx
                    { txid = t,
                      time = 100,
                      inputs = [encode (1 :: Word32) <> B.replicate 28 0 <> encode (0 :: Word32)],
                      body = "body",
                      entries =
                        [ PoolTouches a1,
                          PoolPays a1 (t <> encode (0 :: Word32)) 500 "script",
                          PoolSpends a1 (encode (1 :: Word32) <> B.replicate 28 0 <> encode (0 :: Word32)) 700
                        ]
                    }
            build 0 [0 .. 5] `shouldReturn` Just X.StepAdded
            keeperPut conn keys 32 tx `shouldReturn` True
            -- the pool fills the first item of the page, so a page of two asks
            -- the chain again for the second
            let page between = do
                  pin <- newPin tip
                  cachedUnspentsWith between conn keys cleared pin x (6, 0) Top def {limit = 2}
                txPage between n0 = do
                  pin <- newPin tip
                  cachedTxsWith between conn keys cleared pin x (n0, 0) Top def {limit = 2}
                counted = modifyIORef' ran (+ 1)
            -- the output that the pool pays, then the newest of the chain that
            -- it does not spend, of address 2
            (fmap (map (encode . (.unspent.outpoint)) . snd) <$> page counted)
              `shouldReturn` Hit
                [ t <> encode (0 :: Word32),
                  encode (2 :: Word32) <> B.replicate 28 0 <> encode (0 :: Word32)
                ]
            readIORef ran `shouldReturn` 1
            -- an address added between the two calls: the second call finds
            -- the entry with more addresses, and the request is answered again
            (() <$) <$> page (counted >> (build 6 [6] `shouldReturn` Just X.StepAdded)) `shouldReturn` Moved
            readIORef ran `shouldReturn` 2
            -- the same of the transactions: the one of the pool, then the
            -- newest of the chain, of address 2; and moved by a build
            (fmap (map (\(TxRef _ h) -> encode h) . snd) <$> txPage counted 7)
              `shouldReturn` Hit [t, encode (2 :: Word32) <> B.replicate 28 0]
            readIORef ran `shouldReturn` 3
            (() <$) <$> txPage (counted >> (build 7 [7] `shouldReturn` Just X.StepAdded)) 7 `shouldReturn` Moved
            readIORef ran `shouldReturn` 4

-- | An entry and a pool: the initial gap and the gap; whether each address
-- of each chain is used in the chain, with a place of a chain left out at
-- times; the transactions of the pool, each touching and paying some
-- addresses, by their chain and number; and those of them withdrawn.
data Case = Case
  { gaps :: !(Word32, Word32),
    chains :: !([Bool], [Bool]),
    hole :: !(Maybe (Word8, Int)),
    pool :: ![[(Word8, Word32)]],
    withdrawn :: ![Int]
  }
  deriving (Show)

instance Arbitrary Case where
  arbitrary = do
    -- a gap under two leaves few entries that a scan accepts
    gaps@(igap, gap) <- (,) <$> choose (0, 4) <*> frequency [(1, choose (0, 1)), (3, choose (2, 4))]
    -- most as an indexer writes them: the used addresses with short runs
    -- of unused ones between them, then about the gap twice, unused; the
    -- rest anyhow
    let shaped least = do
          used <- choose (0, 8) >>= (`vectorOf` frequency [(1, pure False), (4, pure True)])
          let g = fromIntegral gap
          more <- frequency [(4, choose (g, 2 * g + 1)), (1, choose (0, g))]
          let f = used <> replicate more False
          return (f <> replicate (least - length f) False)
    chains <-
      frequency
        [ (6, (,) <$> shaped (fromIntegral igap) <*> shaped 0),
          -- a key without a transaction
          (1, (,) <$> unused (fromIntegral igap) <*> unused 0),
          (1, (,) <$> flags <*> flags)
        ]
    hole <- frequency [(6, pure Nothing), (1, Just <$> ((,) <$> choose (0, 1) <*> choose (0, 12)))]
    let touching = choose (1, 2) >>= (`vectorOf` ((,) <$> choose (0, 1) <*> choose (0, 16)))
    pool <- choose (0, 3) >>= (`vectorOf` touching)
    withdrawn <- sublistOf [0 .. length pool - 1]
    return Case {gaps, chains, hole, pool, withdrawn}
    where
      flags = choose (0, 12) >>= (`vectorOf` frequency [(2, pure False), (1, pure True)])
      unused least = (`replicate` False) <$> choose (least, 8)
  shrink c =
    [c {chains = (a, snd c.chains)} | a <- shrink (fst c.chains)]
      <> [c {chains = (fst c.chains, b)} | b <- shrink (snd c.chains)]
      <> [c {pool = p, withdrawn = filter (< length p) c.withdrawn} | p <- shrink c.pool]
      <> [c {hole = Nothing} | Just _ <- [c.hole]]
      <> [c {gaps = g} | g <- shrink c.gaps]

-- | The edges of the scan: no address; a gap of none, of one and of two;
-- the unused addresses after the last used one fewer than the gap, as many
-- and one more; an initial gap that the first used address is within and
-- one past; an address missing in the used run, at the first place of
-- either chain and in the gap; the pool making the first unused address
-- used, then that transaction withdrawn; two transactions of the pool at
-- one used address, the first spending its output; and a long run.
edgeCases :: [Case]
edgeCases =
  [ plain (0, 0) [] [],
    plain (0, 0) [True] [True],
    plain (0, 1) [True, False, True, False] [True, False],
    plain (0, 2) [True, False] [],
    plain (0, 2) [True, True, False, False] [False, False],
    plain (0, 2) [True, False, False, False] [False, False],
    plain (0, 2) [False, False, False] [False, False, False],
    plain (2, 2) [False, False, True, False, False] [False, False],
    plain (2, 2) [False, False, False, True, False, False] [False, False],
    plain (4, 4) (replicate 8 True <> replicate 9 False) (replicate 4 False),
    (plain (0, 2) [True, True, False, False] [False, False]) {hole = Just (0, 1)},
    (plain (0, 2) [True, True, False, False] [False, False]) {hole = Just (0, 0)},
    (plain (0, 2) [True, True, False, False] [False, False]) {hole = Just (1, 0)},
    (plain (0, 2) [True, True, False, False] [False, False]) {hole = Just (0, 3)},
    (plain (0, 2) [True, False, False] [False, False]) {pool = [[(0, 1)]]},
    (plain (0, 2) [True, False, False] [False, False]) {pool = [[(0, 1)]], withdrawn = [0]},
    (plain (0, 2) [True, False, False] [False, False]) {pool = [[(0, 0)], [(0, 0), (1, 0)]]}
  ]
  where
    plain gaps a b = Case {gaps, chains = (a, b), hole = Nothing, pool = [], withdrawn = []}

-- | The fleet tip of the spec.
tip :: B.ByteString
tip = "the tip"

-- | Write the entry and the pool of a case, then read the key both ways.
agree :: Redis.Connection -> FleetKeys -> Case -> IO (Cached Outline)
agree conn keys c = do
  cleared <- newCleared
  void (Redis.runRedis conn (Redis.set keys.tip tip))
  let (igap, gap) = c.gaps
      x = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 3))), deriv = DeriveNormal}
      rows =
        [ (m, fromIntegral n, u)
        | (m, f) <- [(0, fst c.chains), (1, snd c.chains)],
          (n, u) <- zip [0 :: Int ..] f,
          c.hole /= Just (m, n)
        ]
      addition (m, n, u) =
        let a = addressOf m n
            t = encode (1000 * fromIntegral m + n :: Word32) <> B.replicate 28 0
         in X.Addition
              { address = encode a,
                path = B.singleton m <> encode n,
                balance = if u then encode (usedBalance a) else "",
                txs = [(t, place n) | u],
                outs = [(t <> encode (0 :: Word32), place n, "700", "script") | u]
              }
  unless (null rows) $ do
    built <- transact conn 5 (X.build (X.cacheKeys keys.prefix) tip (xpubId x) (0, 0) 1 unlimited (X.changeStamp 0) (map addition rows))
    built `shouldBe` Just X.StepAdded
  -- each transaction of the pool pays the addresses that it touches, and
  -- spends the output in the chain of the first of them that has one that
  -- no transaction before it spends, so that pages leave it out
  let chainOut m n = encode (1000 * fromIntegral m + n :: Word32) <> B.replicate 28 0 <> encode (0 :: Word32)
  foldM_
    ( \spent (i, touched) -> do
        let t = encode (9000 + i) <> B.replicate 28 1
            as = nub [encode (addressOf m n) | (m, n) <- touched]
            spends =
              take
                1
                [ (encode (addressOf m n), chainOut m n)
                | (m, n) <- touched,
                  (m, n, True) `elem` rows,
                  chainOut m n `notElem` spent
                ]
            tx =
              PoolTx
                { txid = t,
                  time = 100 + fromIntegral i,
                  inputs = map snd spends,
                  body = "body",
                  entries =
                    map PoolTouches as
                      <> [PoolPays a (t <> encode j) 500 "script" | (j, a) <- zip [0 :: Word32 ..] as]
                      <> [PoolSpends a o 700 | (a, o) <- spends]
                }
        keeperPut conn keys 32 tx `shouldReturn` True
        return (map snd spends <> spent)
    )
    []
    (zip [0 :: Word32 ..] c.pool)
  forM_ c.withdrawn $ \i -> keeperWithdraw conn keys 32 [encode (9000 + fromIntegral i :: Word32) <> B.replicate 28 1]
  pin <- newPin tip
  whole <- cachedEntry conn keys cleared pin igap gap False x
  outline <- cachedOutline conn keys cleared pin igap gap False x
  outline `shouldBe` fmap (.outline) whole
  -- what window says of the same addresses, each used if the chain or a
  -- transaction that stayed in the pool has it
  let live = [t | (i, t) <- zip [0 ..] c.pool, i `notElem` c.withdrawn]
      usedNow (m, n, u) = (m, n, u || (m, n) `elem` concat live)
      balanceOf (m, n, u) = (fromIntegral m, n, if u then usedBalance (addressOf m n) else zeroBalance (addressOf m n))
      -- an entry with no address is none
      expected = if null rows then Nothing else window igap gap (map (balanceOf . usedNow) rows)
      held m = length [() | (m', _, _) <- rows, m' == m]
      scanned bals m = length [() | XPubBal {path = m' : _} <- bals, m' == fromIntegral m]
      short bals = any (\m -> held m - scanned bals m < fromIntegral gap `div` 2) [0, 1 :: Word8]
      seen = (\e -> (map (.path) e.balances, e.outline.sizes, e.outline.short, e.outline.had)) <$> whole
      had bals = any (\b -> b.balance.txs > 0) bals
  seen `shouldBe` maybe Miss (\bals -> Hit (map (.path) bals, (held 0, held 1), short bals, had bals)) expected
  case whole of
    Hit e -> do
      let paths = Map.fromList [(b.balance.address, b.path) | b <- e.balances]
      cachedUnspents conn keys cleared pin x e.outline.sizes Top def >>= \case
        Hit (v, us) -> do
          v `shouldBe` e.outline.version
          -- each the path that the balances give its address, which a
          -- page found there before
          Just (map (.path) us) `shouldBe` traverse (\u -> u.unspent.address >>= (`Map.lookup` paths)) us
        other -> expectationFailure ("No page of unspent outputs: " <> show (() <$ other))
      slices (cachedTxs conn keys cleared pin x e.outline.sizes Top)
      slices (cachedUnspents conn keys cleared pin x e.outline.sizes Top)
    _ -> return ()
  return outline
  where
    place n = fromIntegral (score BlockRef {height = 10 + n, position = 0})

-- | Each page of a list, from every place and of one to three items, is
-- the slice of the whole list that it names: the script skips the part of
-- the chain that it can, and the store the rest.
slices :: (Eq a, Show a) => (Limits -> IO (Cached (B.ByteString, [a]))) -> IO ()
slices page =
  page def >>= \case
    Hit (_, whole) ->
      forM_ [(o, l) | o <- [0 .. length whole + 1], l <- [1 .. 3]] $ \(o, l) ->
        (fmap snd <$> page def {offset = fromIntegral o, limit = fromIntegral l})
          `shouldReturn` Hit (take l (drop o whole))
    other -> expectationFailure ("No whole list: " <> show (() <$ other))

-- | The balance in the chain of a used address.
usedBalance :: Address -> Balance
usedBalance a = Balance {address = a, confirmed = 700, unconfirmed = 0, utxo = 1, txs = 1, received = 700}

-- | An address of the key, by its chain and its number there.
addressOf :: Word8 -> Word32 -> Address
addressOf m n = PubKeyAddress (addressHash (encode (C.pack "a", m, n)))

-- | A bound of the cache of no account here.
unlimited :: Integer
unlimited = 2 ^ (62 :: Int)
