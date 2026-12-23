-- |
-- Module      : Haskoin.Store.Fleet.Proofs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The double-spend proofs of the pool of a fleet, in Redis: what
-- @getdsprooflist@ and @getdsproof@ of Bitcoin Cash Node answer, for the
-- transactions of the pool.
--
-- = The problem
--
-- Bitcoin Cash Node keeps a proof for a transaction of its mempool when it
-- hears of another one that spends the same coin: a merchant that sees a
-- proof knows not to trust the payment before a block. A store answers
-- @\/dsproof@ for the pool of its fleet, which every store reads, so the
-- proofs are kept where the pool is, in Redis.
--
-- = Who writes them
--
-- The keeper of the pool ("Haskoin.Store.Fleet.Lease"), whole, each time
-- that it reads the node's proofs ('writeProofSet'): the mirror of the
-- node's mempool reads them when the node publishes one (@hashds@) and
-- after each reading of the mempool ("Haskoin.Store.Mirror.Run"). Bitcoin
-- has no proofs, and the set stays empty.
--
-- = The node's own words
--
-- A proof is kept as the node shows it, @getdsprooflist@ with verbosity 3
-- (@src\/rpc\/dsproof.cpp@ of Bitcoin Cash Node): its id, its transaction,
-- the coin that both spenders spend, and the two spenders. The store
-- decodes no proof: it reads only the three fields that it files the
-- proof under, a t'ProofEntry', and serves the node's object as it is. A
-- decoder of its own could only disagree with the node, and would follow
-- each change of the format behind it.
--
-- The node's list leaves out two things that @getdsproof@ shows: @hex@,
-- the proof as the network sends it, which only verbosity 1 shows, and
-- without the other fields; and @descendants@ (with @path@), the
-- transactions of the mempool that spend the one of the proof. The
-- descendants change with every transaction that enters or leaves the
-- mempool, and the proofs are read again only when one comes or a block
-- does: kept, they would soon be wrong. A client finds them from the
-- transaction of the proof (@\/transaction\/:txid@ and its outputs).
--
-- = Read as written last
--
-- A request reads the proofs as the keeper wrote them last, and not at
-- the version of the pool that it took ("Haskoin.Store.Fleet.Redis",
-- @Pin@): they are the node's, and may be a block ahead of the pool or
-- behind it. That is safe only while no answer gives a proof with
-- anything else of the pool, and none does: @\/dsproof@ gives the ids
-- and @\/dsproof\/:id@ the node's object, alone.
--
-- = Why the whole set
--
-- A proof is small and a mempool holds few, so the whole set is written in
-- one step, and a reader sees the old set or the new one, never half of
-- each. Only the keeper writes it, under its tenure, as all its writes.
module Haskoin.Store.Fleet.Proofs
  ( ProofEntry (..),
    ProofFailure (..),
    proofEntry,
    writeProofSet,
    readProofIds,
    readProof,
    proofValue,
  )
where

import Control.Exception (Exception, throwIO)
import Data.Bytewise.Json qualified as A
import Data.Map.Strict qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word32)
import Database.Redis qualified as R
import Haskoin (OutPoint (..), TxHash, hexToTxHash, txHashToHex)
import Haskoin.Store.Fleet.Atomic.Redis (transact)
import Haskoin.Store.Fleet.Pool.Decide qualified as D
import Haskoin.Store.Fleet.Pool.Types (Tenure)
import Haskoin.Store.Fleet.Redis (FleetKeys (..))

-- | A double-spend proof as the node showed it, with the three fields
-- that the pool files it under, read from the node's object.
data ProofEntry = ProofEntry
  { -- | the id of the proof, in hexadecimal as the node writes it
    dspid :: !Text,
    -- | the transaction of the mempool that the proof is attached to
    txid :: !TxHash,
    -- | the coin that both spenders spend
    outpoint :: !OutPoint,
    -- | the node's object, whole: what @\/dsproof\/:id@ answers
    shown :: !A.Object
  }
  deriving (Eq, Show)

-- | What the proofs of the pool could not be read for.
data ProofFailure
  = -- | Redis did not answer, with what it said
    ProofsUnreachable !String
  | -- | a proof in Redis is not one that a store wrote: its key, and what
    -- is wrong with it
    CorruptProof !Text !String
  deriving (Eq, Show)

instance Exception ProofFailure

