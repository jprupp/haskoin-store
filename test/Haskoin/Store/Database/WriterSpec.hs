module Haskoin.Store.Database.WriterSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word64)
import Database.RocksDB (columnFamilies)
import Database.RocksDB.Query (retrieveCF)
import Haskoin
  ( Address,
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    eitherToMaybe,
    finalSequence,
    scriptToAddressBS,
    sha256,
    txHash,
  )
import Haskoin.Store.Data
  ( Balance (..),
    BlockRef (..),
    Unspent (..),
  )
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), spenderCF)
import Haskoin.Store.Database.Rocks.Writer
import Haskoin.Store.Database.Types (BalVal (..), SpenderKey (..), SpenderVal (..), entryOf)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.RocksHistories (dump, openLayered)
import Test.Hspec

-- | A difference to a balance, by what it changes: the confirmed balance,
-- the unspent outputs, the transactions and the amount received. A function
-- and not a record update, because the names of the fields are those of other
-- types too.
delta :: Word64 -> Word64 -> Word64 -> Word64 -> BalVal
delta c o t r = BalVal {confirmed = c, unconfirmed = 0, utxo = o, txs = t, received = r}

spec :: Spec
spec = describe "a batch of writes" $ do
  describe "its read cache" $ do
    it "never hides a change of the batch, whether the key was read ahead or not" $
      withDB $ \db -> do
        batch db $ \w -> insertUnspent w (coin 1) >> setBalance w (balanceOf 1 10)
        batch db $ \w -> do
          -- one that the database has, one that it has not
          readAheadUnspents w [(coin 1).outpoint, (coin 2).outpoint]
          getUnspent w (coin 1).outpoint `shouldReturn` Just (coin 1)
          getUnspent w (coin 2).outpoint `shouldReturn` Nothing
          getBalance w (address 1) `shouldReturn` Just (balanceOf 1 10)
          getBalance w (address 2) `shouldReturn` Nothing
          deleteUnspent w (coin 1).outpoint
          insertUnspent w (coin 2)
          setBalance w (balanceOf 1 20)
          setBalance w (balanceOf 2 30)
          -- reading ahead again changes nothing either
          readAheadUnspents w [(coin 1).outpoint, (coin 2).outpoint]
          getUnspent w (coin 1).outpoint `shouldReturn` Nothing
          getUnspent w (coin 2).outpoint `shouldReturn` Just (coin 2)
          getBalance w (address 1) `shouldReturn` Just (balanceOf 1 20)
          getBalance w (address 2) `shouldReturn` Just (balanceOf 2 30)
          -- a key that was not read ahead is read when asked for
          getUnspent w (coin 3).outpoint `shouldReturn` Nothing
          insertUnspent w (coin 3)
          getUnspent w (coin 3).outpoint `shouldReturn` Just (coin 3)
        Q.getUnspent db (coin 1).outpoint `shouldReturn` Nothing
        Q.getUnspent db (coin 2).outpoint `shouldReturn` Just (coin 2)
        Q.getUnspent db (coin 3).outpoint `shouldReturn` Just (coin 3)
        Q.getBalance db (address 1) `shouldReturn` Just (balanceOf 1 20)

  describe "its merges: changes to values that it has not read" $ do
    it "adds differences to a balance that it has not read, and shows the sum to its own reads" $
      withDB $ \db -> do
        batch db $ \w -> setBalance w (balanceOf 1 10)
        batch db $ \w -> do
          mergeBalance w (address 1) (delta 5 0 1 0)
          mergeBalance w (address 1) (delta (negate 3) 2 0 0)
          mergeBalance w (address 2) (delta 0 0 1 7)
          -- the database is read for the value, and the differences added
          getBalance w (address 1) `shouldReturn` Just (numbers 1 12 3 2 10)
          getBalance w (address 2) `shouldReturn` Just (numbers 2 0 0 1 7)
          getBalance w (address 3) `shouldReturn` Nothing
        Q.getBalance db (address 1) `shouldReturn` Just (numbers 1 12 3 2 10)
        Q.getBalance db (address 2) `shouldReturn` Just (numbers 2 0 0 1 7)
        Q.getBalance db (address 3) `shouldReturn` Nothing
        -- one batch after another, each without a read
        batch db $ \w -> mergeBalance w (address 2) (delta 0 0 0 1)
        batch db $ \w -> mergeBalance w (address 2) (delta 0 0 0 1)
        Q.getBalance db (address 2) `shouldReturn` Just (numbers 2 0 0 1 9)

    it "applies differences to a balance that it has whole, set or deleted" $
      withDB $ \db -> do
        batch db $ \w -> setBalance w (balanceOf 1 10) >> setBalance w (balanceOf 2 20)
        batch db $ \w -> do
          setBalance w (numbers 1 100 1 1 100)
          mergeBalance w (address 1) (delta 1 0 0 0)
          getBalance w (address 1) `shouldReturn` Just (numbers 1 101 1 1 100)
          deleteBalance w (address 2)
          mergeBalance w (address 2) (delta 4 0 1 0)
          getBalance w (address 2) `shouldReturn` Just (numbers 2 4 0 1 0)
        Q.getBalance db (address 1) `shouldReturn` Just (numbers 1 101 1 1 100)
        -- from zero, not from the 20 that the batch deleted
        Q.getBalance db (address 2) `shouldReturn` Just (numbers 2 4 0 1 0)

    it "lets a whole balance take the place of the differences, which whoever set it had read" $
      withDB $ \db -> do
        batch db $ \w -> setBalance w (balanceOf 1 10) >> setBalance w (balanceOf 2 20)
        batch db $ \w -> do
          mergeBalance w (address 1) (delta 5 0 0 0)
          mergeBalance w (address 2) (delta 5 0 0 0)
          -- as the revert of a block does: read, change, write whole
          Just b <- getBalance w (address 1)
          b.confirmed `shouldBe` Satoshi 15
          setBalance
            w
            Balance
              { address = b.address,
                confirmed = Satoshi (b.confirmed.get - 1),
                unconfirmed = b.unconfirmed,
                utxo = b.utxo,
                txs = b.txs,
                received = b.received
              }
          getBalance w (address 1) `shouldReturn` Just (numbers 1 14 1 1 10)
          deleteBalance w (address 2)
          getBalance w (address 2) `shouldReturn` Nothing
          -- and differences after that are applied to the whole value
          mergeBalance w (address 1) (delta 1 0 0 0)
          getBalance w (address 1) `shouldReturn` Just (numbers 1 15 1 1 10)
        Q.getBalance db (address 1) `shouldReturn` Just (numbers 1 15 1 1 10)
        Q.getBalance db (address 2) `shouldReturn` Nothing

    it "puts and deletes the spender of an output under its own key, and shows the changes to its reads" $
      withDB $ \db -> do
        let made = BlockRef 5 3
            other = BlockRef 5 4
            spender i = SpenderVal (BlockRef 6 i) i
        batch db $ \w -> insertSpender w made 1 (spender 1) >> insertSpender w made 40 (spender 40)
        batch db $ \w -> do
          insertSpender w made 2 (spender 2)
          insertSpender w other 0 (spender 9)
          deleteSpender w made 1
          -- the spent outputs of a transaction: what the database has, and
          -- what changed
          spentOutputs w made 48 `shouldReturn` [2, 40]
          spentOutputs w made 10 `shouldReturn` [2]
          spentOutputs w other 1 `shouldReturn` [0]
        batch db $ \w -> do
          spentOutputs w made 48 `shouldReturn` [2, 40]
          -- a later spender takes the place of the one that the output had
          insertSpender w made 2 (spender 22)
        retrieveCF db.db (spenderCF db.db) (SpenderKey made 2) `shouldReturn` Just (spender 22)

  it "writes a large batch, packed on all cores, as it writes the same changes a few at a time" $
    withDB $ \large ->
      withDB $ \small -> do
        -- Two thousand unspent outputs and balances and as many
        -- transactions, then a thousand unspent outputs of three
        -- kilobytes, which fill the buffer of each core more than once.
        -- Among them, so that the records around them have to keep their
        -- place, one with a script too long to be copied into a shared
        -- buffer and one larger than such a buffer.
        let changes =
              concat
                [ [ \w -> insertUnspent w (coin i),
                    \w -> setBalance w (balanceOf i i),
                    \w -> addEntry w (address i) (entryOf (fromIntegral i) (fromIntegral i) 0 0),
                    \w -> insertAddrUnspent w (address i) (coin i),
                    \w -> insertTxRef w (txHash (payment i)) (BlockRef 7 i)
                  ]
                | i <- [1 .. 2000]
                ]
                <> [\w -> insertUnspent w (bulky 1 long), \w -> insertUnspent w (bulky 2 big)]
                <> [\w -> insertUnspent w (bulky (10 + i) wide) | i <- [1 .. 1000]]
                -- and merge records for balances that have no value yet,
                -- two for each key, which one batch makes one record of and
                -- forty at a time two; and spenders, each put twice
                <> concat
                  [ [ \w -> mergeBalance w (address i) (delta (fromIntegral i) 0 1 0),
                      \w -> insertSpender w (BlockRef 9 i) (i `mod` 40) (SpenderVal (BlockRef 10 i) i)
                    ]
                  | i <- [5001 .. 5600] <> [5001 .. 5600]
                  ]
        report <- snd <$> runWriterReport btcRegTest large quiet (\w -> mapM_ ($ w) changes)
        report.operations `shouldBe` 12202
        -- a few at a time, a batch is not packed: each operation is handed
        -- to RocksDB by itself
        forM_ (pieces 40 changes) $ \some -> batch small (\w -> mapM_ ($ w) some)
        forM_ (zip (columnFamilies large.db) (columnFamilies small.db)) $ \(a, b) -> do
          written <- dump large a
          expected <- dump small b
          length written `shouldBe` length expected
          written `shouldBe` expected
        entries <- concat <$> mapM (dump large) (columnFamilies large.db)
        length entries `shouldBe` 12202
        -- every change set a key of its own, or merged into one that had
        -- no value, where the one merge record that the batch makes of
        -- the two is the value. So the bytes of the batch are those of the
        -- keys and values that the database now has
        report.bytes `shouldBe` sum [B.length k + B.length v | (k, v) <- entries]
        report.bytes `shouldSatisfy` (> 3600000)
        Q.getBalance large (address 5001) `shouldReturn` Just (numbers 5001 10002 0 2 0)

