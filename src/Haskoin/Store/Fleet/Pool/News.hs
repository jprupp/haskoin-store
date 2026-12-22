-- |
-- Module      : Haskoin.Store.Fleet.Pool.News
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The news of the pool (@pool:news@): one entry for each step of the
-- keeper that writes the pool or publishes a version, appended in that
-- step, so that each store keeps a view of the pool in memory
-- ("Haskoin.Store.Fleet.PoolView") and needs no read of Redis for what the
-- pool cannot hold. The design and its argument are in
-- @docs\/design\/pool-view-cache.md@.
--
-- Every entry has the next number of @pool:news-n@, which only the keeper
-- counts, under its tenure: a store that finds a number missing has lost
-- news, and reads the pool again whole. And every entry has the word of
-- the counter of versions (@pool:epoch@): a Redis that lost its data
-- counts again under another word.
module Haskoin.Store.Fleet.Pool.News
  ( News (..),
    Told (..),
    Batch (..),
    newsFields,
    readNews,
    newsKeep,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Foldable (for_)
import Data.Persist (Get, getBE, getByteString, putBE, putByteString, remaining, runPut)
import Data.Word (Word16)
import Haskoin.Store.Database.Small (runGetSmall)

-- | An entry of the news: its number, the word of the counter of
-- versions, and what the step did.
data News = News
  { number :: !Integer,
    word :: !ByteString,
    told :: !Told
  }
  deriving (Eq, Show)

-- | What a step of the keeper did to the pool.
data Told
  = -- | a batch of a version ("Haskoin.Store.Fleet.Pool.Write"): the
    -- addresses that its new postings touch (the members that it adds to
    -- @pool:addrs@), the ids of the transactions that it gives a life to,
    -- and the ids of the transactions whose outputs they spend; and
    -- whether it publishes its version. A batch that does not publish
    -- only kills, and adds nothing
    Wrote !Batch
  | -- | the version that readers read is now this one, the tip the same
    Published !Integer
  | -- | the tip moved to this block, and the version that readers read
    -- is now this one; the pool was emptied first, if the flag says so
    Moved !Integer !ByteString !Bool
  deriving (Eq, Show)

-- | What a batch wrote ('Wrote').
data Batch = Batch
  { version :: !Integer,
    publishes :: !Bool,
    addresses :: ![ByteString],
    txids :: ![ByteString],
    spentTxs :: ![ByteString]
  }
  deriving (Eq, Show)

-- | How many entries the stream keeps, about: a store that falls further
-- behind than this reads the pool again whole.
newsKeep :: Int
newsKeep = 1000

-- | The fields of the entry of the stream.
newsFields :: News -> [(ByteString, ByteString)]
newsFields n =
  [("n", num n.number), ("e", n.word)] <> case n.told of
    Wrote Batch {version, publishes, addresses, txids, spentTxs} ->
      [ ("k", "w"),
        ("v", num version),
        ("p", if publishes then "1" else "0"),
        ("a", list addresses),
        ("t", list txids),
        ("s", list spentTxs)
      ]
    Published version -> [("k", "p"), ("v", num version)]
    Moved version tip emptied ->
      [("k", "m"), ("v", num version), ("h", tip), ("x", if emptied then "1" else "0")]
  where
    num :: Integer -> ByteString
    num = C.pack . show
    list xs = runPut (for_ xs (\x -> putBE @Word16 (fromIntegral (B.length x)) >> putByteString x))

-- | An entry from the fields of the stream.
readNews :: [(ByteString, ByteString)] -> Either String News
readNews fields = do
  number <- numberOf "n"
  word <- field "e"
  kind <- field "k"
  version <- numberOf "v"
  told <- case kind of
    "w" ->
      fmap Wrote $
        Batch version
          <$> flag "p"
          <*> (field "a" >>= list)
          <*> (field "t" >>= list)
          <*> (field "s" >>= list)
    "p" -> return (Published version)
    "m" -> Moved version <$> field "h" <*> flag "x"
    _ -> Left ("An entry of the news of an unknown kind: " <> show kind)
  return News {number, word, told}
  where
    field f = maybe (Left ("An entry of the news without " <> show f)) Right (lookup f fields)
    numberOf f =
      field f >>= \b -> case C.readInteger b of
        Just (x, "") -> Right x
        _ -> Left ("Not a number in field " <> show f <> " of the news: " <> show b)
    flag f =
      field f >>= \case
        "1" -> Right True
        "0" -> Right False
        b -> Left ("Not a flag in field " <> show f <> " of the news: " <> show b)
    list = runGetSmall go
      where
        go :: Get [ByteString]
        go =
          remaining >>= \case
            0 -> return []
            _ -> (:) <$> (getBE @Word16 >>= getByteString . fromIntegral) <*> go