-- | A proof from the node's object (verbosity 2 or 3 of @getdsprooflist@
-- and @getdsproof@), or why it is not one: a field that is missing or not
-- of its form, named. A proof without a transaction, an orphan, is not
-- one: the list that the keeper asks for has none.
proofEntry :: A.Value -> Either String ProofEntry
proofEntry = \case
  A.Object o -> do
    dspid <- field "dspid" o >>= hashText
    txid <- field "txid" o >>= hashOf
    outpoint <-
      field "outpoint" o >>= \case
        A.Object p -> do
          hash <- field "txid" p >>= hashOf
          index <-
            field "vout" p >>= \case
              A.Number n | Just i <- toBounded n -> Right i
              v -> Left ("vout is not an index: " <> brief v)
          Right OutPoint {hash, index}
        v -> Left ("outpoint is not an object: " <> brief v)
    Right ProofEntry {dspid, txid, outpoint, shown = o}
  v -> Left ("not an object: " <> brief v)
  where
    field k o = maybe (Left ("no " <> show k)) Right (KeyMap.lookup k o)
    -- a hash of 32 bytes in hexadecimal: the id of a proof is written as
    -- that of a transaction (@uint256::ToString@)
    hashText = \case
      A.String t | Just _ <- hexToTxHash t -> Right (T.toLower t)
      v -> Left ("not a hash: " <> brief v)
    hashOf = \case
      A.String t | Just h <- hexToTxHash t -> Right h
      v -> Left ("not a hash: " <> brief v)
    toBounded n = case properFraction n of
      (i, 0) | i >= 0, i <= toInteger (maxBound :: Word32) -> Just (fromInteger i)
      _ -> Nothing
    brief v = take 200 (show v)

-- | The hash of the proofs of the pool in Redis: the id of each proof to
-- the node's object, in JSON. Only the keeper writes it, whole.
proofsKey :: FleetKeys -> ByteString
proofsKey keys = keys.prefix <> "fleet:dsproofs"

-- | The hash from the id of a transaction of the pool, in hexadecimal, to
-- the id of the proof attached to it.
proofTxKey :: FleetKeys -> ByteString
proofTxKey keys = keys.prefix <> "fleet:dsproof-tx"

-- | Replace the double-spend proofs of the pool in Redis by these, under
-- the keeper's tenure: the two hashes are replaced in one step, and only
-- if the tenure is still the keeper's
-- ('Haskoin.Store.Fleet.Pool.Decide.prove'). Whether they were.
writeProofSet :: R.Connection -> FleetKeys -> Tenure -> [ProofEntry] -> IO Bool
writeProofSet redis keys t ps =
  fromMaybe False <$> transact redis 5 (D.prove (D.poolKeys keys.prefix) t entries byTx)
  where
    entries = [(TE.encodeUtf8 e.dspid, BL.toStrict (A.encode (A.Object e.shown))) | e <- ps]
    byTx = [(TE.encodeUtf8 (txHashToHex e.txid), TE.encodeUtf8 e.dspid) | e <- ps]

-- | A proof as the node showed it: the node's object, whole (see the head
-- of the module).
proofValue :: ProofEntry -> A.Value
proofValue e = A.Object e.shown

-- | The ids of the double-spend proofs of the pool in Redis, in
-- hexadecimal (@getdsprooflist@ of Bitcoin Cash Node). Throws
-- @ProofsUnreachable@ if Redis does not answer.
readProofIds :: R.Connection -> FleetKeys -> IO [Text]
readProofIds conn keys =
  R.runRedis conn (R.hkeys (proofsKey keys)) >>= \case
    Right ids -> return (map TE.decodeUtf8Lenient ids)
    Left e -> throwIO (ProofsUnreachable (show e))

-- | A double-spend proof of the pool in Redis by its id, or by the id of
-- the transaction that it is attached to (@getdsproof@ of Bitcoin Cash
-- Node), both in hexadecimal. Throws @ProofsUnreachable@ if Redis does
-- not answer, and @CorruptProof@ for a proof that is not the node's
-- object.
readProof :: R.Connection -> FleetKeys -> Text -> IO (Maybe ProofEntry)
readProof conn keys i = do
  found <- R.runRedis conn $ do
    byTx <- R.hget (proofTxKey keys) (TE.encodeUtf8 i)
    case byTx of
      Right (Just d) -> fmap (d,) <$> R.hget (proofsKey keys) d
      Right Nothing -> fmap (TE.encodeUtf8 i,) <$> R.hget (proofsKey keys) (TE.encodeUtf8 i)
      Left e -> return (Left e)
  case found of
    Left e -> throwIO (ProofsUnreachable (show e))
    Right (_, Nothing) -> return Nothing
    Right (key, Just bytes) ->
      case A.eitherDecodeStrict bytes >>= proofEntry of
        Right e -> return (Just e)
        Left why -> throwIO (CorruptProof (TE.decodeUtf8Lenient key) why)