quiet :: Logger
quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> return ()}

withDB :: (DatabaseReader 'BtcRegTest -> IO a) -> IO a
withDB action = withSystemTempDirectory "haskoin-store-writer-" $ \dir -> openLayered btcRegTest dir action

batch :: DatabaseReader 'BtcRegTest -> (Writer 'BtcRegTest -> IO a) -> IO a
batch db = fmap fst . runWriterReport btcRegTest db quiet

address :: Word32 -> Address 'BtcRegTest
address i = fromMaybe (error "no address") (eitherToMaybe (scriptToAddressBS (scriptOf i)))

scriptOf :: Word32 -> ByteString
scriptOf i = "\x76\xa9\x14" <> B.take 20 (encode (sha256 (runPut (putBE i)))) <> "\x88\xac"

-- | An unspent output of a number, paid to the address of that number.
coin :: Word32 -> Unspent 'BtcRegTest
coin i =
  Unspent
    { block = BlockRef 7 i,
      outpoint = OutPoint (TxHash (sha256 (runPut (putBE i)))) (i `mod` 3),
      value = Satoshi (1000 + fromIntegral i),
      script = scriptOf i,
      address = Just (address i)
    }

-- | A balance of an address by its numbers: confirmed, unspent outputs,
-- transactions and received.
numbers :: Word32 -> Word64 -> Word64 -> Word64 -> Word64 -> Balance 'BtcRegTest
numbers i confirmed utxo txs received =
  Balance
    { address = address i,
      confirmed = Satoshi confirmed,
      unconfirmed = Satoshi 0,
      utxo,
      txs,
      received = Satoshi received
    }

