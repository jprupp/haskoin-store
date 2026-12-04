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
-- that its proofs change ('writeProofSet'): a store of peers from the
-- mempool that it judges with ("Haskoin.Store.Fleet.Keeper"), a store that
-- follows a node from what the node lists ("Haskoin.Store.Mirror.Run").
-- Bitcoin has no proofs, and the set stays empty.
--
-- = Why the whole set
--
-- A proof is small and a mempool holds few, so the whole set is written in
-- one transaction of Redis, and a reader sees the old set or the new one,
-- never half of each.
module Haskoin.Store.Fleet.Proofs
  ( ProofEntry (..),
    writeProofSet,
    readProofIds,
    readProof,
    dspIdHex,
    proofValue,
  )
where

import Control.Monad (forM_, void)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Functor ((<&>))
import Data.List.NonEmpty (NonEmpty (..), nonEmpty)
import Data.Serialize (decode, encode)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Database.Redis qualified as R
import Haskoin (TxHash (..), encodeHex, opPushData, txHashToHex)
import Haskoin qualified as H
import Haskoin.Store.Fleet.Redis (FleetKeys (..))
import Haskoin.Validation.BitcoinCashNode.Mempool.DoubleSpendProof
  ( DoubleSpendProof (..),
    DspId (..),
    Spender (..),
    decodeProof,
    encodeProof,
  )

-- | A double-spend proof as the pool in Redis keeps it: the proof, and the
-- transaction of the mempool that it is attached to.
data ProofEntry = ProofEntry
  { proof :: !DoubleSpendProof,
    txid :: !TxHash
  }
  deriving (Eq, Show)

-- | The hash of the proofs of the pool in Redis: the id of each proof in
-- hexadecimal to its transaction (32 bytes) and the proof as the network
-- sends it. Only the keeper writes it, whole, when its proofs change.
proofsKey :: FleetKeys -> ByteString
proofsKey keys = keys.prefix <> "fleet:dsproofs"

-- | The hash from the id of a transaction of the pool, in hexadecimal, to
-- the id of the proof attached to it.
proofTxKey :: FleetKeys -> ByteString
proofTxKey keys = keys.prefix <> "fleet:dsproof-tx"

-- | The id of a proof in hexadecimal, its bytes reversed as Bitcoin Cash
-- Node shows a @uint256@ (@GetHex@), like the id of a transaction.
dspIdHex :: DspId -> Text
dspIdHex i = txHashToHex (TxHash i.get)

-- | Replace the double-spend proofs of the pool in Redis by these, each
-- with the transaction that it is attached to: the two hashes are
-- replaced in one transaction of Redis. Whether Redis took it.
writeProofSet :: R.Connection -> FleetKeys -> [(DoubleSpendProof, TxHash)] -> IO Bool
writeProofSet redis keys ps = do
  r <- R.runRedis redis . R.multiExec $ do
    _ <- R.del (proofsKey keys :| [proofTxKey keys])
    forM_ (nonEmpty entries) (void . R.hmset (proofsKey keys))
    forM_ (nonEmpty byTx) (void . R.hmset (proofTxKey keys))
    return (pure ())
  return $ case r of
    R.TxSuccess () -> True
    _ -> False
  where
    entries = [(TE.encodeUtf8 (dspIdHex d.dspId), encode h <> encodeProof d) | (d, h) <- ps]
    byTx = [(TE.encodeUtf8 (txHashToHex h), TE.encodeUtf8 (dspIdHex d.dspId)) | (d, h) <- ps]

-- | A proof as @getdsproof@ of Bitcoin Cash Node shows it: the fields of
-- its verbosity 1 and 3 that the pool of a store has. @hex@ is the proof
-- as the network sends it; @dspid@, @txid@ and @outpoint@ are as in the
-- node; each spender has the fields of the signature hash and its pushes
-- as a script in hexadecimal (@pushdata.hex@). Left out: @descendants@,
-- which the pool does not keep, and @pushdata.asm@.
proofValue :: ProofEntry -> A.Value
proofValue e =
  A.object
    [ "hex" .= encodeHex (encodeProof d),
      "dspid" .= dspIdHex d.dspId,
      "txid" .= e.txid,
      "outpoint" .= A.object ["txid" .= d.outPoint.hash, "vout" .= d.outPoint.index],
      "spenders" .= map spender [d.spender1, d.spender2]
    ]
  where
    d = e.proof
    hash256 h = txHashToHex (TxHash h)
    spender (sp :: Spender) =
      A.object
        [ "txversion" .= sp.txVersion,
          "sequence" .= sp.outSequence,
          "locktime" .= sp.lockTime,
          "hashprevoutputs" .= hash256 sp.hashPrevOutputs,
          "hashsequence" .= hash256 sp.hashSequence,
          "hashoutputs" .= hash256 sp.hashOutputs,
          "pushdata" .= A.object ["hex" .= encodeHex (encode (H.Script (map opPushData sp.pushData)))]
        ]

-- | The ids of the double-spend proofs of the pool in Redis, in
-- hexadecimal (@getdsprooflist@ of Bitcoin Cash Node).
readProofIds :: R.Connection -> FleetKeys -> IO [Text]
readProofIds conn keys =
  R.runRedis conn (R.hkeys (proofsKey keys)) <&> \case
    Right ids -> map TE.decodeUtf8Lenient ids
    Left _ -> []

-- | A double-spend proof of the pool in Redis by its id, or by the id of
-- the transaction that it is attached to (@getdsproof@ of Bitcoin Cash
-- Node), both in hexadecimal.
readProof :: R.Connection -> FleetKeys -> Text -> IO (Maybe ProofEntry)
readProof conn keys i = R.runRedis conn $ do
  byTx <- R.hget (proofTxKey keys) (TE.encodeUtf8 i)
  let dsp = case byTx of
        Right (Just d) -> d
        _ -> TE.encodeUtf8 i
  R.hget (proofsKey keys) dsp <&> \case
    Right (Just bytes) | B.length bytes > 32 -> do
      h <- either (const Nothing) Just (decode (B.take 32 bytes))
      d <- either (const Nothing) Just (decodeProof (B.drop 32 bytes))
      Just ProofEntry {proof = d, txid = h}
    _ -> Nothing
