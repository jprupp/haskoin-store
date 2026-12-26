-- |
-- Module      : Haskoin.Store.Bootstrap.Tokens
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The tokens of Bitcoin Cash (CashTokens) in a bootstrap: what the import
-- of the blocks up to the end height would have left in the run @tokens@
-- (@docs\/cashtokens.md@): the transactions of each category, its unspent
-- outputs, and the tokens of each category at each address, by address and
-- by category.
--
-- The tokens are a few million outputs, where the addresses are billions,
-- so they are in memory whole and need no buckets.
--
-- == What is read
--
-- Only the blocks from the first one where an output may hold tokens
-- (@firstTokenHeight@, one above @upgrade9Height@ of Bitcoin Cash Node):
-- each block is decoded with haskoin-core, with its undo record, which
-- gives the script of every output that it spends. An
-- output of a lower block with a valid token prefix is left out: the node
-- refuses to spend it (@bad-txns-vin-token-created-pre-activation@), and
-- no block before that one could spend tokens, so no lower block moved
-- any. The import of blocks by the store would index such an output; the
-- bootstrap follows the node.
--
-- == The same numbers as the import
--
-- 'txTokens' counts as the step of a block does
-- ("Haskoin.Store.Database.Step"), with the spends that the chain made
-- later already known:
--
-- * a transaction is in the history of every category that it spends or
--   makes, and counts once in the @count@ of each address and category
--   that it spends from or pays to;
-- * an output that holds tokens adds its fungible amount to @received@
--   of its address;
-- * an output that holds tokens and is still unspent at the end height
--   (the bits of the join say so) is an unspent output of its category, and adds its amount,
--   its non-fungible token and one output to the balance of its address.
--   The import adds these when the output is made and takes them off
--   when it is spent: the sum is the same.
--
-- An unspent output here is one that no input spends, as for the import,
-- and not a coin of the node: an output that holds tokens and whose
-- script starts with @OP_RETURN@ stays an output of its category, as the import keeps
-- it.
module Haskoin.Store.Bootstrap.Tokens
  ( -- * The tokens of a chain
    Tokens (..),
    noTokens,
    joinTokens,
    txTokens,
    blockSpends,
    chainTokens,

    -- * The run of the tokens
    tokenRecords,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (decode)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word64)
