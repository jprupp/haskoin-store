{-# LANGUAGE TemplateHaskell #-}

-- | The script that kept the shared mempool before its rules were written
-- in Haskell ("Haskoin.Store.Fleet.Pool.Decide"), with the functions that
-- called it, as they were. No store runs it any more. The specs run it
-- beside the decisions, under another prefix of the same Redis, and
-- compare all that Redis has under each after every step: the script is
-- what the stores ran for months, so that the two do the same is what says
-- that nothing changed for them.
module Haskoin.Store.Fleet.Oracle
  ( luaOffer,
    luaWithdraw,
    luaExpire,
    luaCommit,
    luaRestart,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Maybe (fromMaybe)
import Database.Redis (Connection, Redis, Reply)
import Database.Redis qualified as R
import Haskoin.Store.Fleet (Time)
import Haskoin.Store.Fleet.Redis

-- | The offer of a transaction.
luaOffer ::
  Connection -> FleetKeys -> Int -> Maybe ByteString -> PoolTx -> [Bool] -> [ByteString] -> IO Offered
luaOffer conn keys tsize seen tx unspents replaced =
  run conn (evalScript poolScript [] args) >>= \case
    ["taken"] -> return Taken
    ["known"] -> return Known
    "conflict" : rivals -> return (Conflict rivals)
    "orphan" : outputs -> return (Orphan outputs)
    ["raced"] -> return Late
    other -> fail ("Unexpected answer of the pool script: " <> show (other :: [ByteString]))
  where
    flags = C.pack [if unspent then '1' else '0' | unspent <- unspents]
    args = ["offer", keys.prefix, num tsize, fromMaybe "" seen, flags, B.concat replaced] <> txArgs tx <> [noVersion]

luaWithdraw :: Connection -> FleetKeys -> Int -> [ByteString] -> IO [ByteString]
luaWithdraw conn keys tsize ts =
  run conn (evalScript poolScript [] ["withdraw", keys.prefix, num tsize, B.concat ts, noVersion])

luaExpire :: Connection -> FleetKeys -> Int -> Integer -> Int -> IO [ByteString]
luaExpire conn keys tsize before most =
  run conn (evalScript poolScript [] ["expire", keys.prefix, num tsize, C.pack (show before), num most, noVersion])

-- | The version that the script stamps on the entries of the cache that a
-- change touches. The script still has the cache, and the pool has none
-- any more: nothing watches an address, and no entry takes the version.
noVersion :: ByteString
noVersion = "0"

-- | The commit of a move of the tip: by a store that says what the blocks
-- did, or by one that does not know and may empty the pool if it is alone.
luaCommit ::
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  ByteString ->
  Maybe ByteString ->
  ByteString ->
  Maybe PoolChange ->
  [ByteString] ->
  IO Moved
luaCommit conn keys tsize clock store seen target known path =
  advance conn keys tsize clock seen target how (fromMaybe unchanged known) path
  where
    how = maybe ("1|" <> store) (const "0") known
    unchanged = PoolChange [] [] [] [] Nothing []

-- | A move of the tip that empties the pool, the way being too long.
luaRestart :: Connection -> FleetKeys -> Int -> Maybe Time -> Maybe ByteString -> ByteString -> IO Moved
luaRestart conn keys tsize clock seen target =
  advance conn keys tsize clock seen target "2" (PoolChange [] [] [] [] Nothing []) []

advance ::
  Connection ->
  FleetKeys ->
  Int ->
  Maybe Time ->
  Maybe ByteString ->
  ByteString ->
  ByteString ->
  PoolChange ->
  [ByteString] ->
  IO Moved
advance conn keys tsize clock seen target how change path =
  run conn (evalScript poolScript [] args) >>= \case
    ["moved"] -> return (MovedTo target)
    ["stays"] -> return Stays
    ["raced"] -> return Raced
    other -> fail ("Unexpected answer of the pool script: " <> show (other :: [ByteString]))
  where
    args =
      ["advance", keys.prefix, num tsize, fromMaybe "" seen, target, maybe "" num clock, num keys.size, how]
        <> [maybe "" num change.height]
        <> [B.concat change.gone, B.concat change.confirmed, B.concat change.spent, B.concat change.lost]
        <> [num (length change.returned)]
        <> concatMap txArgs change.returned
        <> [B.concat path, ""]

-- | A transaction as the arguments of the pool script.
txArgs :: PoolTx -> [ByteString]
txArgs tx =
  -- the script took whether a transaction says that it can be replaced by
  -- fee, and kept which could be: no transaction says so any more
  [tx.txid, num tx.time, B.concat tx.inputs, tx.body, "0", num (length tx.entries)]
    <> concatMap entry tx.entries
  where
    entry = \case
      PoolTouches a -> ["t", a, "", "", "", ""]
      PoolSpends a o v -> ["s", a, o, num v, "", ""]
      PoolPays a o v s -> ["o", a, o, num v, s, ""]
      PoolMakes k -> token (if k.nft then "M" else "m") k
      PoolUses k -> token (if k.nft then "U" else "u") k
    token kind k =
      [kind, fromMaybe "" k.address, k.output, num k.amount, maybe "" coins k.coins, k.category]
    coins (v, s) = num v <> " " <> s

num :: (Show a) => a -> ByteString
num = C.pack . show

run :: Connection -> Redis (Either Reply a) -> IO a
run conn f = R.runRedis conn f >>= either (fail . ("Redis error: " <>) . show) return

poolScript :: Script
poolScript = script $(makeRelativeToProject "test/Haskoin/Store/Fleet/pool.lua" >>= embedFile)
{-# NOINLINE poolScript #-}
