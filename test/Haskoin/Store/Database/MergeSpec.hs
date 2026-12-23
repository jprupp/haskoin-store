-- | The merge operator of the database against what it is meant to do,
-- said in Haskell.
--
-- The operator is C functions that RocksDB calls on its own threads
-- ("Haskoin.Store.Database.Rocks.Merge"). They are tested twice. First by
-- calling them directly, as RocksDB would, with random values and merge
-- records: the result must be the bytes of the Haskell fold of the same,
-- records combined beforehand must do what they did one by one, and input
-- that is not of the format must be refused. Then through a database:
-- merge records, puts and deletes written in any order, in memtables and
-- in table files, must read as the same fold, before and after a
-- compaction. The operator of the token balances is tested the same way,
-- with its amount received that stops at 2^64 - 1.
module Haskoin.Store.Database.MergeSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Word (Word32, Word64)
import Database.RocksDB
  ( FullMerge,
    MergeOperator (..),
    PartialMerge,
    columnFamilies,
    compactRange,
    deleteCF,
    flush,
    getCF,
    mergeCF,
    putCF,
  )
import Database.RocksDB.Query (retrieveCF)
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..), CSize (..), CUChar (..))
import Foreign.Marshal.Alloc (alloca, free)
import Foreign.Marshal.Array (withArray)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (FunPtr, Ptr, nullPtr)
import Foreign.Storable (peek)
import Haskoin
  ( Address,
    Net (..),
    TxHash (..),
    bchRegTest,
    btcRegTest,
    eitherToMaybe,
    scriptToAddressBS,
    sha256,
  )
import Haskoin.Store.Database.Records
  ( AddressKey,
    TokensKey (..),
    addressKeyFrom,
    balanceKey,
    combineAddresses,
    combineTokens,
    decodeBalance,
    encodeBalance,
    encodeEntries,
    entryOf,
    rowKey,
    tokensKey,
  )
import Haskoin.Store.Database.Rocks.Merge (balanceOperator, historyOperator, tokenOperator)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), balanceCF, holderCF, tokBalCF)
import Haskoin.Store.Database.Types
  ( BalKey (..),
    BalVal (..),
    HolderKey (..),
    TokBalKey (..),
    TokBalVal (..),
    addBalVal,
    addReceived,
    addTokBalVal,
    defaultBalVal,
    defaultTokBalVal,
    valToBalance,
  )
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.RocksHistories (openLayered)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
  ( Gen,
    arbitrary,
    choose,
    forAll,
    frequency,
    ioProperty,
    listOf,
    listOf1,
    oneof,
    vectorOf,
    (===),
  )

