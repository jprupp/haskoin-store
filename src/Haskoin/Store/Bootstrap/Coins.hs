{-# LANGUAGE MultiWayIf #-}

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
-- No block is read for them. The step of the addresses
-- ("Haskoin.Store.Bootstrap.Rows") goes over every output with an address,
-- and the join left a bit for each output that nothing spends: such an
-- output is a coin. Its record has:
--
-- * the address key, the tx number and the amount: from its address
--   record;
-- * the id of its transaction, and the index of the output there, which is
--   its position in the block less that of the first output of the
--   transaction: from the @txs@ table, written before;
-- * its script, only on Bitcoin Cash and when it has a token prefix. Any
--   other script is made again from the address by the one who reads it
--   ('Haskoin.Store.Database.Records.encodeCoin').
--
-- The addresses are in the order of their keys, and @txs@ is in the order of
-- the chain. So the coins found are first written to a file for each range
-- of tx numbers ('stageCoins'), and then a range at a time gets the ids from
-- its part of the table, which is read whole ('rangeCoins').
--
-- The scan sets aside what this lacks, the kept outputs
-- ('Haskoin.Store.Settled.Scan.BuildRecord.KeptOutput'): the outputs with a
-- token prefix and their scripts, and the others that have no address and can
-- be spent. A coin with no address is in no table of coins, and counts among
-- the coins of the node. The outputs with a token prefix, spent or not, are
-- given to the step of the tokens too ("Haskoin.Store.Bootstrap.Tokens").
--
-- = Which outputs are coins
--
-- Those of the set of a node, so that their count and their amount are
-- what the node answers to @gettxoutsetinfo@:
--
-- * not an output that can never be spent: a script that starts with
--   @OP_RETURN@ or is over 10,000 bytes (@CScript::IsUnspendable@; on
--   Bitcoin Cash, the script after the token prefix). None has an address,
--   and the scan keeps only those with a token prefix, for the tokens;
-- * nothing of the first block, whose coinbase no node holds;
-- * not the coinbases of blocks 91722 and 91812 of Bitcoin, which two later
--   coinbases with the same ids replaced ('isBip30Unspendable').
--
-- = The memory
--
-- The bits of the unspent outputs, an eighth of a byte for each output, and
-- the scripts of the unspent outputs with a token prefix are held once, and
-- the outputs that hold tokens until the tokens are written. A
-- task holds a file of kept outputs with its scripts, or a range with its
-- part of @txs@, 92 MB.
module Haskoin.Store.Bootstrap.Coins
  ( Coins (..),

    -- * The kept outputs
    KeptFiles (..),
    keptCoins,
    TokenScripts,

    -- * The coins with an address
    Outputs (..),
    Stage,
    withStage,
    stageMemory,
    stageCoins,
    Range (..),
    stagedRanges,
    stagedSize,
    rangeMemory,
    rangeCoins,
    plainCoinSize,
    isBip30Unspendable,
  )
where

import Control.Exception (throwIO)
import Control.Monad (unless, when)
import Data.Bits (complement, shiftR, testBit, (.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeIndex, unsafeUseAsCStringLen)
import Data.Either (isRight)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, maybeToList)
import Data.Monoid (Sum (..))
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (peekElemOff, sizeOf)
import Haskoin (Address, BlockHash, BlockHeight, KnownNetwork, Network, hexToBlockHash, scriptToAddressBS)
import Haskoin.Store.Bootstrap.FileError (FileError (..))
import Haskoin.Store.Bootstrap.KeyBuckets (PutRecord)
import Haskoin.Store.Bootstrap.Tokens (TokenOutput, tokenOutput)
import Haskoin.Store.Database.Records (addressKeySize, txRecordSize)
import Haskoin.Store.Database.Schema (coinsKeySize)
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Haskoin.Store.Settled.Build.Drive (SharedAppenders, appendTo, readAt, withAppenders, withFd, withMemory)
import Haskoin.Store.Settled.Build.Numbers (peekBE32, peekBE64, pokeBE32, pokeLE32)
import Haskoin.Store.Settled.Kernel.Route (drain, routeEvenly, withBuckets)
import Haskoin.Store.Settled.Scan.BuildRecord (KeptOutput (..))
import Sediment.Vlq (pokeVlq, vlqSize)
import System.Directory (getFileSize, removeFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly))
import Text.Printf (printf)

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

