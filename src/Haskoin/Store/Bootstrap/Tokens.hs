-- |
-- Module      : Haskoin.Store.Bootstrap.Tokens
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The tokens of Bitcoin Cash (CashTokens) in a bootstrap: what the import
-- of the blocks up to the end height would have left in the four token
-- indexes of the database (@docs\/cashtokens.md@): the transactions of each
-- category (@cat-tx@), its unspent outputs (@cat-out@), and the tokens of
-- each category at each address (@tok-bal@, and @holder@ category first).
--
-- == Why the indexes of the database, and not settled files
--
-- The routes of the tokens already read these four indexes, and the tip
-- layer goes on writing them block after block: a bootstrap that fills
-- them gives the routes their answer, and the import of the next
-- block finds what it adds to. And they are small: the tokens are a few
-- million outputs, where the addresses are billions, so they need neither
-- the buckets nor the kernels in C of the settled files.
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
-- 'txTokens' is @addChainTx@ of "Haskoin.Store.Database.Rocks.Logic" for the tokens, with
-- the spends that the chain made later already known:
--
-- * a transaction is in the history of every category that it spends or
--   makes, and counts once in the @count@ of each address and category
--   that it spends from or pays to;
-- * an output that holds tokens adds its fungible amount to @received@
--   of its address;
-- * an output that holds tokens and is still unspent at the end height
--   (the bits of the join say so) is in @cat-out@, and adds its amount,
--   its non-fungible token and one output to the balance of its address.
--   The import adds these when the output is made and takes them off
--   when it is spent: the sum is the same.
--
-- An unspent output here is one that no input spends, as for the import,
-- and not a coin of the node: an output that holds tokens and whose
-- script starts with @OP_RETURN@ stays in @cat-out@, as the import keeps
-- it.
module Haskoin.Store.Bootstrap.Tokens
  ( -- * The tokens of a chain
    Tokens (..),
    noTokens,
    joinTokens,
    txTokens,
    blockSpends,
    chainTokens,

    -- * Into the database
    tokenOps,

    -- * Into a sediment folder
    tokenRecords,
  )
where

import Control.Exception (throwIO)
import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.Bytewise (decode)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Vector.Storable qualified as VS
import Data.Word (Word64)
import Database.RocksDB (BatchOp, DB)
import Database.RocksDB.Query (insertOpCF)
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
import Haskoin.Store.BlockFiles (BlockReader (..), readBlockBytes, readUndoData)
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
import Haskoin.Store.Database.Rocks.Reader (catOutCF, catTxCF, holderCF, tokBalCF)
import Haskoin.Store.Database.Types
  ( CatOutKey (..),
    CatTxKey (..),
    HolderKey (..),
    OutVal (..),
    TokBalKey (..),
    TokBalVal (..),
    addTokBalVal,
    defaultTokBalVal,
  )
import Haskoin.Store.NodeFiles (decodeUndo)
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Prepared (prevOuts)
import Haskoin.Store.Settled.Build.SpendersFiles (isUnspent)
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..), Blocks, blockAt)

