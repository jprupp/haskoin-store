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
-- No block. All of it follows from the outputs that hold tokens and from the
-- transaction that spends each of them:
--
-- * the outputs are those that the scan kept, with their scripts
--   ("Haskoin.Store.Bootstrap.Coins"), whose tokens and address
--   'tokenOutput' takes from the script;
-- * the transaction that spends one is at its place in the @spenders@ table;
-- * the index of an unspent one in its transaction is its position in its
--   block less that of the first output of the transaction, which the @txs@
--   table has.
--
-- The two tables are read in the order of their numbers, and only where they
-- have something that is asked ('readRecords').
--
-- An output with a valid token prefix that is below the first block where an
-- output may hold tokens (@firstTokenHeight@, one above @upgrade9Height@ of
-- Bitcoin Cash Node) is left out: the node refuses to spend it
-- (@bad-txns-vin-token-created-pre-activation@). The import of blocks by the
-- store would index such an output; the bootstrap follows the node.
--
-- == The same numbers as the import
--
-- The step of a block ("Haskoin.Store.Database.Step") counts from its
-- transactions, and this from the outputs:
--
-- * a transaction is in the history of every category that it spends or
--   makes, and counts once in the @count@ of each address and category
--   that it spends from or pays to: here, the different transactions among
--   those that make and those that spend the outputs of the category, or of
--   the address and category;
-- * an output that holds tokens adds its fungible amount to @received@
--   of its address;
-- * an output that holds tokens and is still unspent at the end height is an
--   unspent output of its category, and adds its amount,
--   its non-fungible token and one output to the balance of its address.
--   The import adds these when the output is made and takes them off
--   when it is spent: the sum is the same.
--
-- An unspent output here is one that no input spends, as for the import,
-- and not a coin of the node: an output that holds tokens and whose
-- script starts with @OP_RETURN@ stays an output of its category, as the import keeps
-- it.
module Haskoin.Store.Bootstrap.Tokens
  ( -- * The outputs that hold tokens
    TokenOutput (..),
    tokenOutput,

    -- * The tokens of a chain
    Tokens,
    Category (..),
    Holder (..),
    Tables (..),
    chainTokens,

    -- * The run of the tokens
    tokenRecords,
  )
where

import Control.Exception (throwIO)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List (partition, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Word (Word32, Word64, Word8)
import Foreign.Ptr (Ptr, plusPtr)
import Haskoin
  ( Address,
    BlockHeight,
    KnownNetwork,
    Net,
    Network,
    TokenAmount (..),
    TokenData (..),
    TxHash,
    scriptToAddressBS,
  )
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.Survey (pooled)
import Haskoin.Store.Data (scriptTokens)
import Haskoin.Store.Database.Records
  ( TokensKey (..),
    addressBytes,
    addressKey,
    catTxMarker,
    encodeOutVal,
    encodeTokBal,
    tokensKey,
    txRecordSize,
  )
import Haskoin.Store.Database.Types (OutVal (..), TokBalVal (..), addTokBalVal, defaultTokBalVal)
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32)
import Haskoin.Store.Settled.Files.Spenders (noSpender, spenderSize)
import System.Posix.IO (OpenMode (ReadOnly))

-- | An output that holds tokens.
data TokenOutput (n :: Net) = TokenOutput
  { -- | the number of its transaction
    tx :: !Word32,
    -- | its number among the outputs of the chain
    output :: !Word64,
    -- | its position among the outputs of its block
    position :: !Word32,
    -- | the category of its tokens
    category :: !TxHash,
    -- | its address, if its script has one
    address :: !(Maybe (Address n)),
    -- | what it adds to the balance of its address while it is unspent
    held :: !TokBalVal,
    -- | its amount and its script, only of an output that nothing spends
    unspent :: !(Maybe OutVal)
  }

-- | The output that holds tokens of a script at a height: takes the number
-- of its transaction, its number among the outputs of the chain, its
-- position in its block, whether nothing spends it, and its amount in
-- satoshis. 'Nothing' when the script has no valid token prefix, or the
-- block is below the first one where an output may hold tokens. Holds
-- nothing of the script given, but a copy of it for an unspent output.
tokenOutput ::
  (KnownNetwork n) =>
  Network n -> BlockHeight -> Word32 -> Word64 -> Word32 -> Bool -> Word64 -> ByteString -> Maybe (TokenOutput n)
tokenOutput net height tx output position isUnspent amount script
  | first == 0 || height < first = Nothing
  | otherwise = case scriptTokens net script of
      Nothing -> Nothing
      -- made now, so that it does not hold the scripts of its file
      Just tokens -> Just $! made tokens
  where
    first = firstTokenHeight net
    made tokens =
      TokenOutput
        { tx,
          output,
          position,
          category = tokens.category,
          address = either (const Nothing) (Just $!) (scriptToAddressBS script),
          held = defaultTokBalVal {amount = tokens.amount.get, nfts = maybe 0 (const 1) tokens.nft, outputs = 1},
          unspent = if isUnspent then Just $! OutVal amount $! B.copy script else Nothing
        }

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

-- | The tokens of a chain, by category.
type Tokens n = Map TxHash (Category n)

