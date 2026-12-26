-- | The unspent outputs and the transactions of several addresses, of the
-- chain and the pool ("Haskoin.Store.Database.Query.Pooled"): read in hand
-- they are those that the join of the addresses streams, in the same order
-- and in the same pages, and those that the blocks and the pool say, worked
-- out plainly. The chain is made up, imported into a folder, and pays 24
-- addresses, enough for the threads that read lists to share them; the
-- pool is made up too, and spends some of the outputs of the chain.
module Haskoin.Store.Database.JoinSpec (spec) where

import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.List (nub, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Word (Word64, Word8)
import Haskoin
  ( Address,
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    btcRegTest,
    finalSequence,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockNode (genesisNode)
import Haskoin.Store.Bootstrap.EqualSpec (chainPaying)
import Haskoin.Store.Common (PagesOf (..), RefPages (..))
import Haskoin.Store.Data (BlockRef (..), TxRef (..), Unspent (..))
import Haskoin.Store.Database.ChainSpec (heightBytes, importPlain, withStore)
import Haskoin.Store.Database.Folder (storeOptions)
import Haskoin.Store.Database.Logic qualified as L
import Haskoin.Store.Database.PlainChain
import Haskoin.Store.Database.Query.Pooled
import Haskoin.Store.Database.Reader (DatabaseReader, withFixed)
import Haskoin.Store.Database.RefPage (refPageList)
import Haskoin.Store.Database.Types (Entry (..))
import Haskoin.Store.Samples (withSamples)
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "The outputs and the transactions of several addresses" $ do
  it "are the same in hand and through the join, as the blocks and the pool say" $
    property . withSamples 10 . forAll paying $ \blocks -> forAll question $ \q ->
      ioProperty (sameJoins blocks q)
  it "are the same past output 255 of a transaction, with a page that ends at its last output" $ do
    let pages =
          [ Page {members, start, skip, most, size}
          | members <- [[0], [0, 24], [0 .. 2], [0 .. 24]],
            start <- [AtTop, AtTx 3, AtTx 2],
            (skip, most) <- [(0, 0), (0, 1), (1, 3), (0, 300), (299, 0), (299, 2), (300, 0), (301, 5)],
            size <- [100, 300, 301]
          ]
        inPool = PoolTx {time = 1, pays = [0, 1, 0], spends = [0, 256]}
    sequence_
      [ sameJoins wide Question {pool, heads = replicate 25 (Just 1), pages} >>= holds
      | pool <- [[], [inPool]]
      ]
  it "are arrays where the pool has none of them, up to the bound" $
    withChain wide $ \r known -> do
      let loose = Question {pool = [], heads = repeat Nothing, pages = []}
          parts = concatMap (refParts loose known) (take 3 addresses)
          rows = sum [length es | a <- take 3 addresses, Just es <- [Map.lookup a known.entries]]
          arrays = \case
            RefArrays _ -> True
            RefLists _ -> False
          inArrays bound = arrays <$> refPagesOf r bound FromTop 0 0 100 parts []
      mapM inArrays [rows, rows - 1] `shouldReturn` [True, False]
  it "are read in hand if they are no more than the bound, nor many more than the join reads" $ do
    let address = addresses !! 0
        member chain newest = CoinPart {address, origin = Loose, made = [], spentByPool = [], chain, newest}
        ten = replicate 10 (member (Just 100) (Just 7))
    -- all of them
    [inHand bound Nothing ten | bound <- [1000, 999]] `shouldBe` [True, False]
    -- a page: the first rows of each member and twice the page, or the page
    let open n = replicate 10 (member (Just n) Nothing)
    [inHand 1000 (Just 20) (open n) | n <- [8, 9]] `shouldBe` [True, False]
    [inHand bound (Just 20) (open 8) | bound <- [80, 79]] `shouldBe` [True, False]
    [inHand 1000 (Just 500) [member (Just n) (Just 7)] | n <- [900, 100]] `shouldBe` [True, True]
    -- a page of fewer items than members that the join can leave closed
    [inHand 1000 (Just want) (replicate 10 (member (Just 5) (Just 7))) | want <- [10, 9]] `shouldBe` [True, False]
    inHand 1000 (Just 9) (open 5) `shouldBe` True
    -- a member with nothing in the chain, and one that may have any number
    [inHand 0 Nothing [member chain (Just 7)] | chain <- [Just 0, Nothing]] `shouldBe` [True, False]
  where
    holds p =
      quickCheckWithResult stdArgs {maxSuccess = 1, chatty = False} p >>= \case
        Success {} -> return ()
        failure -> expectationFailure (output failure)

-------------------------------------------------------------------------------
-- What is asked
-------------------------------------------------------------------------------

-- | A pool, what a page of each address has of its history, and pages.
data Question = Question
  { pool :: [PoolTx],
    -- | how many of the newest transactions of each address are at hand:
    -- nothing for one with no page
    heads :: [Maybe Int],
    pages :: [Page]
  }
  deriving (Show)

-- | A transaction of the pool: when it entered, the addresses that its
-- outputs pay, and the unspent outputs of the chain that it spends, all by
-- their numbers.
data PoolTx = PoolTx {time :: Word64, pays :: [Int], spends :: [Int]}
  deriving (Show)

-- | A page of some addresses, by their numbers.
data Page = Page {members :: [Int], start :: Start, skip :: Int, most :: Int, size :: Int}
  deriving (Show)

-- | Where a page starts: at the newest, or at a transaction of the pool or
-- of the chain, by its number, if there is any.
data Start = AtTop | AtPool Int | AtTx Int
  deriving (Show)

question :: Gen Question
question = do
  count <- choose (0, 6)
  -- the first outputs of the chain by number are the newest of one address
  pool <- vectorOf count (PoolTx <$> choose (1, 3) <*> several 5 24 <*> oneof [several 4 10, several 4 1000])
  heads <- vectorOf 25 (oneof [pure Nothing, Just <$> choose (1, 6)])
  pages <-
    vectorOf 40 $
      Page
        <$> elements [[0], [0, 1], [0, 24], [0 .. 24], [0 .. 24]]
        <*> oneof [pure AtTop, AtPool <$> choose (0, 5), AtTx <$> choose (0, 1000)]
        <*> oneof [pure 0, choose (1, 4), choose (0, 40)]
        <*> oneof [pure 0, choose (1, 4), choose (1, 40)]
        <*> choose (1, 30)
  return Question {pool, heads, pages}
  where
    several most top = choose (0, most) >>= \n -> vectorOf n (choose (0, top))

-- | The addresses, and the scripts that pay them. The chain never pays the
-- last one, so a page of it and another has the history of the other alone.
addresses :: [Address 'BtcRegTest]
addresses = either error id . scriptToAddressBS <$> scripts

scripts :: [ByteString]
scripts = [payTo n | n <- [1 .. 25]]

payTo :: Word8 -> ByteString
payTo n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"

-- | A chain with several transactions in each block, of up to 40 outputs.
paying :: Gen [[Tx 'BtcRegTest]]
paying = do
  count <- choose (3, 10)
  chainPaying count 40 (payTo 1) (init scripts)

-- | A chain with a transaction of 300 outputs, to three addresses in turn.
wide :: [[Tx 'BtcRegTest]]
wide = [[coinbase 1], [coinbase 2, many]]
  where
    coinbase :: Int -> Tx 'BtcRegTest
    coinbase h =
      Tx
        1
        [TxIn nullOutPoint (heightBytes h <> "\x00") finalSequence]
        [TxOut (Satoshi 5000000000) (payTo 99)]
        []
        (LockTime 0)
    many =
      Tx
        2
        [TxIn (OutPoint (txHash (coinbase 1)) 0) "" finalSequence]
        [TxOut (Satoshi 1000) (payTo (1 + fromIntegral (i `mod` 3))) | i <- [0 .. 299 :: Int]]
        []
        (LockTime 0)

-- | A chain worked out plainly, with the unspent outputs and the history of
-- each address.
data Known = Known
  { plain :: PlainChain 'BtcRegTest,
    coins :: Map (Address 'BtcRegTest) [PlainOutput 'BtcRegTest],
    entries :: Map (Address 'BtcRegTest) [Entry]
  }

-- | Run an action with a view of a chain imported into a folder.
withChain :: [[Tx 'BtcRegTest]] -> (DatabaseReader 'BtcRegTest -> Known -> IO a) -> IO a
withChain txss action =
  withPlainChain btcRegTest (chainFrom 600 (genesisNode btcRegTest) txss) $ \files plain ->
    withStore storeOptions btcRegTest files $ \_ live -> do
      L.initBest live >>= either (fail . show) return
      mapM_ (importPlain live) (drop 1 plain.blocks)
      withFixed live $ \r -> action r Known {plain, coins = coinsOf plain, entries = histories plain}

-------------------------------------------------------------------------------
-- What it is of each address
-------------------------------------------------------------------------------

-- | The id of a transaction of the pool, by its number.
poolId :: Int -> TxHash
poolId k = txHash (Tx (fromIntegral k) [] [] [] (LockTime 0))

-- | The unspent outputs of the chain that a transaction of the pool spends.
spentOf :: Known -> PoolTx -> [PlainOutput 'BtcRegTest]
spentOf known t = case concat (Map.elems known.coins) of
  [] -> []
  coins -> [coins !! (i `mod` length coins) | i <- nub (map (`mod` length coins) t.spends)]

-- | An address of the join of unspent outputs.
coinPartOf :: Question -> Known -> Int -> CoinPart 'BtcRegTest
coinPartOf q known i =
  CoinPart
    { address = a,
      origin = OfKey 0 0 (fromIntegral i),
      made =
        sortOn
          (Down . order)
          [ Unspent
              { block = MemRef t.time,
                outpoint = OutPoint (poolId k) index,
                value = Satoshi 7,
                script,
                address = Just a
              }
          | (k, t) <- zip [0 ..] q.pool,
            (index, i') <- zip [0 ..] t.pays,
            i' == i
          ],
      spentByPool = nub [o.point | t <- q.pool, o <- spentOf known t, o.address == Just a],
      chain = Just (fromIntegral (length (chainCoins known a))),
      newest = (q.heads !! i) *> (fmap (.number) . listToMaybe =<< Map.lookup a known.entries)
    }
  where
    a = addresses !! i
    script = scripts !! i

unspentOf :: PlainOutput n -> Unspent n
unspentOf o =
  Unspent {block = o.made, outpoint = o.point, value = Satoshi o.value, script = o.script, address = o.address}

chainCoins :: Known -> Address 'BtcRegTest -> [PlainOutput 'BtcRegTest]
chainCoins known a = Map.findWithDefault [] a known.coins

-- | An address of the join of transactions: one member for the pool and one
-- for its page, as an address of a key has, or one for both if it has no
-- page.
refParts :: Question -> Known -> Address 'BtcRegTest -> [Part 'BtcRegTest]
refParts q known a = case headAt of
  Nothing -> [part (postedAt q known a) NoHead]
  Just n -> [part (postedAt q known a) (Head 0 []), part [] (Head (fromIntegral (length entries)) (take n entries))]
  where
    headAt = listToMaybe [n | (b, Just n) <- zip addresses q.heads, b == a]
    entries = Map.findWithDefault [] a known.entries
    part posted history = Part {address = a, origin = Loose, posted, older = Nothing, history}

-- | What the pool does at an address, newest first.
postedAt :: Question -> Known -> Address 'BtcRegTest -> [Posted]
postedAt q known a =
  sortOn
    (\p -> Down (p.time, Down p.txid))
    [ Posted {time = t.time, txid = poolId k, paid = 7 * fromIntegral (length paid), spent = sum (map (.value) spent)}
    | (k, t) <- zip [0 ..] q.pool,
      let paid = [() | i <- t.pays, addresses !! i == a]
          spent = [o | o <- spentOf known t, o.address == Just a],
      not (null paid && null spent)
    ]

-- | The order of unspent outputs, the greatest first: the newest place,
-- and the bytes of the outpoint, the least first.
order :: Unspent n -> (BlockRef, Down ByteString)
order u = (u.block, Down (encode u.outpoint))

-------------------------------------------------------------------------------
-- The pages
-------------------------------------------------------------------------------

sameJoins :: [[Tx 'BtcRegTest]] -> Question -> IO Property
sameJoins txss q = withChain txss $ \r known ->
  conjoin <$> forM q.pages (\page -> counterexample (show page) <$> both r known page)
  where
    both r known page = (.&&.) <$> sameCoins r known q page <*> sameRefs r known q page

-- | The unspent outputs of a page of several addresses, for bounds on both
-- sides of the number of their rows: at none of them the join gives them.
sameCoins :: DatabaseReader 'BtcRegTest -> Known -> Question -> Page -> IO Property
sameCoins r known q page = do
  lists <- forM bounds $ \bound -> coinsPast r bound from page.skip page.most parts
  paged <- forM bounds $ \bound -> coinPagesOf r bound from page.skip page.most page.size parts (,) >>= inPages
  return $
    conjoin
      [ same "sides of the bound" [rows == 0, rows <= 1, True] [inHand bound Nothing parts | bound <- [0, 1, rows]],
        same "unspent outputs" (map (const expected) bounds) lists,
        samePages "pages of unspent outputs" page expected paged
      ]
  where
    parts = map (coinPartOf q known) page.members
    rows = sum [length (chainCoins known p.address) | p <- parts]
    bounds = boundsOf rows
    from = case page.start of
      AtPool k | Just (time, txid) <- poolPlace q k -> InMempool time txid
      AtTx n -> InChain (chainTx known n).place
      _ -> Top
    startsHere u = case from of
      Top -> True
      InMempool t h -> order u <= (MemRef t, Down (encode (OutPoint h 0)))
      InChain place -> u.block <= place
    expected =
      cut page . sortOn (Down . order . snd) . filter (startsHere . snd) $
        concat
          [ map (p.origin,) p.made
              <> [ (p.origin, unspentOf o)
                 | o <- chainCoins known p.address,
                   o.point `notElem` p.spentByPool
                 ]
          | p <- parts
          ]

-- | The transactions of a page of several addresses, as 'sameCoins'.
sameRefs :: DatabaseReader 'BtcRegTest -> Known -> Question -> Page -> IO Property
sameRefs r known q page = do
  lists <- forM bounds $ \bound -> refsPast r bound from page.skip page.most parts []
  paged <- forM bounds $ \bound ->
    refPagesOf r bound from page.skip page.most page.size parts [] >>= \case
      RefLists pages -> inPages pages
      RefArrays (Pages first more) -> inPages (Pages (refPageList first) (map (fmap (fmap refPageList)) more))
  -- the newest postings of the pool in hand, the others read as the join
  -- comes to them
  split <- forM [(n, b) | n <- [0, 1, 2], b <- bounds] $ \(n, bound) ->
    refsPast r bound from page.skip page.most (map (inHandOnly n return) parts) []
  -- a page from the newest comes to none past two more than it passes over
  -- and shows
  short <- case from of
    FromTop | page.most > 0 -> forM bounds $ \bound ->
      refsPast r bound from page.skip page.most (map (inHandOnly (page.skip + page.most + 2) unread) parts) []
    _ -> return []
  return $
    conjoin
      [ same "transactions" (map (const expected) bounds) lists,
        same "transactions with postings left out" (map (const expected) split) split,
        same "transactions of a page with its postings" (map (const expected) short) short,
        samePages "pages of transactions" page expected paged
      ]
  where
    -- a member with so many of its postings, and what gives the others
    inHandOnly n rest p = case splitAt n p.posted of
      (_, []) -> p
      (ps, others) -> p {posted = ps, older = Just (rest others)}
    unread _ = fail "A page read postings that it does not need"
    asked = map (addresses !!) page.members
    parts = concatMap (refParts q known) asked
    numbers = concat [map (.number) (Map.findWithDefault [] a known.entries) | a <- asked]
    bounds = boundsOf (length numbers)
    from = case page.start of
      AtPool k | Just (time, txid) <- poolPlace q k -> FromPool time txid
      AtTx n -> FromNumber (chainTx known n).number
      _ -> FromTop
    pooled = [(p.time, Down p.txid) | a <- asked, p <- postedAt q known a]
    expected =
      cut page $
        [ TxRef {block = MemRef t, txid = h}
        | (t, Down h) <- Set.toDescList (Set.fromList pooled),
          case from of
            FromTop -> True
            FromPool t' h' -> (t, Down h) <= (t', Down h')
            FromNumber _ -> False
        ]
          <> [ TxRef {block = tx.place, txid = tx.txid}
             | n <- Set.toDescList (Set.fromList numbers),
               case from of
                 FromNumber s -> n <= s
                 _ -> True,
               let tx = known.plain.txs !! fromIntegral n
             ]

-- | When a transaction of the pool entered, and its id, by any number.
poolPlace :: Question -> Int -> Maybe (Word64, TxHash)
poolPlace q k = listToMaybe (drop (k `mod` max 1 (length q.pool)) (zip (map (.time) q.pool) (map poolId [0 ..])))

-- | Bounds on both sides of a number of rows, and none first, where
-- nothing with a row is in hand.
boundsOf :: Int -> [Int]
boundsOf rows = [0, max 0 (rows - 1), rows, maxBound]

-- | A transaction of the chain, by any number.
chainTx :: Known -> Int -> PlainTx 'BtcRegTest
chainTx known n = known.plain.txs !! (n `mod` length known.plain.txs)

-- | The items of a page.
cut :: Page -> [a] -> [a]
cut page = (if page.most == 0 then id else take page.most) . drop page.skip

-- | Pages as they are read, and whether the first is all.
inPages :: PagesOf [a] -> IO (Bool, [[a]])
inPages (Pages first more) = (null more,) . (first :) <$> go more
  where
    go [] = return []
    go (next : rest) = next >>= maybe (return []) (\p -> (p :) <$> go rest)

-- | The pages of all bounds are those of the join, the items in pages of
-- the size asked for, and at most 100 in the first one.
samePages :: (Eq a, Show a) => String -> Page -> [a] -> [(Bool, [[a]])] -> Property
samePages what page expected paged =
  conjoin
    [ same (what <> ", as the join gives them") (map (const (take 1 paged)) paged) (map pure paged),
      same what [chunked (min 100 page.size) expected] (take 1 (map snd paged))
    ]
  where
    chunked size xs = case splitAt size xs of
      (first, []) -> [first]
      (first, rest) -> first : chunked page.size rest

same :: (Eq a, Show a) => String -> a -> a -> Property
same what expected found =
  counterexample (what <> ": " <> show found <> "\nnot as expected: " <> show expected) (expected == found)
