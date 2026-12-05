-- |
-- Module      : Haskoin.Store.Settled.Read
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The questions of the web server, answered from the settled files alone,
-- as values of the types of "Haskoin.Store.Data" (haskoin-core).
--
-- == The problem
--
-- After a bootstrap, the database of the store holds nothing of the chain
-- below the end height: the history is in the settled files
-- (@docs\/bootstrap.md@). The web server answers from the database
-- through a t'Haskoin.Store.Common.StoreRead'. This module gives what the
-- settled files say, so that a reader of the store can take the part of
-- each answer that is below the fold from them
-- ("Haskoin.Store.Database.Query.Settled").
--
-- == The design
--
-- A t'Generation' is one set of settled files, named by its manifest,
-- open, with the block files of the store that their table of blocks
-- points into. Every function takes one, so that an answer is of one
-- generation. Each answers for the settled blocks only: a block above the
-- end height is not there, an output spent above it is unspent here, and
-- the mempool is not looked at. The reader of the store lays the tip
-- layer and the pool over these answers.
--
-- The readers are those of haskoin-indexer, taken into the store
-- ("Haskoin.Store.Settled.Read.Index", "Haskoin.Store.Settled.Read.Txs",
-- "Haskoin.Store.Settled.Read.Blocks",
-- "Haskoin.Store.Settled.Read.Addresses"), and the joins of this module
-- are those of its module @Haskoin.Indexer.Answers@, without its tip
-- layer and its mempool.
--
-- The history of addresses is asked for with a t'TxPage': where it
-- starts, how many transactions to skip, and how many to give. The
-- reader of the store skips what the pool and the tip layer gave, which
-- are newer, and asks for the rest of the page. The history is made of
-- transaction numbers, which are in the order of the chain: the
-- histories of several addresses are joined on them, the offset is
-- skipped by rank, and only the transactions of the page are read, for
-- their ids ("Haskoin.Store.Settled.Read.History"). The unspent outputs
-- are asked for with a t'Want': where the list starts, and how many
-- outputs at least; the reader of the store cuts the page after it
-- joined the tip layer and the pool.
--
-- == Two scripts with one key
--
-- An address file names a record by the first 12 bytes of the SHA-256 of
-- a script ("Haskoin.Store.Settled.Scan.AddressKey"). Two scripts with
-- the same 12 bytes share a record, and its totals and lists are those of
-- both. A search for a second script with the key of a given one takes
-- 2^96 attempts, but a search for two scripts that share a key takes
-- 2^48: anyone can make two addresses of his own that do. The rule:
--
-- 1. The manifest lists the keys of the exact path: those that two
--    scripts of the settled blocks share, and those whose record holds
--    two transactions of one id ("Haskoin.Store.Settled.Files.Manifest").
--    For such a key, every answer is made on the exact path
--    ('exactAddress'): every transaction of the record is read, with the
--    outputs that it spends, and only what pays or spends the address
--    asked is kept. Its balance is counted from what is kept.
-- 2. The record of any other key holds the outputs of one script. Its
--    history and its count are those of the record, once one of its
--    outputs shows that the script is the address asked
--    ('recordWitness'): an address that no settled block pays can have
--    the key of one that a block pays, and has no history.
-- 3. A list of unspent outputs compares each output with the address
--    asked, by its address and not by its key, as before the manifest
--    listed the keys: an output that pays another address sends the
--    answer to the exact path.
-- 4. The balance of a key that is not listed is the start of the record,
--    with no transaction read. For an address that no settled block pays
--    and that has the key of one that a block pays, it is the balance of
--    the other: the one case that is not exact
--    (@docs\/settled-api.md@, "Two scripts with one key").
module Haskoin.Store.Settled.Read
  ( -- * A generation
    Generation (..),
    openGeneration,
    openGenerationAt,
    withGeneration,
    generationOf,
    settledTop,

    -- * Blocks
    TxList (..),
    blockAtHeight,
    settledHash,
    settledHeader,
    blockByHash,
    blockTransactions,
    blockTxBytes,
    rawBlock,

    -- * Transactions
    txData,
    txDataMany,
    txRef,
    shortIdTxs,
    rawTx,
    rawTxs,
    spenderOf,
    unspentAt,

    -- * Addresses
    TxPage (..),
    everyTx,
    Want (..),
    wantAll,
    balance,
    balances,
    addressTxs,
    addressTxCount,
    addressUnspents,
    unspentOrder,
    exactAddress,
    Exact (..),
    Numbered (..),
    sharedBy,

    -- * Failures
    Failure (..),
    OpenFailure (..),
    describeFailure,
    describeOpenFailure,
  )