spec :: Spec
spec = describe "the merge operator of the database" $ do
  describe "the format that it reads and writes" $
    it "is that of the values: forty bytes for a balance" $
      encode (BalVal 1 2 3 4 0x0102030405060708)
        `shouldBe` B.pack (concat [[0, 0, 0, 0, 0, 0, 0, n] | n <- [1 .. 4]] <> [1 .. 8])

  describe "of balances" $ do
    prop "adds the differences to the balance, each number modulo 2^64, from zero if there is none" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genBalVal] <*> listOf genBalVal) $ \(existing, records) ->
        ioProperty $
          fullOf balanceOperator (encode <$> existing) (map encode records)
            `shouldReturn` Just (encode (foldl addBalVal (fromMaybe defaultBalVal existing) records))
    prop "makes one record of several, which does what they did" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genBalVal] <*> listOf1 (listOf1 genBalVal)) $
        \(existing, parts) -> ioProperty $ do
          combined <- mapM (partialOf balanceOperator . map encode) parts
          map (fmap B.length) combined `shouldBe` map (const (Just 40)) parts
          combined `shouldBe` map (Just . encode . foldl1 addBalVal) parts
          one <- fullOf balanceOperator (encode <$> existing) (map encode (concat parts))
          fullOf balanceOperator (encode <$> existing) [r | Just r <- combined] `shouldReturn` one
    it "takes a number down by its two's complement" $ do
      let had = BalVal {confirmed = 5000, unconfirmed = 0, utxo = 2, txs = 7, received = 9000}
          spent = defaultBalVal {confirmed = negate 3000, utxo = negate 1, txs = 1}
      fullOf balanceOperator (Just (encode had)) [encode spent]
        `shouldReturn` Just (encode BalVal {confirmed = 2000, unconfirmed = 0, utxo = 1, txs = 8, received = 9000})
    it "refuses what is not forty bytes" $ do
      let good = encode defaultBalVal
      fullOf balanceOperator (Just good) [good] `shouldReturn` Just good
      fullOf balanceOperator (Just (B.init good)) [good] `shouldReturn` Nothing
      fullOf balanceOperator (Just good) [good, good <> "\0"] `shouldReturn` Nothing
      fullOf balanceOperator Nothing [""] `shouldReturn` Nothing
      fullOf balanceOperator (Just "") [good] `shouldReturn` Nothing
      partialOf balanceOperator [good, B.take 8 good] `shouldReturn` Nothing

  describe "of token balances" $ do
    prop "adds the differences as for a balance, but stops the amount received at 2^64 - 1" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genTokBalVal] <*> listOf genTokBalVal) $ \(existing, records) ->
        ioProperty $
          fullOf tokenOperator (encode <$> existing) (map encode records)
            `shouldReturn` Just (encode (foldl addTokBalVal (fromMaybe defaultTokBalVal existing) records))
    prop "makes one record of several, which does what they did" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genTokBalVal] <*> listOf1 (listOf1 genTokBalVal)) $
        \(existing, parts) -> ioProperty $ do
          combined <- mapM (partialOf tokenOperator . map encode) parts
          combined `shouldBe` map (Just . encode . foldl1 addTokBalVal) parts
          one <- fullOf tokenOperator (encode <$> existing) (map encode (concat parts))
          fullOf tokenOperator (encode <$> existing) [r | Just r <- combined] `shouldReturn` one
    prop "gives an amount received that is the true sum, or 2^64 - 1 if that is smaller, in any grouping" $
      forAll (listOf1 (listOf1 received)) $ \parts ->
        let true = sum (map toInteger (concat parts))
            capped = fromInteger (min true (toInteger (maxBound :: Word64)))
         in foldl addReceived 0 (map (foldl addReceived 0) parts) === capped
    prop "never lowers the amount received when tokens come in, and never wraps around" $
      forAll ((,) <$> received <*> received) $ \(had, more) ->
        let now = addReceived had more
         in (now >= had && now >= more, toInteger now)
              === (True, min (toInteger had + toInteger more) (toInteger (maxBound :: Word64)))
    it "stops at 2^64 - 1 from a sum of 2^64, the least that passes it, and not below" $ do
      addReceived maxBound 1 `shouldBe` maxBound
      addReceived (maxBound - 1) 2 `shouldBe` maxBound
      addReceived (maxBound - 1) 1 `shouldBe` maxBound
      addReceived (maxBound - 2) 1 `shouldBe` maxBound - 1
      addReceived (2 ^ (63 :: Int) - 1) (2 ^ (63 :: Int) - 1) `shouldBe` maxBound - 1
      fullOf tokenOperator Nothing [encode (TokBalVal 0 0 0 0 (maxBound - 1)), encode (TokBalVal 0 0 0 0 2)]
        `shouldReturn` Just (encode (TokBalVal 0 0 0 0 maxBound))
      fullOf tokenOperator Nothing [encode (TokBalVal 0 0 0 0 (maxBound - 2)), encode (TokBalVal 0 0 0 0 1)]
        `shouldReturn` Just (encode (TokBalVal 0 0 0 0 (maxBound - 1)))
    it "stops at 2^64 - 1 when the whole supply of a category comes in three times" $ do
      let supply = TokBalVal 0 0 0 0 (2 ^ (63 :: Int) - 1)
          ceiling' = TokBalVal 0 0 0 0 maxBound
      fullOf tokenOperator Nothing (replicate 3 (encode supply)) `shouldReturn` Just (encode ceiling')
      partialOf tokenOperator (replicate 3 (encode supply)) `shouldReturn` Just (encode ceiling')
      -- the balances in satoshis keep the sum modulo 2^64
      let coins = BalVal 0 0 0 0 (2 ^ (63 :: Int) - 1)
      fullOf balanceOperator Nothing (replicate 3 (encode coins))
        `shouldReturn` Just (encode (BalVal 0 0 0 0 (2 ^ (63 :: Int) - 3)))
    it "takes the other numbers down by their two's complement" $ do
      let had = TokBalVal {amount = 50, nfts = 1, outputs = 2, count = 3, received = maxBound}
          spent = defaultTokBalVal {amount = negate 20, outputs = negate 1, count = 1}
      fullOf tokenOperator (Just (encode had)) [encode spent]
        `shouldReturn` Just (encode TokBalVal {amount = 30, nfts = 1, outputs = 1, count = 4, received = maxBound})

  -- the sediment folder has no merge operators: its runs combine records
  -- with the functions of "Haskoin.Store.Database.Records", which must
  -- give what these gave, until RocksDB goes
  describe "against the combine of the runs of the sediment folder" $ do
    prop "gives the balances that the combine of addresses gives" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genBalVal] <*> listOf1 genBalVal) $ \(existing, records) ->
        ioProperty $ do
          let combined = foldl (combineAddresses sedBalance) (maybe "" encodeBalance existing) (map encodeBalance records)
          fullOf balanceOperator (encode <$> existing) (map encode records)
            `shouldReturn` either (const Nothing) (Just . encode) (decodeBalance combined)
    prop "gives the token balances that the combine of tokens gives" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genTokBalVal] <*> listOf1 genTokBalVal) $ \(existing, records) ->
        ioProperty $
          fullOf tokenOperator (encode <$> existing) (map encode records)
            `shouldReturn` Just (foldl (combineTokens sedTokBal) (maybe "" encode existing) (map encode records))
    prop "gives the rows that the combine of addresses gives, for records whose numbers go down" $
      forAll genHistory $ \rows -> case rows of
        older : newer ->
          ioProperty $ fullOf historyOperator (Just older) newer `shouldReturn` Just (foldl1 (combineAddresses sedRow) rows)
        [] -> ioProperty (pure ())

  describe "in a database" $ do
    -- the edges are the orders of a value written whole, a deletion, a
    -- merge and a flush to a file, around one key: every three of them,
    -- each order on a key of its own
    it "give the balances that the same writes give when each is read and written whole, in every order" $
      withDB $ \db ->
        balancesAgree db (everyThree (BalVal 5 0 1 maxBound 3) (BalVal (negate 7) 2 (negate 1) 1 maxBound))
    it "give the token balances that the same writes give when each is read and written whole, in every order" $
      withTokenDB $ \db ->
        tokensAgree db (everyThree (TokBalVal 1 0 1 1 (maxBound - 1)) (TokBalVal (negate 1) 1 0 1 2))
    prop "give the balances that the same writes give when each is read and written whole" $
      forAll (listOf (genStep genBalVal)) $
        \steps -> ioProperty (withDB (`balancesAgree` steps))
    prop "give the token balances that the same writes give when each is read and written whole" $
      forAll (listOf (genStep genTokBalVal)) $
        \steps -> ioProperty (withTokenDB (`tokensAgree` steps))
    it "has the operator on its column families, the one that keeps older stores out, those of tokens, and numbers" $
      withDB $
        \db -> length (columnFamilies db.db) `shouldBe` 14

