-- |
-- Module      : Haskoin.Store.Bootstrap.Coins
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The coins of a bootstrap: the outputs that no block up to the end height
-- spends, counted with their amounts, and those with an address made
-- records of the run @coins@ (@docs\/bootstrap.md@).
--
-- = Where a coin comes from
--
-- No block is read for them. The spread of the fundings
-- ("Haskoin.Store.Bootstrap.Spread") goes over every output with an
-- address, and finds what spends it. An output that nothing spends is a
-- coin, and its record has:
--
-- * the address key, the tx number and the amount: from its address
--   record, which the spread has just made;
-- * the id of its transaction, and the index of the output there, which is
--   its position in the block less that of the first output of the
--   transaction: from the @txs@ table, written before;
-- * its script, only on Bitcoin Cash and when it has a token prefix. Any
--   other script is made again from the address by the one who reads it
--   ('Haskoin.Store.Database.Records.encodeCoin').
--
-- The scan sets aside what this lacks, the kept outputs
-- ('Haskoin.Store.Settled.Scan.BuildRecord.KeptOutput'): the scripts with a
-- token prefix, and the outputs that have no address and can be spent. The
-- latter are in no table, and count among the coins of the node.
--
-- = Which outputs are coins
--
-- Those of the set of a node, so that their count and their amount are
-- what the node answers to @gettxoutsetinfo@:
--
-- * not an output that can never be spent: a script that starts with
--   @OP_RETURN@ or is over 10,000 bytes (@CScript::IsUnspendable@; on
--   Bitcoin Cash, the script after the token prefix). The scan does not keep
--   them, and none has an address;
-- * nothing of the first block, whose coinbase no node holds;
-- * not the coinbases of blocks 91722 and 91812 of Bitcoin, which two later
--   coinbases with the same ids replaced ('isBip30Unspendable').
--
-- = The memory
--
-- For a block file, its kept outputs and their scripts, and the records of
-- @txs@ of one block at a time.
module Haskoin.Store.Bootstrap.Coins
  ( Coins (..),
    CoinFiles (..),
    fileCoins,
    plainCoinSize,
    isBip30Unspendable,
  )
where

import Control.Exception (throwIO)
import Control.Monad (unless, when)
import Data.Bits (complement)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekElemOff, sizeOf)
import Haskoin (BlockHash, BlockHeight, hexToBlockHash)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.KeyBuckets (PutRecord)
import Haskoin.Store.Bootstrap.Spread (Spread (..), addressRecordSize, fundingPlace, fundingSize, outputSpender)
import Haskoin.Store.Database.Records (addressKeySize, txRecordSize)
import Haskoin.Store.Database.Schema (coinsKeySize)
import Haskoin.Store.Settled.Build.Drive (readAt, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, peekBE64, pokeBE32, pokeLE32)
import Haskoin.Store.Settled.Files.Spenders (noSpender)
import Haskoin.Store.Settled.Scan.BuildRecord (KeptOutput (..))
import Sediment.Vlq (pokeVlq, vlqSize)
import System.Directory (getFileSize, removeFile)
import System.Posix.IO (OpenMode (ReadOnly))

-- | How many coins there are, and their amount in satoshis.
data Coins = Coins
  { count :: !Int,
    amount :: !Word64
  }
  deriving (Eq, Show)

instance Semigroup Coins where
  a <> b = Coins {count = a.count + b.count, amount = a.amount + b.amount}

instance Monoid Coins where
  mempty = Coins {count = 0, amount = 0}

-- | Where the coins of a block file come from, beside its fundings.
data CoinFiles = CoinFiles
  { -- | the @txs@ table
    txs :: !FilePath,
    -- | the kept outputs of the block file, and their scripts
    -- ("Haskoin.Store.Settled.Build.ScanFiles")
    kept :: !FilePath,
    scripts :: !FilePath,
    -- | the transactions of the largest block of the chain
    largestBlock :: !Int,
    -- | the hash of the block of each height
    hashOf :: !(BlockHeight -> BlockHash)
  }

-- | Bytes of the record of a coin with no script: the key, the size of the
-- value in one byte, the amount and the id.
plainCoinSize :: Int
plainCoinSize = coinsKeySize + 1 + plainValueSize

plainValueSize :: Int
plainValueSize = 8 + 32

