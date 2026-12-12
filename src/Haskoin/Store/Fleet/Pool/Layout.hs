{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Fleet.Pool.Layout
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- How the shared mempool lies in Redis, byte by byte, and the one rule of
-- what a reader sees of it: pure functions, shared by the keeper that
-- writes ("Haskoin.Store.Fleet.Pool.Write"), the stores that read
-- (@read.lua@ and "Haskoin.Store.Fleet.Member"), and the tests.
--
-- = Records in, sums at read time
--
-- The pool keeps no sums and no counters. For each transaction it keeps
-- its record, written once, and one short line for each address and each
-- category of tokens that the transaction touches: a /posting/, which says
-- what the transaction does there. A balance is the fold of the postings
-- of an address ('summarise'), worked out when it is asked. Until 3.0.0
-- the pool kept a sum for each address and each category, and the lists
-- of every cached extended key, up to date at each change: a transaction
-- cost thirty writes or more, the keeper's import of a mempool of a
-- hundred thousand took seconds, and every change of the pool rewrote the
-- entries of the keys that it touched.
--
-- = Versions, and nothing overwritten between two blocks
--
-- Each write of the keeper takes the next number of a counter, the
-- /version/ (@pool:ver@). Between two blocks nothing is overwritten or
-- deleted: a transaction that enters is born at a version, one that
-- leaves dies at one, and its record and postings stay. What happens to a
-- transaction is its /life/ ('Life'): the versions at which it was born
-- and died, in turn. A reader names a version and sees the pool as it was
-- then ('alive'), so two reads of one request see one state of the pool,
-- whatever the keeper wrote between them. What died is removed for good
-- only when no reader can ask for a version at which it was alive
-- ("Haskoin.Store.Fleet.Pool.Write", the clean-up).
--
-- A posting carries no version: the life of its transaction says whether
-- it is seen. So a transaction that leaves and comes back before the
-- clean-up writes the same postings again, which are the same members of
-- the sorted sets, and is never listed twice.
--
-- = Folds kept once for each change
--
-- A fold of an address or a category with thousands of postings, as an
-- exchange's, takes about 20 ms: each posting is read, with the life of
-- its transaction. But what the pool has there changes only when a
-- transaction that touches it is born or dies. A batch that readers see at
-- once writes the version at which that last happened, in the same step
-- (@pool:changed@, 'changedFields'); a batch ahead of the readers writes
-- nothing there, as what it kills is seen only from the start of the next
-- tip, at its version (@pool:tips@). So the fold is the same at every
-- version of one tip from the last change on, and the first reader that
-- folds it keeps it in Redis under the two versions (@pool:memo@), and the
-- others of the same tip read it there ('memoAbove'). A memo is right for
-- as long as its versions are those of a reader, and is never used after:
-- nothing has to take it back. It is the one key of the pool that the
-- readers write. Marking the deaths of a move would read back the records
-- of every transaction of a block, bodies included; a fold for each block
-- costs nothing to speak of.
module Haskoin.Store.Fleet.Pool.Layout
  ( -- * Keys
    Names (..),
    poolNames,
    poolLua,
    readableTips,
    memoAbove,
    memoFolds,

    -- * Lives
    Version,
    Life,
    alive,
    lifeText,
    readLife,
    lifeEnd,

    -- * Records
    record,
    readRecord,

    -- * Postings
    Posting (..),
    addressPostings,
    categoryPostings,
    addressPrefix,
    readAddressPosting,
    readCategoryPosting,
    spentMember,
    readSpentMember,
    touchedBy,
    changedFields,
    categoriesOf,

    -- * Folds
    summarise,
    paidOutputs,
    tokenTotals,
    categoryTotals,
    categoryOutputs,
  )
where

import Control.Monad (replicateM)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder.Extra qualified as BB
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as BL
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Serialize
  ( Get,
    Put,
    execPut,
    getByteString,
    getWord16be,
    getWord32be,
    getWord64be,
    getWord8,
    putByteString,
    putWord16be,
    putWord32be,
    putWord64be,
    putWord8,
    remaining,
    runGet,
    runPut,
  )
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Store.Database.Types (CategorySummary (..), MemSummary (..), PoolTokens (..), addReceived)
import Haskoin.Store.Fleet.Pool.Types

-------------------------------------------------------------------------------
-- Keys
-------------------------------------------------------------------------------

-- | The keys of the pool under the prefix of a fleet. Each is one key: no
-- key is made for an address, a category or a transaction, so the pool is
-- emptied by deleting these, and nothing walks the keys of Redis.
data Names = Names
  { -- | the prefix of the fleet, which the scripts take to name the keys
    prefix :: !ByteString,
    -- | the record of each transaction ('record'), by its id
    tx :: !ByteString,
    -- | the life of each transaction ('Life'), by its id
    life :: !ByteString,
    -- | the postings of every address ('addressPostings'), a sorted set
    -- whose scores are all zero
    addr :: !ByteString,
    -- | the postings of every category of tokens ('categoryPostings')
    cat :: !ByteString,
    -- | which transaction spends each output with which input
    -- ('spentMember'), a sorted set whose scores are all zero
    spent :: !ByteString,
    -- | every transaction by the time at which it entered a mempool
    time :: !ByteString,
    -- | every transaction, ordered by its id, scores all zero
    ids :: !ByteString,
    -- | the addresses with a posting: a set that only grows between two
    -- blocks, and that the clean-up trims. A reader of an extended key asks
    -- it first, for all its addresses at once: one that is not a member
    -- has no posting at any version, and is read no further.
    addrs :: !ByteString,
    -- | each transaction that died, by the version at which it last did:
    -- what the clean-up looks at
    died :: !ByteString,
    -- | the counter of the keeper's writes: each takes the next number
    ver :: !ByteString,
    -- | the version that readers read: the last that the keeper published
    published :: !ByteString,
    -- | the lowest version that a reader may read: what died at or below
    -- it may be gone ("Haskoin.Store.Fleet.Pool.Write".@cleanUp@)
    floor :: !ByteString,
    -- | the version at which each of the last tips began, newest first,
    -- separated by spaces: the floor is the oldest ('readableTips')
    tips :: !ByteString,
    -- | the word of the tenure of the keeper that made the counter: a
    -- Redis that lost its data counts again from one, under another word
    epoch :: !ByteString,
    -- | the version at which what the pool has at each address (field
    -- @a@ and the address) and each category (@c@ and the category) last
    -- changed: written with each birth and death, trimmed by the clean-up
    changed :: !ByteString,
    -- | folds of the postings of an address or a category, each under the
    -- version of its last change, as readers worked them out: the field
    -- is a letter of the fold and the field of 'changed', the value the
    -- version, a space and the fold
    memo :: !ByteString,
    -- | the keeper's tenure, which every write of the pool is fenced by
    tenure :: !ByteString,
    -- | the fleet tip, which a put is fenced by: it is planned at a tip,
    -- and written only if that is still the tip
    -- ("Haskoin.Store.Fleet.Pool.Write".@Fence@)
    tip :: !ByteString,
    -- | the events of the fleet, which the writes that publish append to
    events :: !ByteString
  }

-- | How many tips the states of the pool stay readable for: a request
-- that took the state of a tip may read the pool at its version until
-- this many moves later, and the clean-up takes nothing that was in the
-- pool then. Three, so that a request that began before a move and reads
-- after it is answered from the old block and the old pool whole, and a
-- long answer sent in pieces is cut only after three blocks. The views of
-- the database that go with them are kept longer still (six blocks,
-- @prune@ of "Haskoin.Store.Fleet.Member").
readableTips :: Int
readableTips = 3

-- | How many postings a fold must read for its reader to keep it
-- (@pool:memo@): an address or a category with fewer is folded at each
-- read in a fraction of a millisecond, and keeping its fold would cost a
-- write for nothing.
memoAbove :: Int
memoAbove = 256

-- | The letters of the folds that readers keep (@pool:memo@): of an
-- address, its summary (@s@) and its tokens by category (@t@); of a
-- category, its summary (@c@) and its holders (@h@).
memoFolds :: [ByteString]
memoFolds = ["s", "t", "c", "h"]

-- | What every script that reads the pool begins with (@pool.lua@): its
-- keys, and the one rule of what a reader sees of it, which is 'alive'.
poolLua :: ByteString
poolLua = $(makeRelativeToProject "src/Haskoin/Store/Fleet/lua/pool.lua" >>= embedFile)
{-# NOINLINE poolLua #-}

-- | The keys of the pool under a prefix.
poolNames :: ByteString -> Names
poolNames p =
  Names
    { prefix = p,
      tx = p <> "pool:tx",
      life = p <> "pool:life",
      addr = p <> "pool:addr",
      cat = p <> "pool:cat",
      spent = p <> "pool:spent",
      time = p <> "pool:time",
      ids = p <> "pool:ids",
      addrs = p <> "pool:addrs",
      died = p <> "pool:died",
      ver = p <> "pool:ver",
      published = p <> "pool:published",
      floor = p <> "pool:floor",
      tips = p <> "pool:tips",
      epoch = p <> "pool:epoch",
      changed = p <> "pool:changed",
      memo = p <> "pool:memo",
      tenure = p <> "fleet:tenure",
      tip = p <> "fleet:tip",
      events = p <> "fleet:events"
    }

-------------------------------------------------------------------------------
-- Lives
-------------------------------------------------------------------------------

-- | A number of the counter of the pool's writes (@pool:ver@).
type Version = Integer

-- | What happened to a transaction: the versions at which it was born and
-- died, in turn, oldest first. It is born first, so it is in the pool at a
-- version when an odd number of them are at or below it.
--
-- A life only grows between two blocks: a transaction that leaves and is
-- put again, as one that its node dropped and took back, gets two more
-- versions, and what readers of the older versions see does not change.
-- So the rule of what a reader sees is one function ('alive'), here and in
-- @read.lua@ (@alive@), and nowhere else.
type Life = [Version]

-- | Whether a transaction of this life is in the pool at a version.
alive :: Version -> Life -> Bool
alive v life = odd (length (takeWhile (<= v) life))

-- | A life as Redis keeps it, the field of @pool:life@: its versions in
-- decimal, separated by spaces, which a script reads with no help.
lifeText :: Life -> ByteString
lifeText = C.unwords . map (C.pack . show)

-- | A life from what Redis keeps, or 'Nothing' for what is not one.
readLife :: ByteString -> Maybe Life
readLife = mapM number . C.words
  where
    number w = case C.readInteger w of
      Just (n, rest) | C.null rest, n > 0 -> Just n
      _ -> Nothing

-- | The last thing that happened to a transaction, and when: whether it
-- was born then, and the version. 'Nothing' for a life with nothing.
lifeEnd :: Life -> Maybe (Bool, Version)
lifeEnd life = case reverse life of
  [] -> Nothing
  v : _ -> Just (odd (length life), v)

-------------------------------------------------------------------------------
-- Records
-------------------------------------------------------------------------------

-- | The record of a transaction, the field of @pool:tx@: the time at which
-- it entered a mempool, the outputs that it spends, its body and what it
-- does at addresses and to tokens. Written once: a transaction put again
-- before the clean-up keeps its record, and so its time and its place in
-- every list.
record :: PoolTx -> ByteString
record tx = runPut $ do
  putWord64be tx.time
  putWord32be (fromIntegral (length tx.inputs))
  mapM_ putShort tx.inputs
  putLong tx.body
  putWord32be (fromIntegral (length tx.entries))
  mapM_ putEntry tx.entries

-- | The transaction of a record, given its id.
readRecord :: ByteString -> ByteString -> Either String PoolTx
readRecord txid = runGet $ do
  time <- getWord64be
  inputs <- getWord32be >>= \n -> replicateM (fromIntegral n) getShort
  body <- getLong
  entries <- getWord32be >>= \n -> replicateM (fromIntegral n) getEntry
  return PoolTx {txid, time, inputs, body, entries}

putShort :: ByteString -> Put
putShort s = putWord16be (fromIntegral (B.length s)) >> putByteString s

getShort :: Get ByteString
getShort = getWord16be >>= getByteString . fromIntegral

putLong :: ByteString -> Put
putLong s = putWord32be (fromIntegral (B.length s)) >> putByteString s

getLong :: Get ByteString
getLong = getWord32be >>= getByteString . fromIntegral

putMaybe :: (a -> Put) -> Maybe a -> Put
putMaybe f = maybe (putWord8 0) (\x -> putWord8 1 >> f x)

getMaybe :: Get a -> Get (Maybe a)
getMaybe g = getWord8 >>= \case 0 -> return Nothing; _ -> Just <$> g

putEntry :: PoolEntry -> Put
putEntry = \case
  PoolTouches a -> putWord8 0 >> putShort a
  PoolSpends a o v -> putWord8 1 >> putShort a >> putShort o >> putWord64be v
  PoolPays a o v s -> putWord8 2 >> putShort a >> putShort o >> putWord64be v >> putShort s
  PoolMakes o -> putWord8 3 >> putToken o
  PoolUses o -> putWord8 4 >> putToken o
  where
    putToken o = do
      putMaybe putShort o.address
      putShort o.output
      putShort o.category
      putWord64be o.amount
      putWord8 (if o.nft then 1 else 0)
      putMaybe (\(v, s) -> putWord64be v >> putShort s) o.coins

getEntry :: Get PoolEntry
getEntry =
  getWord8 >>= \case
    0 -> PoolTouches <$> getShort
    1 -> PoolSpends <$> getShort <*> getShort <*> getWord64be
    2 -> PoolPays <$> getShort <*> getShort <*> getWord64be <*> getShort
    3 -> PoolMakes <$> getToken
    4 -> PoolUses <$> getToken
    _ -> fail "Not an entry of the pool"
  where
    getToken = do
      address <- getMaybe getShort
      output <- getShort
      category <- getShort
      amount <- getWord64be
      nft <- (/= 0) <$> getWord8
      coins <- getMaybe ((,) <$> getWord64be <*> getShort)
      return PoolTokenOut {address, output, category, amount, nft, coins}

-------------------------------------------------------------------------------
-- Postings
-------------------------------------------------------------------------------

-- | What a transaction does at one address, or to one category of tokens:
-- a member of @pool:addr@ or @pool:cat@, all of whose scores are zero, so
-- that Redis orders them by their bytes. The bytes are the address (its
-- length in two bytes first) or the category, the time at which the
-- transaction entered a mempool, upside down so that the newest comes
-- first, the transaction, and its entries there. So the postings of one
-- address are one range of the set, newest first and in the order of the
-- ids within a second, as the API lists them, and a page is a range that
-- starts at a time and an id.
data Posting = Posting
  { -- | the address or the category
    key :: !ByteString,
    time :: !Word64,
    txid :: !ByteString,
    -- | what the transaction does there, as it gave it
    entries :: ![PoolEntry]
  }
  deriving (Eq, Show)

-- | The start of every posting of an address.
addressPrefix :: ByteString -> ByteString
addressPrefix a = runPut (putShort a)

-- | The postings of a transaction at the addresses that it touches, as
-- members of @pool:addr@, each with its address.
addressPostings :: PoolTx -> [(ByteString, ByteString)]
addressPostings tx =
  [ (a, small (putShort a >> stamp tx >> mapM_ putAt (filter (at a) tx.entries)))
  | a <- touchedBy tx.entries
  ]
  where
    at a = \case
      PoolTouches _ -> False
      PoolSpends b _ _ -> b == a
      PoolPays b _ _ _ -> b == a
      PoolMakes o -> o.address == Just a
      PoolUses o -> o.address == Just a
    -- the address is the posting's: it is not written again
    putAt = \case
      PoolSpends _ o v -> putWord8 1 >> putShort o >> putWord64be v
      PoolPays _ o v s -> putWord8 2 >> putShort o >> putWord64be v >> putShort s
      PoolMakes o -> putWord8 3 >> putTokenAt o
      PoolUses o -> putWord8 4 >> putTokenAt o
      PoolTouches _ -> return ()
    putTokenAt o = do
      putShort o.output
      putShort o.category
      putWord64be o.amount
      putWord8 (if o.nft then 1 else 0)

-- | The postings of a transaction at the categories of tokens that it
-- moves, as members of @pool:cat@.
categoryPostings :: PoolTx -> [ByteString]
categoryPostings tx =
  [ small (putShort c >> stamp tx >> mapM_ putOf [x | x@(_, o) <- outs, o.category == c])
  | c <- nub (map ((.category) . snd) outs)
  ]
  where
    -- the outputs with tokens that it makes (3) and uses up (4)
    outs = concatMap (\case PoolMakes o -> [(3, o)]; PoolUses o -> [(4, o)]; _ -> []) tx.entries
    -- the category is the posting's: it is not written again
    putOf (kind, o) = do
      putWord8 kind
      putMaybe putShort o.address
      putShort o.output
      putWord64be o.amount
      putWord8 (if o.nft then 1 else 0)
      putMaybe (\(v, s) -> putWord64be v >> putShort s) o.coins

-- | The bytes of something short, such as a posting or a member of
-- @pool:spent@: in one piece of 256 bytes, taken whole when it fits.
-- 'runPut' starts every piece with 4 kB and copies it into one that fits:
-- the import of 100,000 transactions on the bench of the pool allocated
-- 9.5 GB that way, and 7.0 GB this way, in the same time.
small :: Put -> ByteString
small = BL.toStrict . BB.toLazyByteStringWith (BB.untrimmedStrategy 256 BB.smallChunkSize) BL.empty . execPut

-- | The time, upside down, and the id of a transaction, after the key of a
-- posting.
stamp :: PoolTx -> Put
stamp tx = putWord64be (complement tx.time) >> putByteString tx.txid

-- | A posting of @pool:addr@, given the size of a transaction id.
readAddressPosting :: Int -> ByteString -> Either String Posting
readAddressPosting tsize = runGet $ do
  a <- getShort
  (time, txid) <- getStamp tsize
  entries <- many (entryAt a)
  return Posting {key = a, time, txid, entries}
  where
    entryAt a =
      getWord8 >>= \case
        1 -> PoolSpends a <$> getShort <*> getWord64be
        2 -> PoolPays a <$> getShort <*> getWord64be <*> getShort
        3 -> PoolMakes <$> tokenAt a
        4 -> PoolUses <$> tokenAt a
        _ -> fail "Not an entry of a posting"
    tokenAt a = do
      output <- getShort
      category <- getShort
      amount <- getWord64be
      nft <- (/= 0) <$> getWord8
      return PoolTokenOut {address = Just a, output, category, amount, nft, coins = Nothing}

-- | A posting of @pool:cat@, given the size of a transaction id.
readCategoryPosting :: Int -> ByteString -> Either String Posting
readCategoryPosting tsize = runGet $ do
  c <- getShort
  (time, txid) <- getStamp tsize
  entries <- many (entryOf c)
  return Posting {key = c, time, txid, entries}
  where
    entryOf c = do
      kind <- getWord8
      address <- getMaybe getShort
      output <- getShort
      amount <- getWord64be
      nft <- (/= 0) <$> getWord8
      coins <- getMaybe ((,) <$> getWord64be <*> getShort)
      let o = PoolTokenOut {address, output, category = c, amount, nft, coins}
      case kind of
        3 -> return (PoolMakes o)
        4 -> return (PoolUses o)
        _ -> fail "Not an entry of a posting"

getStamp :: Int -> Get (Word64, ByteString)
getStamp tsize = (,) <$> (complement <$> getWord64be) <*> getByteString tsize

-- | What is left of a posting, read to its end.
many :: Get a -> Get [a]
many g =
  remaining >>= \case
    0 -> return []
    _ -> (:) <$> g <*> many g

-- | The member of @pool:spent@ that says that a transaction spends an
-- output with an input: the output, the transaction and the number of the
-- input in four bytes. A replacement adds a member for the same output,
-- and the lives of the two spenders say which spends it at a version.
spentMember :: ByteString -> ByteString -> Int -> ByteString
spentMember o t i = small (putByteString o >> putByteString t >> putWord32be (fromIntegral i))

-- | The output, the spender and the number of its input of a member of
-- @pool:spent@, given the size of a transaction id.
readSpentMember :: Int -> ByteString -> Either String (ByteString, ByteString, Int)
readSpentMember tsize = runGet $ do
  o <- getByteString (tsize + 4)
  t <- getByteString tsize
  i <- getWord32be
  return (o, t, fromIntegral i)

-- | The fields of @pool:changed@ that a transaction changes when it is born
-- or dies: @a@ and each address that it touches, @c@ and each category of
-- tokens that it moves.
changedFields :: PoolTx -> [ByteString]
changedFields tx = map ("a" <>) (touchedBy tx.entries) <> map ("c" <>) (categoriesOf tx)

-- | The categories of tokens that a transaction moves.
categoriesOf :: PoolTx -> [ByteString]
categoriesOf tx = nub [o.category | e <- tx.entries, Just o <- [tokens e]]
  where
    tokens = \case
      PoolMakes o -> Just o
      PoolUses o -> Just o
      _ -> Nothing

-- | The addresses that a transaction touches, each once, in the order of
-- its entries.
touchedBy :: [PoolEntry] -> [ByteString]
touchedBy = nub . concatMap addressOf
  where
    addressOf = \case
      PoolTouches a -> [a]
      PoolSpends a _ _ -> [a]
      PoolPays a _ _ _ -> [a]
      PoolMakes o -> maybe [] pure o.address
      PoolUses o -> maybe [] pure o.address

-------------------------------------------------------------------------------
-- Folds
-------------------------------------------------------------------------------

-- | What the pool does at an address, from all its postings at a version:
-- the transactions, what it pays there and what it spends, and the outputs
-- that it both pays and spends, which a balance counts once. 'Nothing'
-- without a posting, as for an address that the pool does not touch.
summarise :: [Posting] -> Maybe MemSummary
summarise [] = Nothing
summarise ps =
  Just
    MemSummary
      { txs = fromIntegral (length ps),
        paid = sum [v | (_, v) <- pays],
        paidCount = fromIntegral (length pays),
        spent = sum (Map.elems spends),
        spentCount = fromIntegral (Map.size spends),
        both = sum inside,
        bothCount = fromIntegral (length inside)
      }
  where
    es = concatMap (.entries) ps
    pays = [(o, v) | PoolPays _ o v _ <- es]
    spends = Map.fromList [(o, v) | PoolSpends _ o v <- es]
    inside = [v | (o, v) <- pays, Map.member o spends]

-- | The outputs that postings pay, in their order and, within one, in the
-- order of the outputs of its transaction, each with its time, amount and
-- script, and whether the postings also spend it: for the outputs of an
-- address, given all its postings.
paidOutputs :: [Posting] -> [(Word64, ByteString, Word64, ByteString, Bool)]
paidOutputs ps =
  [ (p.time, o, v, s, Set.member o spent)
  | p <- ps,
    PoolPays _ o v s <- p.entries
  ]
  where
    spent = Set.fromList [o | p <- ps, PoolSpends _ o _ <- p.entries]

-- | What the postings of a key do to the tokens of each category, by the
-- category or the address that is not the key: for the tokens of an
-- address, given all its postings, by category; for the holders of a
-- category, given all its postings, by address. An output is /free/ while
-- the pool makes it and does not use it up, and /spent/ while the pool
-- uses it up and the chain made it. The amount received counts every
-- output that the pool makes, and stops at 2^64 - 1 ('addReceived'), as
-- the chain's does.
tokenTotals :: (PoolTokenOut -> Maybe ByteString) -> [Posting] -> [(ByteString, PoolTokens)]
tokenTotals by ps = Map.toList (Map.map totals groups)
  where
    groups =
      Map.fromListWith
        (<>)
        [(k, [(p.txid, e)]) | p <- ps, e <- p.entries, Just o <- [tokenOf e], Just k <- [by o]]
    tokenOf = \case
      PoolMakes o -> Just o
      PoolUses o -> Just o
      _ -> Nothing
    totals xs =
      let made = Map.fromList [(o.output, o) | (_, PoolMakes o) <- xs]
          used = Map.fromList [(o.output, o) | (_, PoolUses o) <- xs]
          free = Map.elems (Map.difference made used)
          spent = Map.elems (Map.difference used made)
       in PoolTokens
            { txs = fromIntegral (Set.size (Set.fromList (map fst xs))),
              free = sum (map (.amount) free),
              freeNfts = count (.nft) free,
              freeOutputs = fromIntegral (length free),
              spent = sum (map (.amount) spent),
              spentNfts = count (.nft) spent,
              spentOutputs = fromIntegral (length spent),
              received = foldl' addReceived 0 (map (.amount) (Map.elems made))
            }
    count f = fromIntegral . length . filter f

-- | What the pool does to a category, from all its postings: its
-- transactions, the outputs that it makes and does not use up, and those
-- of the chain that it uses up. 'Nothing' without a posting.
categoryTotals :: [Posting] -> Maybe CategorySummary
categoryTotals [] = Nothing
categoryTotals ps =
  Just
    CategorySummary
      { txs = fromIntegral (length ps),
        free = fromIntegral (Set.size (Set.difference made used)),
        spent = fromIntegral (Set.size (Set.difference used made))
      }
  where
    made = Set.fromList [o.output | p <- ps, PoolMakes o <- p.entries]
    used = Set.fromList [o.output | p <- ps, PoolUses o <- p.entries]

-- | The outputs that the postings of a category make, in their order and,
-- within one, in the order of the outputs of its transaction, each with
-- its time, amount and script, and whether the postings also use it up.
categoryOutputs :: [Posting] -> [(Word64, ByteString, Word64, ByteString, Bool)]
categoryOutputs ps =
  [ (p.time, o.output, v, s, Set.member o.output used)
  | p <- ps,
    PoolMakes o <- p.entries,
    Just (v, s) <- [o.coins]
  ]
  where
    used = Set.fromList [o.output | p <- ps, PoolUses o <- p.entries]