balanceOf :: Word32 -> Word32 -> Balance 'BtcRegTest
balanceOf i n =
  Balance
    { address = address i,
      confirmed = Satoshi (fromIntegral n),
      unconfirmed = Satoshi 0,
      utxo = 1,
      txs = 1,
      received = Satoshi (fromIntegral n)
    }

payment :: Word32 -> Tx 'BtcRegTest
payment i =
  Tx 2 [TxIn (coin i).outpoint "" finalSequence] [TxOut (Satoshi 900) (scriptOf (i + 1))] [] (LockTime 0)

-- | An output script of twenty kilobytes.
long :: ByteString
long = B.replicate 20000 0x6a

-- | An output script of three kilobytes: short enough to be copied into a
-- shared buffer, and a few dozen of them fill one.
wide :: ByteString
wide = B.replicate 3000 0x6a

-- | An output script of four hundred kilobytes.
big :: ByteString
big = B.replicate 400000 0x6a

-- | An unspent output of a number with a script, apart from those of
-- 'coin'.
bulky :: Word32 -> ByteString -> Unspent 'BtcRegTest
bulky i script =
  Unspent
    { block = BlockRef 8 i,
      outpoint = OutPoint (TxHash (sha256 (runPut (putBE i)))) 9,
      value = Satoshi 1,
      script,
      address = Nothing
    }

pieces :: Int -> [a] -> [[a]]
pieces _ [] = []
pieces n xs = let (a, b) = splitAt n xs in a : pieces n b