-- | What the tokens of some transactions leave in the four indexes.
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
        { txs = foldl' (flip Set.insert) acc.txs [(c, ref) | c <- categories],
          outputs = [entry i o t | (i, o, _, t) <- madeTokens, unspent i] <> acc.outputs,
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
    entry i o t = (t.category, block, OutPoint h (fromIntegral i), OutVal o.value.get o.script)
    add m (k, v) = Map.insertWith addTokBalVal k v m

-- | What an output that holds tokens adds to the balance of its address
-- while it is unspent, as 'Haskoin.Store.Database.Rocks.Logic.tokensIn' counts it.
tokensIn :: TokenData -> TokBalVal
tokensIn t = defaultTokBalVal {amount = t.amount.get, nfts = maybe 0 (const 1) t.nft, outputs = 1}

-- | The outputs that each transaction of a block spends, in its order,
-- from its undo record: none for the coinbase. 'Left' when they are not
-- all there, which the import refuses too
-- ('Haskoin.Store.Prepared.BlockNotInFiles'): no undo record for a block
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

-- | The tokens of the chain up to the end height of the table of blocks,
-- read from the block and undo files, so many blocks at once: see the
-- head of the module. Takes the bits of the unspent outputs that the join
-- left. Nothing is read on a network without tokens. Throws an
-- 'IOError' for a block or an undo record that cannot be read, or an undo
-- record that is missing or short ('blockSpends').
chainTokens :: (KnownNetwork n) => Int -> BlockReader n -> Blocks -> BlockHeight -> ByteString -> IO (Tokens n)
chainTokens atOnce folder blocks end bits
  | folder.network.chain /= BitcoinCash || first == 0 || first > end = pure noTokens
  | otherwise = do
      parts <- pooled atOnce (chunks [first .. end]) (foldMapM one)
      pure $! foldl' joinTokens noTokens parts
  where
    first = firstTokenHeight folder.network
    chunks [] = []
    chunks hs = let (a, b) = splitAt 256 hs in a : chunks b
    foldMapM f = go noTokens
      where
        go acc [] = pure acc
        go acc (x : xs) = f x acc >>= \acc' -> acc' `seq` go acc' xs
    one height acc = case blockAt blocks height of
      Nothing -> failed height "the table of blocks has no record for it"
      Just entry -> do
        raw <- readBlockBytes folder entry.block >>= maybe (failed height "the block is not whole in its file") pure
        block <- either (failed height) pure (decode raw)
        undo <- forM entry.undo $ \place ->
          readUndoData folder place block.header.prev >>= either (failed height) pure
        spends <- either (failed height) pure (blockSpends folder.network block undo)
        let unspent i = isUnspent bits (entry.firstOutput + i)
        pure $! blockTokens folder.network height (zip block.txs spends) unspent acc
    failed :: BlockHeight -> String -> IO a
    failed height why = throwIO (userError ("the tokens of block " <> show height <> ": " <> why))

-- | The writes of the tokens into the four indexes. The balances are
-- written whole, under both keys: the database is new.
tokenOps :: (KnownNetwork n) => DB -> Tokens n -> [BatchOp]
tokenOps db tokens =
  [insertOpCF (catTxCF db) (CatTxKey c t) () | (c, t) <- Set.toList tokens.txs]
    <> [insertOpCF (catOutCF db) (CatOutKey c b p) v | (c, b, p, v) <- tokens.outputs]
    <> concat
      [ [insertOpCF (tokBalCF db) (TokBalKey a c) v, insertOpCF (holderCF db) (HolderKey c a) v]
      | ((a, c), v) <- Map.toList tokens.balances
      ]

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
tokenRecords :: (KnownNetwork n) => (ByteString -> ByteString) -> VS.Vector Word64 -> Tokens n -> Either String [(ByteString, ByteString)]
tokenRecords keyed firsts tokens = do
  txs <- sequence [(\n -> (tokensKey (CatTxOf c n), catTxMarker)) <$> numberOf ref.block | (c, ref) <- Set.toList tokens.txs]
  outs <- sequence [(\n -> (tokensKey (CatOutOf c n o.index), encodeOutVal v)) <$> numberOf b | (c, b, o, v) <- tokens.outputs]
  let balances =
        concat
          [ [(tokensKey (TokBalOf (addressKey keyed a) c), encodeTokBal v), (tokensKey (HolderOf c (addressBytes a)), encodeTokBal v)]
          | ((a, c), v) <- Map.toList tokens.balances
          ]
  pure (Map.toList (Map.fromList (txs <> outs <> balances)))
  where
    numberOf = \case
      BlockRef {height, position} -> placeNumber firsts height position
      _ -> Left "a token place in the mempool"