where

import Control.Monad (join, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as BSS
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.List (sortBy, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Ord (Down (..), comparing)
import Data.Serialize (encode)
import Data.Bits ((.|.))
import Data.Word (Word16, Word32, Word64, Word8, byteSwap32)
import Haskoin.Address (Address, addressToScriptBS, scriptToAddressBS)
import Haskoin.Block.Common (BlockHash, BlockHeader, BlockHeight, headerHash)
import Haskoin.Store.Data
  ( Balance (..),
    BlockData,
    BlockRef (..),
    Prev (..),
    Spender (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
  )
import Haskoin.Store.Settled.Files.Address.Join (Totals (..))
import Haskoin.Store.Settled.Files.Address.Lookup (Page (..))
import Haskoin.Store.Settled.Files.Blocks (BlockEntry (..))
import Haskoin.Store.Settled.Files.Manifest (Manifest (..))
import Haskoin.Store.Settled.Node.BlocksFolder (BlocksFolder, openBlocksFolder)
import Haskoin.Store.Settled.Read.Addresses
  ( KeyOf,
    Records (..),
    UnspentOutput (..),
    findRecords,
    hasRecord,
    historyPiece,
    recordNumbers,
    recordWitness,
    settledHistory,
    settledTotals,
    settledUnspent,
    txRefs,
    unspentTxs,
  )
import Haskoin.Store.Settled.Read.Blocks (TxList (..), blockData, blockRawTxs, blockTxs)
import Haskoin.Store.Settled.Read.Confirmed (Confirmed (..), settledOnly, settledTxidsIn)
import Haskoin.Store.Settled.Read.History (Numbers (..), distinctCount, distinctPage, noMore)
import Haskoin.Store.Settled.Read.Index
  ( Failure (..),
    Index (..),
    IndexFile (..),
    Lookup,
    OpenFailure (..),
    defect,
    describeFailure,
    describeOpenFailure,
    inParallel,
    nodeBlock,
    openIndex,
    orDefect,
    reopenIndex,
    runLookup,
    settingsAt,
    settingsFor,
  )
import Haskoin.Store.Settled.Read.Txs
  (SettledTx (..), findTx, fullTx, fullTxs, prevsMany, readTx, spendersFrom)
import Haskoin.Store.Settled.Files.Txids (idPrefix)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey, addressDigest, addressKey)
import Text.Printf (printf)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxOut (..))
import Haskoin.Util (eitherToMaybe)
import Haskoin.Store.NodeFiles.BlockTable (headerSize)

-- | One generation of settled files, open: see the head of the module.
data Generation = Generation
  { -- | the files, open
    index :: !Index,
    -- | the facts of the settled chain, from the files alone
    chain :: !Confirmed,
    -- | The address key of an output script: 'addressKey' of the
    -- network, as the build computed it. A test gives another, to make
    -- two scripts share a key.
    keyOf :: KeyOf,
    -- | The keys of the exact path, from the manifest: see the head of
    -- the module. A test that makes two scripts share a key lists it.
    exactKeys :: !(Set AddressKey),
    -- | How many numbers of a history a join reads at a time:
    -- 'historyPiece'. A test gives fewer, so that its short histories end
    -- pieces.
    pieceSize :: !Int
  }

-- | Opens the settled files of a folder, on the block files of the node
-- in another, with the action that closes them. The folder of the block
-- files is the one that the table of blocks names places in: the node's,
-- which the bootstrap read (@docs\/block-files.md@).
openGeneration :: Network -> FilePath -> FilePath -> IO (Either OpenFailure (Generation, IO ()))
openGeneration network settled blocks = do
  folder <- openBlocksFolder network blocks
  fmap (\(index, close) -> (generationOf index, close)) <$> openIndex (settingsFor settled) folder

-- | Opens the generation of the settled files of a folder that a
-- manifest names, a later one than a bootstrap's after a fold
-- ('Haskoin.Store.Settled.Fold.manifestOf'). The tables of first keys of
-- the base files are taken from a generation open already, if one is
-- given and names the same base files ('reopenIndex'): they are most of
-- the memory of a generation, and a fold does not change them.
openGenerationAt ::
  Network -> FilePath -> FilePath -> FilePath -> Maybe Generation -> IO (Either OpenFailure (Generation, IO ()))
openGenerationAt network settled manifest blocks before = do
  folder <- openBlocksFolder network blocks
  let settings = settingsAt settled manifest
  fmap (\(index, close) -> (generationOf index, close)) <$> case before of
    Nothing -> openIndex settings folder
    Just open -> reopenIndex settings folder open.index

-- | Opens the settled files of a folder on a folder of block files that is
-- open already, runs an action, and closes the settled files. The action
-- must not let a lookup run after it ends.
withGeneration :: FilePath -> BlocksFolder -> (Generation -> IO a) -> IO (Either OpenFailure a)
withGeneration settled folder action =
  openIndex (settingsFor settled) folder >>= \case
    Left failure -> pure (Left failure)
    Right (index, close) -> Right <$> (action (generationOf index) <* close)

-- | The generation of an index that is open.
generationOf :: Index -> Generation
generationOf index =
  Generation
    { index,
      chain = settledOnly index,
      keyOf = addressKey index.network,
      exactKeys = Set.fromList index.manifest.exactKeys,
      pieceSize = historyPiece
    }

-- | The last settled block: its height and its hash.
settledTop :: Generation -> (BlockHeight, BlockHash)
settledTop generation = (generation.index.manifest.height, generation.index.manifest.hash)

-------------------------------------------------------------------------------
-- Blocks
-------------------------------------------------------------------------------

-- | The settled block at a height, or 'Nothing' above the last one.
blockAtHeight :: Generation -> TxList -> BlockHeight -> IO (Either Failure (Maybe BlockData))
blockAtHeight generation list height = runLookup (blockData generation.chain list height)

-- | The hash of the settled block at a height, from the table of blocks in
-- memory, with no read.
settledHash :: Generation -> BlockHeight -> Maybe BlockHash
settledHash generation height = headerHash . (\entry -> entry.header) <$> generation.chain.entryAt height

-- | The header of the settled block at a height, from the table of blocks
-- in memory, with no read: what a search by time needs of a block. A
-- block read whole ('blockAtHeight') reads it from the node's files and
-- checks its merkle root, for its ids; a search that halves on a hundred
-- thousand blocks needs none of that. 'Nothing' above the last one.
settledHeader :: Generation -> BlockHeight -> Maybe BlockHeader
settledHeader generation height = (\entry -> entry.header) <$> generation.chain.entryAt height

-- | The settled block of a hash, or 'Nothing' for a block that is not a
-- settled block of the main chain.
blockByHash :: Generation -> TxList -> BlockHash -> IO (Either Failure (Maybe BlockData))
blockByHash generation list hash = case generation.chain.heightOfHash hash of
  Nothing -> pure (Right Nothing)
  Just height -> blockAtHeight generation list height

-- | The transactions of a settled block, in their order in it, each with
-- its id, the outputs that it spends and the inputs of settled blocks
-- that spend its outputs. 'Nothing' for a block that is not settled.
blockTransactions :: Generation -> BlockHash -> IO (Either Failure (Maybe [(TxHash, TxData)]))
blockTransactions generation hash = case generation.chain.heightOfHash hash of
  Nothing -> pure (Right Nothing)
  Just height -> runLookup (blockTxs generation.chain height)

-- | The transactions of a settled block as the bytes of the network, in
-- their order in it, cut out of one read of the whole block, whose merkle
-- root is compared with its header. 'Nothing' for a block that is not
-- settled. A transaction read alone ('rawTx') costs a lookup of its id
-- and a read of its own: this is for all the transactions of a block.
blockTxBytes :: Generation -> BlockHash -> IO (Either Failure (Maybe [ByteString]))
blockTxBytes generation hash = runLookup $ case generation.chain.heightOfHash hash >>= generation.chain.entryAt of
  Nothing -> pure Nothing
  Just entry -> Just <$> blockRawTxs generation.index entry

-- | A settled block as the bytes of the network, with one read of the
-- block files. Its header is compared with the table of blocks.
rawBlock :: Generation -> BlockHash -> IO (Either Failure (Maybe ByteString))
rawBlock generation hash = runLookup $ case generation.chain.heightOfHash hash >>= generation.chain.entryAt of
  Nothing -> pure Nothing
  Just entry -> do
    bytes <- nodeBlock generation.index entry.block
    unless (BS.take headerSize bytes == encode entry.header && headerHash entry.header == hash) $
      defect TableOfBlocks "the block files do not hold the block at the place of its record"
    pure (Just bytes)

-------------------------------------------------------------------------------
-- Transactions
-------------------------------------------------------------------------------

-- | A settled transaction, with the outputs that it spends and the inputs
-- of settled blocks that spend its outputs, or 'Nothing'. The file of ids
-- holds 8 bytes of each id: the transaction is read and its whole id
-- compared ("Haskoin.Store.Settled.Read.Txs").
txData :: Generation -> TxHash -> IO (Either Failure (Maybe TxData))
txData generation txid = runLookup (findTx generation.chain txid >>= traverse (fullTx generation.chain))

-- | Settled transactions, in the order of the ids, read several at once:
-- 'txData' for each id, with the same answers. An id asked twice is read
-- once, and the undo data of a block once for all the transactions of
-- that block ('fullTxs'): read for each transaction, it made a request
-- for many transactions of one block cost the square of their count.
txDataMany :: Generation -> [TxHash] -> IO (Either Failure [Maybe TxData])
txDataMany generation txids = runLookup $ do
  let unique = nubOrd txids
  found <- catMaybes <$> inParallel generation.index (findTx generation.chain) unique
  datas <- fullTxs generation.chain found
  let byId = Map.fromList (zip (map (\tx -> tx.txid) found) datas)
  pure [Map.lookup txid byId | txid <- txids]

-- | The settled transactions whose id starts with 53 bits, the short id of
-- Blockchain.info: its first 6 bytes, and the 5 high bits of the seventh
-- as a byte whose 3 low bits are clear
-- ('Haskoin.Store.Database.Types.decodeTxKey'). Each with its id, in no
-- order, and once: of two transactions with one id, the later, as
-- 'txData' finds it.
--
-- The file of ids is sorted by the first 8 bytes of each id, so the
-- transactions of a short id are the records of one range of those 8
-- bytes, in one read ('settledTxidsIn'); then each is read and its
-- whole id hashed, as for 'txData'. A record whose transaction does not
-- have its 8 bytes is a defect of the file.
shortIdTxs :: Generation -> (Word32, Word16) -> Word8 -> IO (Either Failure [(TxHash, TxData)])
shortIdTxs generation (high4, low2) seventh = runLookup $ do
  records <- settledTxidsIn generation.index (start <> BS.pack [seventh, 0]) (start <> BS.pack [seventh .|. 7, 0xff])
  found <- inParallel generation.index checked records
  let unique = nubOrdOn (\tx -> tx.txid) found
  datas <- fullTxs generation.chain unique
  pure (zip (map (\tx -> tx.txid) unique) datas)
  where
    start = encode high4 <> encode low2
    checked (prefix, number) = do
      found <- readTx generation.chain TxidsFile number
      unless (idPrefix found.txid == prefix) $
        defect TxidsFile (printf "it gives transaction %d for an id that the transaction does not start with" number)
      pure found

-- | Where a settled transaction is, or 'Nothing': for the start of a page.
txRef :: Generation -> TxHash -> IO (Either Failure (Maybe BlockRef))
txRef generation txid =
  runLookup (fmap (\found -> BlockRef {height = found.height, position = found.position}) <$> findTx generation.chain
        txid)

-- | A settled transaction as the bytes of the network, as its block holds
-- them, or 'Nothing'.
rawTx :: Generation -> TxHash -> IO (Either Failure (Maybe ByteString))
rawTx generation txid = runLookup (fmap (\found -> found.raw) <$> findTx generation.chain txid)

-- | Settled transactions as the bytes of the network, in the order of
-- the ids: 'rawTx' for each, looked up several at once ('inParallel').
rawTxs :: Generation -> [TxHash] -> IO (Either Failure [Maybe ByteString])
rawTxs generation txids =
  runLookup (map (fmap (\found -> found.raw)) <$> inParallel generation.index (findTx generation.chain) txids)

-- | The input of a settled block that spends an output of a settled
-- transaction, or 'Nothing'.
spenderOf :: Generation -> OutPoint -> IO (Either Failure (Maybe Spender))
spenderOf generation outpoint = runLookup $ do
  found <- findTx generation.chain outpoint.hash
  case found of
    Just tx | fromIntegral outpoint.index < length tx.tx.outputs -> do
      numbers <- generation.chain.spenders
            (tx.block.firstOutput + fromIntegral tx.firstOutput + fromIntegral outpoint.index) 1
      case numbers of
        [Just number] -> fmap headMaybe (spendersFrom generation.chain (const Nothing) [(outpoint, number)])
        _ -> pure Nothing
    _ -> pure Nothing
  where
    headMaybe = \case
      spender : _ -> Just spender
      [] -> Nothing

-- | An output of a settled transaction that no settled block spends, or
-- 'Nothing'.
unspentAt :: Generation -> OutPoint -> IO (Either Failure (Maybe Unspent))
unspentAt generation outpoint = runLookup $ do
  found <- findTx generation.chain outpoint.hash
  case found of
    Just tx | output : _ <- drop (fromIntegral outpoint.index) tx.tx.outputs -> do
      numbers <- generation.chain.spenders
            (tx.block.firstOutput + fromIntegral tx.firstOutput + fromIntegral outpoint.index) 1
      pure $ case numbers of
        [Nothing] ->
          Just
            Unspent
              { block = BlockRef {height = tx.height, position = tx.position},
                outpoint,
                value = output.value,
                script = output.script,
                address = eitherToMaybe (scriptToAddressBS generation.index.network output.script)
              }
        _ -> Nothing
    _ -> pure Nothing

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | Which entries of a list of the settled files a question wants. A list
-- is newest first.
data Want = Want
  { -- | Only the entries at or below this place in the chain. 'Nothing',
    -- or a place above the last settled block, for the newest entries.
    from :: !(Maybe BlockRef),
    -- | how many entries at least, from there; 'maxBound' for all
    count :: !Int
  }
  deriving (Eq, Show)

-- | Every entry of a list.
wantAll :: Want
wantAll = Want {from = Nothing, count = maxBound}

-- | The transaction number at or below a place in the chain, for a page:
-- 'Nothing' for a place above the settled blocks, or none; @Just
-- Nothing@ for a place below every settled transaction, where a page is
-- empty.
numberAt :: Confirmed -> Maybe BlockRef -> Maybe (Maybe Word32)
numberAt chain = \case
  Just BlockRef {height, position}
    | height <= chain.best -> case chain.entryAt height of
        Just entry
          | entry.txCount > 0 -> Just (Just (entry.firstTx + min position (entry.txCount - 1)))
        _ -> Just Nothing
  _ -> Nothing

-- | The key of an address in the address files: none for an address with
-- no script.
keyOf :: Generation -> Address -> Maybe AddressKey
keyOf generation address = addressToScriptBS address >>= generation.keyOf

-- | The balance of an address in the settled blocks, or 'Nothing' for an
-- address that no settled block pays: the start of its record, with one
-- read of each address file. For a key of the exact path, the balance is
-- counted on the exact path. See the head of the module for an address
-- that shares its record.
balance :: Generation -> Address -> IO (Either Failure (Maybe Balance))
balance generation address = runLookup (balanceOf generation address)

-- | 'Haskoin.Store.Settled.Read.balance' for several addresses, in their
-- order, looked up several at once ('inParallel'): a list of balances read
-- one after the other waited for each read of the address files in turn.
balances :: Generation -> [Address] -> IO (Either Failure [Maybe Balance])
balances generation addresses = runLookup (inParallel generation.index (balanceOf generation) addresses)

-- | The lookup of 'Haskoin.Store.Settled.Read.balance'.
balanceOf :: Generation -> Address -> Lookup (Maybe Balance)
balanceOf generation address = case keyOf generation address of
  Nothing -> pure Nothing
  Just key
    | key `Set.member` generation.exactKeys -> do
        exact <- exactAddress generation key address
        pure (if null exact.history then Nothing else Just exact.totals)
    | otherwise -> do
        records <- findRecords generation.index key
        if not (hasRecord records)
          then pure Nothing
          else do
            totals <- orDefect AddressFile (settledTotals records)
            pure
              ( Just
                  Balance
                    { address,
                      confirmed = totals.balance,
                      unconfirmed = 0,
                      utxo = totals.unspentCount,
                      txs = totals.txCount,
                      received = totals.received
                    }
              )

-- | Which transactions of the history of addresses a page wants. A
-- history is newest first.
data TxPage = TxPage
  { -- | Only the transactions at or below this place in the chain.
    -- 'Nothing', or a place above the last settled block, for the
    -- newest.
    from :: !(Maybe BlockRef),
    -- | how many transactions to leave out first, from there
    skip :: !Int,
    -- | how many transactions at most, after them; 'maxBound' for all
    limit :: !Int
  }
  deriving (Eq, Show)

-- | Every transaction of a history.
everyTx :: TxPage
everyTx = TxPage {from = Nothing, skip = 0, limit = maxBound}

-- | The transactions of addresses in the settled blocks, newest first,
-- each once: the page that a t'TxPage' says.
--
-- The histories are joined on their transaction numbers, which are in
-- the order of the chain, and the offset is skipped by rank: only the
-- transactions of the page are read, for their ids. One address skips
-- with the table of the blocks of its record; several decode the
-- numbers of the offset of each, a piece at a time, and hold no more
-- than a piece of each ("Haskoin.Store.Settled.Read.History").
addressTxs :: Generation -> [Address] -> TxPage -> IO (Either Failure [TxRef])
addressTxs generation addresses page = runLookup $ case numberAt generation.chain page.from of
  Just Nothing -> pure []
  _ | page.limit <= 0 -> pure []
  bound -> do
    let from = join bound
    numbers <- case askedOf generation addresses of
      [one] ->
        historyOf generation from one >>= \case
          NoHistory -> pure []
          Listed listed -> pure (take page.limit (drop page.skip (onePerId [listed])))
          InRecord records ->
            settledHistory generation.index records Page {from, skip = page.skip, limit = page.limit}
      asked -> distinctPage page.skip page.limit =<< opened generation from asked
    txRefs generation.chain numbers

-- | The count of the distinct transactions of addresses in the settled
-- blocks. The count of one address is the one of its record. Those of
-- several are joined on their numbers, as 'addressTxs' joins them, and no
-- transaction is read.
addressTxCount :: Generation -> [Address] -> IO (Either Failure Word64)
addressTxCount generation addresses = runLookup $ case askedOf generation addresses of
  [one] ->
    historyOf generation Nothing one >>= \case
      NoHistory -> pure 0
      Listed listed -> pure (fromIntegral (length (onePerId [listed])))
      InRecord records -> (\totals -> totals.txCount) <$> orDefect AddressFile (settledTotals records)
  asked -> fromIntegral <$> (distinctCount =<< opened generation Nothing asked)

-- | The keys of addresses, each address once. An address with no script
-- has no key, and no history.
askedOf :: Generation -> [Address] -> [(AddressKey, Address)]
askedOf generation addresses =
  nubOrdOn snd [(key, address) | address <- addresses, Just key <- [keyOf generation address]]

-- | Where the history of an address is in the settled blocks.
data History
  = -- | nowhere: no record has its key, or the record is of another
    -- address
    NoHistory
  | -- | Its transactions, newest first, read on the exact path: its key
    -- is one of the exact path.
    Listed ![(Word32, TxHash)]
  | -- | Its record, of a key that the manifest does not list: every
    -- number of the record is one of its transactions.
    InRecord !Records

-- | Where the history of an address is, at or below a transaction number
-- when one is given: see the head of the module. A key of the exact path
-- reads the whole record. Of a record of another key, one output is read,
-- to see that it pays the address ('recordWitness').
historyOf :: Generation -> Maybe Word32 -> (AddressKey, Address) -> Lookup History
historyOf generation from (key, address)
  | key `Set.member` generation.exactKeys = do
      exact <- exactAddress generation key address
      pure (Listed [(number, ref.txid) | (number, ref) <- exact.history, maybe True (number <=) from])
  | otherwise = do
      records <- findRecords generation.index key
      if not (hasRecord records)
        then pure NoHistory
        else do
          script <- recordWitness generation.chain generation.keyOf key records
          pure $
            if eitherToMaybe (scriptToAddressBS generation.index.network script) == Just address
              then InRecord records
              else NoHistory

-- | The numbers of transactions read on the exact path, newest first,
-- each id once, the newest of it. Two transactions have one id only in a
-- chain before BIP 34, which let two coinbases be the same; the history
-- of addresses gives each id once, as the store does. Every record that
-- holds such a transaction has a key of the exact path, so the other
-- histories of a join need no such care.
onePerId :: [[(Word32, TxHash)]] -> [Word32]
onePerId listed = map fst (nubOrdOn snd (sortOn (Down . fst) (concat listed)))

-- | The histories of addresses, each with its first piece read, several
-- at once, for a join: those with no transaction are left out. The
-- histories read on the exact path are one, with each id once
-- ('onePerId').
opened :: Generation -> Maybe Word32 -> [(AddressKey, Address)] -> Lookup [([Word32], Numbers Lookup)]
opened generation from asked = do
  found <- inParallel generation.index (historyOf generation from) asked
  let pieceOf records = (recordNumbers generation.pieceSize generation.index records from).next
  firsts <- catMaybes <$> inParallel generation.index pieceOf [records | InRecord records <- found]
  pure $ case onePerId [listed | Listed listed <- found] of
    [] -> firsts
    numbers -> (numbers, noMore) : firsts

-- | The unspent outputs of addresses in the settled blocks, in the order
-- of the store ('unspentOrder'), each once: so many at least from where
-- the list starts, as t'Want' says, and every other output of the
-- transaction of the last one, which the store may order before it.
addressUnspents :: Generation -> [Address] -> Want -> IO (Either Failure [Unspent])
addressUnspents generation addresses want = runLookup $ case numberAt generation.chain want.from of
  Just Nothing -> pure []
  bound -> do
    let from = join bound
    lists <- inParallel generation.index (unspentsOf from) (askedOf generation addresses)
    pure (sortBy unspentOrder (concat lists))
  where
    network = generation.index.network
    exactly from key address = do
      exact <- exactAddress generation key address
      pure [unspentOf network output | output <- exact.unspent, maybe True (\top -> output.number <= top) from]
    unspentsOf from (key, address)
      | key `Set.member` generation.exactKeys = exactly from key address
      | otherwise = do
          records <- findRecords generation.index key
          outputs <- settledUnspent generation.index records from want.count
          (found, shared) <- unspentTxs generation.chain generation.keyOf key address outputs
          if shared
            then exactly from key address
            else pure [unspentOf network Numbered {number, output} | (number, output) <- found]

-- | An unspent output, with the number of its transaction.
data Numbered = Numbered
  { number :: !Word32,
    output :: !UnspentOutput
  }

-- | An unspent output as the store gives it.
unspentOf :: Network -> Numbered -> Unspent
unspentOf network numbered =
  Unspent
    { block = BlockRef {height = output.height, position = output.position},
      outpoint = OutPoint {hash = output.txid, index = output.index},
      value = output.value,
      script,
      address = eitherToMaybe (scriptToAddressBS network script)
    }
  where
    output = numbered.output
    script = BSS.fromShort output.script

-- | The order of the store for unspent outputs, newest first: by block and
-- place in the block, falling, then by the bytes of the output point,
-- rising ('Haskoin.Store.Common.unspentKey'). The bytes of the index of
-- an output are least significant first, so output 256 of a transaction
-- comes before output 1. From @unspentOrder@ of haskoin-indexer.
unspentOrder :: Unspent -> Unspent -> Ordering
unspentOrder = comparing
      (\unspent -> Down (unspent.block, Down (unspent.outpoint.hash, byteSwap32 unspent.outpoint.index)))

-- | What the settled blocks say of one address of a shared record, read
-- whole: see the head of the module.
data Exact = Exact
  { -- | its transactions, newest first, each with its number
    history :: ![(Word32, TxRef)],
    -- | its unspent outputs, in the order of the record
    unspent :: ![Numbered],
    -- | its balance, from what is kept
    totals :: !Balance
  }

-- | The exact path for an address whose record may be shared: every
-- transaction of the record is read, with the outputs that it spends, and
-- kept when it pays the address or spends from it; every unspent output
-- of the record is read, and kept when it pays the address. The balance
-- is counted from what is kept. Its cost is that of the whole record: it
-- is for a shared record only.
exactAddress :: Generation -> AddressKey -> Address -> Lookup Exact
exactAddress generation key address = do
  records <- findRecords generation.index key
  numbers <- settledHistory generation.index records Page {from = Nothing, skip = 0, limit = maxBound}
  kept <- concat <$> mapM keepSome (inGroups numbers)
  outputs <- settledUnspent generation.index records Nothing maxBound
  (found, _) <- unspentTxs generation.chain generation.keyOf key address outputs
  let unspent = [Numbered {number, output} | (number, output) <- found]
  pure
    Exact
      { history = [(number, ref) | (number, ref, _) <- kept],
        unspent,
        totals =
          Balance
            { address,
              confirmed = sum [numbered.output.value | numbered <- unspent],
              unconfirmed = 0,
              utxo = fromIntegral (length unspent),
              txs = fromIntegral (length kept),
              received = sum [paid | (_, _, paid) <- kept]
            }
      }
  where
    network = generation.index.network
    pays script = eitherToMaybe (scriptToAddressBS network script) == Just address
    -- A thousand transactions at a time, read several at once, with the
    -- undo data of a block decoded once for those of them in it
    -- ('prevsMany'), and no more than a thousand held at once
    keepSome group = do
      txs <- inParallel generation.index (readTx generation.chain AddressFile) group
      prevs <- prevsMany generation.index txs
      pure (catMaybes (zipWith3 keep group txs prevs))
    inGroups items = case splitAt 1000 items of
      ([], _) -> []
      (some, rest) -> some : inGroups rest
    keep number tx prevs =
      let paid = sum [output.value | output <- tx.tx.outputs, pays output.script]
          mine = any (\output -> pays output.script) tx.tx.outputs || any (\prev -> pays prev.script) prevs
       in if mine
            then Just (number, TxRef {block = BlockRef {height = tx.height, position = tx.position}, txid = tx.txid},
                  paid :: Word64)
            else Nothing

-- | The keys that outputs of new blocks make keys of the exact path, from
-- the key of each output and the whole SHA-256 of its script
-- ('addressDigest'), for a fold of these blocks onto a generation: a key
-- with two digests among the outputs, and a key with one whose record in
-- the generation is of another script ('recordWitness'). A key that the
-- generation lists already is not given again.
--
-- It reads the records of the keys of the outputs, and one transaction
-- for each that has one, several at once: about one read of each address
-- file for each address that the blocks pay, and one transaction for
-- each such address that the settled blocks paid too.
sharedBy :: Generation -> [(AddressKey, ByteString)] -> IO (Either Failure [AddressKey])
sharedBy generation outputs = runLookup $ do
  let digests = Map.fromListWith Set.union [(key, Set.singleton digest) | (key, digest) <- outputs]
      fresh = Map.filterWithKey (\key _ -> key `Set.notMember` generation.exactKeys) digests
      (two, one) = Map.partition ((> 1) . Set.size) fresh
  others <- catMaybes <$> inParallel generation.index other (Map.toList one)
  pure (Map.keys two <> others)
  where
    other (key, digest) = do
      records <- findRecords generation.index key
      if not (hasRecord records)
        then pure Nothing
        else do
          script <- recordWitness generation.chain generation.keyOf key records
          let witness = addressDigest generation.index.network script
          pure (if fmap Set.singleton witness == Just digest then Nothing else Just key)