import Haskoin
  ( Address,
    Block (..),
    BlockHeader (..),
    BlockHeight,
    ChainFamily (..),
    KnownNetwork,
    Net,
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxOut (..),
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockFiles (BlockReader (..), Kind (..), notHeld, readBlockBytes, readUndoData)
import Haskoin.Store.Bootstrap.Numbers (placeNumber)
import Haskoin.Store.Bootstrap.Survey (pooled)
import Haskoin.Store.Data (BlockRef (..), TxRef (..), scriptTokens)
import Haskoin.Store.Database.Records
  ( TokensKey (..),
    addressBytes,
    addressKey,
    catTxMarker,
    encodeOutVal,
    encodeTokBal,
    tokensKey,
  )
import Haskoin.Store.Database.Types (OutVal (..), TokBalVal (..), addTokBalVal, defaultTokBalVal)
import Haskoin.Store.NodeFiles (decodeUndo)
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Prepared (prevOuts)
import Haskoin.Store.Settled.Build.SpendersFiles (isUnspent)

-- | What the tokens of some transactions leave in the run @tokens@.
data Tokens (n :: Net) = Tokens
  { -- | each category with each transaction that spends or makes some
    -- of its tokens
    txs :: !(Set (TxHash, TxRef)),
    -- | each unspent output that holds tokens, under its category
    outputs :: ![(TxHash, BlockRef, OutPoint, OutVal)],
    -- | the tokens of each category at each address
    balances :: !(Map (Address n, TxHash) TokBalVal)
  }

-- | No token.
noTokens :: Tokens n
noTokens = Tokens Set.empty [] Map.empty

-- | The tokens of two sets of transactions, which share none.
joinTokens :: Tokens n -> Tokens n -> Tokens n
joinTokens a b =
  Tokens
    { txs = Set.union a.txs b.txs,
      outputs = a.outputs <> b.outputs,
      balances = Map.unionWith addTokBalVal a.balances b.balances
    }

-- | The tokens of one transaction: see the head of the module. Takes
-- whether an output of the transaction is still unspent, by its index,
-- and the outputs that it spends, in the order of its inputs (none for a
-- coinbase).
txTokens :: (KnownNetwork n) => Network n -> (Word64 -> Bool) -> BlockRef -> Tx n -> [TxOut] -> Tokens n -> Tokens n
txTokens net unspent block tx spent acc
  | null spentTokens && null madeTokens = acc
  | otherwise =
      Tokens
        { txs = foldl' touch acc.txs categories,
          outputs = foldl' keep acc.outputs [(i, o, t) | (i, o, _, t) <- madeTokens, unspent i],
          balances = foldl' add acc.balances (counted <> received <> held)
        }
  where
    h = txHash tx
    ref = TxRef {block, txid = h}
    tokensOf o = scriptTokens net o.script
    addressOf o = either (const Nothing) Just (scriptToAddressBS o.script)
    spentTokens = [(addressOf o, t) | o <- spent, Just t <- [tokensOf o]]
    madeTokens = [(i, o, addressOf o, t) | (i, o) <- zip [0 ..] tx.outputs, Just t <- [tokensOf o]]
    both = spentTokens <> [(a, t) | (_, _, a, t) <- madeTokens]
    categories = Set.toList (Set.fromList [t.category | (_, t) <- both])
    counted =
      [ (k, defaultTokBalVal {count = 1})
      | k <- Set.toList (Set.fromList [(a, t.category) | (Just a, t) <- both])
      ]
    received = [((a, t.category), defaultTokBalVal {received = t.amount.get}) | (_, _, Just a, t) <- madeTokens]
    held = [((a, t.category), tokensIn t) | (i, _, Just a, t) <- madeTokens, unspent i]
    -- What these three keep is evaluated at once, and a script is
    -- copied: each would hold the decoded transaction and the bytes of
    -- the whole block otherwise.
    touch kept !category = let !tx' = ref in Set.insert (category, tx') kept
    keep kept (i, o, t) =
      let !category = t.category
          !point = OutPoint h (fromIntegral i)
          !value = OutVal o.value.get $! B.copy o.script
       in (category, block, point, value) : kept
    add m (k@(!_, !_), v) = Map.insertWith addTokBalVal k v m

-- | What an output that holds tokens adds to the balance of its address
-- while it is unspent.
tokensIn :: TokenData -> TokBalVal
tokensIn t = defaultTokBalVal {amount = t.amount.get, nfts = maybe 0 (const 1) t.nft, outputs = 1}

-- | The outputs that each transaction of a block spends, in its order,
-- from its undo record: none for the coinbase. 'Left' when they are not
-- all there, which the import refuses too
-- ('Haskoin.Store.Prepared.UndoNotRead'): no undo record for a block
-- that spends, a record that does not decode, or one with more or fewer
-- transactions or coins than the block spends.
blockSpends :: Network n -> Block n -> Maybe ByteString -> Either String [[Utxo]]
blockSpends net block = \case
  Nothing
    | all (null . prevOuts) block.txs -> Right (map (const []) block.txs)
    | otherwise -> Left "the block spends outputs, and has no undo record"
  Just bytes -> do
    lists <- either (Left . show) Right (decodeUndo net bytes)
    if map length ([] : lists) == map (length . prevOuts) block.txs
      then Right ([] : lists)
      else Left "its undo record does not have the outputs that the block spends"

-- | The tokens of the transactions of a block, each with the outputs that
-- it spends ('blockSpends'), and whether an output of the block is
-- unspent, by its position among the outputs of the block.
blockTokens ::
  (KnownNetwork n) => Network n -> BlockHeight -> [(Tx n, [Utxo])] -> (Word64 -> Bool) -> Tokens n -> Tokens n
blockTokens net height txs unspent start = go start 0 (zip [0 ..] txs)
  where
    go acc _ [] = acc
    go acc first ((position, (tx, spends)) : rest) =
      let ref = BlockRef {height, position}
          acc' = txTokens net (\i -> unspent (first + i)) ref tx (map (.output) spends) acc
       in acc' `seq` go acc' (first + fromIntegral (length tx.outputs)) rest