-- | The steps written to the column family of balances, then read through
-- the database and from the family, after a flush, and after compaction:
-- what the model says each key of the steps holds.
balancesAgree :: DatabaseReader 'BtcRegTest -> [Step BalVal] -> IO ()
balancesAgree db steps = do
  let cf = balanceCF db.db
      wanted = model addBalVal defaultBalVal steps
      agree = forM_ (keysOf steps) $ \k -> do
        let a = address (fromIntegral k)
        Q.getBalance db a `shouldReturn` (valToBalance a <$> Map.lookup k wanted)
        retrieveCF db.db cf (BalKey a) `shouldReturn` Map.lookup k wanted
  forM_ steps $ \case
    Whole k v -> putCF db.db cf (encode (BalKey (address (fromIntegral k)))) (encode v)
    Gone k -> deleteCF db.db cf (encode (BalKey (address (fromIntegral k))))
    Change k v -> mergeCF db.db cf (encode (BalKey (address (fromIntegral k)))) (encode v)
    ToFile -> flush db.db (Just cf)
  agree
  flush db.db (Just cf)
  agree
  compactRange db.db (Just cf) Nothing Nothing
  agree

-- | The same for the two column families of token balances.
tokensAgree :: DatabaseReader 'BchRegTest -> [Step TokBalVal] -> IO ()
tokensAgree db steps = do
  let wanted = model addTokBalVal defaultTokBalVal steps
      families = [(tokBalCF db.db, encode . tokKey), (holderCF db.db, encode . holderKey)]
      agree = forM_ families $ \(cf, keyOf) -> forM_ (keysOf steps) $ \k ->
        getCF db.db cf (keyOf k) `shouldReturn` (encode <$> Map.lookup k wanted)
  forM_ families $ \(cf, keyOf) -> forM_ steps $ \case
    Whole k v -> putCF db.db cf (keyOf k) (encode v)
    Gone k -> deleteCF db.db cf (keyOf k)
    Change k v -> mergeCF db.db cf (keyOf k) (encode v)
    ToFile -> flush db.db (Just cf)
  agree
  forM_ families $ \(cf, _) -> flush db.db (Just cf) >> compactRange db.db (Just cf) Nothing Nothing
  agree