-- | Counts the coins of a block file, and writes the records of those with
-- an address, from this many fundings of the scan and their address
-- records, both in the order of the scan. Then deletes the two files of the
-- kept outputs. Throws a t'FileError' for files that do not agree.
fileCoins :: Spread -> CoinFiles -> PutRecord -> Ptr Word8 -> Ptr Word8 -> Int -> IO Coins
fileCoins sp files put fundings records count = do
  (without, scripts) <- keptCoins sp files
  with <- withFd files.txs ReadOnly $ \fd ->
    -- room for the records of the largest block
    withMemory (txRecordSize * files.largestBlock) $ \block -> do
      let load height = readAt files.txs fd (txRecordSize * first) block (txRecordSize * (after - first))
            where
              (first, after) = txsOf height
      fundingCoins load block scripts
  removeFile files.kept
  removeFile files.scripts
  pure (without <> with)
  where
    -- the numbers of the first transaction of a block and of the next one
    txsOf :: Word32 -> (Int, Int)
    txsOf height = (fromIntegral (sp.firstTxs VS.! at), fromIntegral (sp.firstTxs VS.! (at + 1)))
      where
        at = fromIntegral height

    fundingCoins :: (Word32 -> IO ()) -> Ptr Word8 -> [TokenScript] -> IO Coins
    fundingCoins load block = go 0 Nothing 0 0
      where
        go :: Int -> Maybe Word32 -> Int -> Word64 -> [TokenScript] -> IO Coins
        go !i !loaded !found !total !scripts
          | i >= count = do
              unless (null scripts) $ refuse files.kept "a kept script is of no funding"
              pure Coins {count = found, amount = total}
          | otherwise = do
              let record = records `plusPtr` (i * addressRecordSize)
              (height, position, inBlock) <- fundingPlace (fundings `plusPtr` (i * fundingSize))
              spender <- peekBE32 record 24
              let coin = spender == noSpender && not (neverCoin files height position)
                  next script later
                    | coin = do
                        unless (loaded == Just height) $ load height
                        let tx = block `plusPtr` (txRecordSize * fromIntegral position)
                        firstOutput <- peekBE32 tx (txRecordSize - 4)
                        when (firstOutput > inBlock) $ refuse files.txs "a transaction starts after its output"
                        putCoin put record tx (inBlock - firstOutput) script
                        amount <- peekBE64 record 16
                        go (i + 1) (Just height) (found + 1) (total + amount) later
                    | otherwise = go (i + 1) loaded found total later
              case scripts of
                s : rest | s.height == height && s.output == inBlock -> next s.script rest
                _ -> next B.empty scripts

-- | Writes the record of a coin ('Haskoin.Store.Database.Records.coinKey',
-- 'Haskoin.Store.Database.Records.encodeCoin'), from its address record, the
-- record of its transaction, its index there, and its script, empty when
-- the address says it.
putCoin :: PutRecord -> Ptr Word8 -> Ptr Word8 -> Word32 -> ByteString -> IO ()
putCoin put record tx index script =
  put (coinsKeySize + vlqSize (fromIntegral value) + value) $ \to -> do
    copyBytes to record addressKeySize
    number <- peekBE32 record addressKeySize
    pokeBE32 to addressKeySize (complement number)
    pokeLE32 to (addressKeySize + 4) index
    at <- pokeVlq (to `plusPtr` coinsKeySize) (fromIntegral value)
    copyBytes at (record `plusPtr` 16) 8
    copyBytes (at `plusPtr` 8) tx 32
    unsafeUseAsCStringLen script $ \(from, size) -> copyBytes (at `plusPtr` plainValueSize) (castPtr from) size
  where
    value = plainValueSize + B.length script

-- | A script with a token prefix, and the output that has it: the height of
-- its block and its position among the outputs of the block.
data TokenScript = TokenScript
  { height :: !Word32,
    output :: !Word32,
    script :: !ByteString
  }

-- | The coins with no address among the kept outputs of a block file, and
-- the scripts of the others, in the order of the fundings.
keptCoins :: Spread -> CoinFiles -> IO (Coins, [TokenScript])
keptCoins sp files = do
  size <- fromIntegral <$> getFileSize files.kept
  unless (size `mod` recordSize == 0) $ refuse files.kept "a file of kept outputs does not hold whole records"
  scripts <- B.readFile files.scripts
  withMemory size $ \from -> do
    withFd files.kept ReadOnly $ \fd -> readAt files.kept fd 0 from size
    let go !i !coins found !rest
          | i >= size `div` recordSize = do
              unless (B.null rest) $ refuse files.scripts "a script is of no kept output"
              pure (coins, reverse found)
          | otherwise = do
              kept <- peekElemOff (castPtr from :: Ptr KeptOutput) i
              if kept.scriptSize > 0
                then do
                  let (script, after) = B.splitAt (fromIntegral kept.scriptSize) rest
                  when (B.length script < fromIntegral kept.scriptSize) $
                    refuse files.scripts "the file ends inside a script"
                  go (i + 1) coins (TokenScript {height = kept.height, output = kept.output, script} : found) after
                else do
                  spender <- outputSpender sp kept.height kept.output
                  if spender /= noSpender || neverCoin files kept.height kept.position
                    then go (i + 1) coins found rest
                    else go (i + 1) (coins <> Coins {count = 1, amount = kept.amount}) found rest
    go (0 :: Int) mempty [] scripts
  where
    recordSize = sizeOf (undefined :: KeptOutput)

refuse :: FilePath -> String -> IO a
refuse path = throwIO . FileError path

-- | Whether no node has the outputs of the transaction at a height and a
-- position in its block among its coins, whatever spends them.
neverCoin :: CoinFiles -> Word32 -> Word32 -> Bool
neverCoin files height position =
  height == 0 || (position == 0 && isBip30Unspendable height (files.hashOf height))

-- | The two blocks of the main chain whose coinbases later coinbases
-- repeated, and which are therefore not in the set of the node
-- (@IsBIP30Unspendable@ of @validation.cpp@ of both nodes): 91722 and
-- 91812. Bitcoin Cash shares them.
--
-- A store that imports these blocks one by one does not leave them out,
-- and still answers the same: each of the four coinbases pays only a bare
-- public key, which has no address, so none has a row in @coins@, a
-- balance or a history. The other tables have both transactions of an id
-- either way, and a read by txid takes the later one.
isBip30Unspendable :: BlockHeight -> BlockHash -> Bool
isBip30Unspendable height hash =
  (height == 91722 && is "00000000000271a2dc26e7667f8419f2e15416dc6955e5a6c6cdf3f2574dd08e")
    || (height == 91812 && is "00000000000af0aed4792b1acee3d966af36cf5def14935db8de83d6f9306f2f")
  where
    is t = Just hash == hexToBlockHash t