-- | The tokens of a category.
data Category (n :: Net) = Category
  { -- | the numbers of the transactions that spend or make some of them
    txs :: !IntSet,
    -- | the unspent outputs, by the number of the transaction and the index
    -- there
    outputs :: !(Map (Word32, Word32) OutVal),
    -- | the tokens at each address
    holders :: !(Map (Address n) Holder)
  }

-- | The tokens of a category at an address: the numbers of the transactions
-- that spend or make some of them, and their balance, whose @count@ is 0
-- here: it is the size of that set.
data Holder = Holder
  { txs :: !IntSet,
    balance :: !TokBalVal
  }

-- | The files of the two tables that the tokens need.
data Tables = Tables
  { txs :: !FilePath,
    spenders :: !FilePath
  }

-- | The tokens of a chain, from all the outputs that hold some, in any
-- order, with so many threads that read the tables: see the head of the
-- module. Throws an 'IOError' or a t'FileError' for a table that does not
-- have what the outputs say.
chainTokens :: Int -> Tables -> [TokenOutput n] -> IO (Tokens n)
chainTokens threads tables made = do
  let (spent, unspent) = partition (\o -> isNothing o.unspent) made
  spentBy <- readRecords threads tables.spenders spenderSize (.output) spent $ \record _ -> do
    spender <- peekBE32 record 0
    if spender == noSpender
      then throwIO (FileError tables.spenders "a spent output has no spender")
      else pure spender
  indexes <- readRecords threads tables.txs txRecordSize (fromIntegral . (.tx)) unspent $ \record o -> do
    first <- peekBE32 record (txRecordSize - 4)
    if first > o.position
      then throwIO (FileError tables.txs "a transaction starts after its output")
      else pure (o.position - first)
  pure $! foldl' keep (foldl' spend Map.empty spentBy) indexes
  where
    spend tokens (o, spender) =
      touch o (IntSet.fromList [fromIntegral o.tx, fromIntegral spender]) received Map.empty tokens
      where
        received = defaultTokBalVal {received = o.held.amount}
    keep tokens (o, index) =
      touch o (IntSet.singleton (fromIntegral o.tx)) o.held {received = o.held.amount} coin tokens
      where
        coin = maybe Map.empty (Map.singleton (o.tx, index)) o.unspent
    -- one more output of a category: the transactions that make and spend it,
    -- what it adds to the balance of its address, and itself when unspent
    touch o txs balance coin = Map.insertWith (const add) o.category (add (Category IntSet.empty Map.empty Map.empty))
      where
        add c =
          Category
            { txs = IntSet.union txs c.txs,
              outputs = Map.union coin c.outputs,
              holders = maybe c.holders (\a -> Map.insertWith join a Holder {txs, balance} c.holders) o.address
            }
        join a b = Holder {txs = IntSet.union a.txs b.txs, balance = addTokBalVal a.balance b.balance}

-- | Reads a record of a table for each item, by its number, and gives each
-- item with what the action makes of the bytes of its record.
--
-- The items are taken in the order of their numbers and read in pieces of the
-- file of up to a mebibyte, each from the record of one item to that of a
-- later one, by so many threads.
readRecords :: Int -> FilePath -> Int -> (item -> Word64) -> [item] -> (Ptr Word8 -> item -> IO a) -> IO [(item, a)]
readRecords threads path size number items action =
  concat <$> pooled threads (pieces (sortOn number items)) piece
  where
    place = (* size) . fromIntegral . number
    pieces = \case
      [] -> []
      items'@(first : _) ->
        let (these, others) = span (\item -> place item + size - place first <= pieceBytes) items'
         in (place first, these) : pieces others
    piece (start, these) = do
      let bytes = place (last these) + size - start
      withMemory bytes $ \memory -> do
        withFd path ReadOnly $ \fd -> readAt path fd start memory bytes
        mapM (\item -> action (memory `plusPtr` (place item - start)) item >>= \ !a -> pure (item, a)) these
    pieceBytes = 1024 * 1024

-- | The records of the run @tokens@ of a sediment folder, in the order of
-- their keys, as the steps of the blocks leave them: each category at
-- each address, by its key and by its bytes ('TokBalOf', 'HolderOf'),
-- the transactions of each category ('CatTxOf') and its unspent outputs
-- ('CatOutOf'), the transactions by tx number. Takes the keyed hash of the
-- folder's seed.
tokenRecords :: (KnownNetwork n) => (ByteString -> ByteString) -> Tokens n -> [(ByteString, ByteString)]
tokenRecords keyed tokens = Map.toList (Map.fromList (concatMap records (Map.toList tokens)))
  where
    records (c, category) =
      [(tokensKey (CatTxOf c (fromIntegral n)), catTxMarker) | n <- IntSet.toList category.txs]
        <> [(tokensKey (CatOutOf c n index), encodeOutVal v) | ((n, index), v) <- Map.toList category.outputs]
        <> concat
          [ [(tokensKey (TokBalOf (addressKey keyed a) c), value), (tokensKey (HolderOf c (addressBytes a)), value)]
          | (a, holder) <- Map.toList category.holders,
            let value = encodeTokBal holder.balance {count = fromIntegral (IntSet.size holder.txs)}
          ]
