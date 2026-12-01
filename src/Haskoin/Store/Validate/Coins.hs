-- |
-- Module      : Haskoin.Store.Validate.Coins
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The hash of the whole coin set of a database, for a store that is told
-- to carry it and has none ("Haskoin.Store.Validate", the setting
-- @commitment@): one that ran without the setting, or that an older store
-- wrote.
--
-- The hash of a set does not depend on the order of its coins, so the
-- unspent outputs are read as the database has them, a megabyte at a
-- time, and each coin of the nodes among them is added to the hash
-- ('Haskoin.Store.Validate.storeCoin' says which are). Nothing is held
-- but the hash. It costs 10 to 18 microseconds a coin: about half an hour
-- for the 180 million coins of Bitcoin, once.
module Haskoin.Store.Validate.Coins
  ( ensureCoinHash,
    hashStoredCoins,
  )
where

import Control.Monad (unless, when)
import Data.Default (def)
import Data.Serialize (decode, encode)
import Data.String.Conversions (cs)
import Data.Text (Text)
import Database.RocksDB (ChunkConfig (..), IterConfig (..), iterChunk, iterSeek, prefixUpperBound, withIterConfig)
import Database.RocksDB.Query (writeBatch)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), unspentCF)
import Haskoin.Store.Database.Types (UnspentKey (..), valToUnspent)
import Haskoin.Store.Validate (storeCoin)
import Haskoin.Store.Validate.State (coinHashOp, getCoinHash)
import Haskoin.Validation (UtxoHash, addCoin, emptyUtxoHash)

-- | The hash of every coin of the database, with how many there are.
hashStoredCoins :: DatabaseReader -> IO (UtxoHash, Int)
hashStoredCoins r =
  withIterConfig r.db (Just (unspentCF r.db)) def {upperBound = prefixUpperBound prefix} $ \it -> do
    iterSeek it prefix
    go it (emptyUtxoHash r.net) 0
  where
    prefix = encode UnspentKeyB
    go it !h !n = do
      (entries, more) <- iterChunk it def {chunkPrefix = prefix, chunkEntries = 4096, chunkBytes = 1_048_576}
      let (h', n') = foldl add (h, n) entries
      if more then go it h' n' else return (h', n')
    add (!h, !n) (k, v) = case (decode k, decode v) of
      (Right (UnspentKey op), Right val)
        | Just coin <- storeCoin r.net (valToUnspent r.net op val) -> (addCoin op coin h, n + 1)
      _ -> (h, n)

-- | Make sure that a store that carries the hash of its coin set has it
-- for its best block: if the database holds no hash, or the hash of
-- another block, the hash is worked out from every coin and written.
-- Given where to say that it does so, the database, and whether the store
-- carries the hash at all. A database with no block yet has nothing to
-- hash: the hash starts empty with its first block.
ensureCoinHash :: (Text -> IO ()) -> DatabaseReader -> Bool -> IO ()
ensureCoinHash say r wanted = when wanted $ do
  best <- Q.getBestBlock r
  stored <- getCoinHash r
  case best of
    Nothing -> return ()
    Just b -> unless (fmap fst stored == Just b) $ do
      say "Hashing the coin set of the database, which has no hash for its best block: this reads every coin"
      (h, n) <- hashStoredCoins r
      writeBatch r.db [coinHashOp b (encode h)]
      say ("Hashed " <> cs (show n) <> " coins")
