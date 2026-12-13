-- | What the pool should hold for each address and each category of
-- tokens, worked out from the transactions that it has: the oracle of the
-- tests of the reads of the pool in "Haskoin.Store.Fleet.RedisSpec".
--
-- The pool in Redis keeps these sums up to date as transactions come and
-- go, a few commands for each entry, so that a balance is one read. Here
-- they are worked out again from scratch, with plain maps: they depend on
-- which transactions are in the pool and on nothing else, so a test can
-- compare the two after any step.
module Haskoin.Store.Fleet.PoolSums
  ( -- * What the pool holds for each address
    Entry (..),
    AddressPool (..),
    Totals (..),
    addresses,
    totals,

    -- * What the pool holds for tokens
    TokenOut (..),
    TokenTotals (..),
    CategoryPool (..),
    tokenTotals,
    categories,
  )
where

import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Word (Word64)

-- | What a transaction does at an address, for addresses of type @a@, and
-- to tokens of categories of type @c@, which a store works out from the
-- transaction alone and gives to the pool with it
-- (@poolTx@ of "Haskoin.Store.Fleet.Member").
data Entry a o c
  = -- | it spends from the address or pays to it
    Touches !a
  | -- | it spends this output of the address, of this amount
    Spends !a !o !Word64
  | -- | it pays this output to the address, with this amount
    Pays !a !o !Word64
  | -- | it makes an output that holds tokens (CashTokens)
    Makes !(TokenOut a o c)
  | -- | it uses up an output that holds tokens
    Uses !(TokenOut a o c)
  deriving (Eq, Show)

-- | An output that holds tokens.
data TokenOut a o c = TokenOut
  { -- | its address, if it has one
    owner :: !(Maybe a),
    output :: !o,
    category :: !c,
    -- | fungible tokens
    amount :: !Word64,
    -- | whether it holds a non-fungible token
    nft :: !Bool
  }
  deriving (Eq, Show)

-- | What the pool holds for an address: the union of the entries of its
-- transactions at that address, in the order in which queries list them.
data AddressPool t o = AddressPool
  { -- | the transactions that touch it with the time each entered a
    -- mempool, newest first, and in the order of their ids within a time
    txs :: ![(Word64, t)],
    -- | the outputs paid to it, in the same order, with their amounts
    paid :: ![(Word64, o, Word64)],
    -- | the outputs of it that are spent, with their amounts
    spent :: !(Map o Word64)
  }
  deriving (Eq, Show)

-- | The sums that the pool keeps for an address, so that a balance does
-- not take reading its entries: the summary of
-- 'Haskoin.Store.Database.Types.MemSummary'.
data Totals = Totals
  { txs :: !Word64,
    paid :: !Word64,
    paidCount :: !Word64,
    spent :: !Word64,
    spentCount :: !Word64,
    -- | amount of the outputs that the pool both pays and spends
    both :: !Word64,
    bothCount :: !Word64
  }
  deriving (Eq, Show)

-- | What a pool holds for each address, given its transactions, each with
-- the time it entered a mempool and its entries.
addresses :: (Ord a, Ord t, Ord o) => [(t, Word64, [Entry a o c])] -> Map a (AddressPool t o)
addresses members = Map.map ordered (Map.fromListWith merge (concatMap single members))
  where
    single (t, time, entries) = mapMaybe (one t time) entries
    one t time = \case
      Touches a -> Just (a, AddressPool [(time, t)] [] Map.empty)
      Spends a o v -> Just (a, AddressPool [] [] (Map.singleton o v))
      Pays a o v -> Just (a, AddressPool [] [(time, o, v)] Map.empty)
      _ -> Nothing
    merge x y = AddressPool (x.txs <> y.txs) (x.paid <> y.paid) (Map.union x.spent y.spent)
    ordered p =
      AddressPool
        (Map.elems (Map.fromList [((Down time, t), (time, t)) | (time, t) <- p.txs]))
        (Map.elems (Map.fromList [((Down time, o), (time, o, v)) | (time, o, v) <- p.paid]))
        p.spent

-- | The sums of what a pool holds for an address.
totals :: (Ord o) => AddressPool t o -> Totals
totals p =
  Totals
    { txs = fromIntegral (length p.txs),
      paid = sum [v | (_, _, v) <- p.paid],
      paidCount = fromIntegral (length p.paid),
      spent = sum (Map.elems p.spent),
      spentCount = fromIntegral (Map.size p.spent),
      both = sum inside,
      bothCount = fromIntegral (length inside)
    }
  where
    inside = [v | (_, o, v) <- p.paid, Map.member o p.spent]