-- | What the coins need of the outputs of the chain.
data Outputs = Outputs
  { -- | A bit for each output, 1 when nothing spends it: output N is bit
    -- N mod 8 of byte N div 8 ('Haskoin.Store.Settled.Build.SpendersFiles.unspentFile')
    unspent :: !ByteString,
    -- | the number of the first output and of the first transaction of each
    -- height, then the counts of the chain
    firstOutputs :: !(VS.Vector Word64),
    firstTxs :: !(VS.Vector Word64)
  }

-- | Whether nothing spends an output, by the height of its block and its
-- position among the outputs of the block. Throws a t'FileError'.
isUnspent :: Outputs -> Int -> Word32 -> IO Bool
isUnspent outputs height position = do
  when (byte >= B.length outputs.unspent) $ refuse "the unspent outputs" "an output is past those of the chain"
  pure (testBit (unsafeIndex outputs.unspent byte) (fromIntegral (output .&. 7)))
  where
    output = VS.unsafeIndex outputs.firstOutputs height + fromIntegral position
    byte = fromIntegral (output `shiftR` 3)
{-# INLINE isUnspent #-}

-- | Bytes of the record of a coin with no script: the key, the size of the
-- value in one byte, the amount and the id.
plainCoinSize :: Int
plainCoinSize = coinsKeySize + 1 + plainValueSize

plainValueSize :: Int
plainValueSize = 8 + 32

-- | The files of the coins that were found with their addresses, one for
-- each range of tx numbers. A record is of 'stagedSize' bytes: the tx number
-- and the position of the output in its block, most significant byte first,
-- then the amount and the address key.
data Stage = Stage
  { files :: !SharedAppenders,
    ranges :: ![Range]
  }

-- | The coins found of a range of transactions: the number of its first one
-- and of the one after the last, and the file.
data Range = Range
  { first :: !Int,
    after :: !Int,
    path :: !FilePath
  }

-- | The bytes of a coin in the file of its range.
stagedSize :: Int
stagedSize = 28

-- | The transactions of a range, a power of two: 2^21 have 92 MB of @txs@.
-- More when the ranges would be more files than may be open.
rangeOf :: Int -> Int -> Int
rangeOf most txs = until (\range -> (txs + range - 1) `div` range <= max 1 most) (* 2) (2 ^ (21 :: Int))

-- | Runs an action with the empty files of the ranges, in a folder, for a
-- chain of so many transactions, no more than so many files.
withStage :: FilePath -> Int -> Int -> (Stage -> IO a) -> IO a
withStage dir most txs action = withAppenders (map (.path) ranges) $ \files -> action Stage {files, ranges}
  where
    range = rangeOf most txs
    ranges =
      [ Range {first, after = min txs (first + range), path = dir </> printf "staged-%05d.dat" n}
      | (n, first) <- zip [0 :: Int ..] [0, range .. txs - 1]
      ]

-- | The ranges, once every coin is found: their files are whole.
stagedRanges :: Stage -> [Range]
stagedRanges stage = stage.ranges

-- | The bytes of the buffer of each range that a task fills.
stageBuffer :: Int
stageBuffer = 4096

-- | The coins that a task finds before they go to the buffers.
foundAtOnce :: Int
foundAtOnce = 1024

-- | The memory, in bytes, of 'stageCoins'.
stageMemory :: Stage -> Int
stageMemory stage = stageBuffer * length stage.ranges + stagedSize * foundAtOnce

-- | Writes the coins among so many address records to the files of their
-- ranges. The records of blocks that follow each other are together in a
-- bucket, so what is read of the bits and of the heights is mostly near what
-- was read before.
stageCoins :: Outputs -> Stage -> Ptr Word8 -> Int -> IO ()
stageCoins outputs stage records count =
  withBuckets (length stage.ranges) stageBuffer $ \buffers -> withMemory (stagedSize * foundAtOnce) $ \found -> do
    let write n =
          routeEvenly parts buffers stagedSize found n (appendTo stage.files)
            >>= either (refuse "the coins" . show) pure
        go :: Int -> Int -> Int -> IO ()
        go !i !height !n
          | i >= count = write n
          | n >= foundAtOnce = write n >> go i height 0
          | otherwise = do
              let record = records `plusPtr` (stagedSize * i)
              position <- peekBE32 record 24
              if position == maxBound
                then go (i + 1) height n
                else do
                  tx <- complement <$> peekBE32 record addressKeySize
                  when (fromIntegral tx >= VS.last firsts) $
                    refuse "the coins" "an output is of a transaction past those of the chain"
                  let here = blockFrom firsts height (fromIntegral tx)
                  coin <- isUnspent outputs here position
                  when coin $ do
                    let to = found `plusPtr` (stagedSize * n)
                    pokeBE32 to 0 tx
                    pokeBE32 to 4 position
                    copyBytes (to `plusPtr` 8) (record `plusPtr` 16) 8
                    copyBytes (to `plusPtr` 16) record addressKeySize
                  go (i + 1) here (if coin then n + 1 else n)
    go 0 0 0
    drain buffers (appendTo stage.files)
  where
    parts = case stage.ranges of
      -- the ranges are of a power of two, and so are the parts of the numbers
      one : _ : _ -> fromIntegral ((2 ^ (32 :: Int)) `div` (one.after - one.first))
      _ -> 1
    firsts = outputs.firstTxs

-- | The height of the block of a transaction, which the chain has, by the
-- first transaction of each height and, after them, the count of all. It is
-- the last height whose first transaction is not above this one. The search
-- starts at a height that is likely near, in steps that double.
blockFrom :: VS.Vector Word64 -> Int -> Word64 -> Int
blockFrom firsts near tx
  | firstOf near > tx = down near 1
  | otherwise = up near 1
  where
    firstOf = VS.unsafeIndex firsts
    -- not above at the low height, above at the high one
    up !low !step
      | firstOf high <= tx = up high (2 * step)
      | otherwise = search low high
      where
        high = min (VS.length firsts - 1) (low + step)
    down !high !step
      | firstOf low > tx = down low (2 * step)
      | otherwise = search low high
      where
        low = max 0 (high - step)
    search !low !high
      | high - low <= 1 = low
      | firstOf middle <= tx = search middle high
      | otherwise = search low middle
      where
        middle = (low + high) `div` 2

-- | The memory, in bytes, of a range whose file has this size, beside that of
-- the writer.
rangeMemory :: Range -> Int -> Int
rangeMemory range size = size + txRecordSize * (range.after - range.first)

-- | Counts the coins found of a range, writes their records, with the ids
-- of the @txs@ table at this path, and deletes the file. Gives the count
-- of the token scripts that were used too. Throws a t'FileError' for files
-- that do not agree.
rangeCoins :: FilePath -> TokenScripts -> PutRecord -> Range -> IO (Coins, Sum Int)
rangeCoins txs scripts put range = do
  size <- fromIntegral <$> getFileSize range.path
  unless (size `mod` stagedSize == 0) $ refuse range.path "a file of coins does not hold whole records"
  found <- if size == 0 then pure mempty else ofRange size
  removeFile range.path
  pure found
  where
    transactions = range.after - range.first
    ofRange size = withMemory size $ \staged -> withMemory (txRecordSize * transactions) $ \table -> do
      withFd range.path ReadOnly $ \fd -> readAt range.path fd 0 staged size
      withFd txs ReadOnly $ \fd -> readAt txs fd (txRecordSize * range.first) table (txRecordSize * transactions)
      let go :: Int -> Word64 -> Int -> IO (Coins, Sum Int)
          go !at !total !used
            | at >= size = pure (Coins {count = size `div` stagedSize, amount = total}, Sum used)
            | otherwise = do
                let coin = staged `plusPtr` at
                number <- peekBE32 coin 0
                position <- peekBE32 coin 4
                let place = fromIntegral number - range.first
                when (place < 0 || place >= transactions) $ refuse range.path "a coin is outside its range"
                let tx = table `plusPtr` (txRecordSize * place)
                firstOutput <- peekBE32 tx (txRecordSize - 4)
                when (firstOutput > position) $ refuse txs "a transaction starts after its output"
                let script = if Map.null scripts then Nothing else Map.lookup (number, position) scripts
                putCoin put coin tx (position - firstOutput) (fromMaybe B.empty script)
                amount <- peekBE64 coin 8
                go (at + stagedSize) (total + amount) (if isJust script then used + 1 else used)
      go 0 0 0

-- | Writes the record of a coin ('Haskoin.Store.Database.Records.coinKey',
-- 'Haskoin.Store.Database.Records.encodeCoin'), from its record in the file
-- of its range, the record of its transaction, its index there, and its
-- script, empty when the address says it.
putCoin :: PutRecord -> Ptr Word8 -> Ptr Word8 -> Word32 -> ByteString -> IO ()
putCoin put coin tx index script =
  put (coinsKeySize + vlqSize (fromIntegral value) + value) $ \to -> do
    copyBytes to (coin `plusPtr` 16) addressKeySize
    number <- peekBE32 coin 0
    pokeBE32 to addressKeySize (complement number)
    pokeLE32 to (addressKeySize + 4) index
    at <- pokeVlq (to `plusPtr` coinsKeySize) (fromIntegral value)
    copyBytes at (coin `plusPtr` 8) 8
    copyBytes (at `plusPtr` 8) tx 32
    unsafeUseAsCStringLen script $ \(from, size) -> copyBytes (at `plusPtr` plainValueSize) (castPtr from) size
  where
    value = plainValueSize + B.length script

-- | The scripts with a token prefix of the coins with an address, by the
-- number of the transaction and the position of the output in its block.
type TokenScripts = Map (Word32, Word32) ByteString

-- | The kept outputs of a block file, and their scripts
-- ("Haskoin.Store.Settled.Build.ScanFiles").
data KeptFiles = KeptFiles
  { kept :: !FilePath,
    scripts :: !FilePath
  }

-- | The coins with no address among the kept outputs of a block file, the
-- scripts of the coins that have an address, and the outputs that hold
-- tokens; then deletes the two files. The hashes are those of the blocks of
-- each height.
keptCoins ::
  forall n.
  (KnownNetwork n) =>
  Network n -> Outputs -> (BlockHeight -> BlockHash) -> KeptFiles -> IO (Coins, TokenScripts, [TokenOutput n])
keptCoins net outputs hashOf files = do
  size <- fromIntegral <$> getFileSize files.kept
  unless (size `mod` recordSize == 0) $ refuse files.kept "a file of kept outputs does not hold whole records"
  scripts <- B.readFile files.scripts
  found <- withMemory size $ \from -> do
    withFd files.kept ReadOnly $ \fd -> readAt files.kept fd 0 from size
    let go !i !coins !found !tokens !rest
          | i >= size `div` recordSize = do
              unless (B.null rest) $ refuse files.scripts "a script is of no kept output"
              pure (coins, found, tokens)
          | otherwise = do
              kept <- peekElemOff (castPtr from :: Ptr KeptOutput) i
              let height = fromIntegral kept.height
                  (script, after) = B.splitAt (fromIntegral kept.scriptSize) rest
                  tx = fromIntegral (outputs.firstTxs VS.! height) + kept.position
              when (B.length script < fromIntegral kept.scriptSize) $
                refuse files.scripts "the file ends inside a script"
              unspent <- isUnspent outputs height kept.output
              let output = outputs.firstOutputs VS.! height + fromIntegral kept.output
                  !held = tokenOutput net kept.height tx output kept.output unspent kept.amount script
                  more = maybeToList held <> tokens
                  paid = not (B.null script) && isRight (scriptToAddressBS script :: Either String (Address n))
              if
                | not unspent || neverCoin hashOf kept.height kept.position -> go (i + 1) coins found more after
                -- a copy, so that the file is not held for the scripts of its coins
                | paid -> go (i + 1) coins (Map.insert (tx, kept.output) (B.copy script) found) more after
                -- the scan keeps an output with no script here because it can be spent
                | B.null script || isCoin net script ->
                    go (i + 1) (coins <> Coins {count = 1, amount = kept.amount}) found more after
                | otherwise -> go (i + 1) coins found more after
    go (0 :: Int) mempty Map.empty [] scripts
  removeFile files.kept
  removeFile files.scripts
  pure found
  where
    recordSize = sizeOf (undefined :: KeptOutput)

refuse :: FilePath -> String -> IO a
refuse path = throwIO . FileError path

-- | Whether no node has the outputs of the transaction at a height and a
-- position in its block among its coins, whatever spends them. None of them
-- has an address ('isBip30Unspendable'), so only the kept outputs are asked.
neverCoin :: (BlockHeight -> BlockHash) -> Word32 -> Word32 -> Bool
neverCoin hashOf height position =
  height == 0 || (position == 0 && isBip30Unspendable height (hashOf height))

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