-- | The keys that steps write to, and those of 'keys' besides.
keysOf :: [Step v] -> [Int]
keysOf steps = Set.toList (Set.fromList ([0 .. keys - 1] <> [k | step <- steps, k <- keyOfStep step]))
  where
    keyOfStep = \case
      Whole k _ -> [k]
      Gone k -> [k]
      Change k _ -> [k]
      ToFile -> []

-- | What 'everyThree' does to a key at one step.
data Act = PutWhole | Delete | MergeIn | MergeWhole | Flush
  deriving (Eq)

-- | Every order of three steps on one key, of a value written whole, a
-- deletion, a merge of either value and a flush: 125 orders, each on a
-- key of its own. The first steps of every order come first, then the
-- second, then the third, with one flush where any order has one.
everyThree :: v -> v -> [Step v]
everyThree whole change =
  concat
    [ [stepOf k (order !! at) | (k, order) <- zip [0 ..] orders, order !! at /= Flush]
        <> [ToFile | any ((== Flush) . (!! at)) orders]
    | at <- [0 .. 2]
    ]
  where
    orders = mapM (const [PutWhole, Delete, MergeIn, MergeWhole, Flush]) [1 .. 3 :: Int]
    stepOf k = \case
      PutWhole -> Whole k whole
      Delete -> Gone k
      MergeIn -> Change k change
      MergeWhole -> Change k whole
      Flush -> ToFile

-------------------------------------------------------------------------------

foreign import ccall "dynamic" callFull :: FunPtr FullMerge -> FullMerge

foreign import ccall "dynamic" callPartial :: FunPtr PartialMerge -> PartialMerge

-- | The full merge of an operator: the value that a key has, if any, and
-- its merge records, oldest first. 'Nothing' if the function says that it
-- failed, which it must say as RocksDB's C API reads it: with no bytes.
fullOf :: MergeOperator -> Maybe ByteString -> [ByteString] -> IO (Maybe ByteString)
fullOf op existing records = case op of
  MergeFunctions {fullMerge = function} ->
    operands records $ \pointers lengths count success size -> do
      let call (value, n) =
            callFull function nullPtr nullPtr 0 value (fromIntegral n) pointers lengths count success size
      maybe (call (nullPtr, 0 :: Int)) (`B.useAsCStringLen` call) existing
  UInt64Add -> fail "not an operator of the store"

-- | The partial merge of an operator: merge records, oldest first.
partialOf :: MergeOperator -> [ByteString] -> IO (Maybe ByteString)
partialOf op records = case op of
  MergeFunctions {partialMerge = function} ->
    operands records $ \pointers lengths count success size ->
      callPartial function nullPtr nullPtr 0 pointers lengths count success size
  UInt64Add -> fail "not an operator of the store"

-- | Hand merge records to a function as RocksDB's C API does, and read
-- what it returns: memory from malloc, a length, and whether it worked.
operands ::
  [ByteString] ->
  (Ptr CString -> Ptr CSize -> CInt -> Ptr CUChar -> Ptr CSize -> IO CString) ->
  IO (Maybe ByteString)
operands records call =
  withMany B.useAsCStringLen records $ \rows ->
    withArray (map fst rows) $ \pointers ->
      withArray (map (fromIntegral . snd) rows :: [CSize]) $ \lengths ->
        alloca $ \success ->
          alloca $ \size -> do
            bytes <- call pointers lengths (fromIntegral (length rows)) success size
            ok <- peek success
            n <- peek size
            if ok == 0
              then do
                -- RocksDB copies this many bytes before it looks at the flag
                (bytes, n) `shouldBe` (nullPtr, 0)
                return Nothing
              else do
                result <- B.packCStringLen (bytes, fromIntegral n)
                free bytes
                return (Just result)

-------------------------------------------------------------------------------
-- What they are meant to do
-------------------------------------------------------------------------------

-- | A write to one of a few keys: a whole value, a delete, a merge record,
-- or a flush of the memtable to a table file.
data Step v
  = Whole Int v
  | Gone Int
  | Change Int v
  | ToFile
  deriving (Show)

-- | The keys that the steps write to.
keys :: Int
keys = 4