-- | The sums that the pool keeps for the tokens of a category at an
-- address: what 'Haskoin.Store.Database.Types.PoolTokens' reads.
data TokenTotals = TokenTotals
  { txs :: !Word64,
    -- | fungible tokens, non-fungible tokens and number of the outputs that
    -- the pool makes and does not use up
    free :: !Word64,
    freeNfts :: !Word64,
    freeOutputs :: !Word64,
    -- | the same of the outputs that the pool uses up and does not make
    spent :: !Word64,
    spentNfts :: !Word64,
    spentOutputs :: !Word64,
    -- | fungible tokens of every output that the pool makes
    received :: !Word64
  }
  deriving (Eq, Show)

-- | What the pool holds for a category of tokens.
data CategoryPool t o = CategoryPool
  { -- | the transactions that move it, newest first, and in the order of
    -- their ids within a time
    txs :: ![(Word64, t)],
    -- | the outputs that hold it and that the pool makes, in the same order
    outs :: ![(Word64, o)],
    -- | how many of those the pool does not use up
    free :: !Word64,
    -- | how many outputs that hold it the pool uses up and does not make
    spent :: !Word64
  }
  deriving (Eq, Show)

-- | The sums of what a pool does to each category at each address, given
-- which transaction made an output and the pool's transactions with their
-- times and entries. Only the outputs with an address count. A
-- transaction moves the tokens of a category at an address when it makes
-- or uses up an output of the address that holds some.
tokenTotals :: (Ord a, Ord t, Ord o, Ord c) => (o -> t) -> [(t, Word64, [Entry a o c])] -> Map (c, a) TokenTotals
tokenTotals maker members = Map.fromListWith plus (moved <> concatMap sums made <> concatMap sums' used)
  where
    ids = Set.fromList [t | (t, _, _) <- members]
    made = [k | (_, _, es) <- members, Makes k <- es]
    used = [k | (_, _, es) <- members, Uses k <- es]
    usedUp = Set.fromList (map (.output) used)
    -- in the order of the fields: txs, the three that are free, the three
    -- that are spent, received
    nfts k = if k.nft then 1 else 0
    moved =
      [ ((c, a), TokenTotals 1 0 0 0 0 0 0 0)
      | (_, _, es) <- members,
        (c, a) <- Set.toList (Set.fromList [(k.category, a) | e <- es, Just k <- [token e], Just a <- [k.owner]])
      ]
    sums k = case k.owner of
      Nothing -> []
      Just a
        | Set.member k.output usedUp -> [((k.category, a), TokenTotals 0 0 0 0 0 0 0 k.amount)]
        | otherwise ->
            [((k.category, a), TokenTotals 0 k.amount (nfts k) 1 0 0 0 k.amount)]
    sums' k = case k.owner of
      Just a
        | not (Set.member (maker k.output) ids) ->
            [((k.category, a), TokenTotals 0 0 0 0 k.amount (nfts k) 1 0)]
      _ -> []
    plus x y =
      TokenTotals
        { txs = x.txs + y.txs,
          free = x.free + y.free,
          freeNfts = x.freeNfts + y.freeNfts,
          freeOutputs = x.freeOutputs + y.freeOutputs,
          spent = x.spent + y.spent,
          spentNfts = x.spentNfts + y.spentNfts,
          spentOutputs = x.spentOutputs + y.spentOutputs,
          -- stops at 2^64 - 1, as the store's sum does
          received = fromInteger (min (toInteger x.received + toInteger y.received) (toInteger (maxBound :: Word64)))
        }

-- | What the pool holds for each category, given which transaction made an
-- output and the pool's transactions with their times and entries.
categories :: (Ord t, Ord o, Ord c) => (o -> t) -> [(t, Word64, [Entry a o c])] -> Map c (CategoryPool t o)
categories maker members = Map.map ordered (Map.fromListWith merge (concatMap single members))
  where
    ids = Set.fromList [t | (t, _, _) <- members]
    usedUp = Set.fromList [k.output | (_, _, es) <- members, Uses k <- es]
    single (t, time, es) =
      [(c, CategoryPool [(time, t)] [] 0 0) | c <- Set.toList (Set.fromList [k.category | Just k <- map token es])]
        <> [ (k.category, CategoryPool [] [(time, k.output)] (if Set.member k.output usedUp then 0 else 1) 0)
           | Makes k <- es
           ]
        <> [(k.category, CategoryPool [] [] 0 1) | Uses k <- es, not (Set.member (maker k.output) ids)]
    merge x y = CategoryPool (x.txs <> y.txs) (x.outs <> y.outs) (x.free + y.free) (x.spent + y.spent)
    ordered p =
      p
        { txs = Map.elems (Map.fromList [((Down time, t), (time, t)) | (time, t) <- p.txs]),
          outs = Map.elems (Map.fromList [((Down time, o), (time, o)) | (time, o) <- p.outs])
        }

-- | The output that holds tokens of an entry, if it is one.
token :: Entry a o c -> Maybe (TokenOut a o c)
token = \case
  Makes k -> Just k
  Uses k -> Just k
  _ -> Nothing