-- | The tokens of a chain, read from the block and undo files, so many
-- blocks at once: see the head of the module. Takes the blocks of the
-- chain and the number of the first output of each, by height, and the bits
-- of the unspent outputs that the join left. Nothing is read on a network without tokens. Throws an
-- 'IOError' for a block or an undo record that cannot be read, or an undo
-- record that is missing or short ('blockSpends').
chainTokens ::
  (KnownNetwork n) => Int -> BlockReader n -> V.Vector ChainBlock -> VS.Vector Word64 -> ByteString -> IO (Tokens n)
chainTokens atOnce folder chain firstOutputs bits
  | folder.network.chain /= BitcoinCash || first == 0 || first > end = pure noTokens
  | otherwise = do
      parts <- pooled atOnce (chunks [first .. end]) (foldMapM one)
      pure $! foldl' joinTokens noTokens parts
  where
    first = firstTokenHeight folder.network
    end = fromIntegral (V.length chain) - 1
    chunks [] = []
    chunks hs = let (a, b) = splitAt 256 hs in a : chunks b
    foldMapM f = go noTokens
      where
        go acc [] = pure acc
        go acc (x : xs) = f x acc >>= \acc' -> acc' `seq` go acc' xs
    one height acc = do
      let mapped = chain V.! fromIntegral height
          place = mapped.block.place
      raw <- readBlockBytes folder place >>= maybe (failed height (notHeld BlockFile place)) pure
      block <- either (failed height) pure (decode raw)
      undo <- forM mapped.undo $ \at -> readUndoData folder at block.header.prev >>= either (failed height) pure
      spends <- either (failed height) pure (blockSpends folder.network block undo)
      let unspent i = isUnspent bits (firstOutputs VS.! fromIntegral height + i)
      pure $! blockTokens folder.network height (zip block.txs spends) unspent acc
    failed :: BlockHeight -> String -> IO a
    failed height why = throwIO (userError ("the tokens of block " <> show height <> ": " <> why))

-- | The height of the first block where a coin may hold tokens, one above
-- the height @upgrade9Height@ of Bitcoin Cash Node (@chainparams.cpp@), on
-- each network of the library. A coin with valid tokens from a lower block
-- cannot be spent. Networks without tokens give 0.
firstTokenHeight :: Network n -> BlockHeight
firstTokenHeight net = case net.name of
  "bch" -> 792773
  "bchtest3" -> 1552788
  "bchtest4" -> 148044
  "bchchip" -> 121957
  "bchreg" -> 1
  _ -> 0

-- | The records of the run @tokens@ of a sediment folder, in the order of
-- their keys, as the steps of the blocks leave them: each category at
-- each address, by its key and by its bytes ('TokBalOf', 'HolderOf'),
-- the transactions of each category ('CatTxOf') and its unspent outputs
-- ('CatOutOf'), the transactions by tx number. Takes the keyed hash of the
-- folder's seed, and the number of the first transaction of each height,
-- then the count of the chain. 'Left' for a place outside the chain.
tokenRecords ::
  (KnownNetwork n) =>
  (ByteString -> ByteString) ->
  VS.Vector Word64 ->
  Tokens n ->
  Either String [(ByteString, ByteString)]
tokenRecords keyed firsts tokens = do
  txs <-
    sequence
      [(\n -> (tokensKey (CatTxOf c n), catTxMarker)) <$> numberOf ref.block | (c, ref) <- Set.toList tokens.txs]
  outs <-
    sequence
      [(\n -> (tokensKey (CatOutOf c n o.index), encodeOutVal v)) <$> numberOf b | (c, b, o, v) <- tokens.outputs]
  let balances =
        concat
          [ [ (tokensKey (TokBalOf (addressKey keyed a) c), encodeTokBal v),
              (tokensKey (HolderOf c (addressBytes a)), encodeTokBal v)
            ]
          | ((a, c), v) <- Map.toList tokens.balances
          ]
  pure (Map.toList (Map.fromList (txs <> outs <> balances)))
  where
    numberOf = \case
      BlockRef {height, position} -> placeNumber firsts height position
      _ -> Left "a token place in the mempool"