genStep :: Gen v -> Gen (Step v)
genStep value =
  frequency
    [ (2, Whole <$> key <*> value),
      (1, Gone <$> key),
      (6, Change <$> key <*> value),
      (2, pure ToFile)
    ]
  where
    key = choose (0, keys - 1)

-- | What each key holds after the steps, given how a merge record changes
-- a value and the value that a key without one counts from.
model :: (v -> v -> v) -> v -> [Step v] -> Map.Map Int v
model merge zero = foldl step Map.empty
  where
    step m (Whole k v) = Map.insert k v m
    step m (Gone k) = Map.delete k m
    step m (Change k v) = Map.insert k (merge (Map.findWithDefault zero k m) v) m
    step m ToFile = m

-- | Numbers of any size, so that sums wrap around, and small ones.
genBalVal :: Gen BalVal
genBalVal = BalVal <$> number <*> number <*> number <*> number <*> number
  where
    number = oneof [arbitrary, fromIntegral <$> choose (0, 3 :: Int), negate . fromIntegral <$> choose (1, 3 :: Int)]

-- | Numbers as 'genBalVal' has them, and an amount received that is large
-- or small but never a two's complement: no record takes from it.
genTokBalVal :: Gen TokBalVal
genTokBalVal = TokBalVal <$> number <*> number <*> number <*> number <*> received
  where
    number = oneof [arbitrary, fromIntegral <$> choose (0, 3 :: Int), negate . fromIntegral <$> choose (1, 3 :: Int)]

-- | An amount of tokens received: any number, small ones, and amounts near
-- the largest supply of a category, 2^63 - 1, so that sums pass 2^64 - 1.
received :: Gen Word64
received =
  oneof
    [ arbitrary,
      fromIntegral <$> choose (0, 3 :: Int),
      (2 ^ (63 :: Int) -) . fromIntegral <$> choose (1, 3 :: Int),
      pure maxBound
    ]

-- | The rows of a history that one address gets, oldest first: entries
-- of numbers of one span that go down from one record to the next older,
-- as the import of blocks writes them.
genHistory :: Gen [ByteString]
genHistory = do
  numbers <- sortOn Down . Set.toList . Set.fromList <$> listOf1 (choose (0, 0xffff :: Word64))
  cuts <- vectorOf (length numbers) arbitrary
  entries <- mapM (\n -> entryOf n <$> amount <*> amount <*> amount) numbers
  pure (reverse (map (encodeEntries 16) (groups cuts entries)))
  where
    amount = oneof [pure 0, fromIntegral <$> choose (1, 100000 :: Int)]
    groups (cut : cuts) (x : xs) = case groups cuts xs of
      g : gs | not cut -> (x : g) : gs
      gs -> [x] : gs
    groups _ _ = []

-- | Keys of the runs of the sediment folder, of an address key of sevens.
sedBalance, sedRow, sedTokBal :: ByteString
sedBalance = balanceKey sevens
sedRow = rowKey sevens 0
sedTokBal = tokensKey (TokBalOf sevens category)

sevens :: AddressKey
sevens = either error id (addressKeyFrom (B.replicate 12 7))

-- | The category of the token balances of the tests.
category :: TxHash
category = TxHash (sha256 ("category" :: ByteString))

tokKey :: Int -> TokBalKey 'BchRegTest
tokKey k = TokBalKey (tokenAddress (fromIntegral k)) category

holderKey :: Int -> HolderKey 'BchRegTest
holderKey k = HolderKey category (tokenAddress (fromIntegral k))

tokenAddress :: Word32 -> Address 'BchRegTest
tokenAddress i =
  fromMaybe (error "no address") . eitherToMaybe . scriptToAddressBS $
    "\x76\xa9\x14" <> B.take 20 (encode (sha256 (runPut (putBE i)))) <> "\x88\xac"

withTokenDB :: (DatabaseReader 'BchRegTest -> IO a) -> IO a
withTokenDB action = withSystemTempDirectory "haskoin-store-merge-" $ \dir -> openLayered bchRegTest dir action

address :: Word32 -> Address 'BtcRegTest
address i =
  fromMaybe (error "no address") . eitherToMaybe . scriptToAddressBS $
    "\x76\xa9\x14" <> B.take 20 (encode (sha256 (runPut (putBE i)))) <> "\x88\xac"

withDB :: (DatabaseReader 'BtcRegTest -> IO a) -> IO a
withDB action = withSystemTempDirectory "haskoin-store-merge-" $ \dir -> openLayered btcRegTest dir action
