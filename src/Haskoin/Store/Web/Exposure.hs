-- |
-- Module      : Haskoin.Store.Web.Exposure
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The rules of @POST \/transactions?protect=true@: whether a transaction
-- would make or leave a coin on an address whose key is shown
-- (@docs\/publishing.md@, "Refusing key exposure, when asked").
--
-- Pure, in two steps, so that the rules are tested without a store:
--
-- 1. 'toRead': from the transaction and its parents, the addresses whose
--    balances the rules need, or the refusal of rule 5 when a parent is
--    missing;
-- 2. 'verdict': with those balances, the first rule broken, or none.
--
-- The rules, in the order that they are checked:
--
-- 5. every input spends an output that the view has (checked first, since
--    rule 1 needs the parents);
-- 1. an address that the transaction spends from is left empty: nothing is
--    paid to it, and every coin that it has in the view is spent;
-- 2. no address that the transaction pays has spent before;
-- 3. no address is paid twice;
-- 4. no output shows its key: no P2PK output and no Taproot output.
--
-- Inside a rule the address named is the first that breaks it: inputs in
-- input order, then outputs in output order. No rule looks at an exempt
-- address. A P2PK output or coin has no address, and counts under the
-- P2PKH address of its key for the exempt list and for rule 1. A
-- pay-to-anchor output (witness version 1, a program of two bytes) has no
-- key and is not looked at.
module Haskoin.Store.Web.Exposure
  ( Exposure (..),
    parentIds,
    toRead,
    verdict,
    exposureText,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet (HashSet)
import Data.HashSet qualified as HashSet
import Data.IntMap.Strict qualified as IntMap
import Data.List (find, nub)
import Data.Maybe (isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin
  ( Address (..),
    KnownNetwork,
    Net,
    Network,
    OutPoint (..),
    PublicKey,
    Satoshi (..),
    ScriptOutput (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    addrToText,
    decodeOutput,
    plainAddress,
    pubKeyAddr,
    scriptToAddressBS,
    txHashToHex,
  )
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.Data (Balance (..), TxData (..))
import Haskoin.Util.Marshal (decodeSerial)

-- | A rule broken, with the address or the output that breaks it.
data Exposure (n :: Net)
  = -- | rule 1: the transaction spends from this address and leaves coins
    -- on it
    LeavesCoins !(Address n)
  | -- | rule 2: the transaction pays this address, which has spent before
    PaysSpent !(Address n)
  | -- | rule 3: the transaction pays this address more than once
    PaysTwice !(Address n)
  | -- | rule 4: the transaction pays this address with an output that
    -- shows its key: P2PK (by the P2PKH address of its key) or Taproot
    ShowsKey !(Address n)
  | -- | rule 5: the view has no output that this input spends
    Unplaced !OutPoint
  deriving (Eq, Show)

-- | What the rules see of a locking script.
data Lock (n :: Net)
  = -- | an address that the index files the coin under
    Filed !(Address n)
  | -- | a P2PK script: the P2PKH address of its key
    Borrowed !(Address n)
  | -- | a pay-to-anchor output, or a script with no address
    Ignored
  deriving (Eq, Show)

-- | An input, with the output that it spends.
data Spend (n :: Net) = Spend
  { outpoint :: !OutPoint,
    lock :: !(Lock n),
    -- | the view has the output unspent: not by a transaction of the pool
    -- that this one replaces, nor by this one if the pool has it
    unspent :: !Bool
  }

-- | The transactions whose outputs the inputs spend, each once, in input
-- order: what the rules read first.
parentIds :: Tx n -> [TxHash]
parentIds tx = nub [i.outpoint.hash | i <- tx.inputs]

-- | The addresses whose balances 'verdict' needs, each once, inputs first:
-- every address, not exempt, that the transaction spends from (a P2PK coin
-- by the P2PKH address of its key) or pays. The refusal of rule 5 if an
-- input spends an output that the parents given do not have.
toRead ::
  (KnownNetwork n) =>
  Network n ->
  [Address n] ->
  Tx n ->
  HashMap TxHash (TxData n) ->
  Either (Exposure n) [Address n]
toRead net exempt tx parents = do
  spends <- spendsOf net tx parents
  let from = [a | s <- spends, Just a <- [lockAddress s.lock]]
      paid = [a | Filed a <- map (lockOf net . (.script)) tx.outputs]
  return (nub (filter (not . exempted (exemptSet exempt)) (from <> paid)))

-- | The first rule broken, in the order of the module header, or 'Nothing'
-- when the transaction keeps to every one. The balances are those of the
-- addresses that 'toRead' gave, as the view has them, by their address:
-- one that is missing is a fault of the caller, and fails loudly.
verdict ::
  forall n.
  (KnownNetwork n) =>
  Network n ->
  [Address n] ->
  Tx n ->
  HashMap TxHash (TxData n) ->
  HashMap (Address n) (Balance n) ->
  Either String (Maybe (Exposure n))
verdict net exempt tx parents balances = do
  spends <- either (const (Left lacking)) Right (spendsOf net tx parents)
  let free = exempted (exemptSet exempt)
      locks = map (lockOf net . (.script)) tx.outputs
      paidTo = [a | Filed a <- locks, not (free a)]
      from = nub [a | s <- spends, Just a <- [lockAddress s.lock], not (free a)]
      -- rule 1: nothing paid to the address, by its address or by the
      -- P2PK borrow, and every coin of the index under it spent
      paysBack a = any ((== Just a) . lockAddress) locks
      coinsSpent a = length (nub [s.outpoint | s <- spends, s.lock == Filed a, s.unspent])
  rule1 <- firstM (\a -> (\b -> paysBack a || toInteger b.utxo /= toInteger (coinsSpent a)) <$> balanceOf a) from
  rule2 <- firstM (fmap hasSpent . balanceOf) paidTo
  let rule3 = find (\a -> length (filter (== a) paidTo) > 1) paidTo
      rule4 = find (not . free) (mapMaybe showsKey locks)
  return $ case (rule1, rule2, rule3, rule4) of
    (Just a, _, _, _) -> Just (LeavesCoins a)
    (_, Just a, _, _) -> Just (PaysSpent a)
    (_, _, Just a, _) -> Just (PaysTwice a)
    (_, _, _, Just a) -> Just (ShowsKey a)
    _ -> Nothing
  where
    lacking = "the parents of the transaction lack an output that it spends"
    balanceOf a = maybe (Left ("no balance was read for " <> show a)) Right (HashMap.lookup a balances)
    -- received more than it holds: it has spent, but for an address whose
    -- every spent output was worth nothing
    hasSpent :: Balance n -> Bool
    hasSpent b = toInteger b.received.get > toInteger b.confirmed.get + toInteger b.unconfirmed.get
    showsKey = \case
      Borrowed a -> Just a
      Filed a | taproot a -> Just a
      _ -> Nothing

-- | The first of a list that a test in 'Either' holds for.
firstM :: (a -> Either e Bool) -> [a] -> Either e (Maybe a)
firstM _ [] = Right Nothing
firstM f (x : xs) =
  f x >>= \case
    True -> Right (Just x)
    False -> firstM f xs

-- | The words of a refusal, as the store answers it.
exposureText :: (KnownNetwork n) => Exposure n -> Text
exposureText =
  ("Not sent: " <>) . \case
    LeavesCoins a -> "the transaction spends from " <> name a <> " and leaves coins on it"
    PaysSpent a -> "the transaction pays " <> name a <> ", which has spent before"
    PaysTwice a -> "the transaction pays " <> name a <> " more than once"
    ShowsKey a -> "the transaction pays " <> name a <> " with an output that shows its key"
    Unplaced o ->
      "the store does not have the output "
        <> txHashToHex o.hash
        <> ":"
        <> T.pack (show o.index)
        <> " that the transaction spends"
  where
    name = addrToText

-- | The inputs, each with the output that it spends, or rule 5 for the
-- first whose output the parents do not have.
spendsOf :: (KnownNetwork n) => Network n -> Tx n -> HashMap TxHash (TxData n) -> Either (Exposure n) [Spend n]
spendsOf net tx parents = mapM spend tx.inputs
  where
    spend i =
      case HashMap.lookup i.outpoint.hash parents of
        Just td
          | Just out <- nth (fromIntegral i.outpoint.index) td.tx.outputs ->
              Right
                Spend
                  { outpoint = i.outpoint,
                    lock = lockOf net out.script,
                    unspent = not (IntMap.member (fromIntegral i.outpoint.index) td.spenders)
                  }
        _ -> Left (Unplaced i.outpoint)
    nth n xs = case drop n xs of
      x : _ | n >= 0 -> Just x
      _ -> Nothing

-- | What the rules see of a locking script: its address, as the index files
-- it, or the P2PKH address of the key of a P2PK script, found after the
-- token prefix of Bitcoin Cash.
lockOf :: (KnownNetwork n) => Network n -> ByteString -> Lock n
lockOf net bytes = case scriptToAddressBS bytes of
  Right a
    | anchor a -> Ignored
    | otherwise -> Filed a
  Left _ -> maybe Ignored (Borrowed . pubKeyAddr) (payKey net bytes)

-- | The key of a P2PK locking script, after the token prefix on a network
-- of CashTokens.
payKey :: Network n -> ByteString -> Maybe PublicKey
payKey net bytes = do
  plain <-
    if isJust net.cashAddrPrefix
      then either (const Nothing) (Just . snd) (splitTokenData bytes)
      else Just bytes
  case decodeOutput =<< decodeSerial plain of
    Right (PayPK k) -> Just k
    _ -> Nothing

-- | The address that a lock counts under, for the exempt list and rule 1.
lockAddress :: Lock n -> Maybe (Address n)
lockAddress = \case
  Filed a -> Just a
  Borrowed a -> Just a
  Ignored -> Nothing

-- | A Taproot output: witness version 1 and a program of 32 bytes.
taproot :: Address n -> Bool
taproot = \case
  WitnessAddress 1 b -> B.length b == 32
  _ -> False

-- | A pay-to-anchor output: witness version 1 and a program of 2 bytes. It
-- has no key.
anchor :: Address n -> Bool
anchor = \case
  WitnessAddress 1 b -> B.length b == 2
  _ -> False

-- | The exempt list, each in its plain form: a token-aware address counts
-- as the plain address of the same script.
exemptSet :: [Address n] -> HashSet (Address n)
exemptSet = HashSet.fromList . map plainAddress

-- | Whether an address is exempt.
exempted :: HashSet (Address n) -> Address n -> Bool
exempted = flip HashSet.member
