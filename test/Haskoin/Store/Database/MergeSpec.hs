-- | The merge operator of the database against what it is meant to do,
-- said in Haskell.
--
-- The operator is C functions that RocksDB calls on its own threads
-- ("Haskoin.Store.Database.Merge"). They are tested twice. First by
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
import Data.Default (def)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Serialize (encode)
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
    TxHash (..),
    bchRegTest,
    btcRegTest,
    eitherToMaybe,
    scriptToAddressBS,
    sha256,
  )
import Haskoin.Store.Database.Merge (balanceOperator, tokenOperator)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), balanceCF, holderCF, tokBalCF)
import Haskoin.Store.Database.Types
  ( BalKey (..),
    BalVal (..),
    HolderKey (..),
    TokBalKey (..),
    TokBalVal (..),
    addBalVal,
    addReceived,
    addTokBalVal,
    valToBalance,
  )
import Haskoin.Store.Histories (openLayered)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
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
    shuffle,
    (===),
  )

spec :: Spec
spec = describe "the merge operator of the database" $ do
  describe "the format that it reads and writes" $
    it "is that of the values: fifty-six bytes for a balance, forty for a token balance" $ do
      let number n = [0, 0, 0, 0, 0, 0, 0, n]
      encode (BalVal 1 2 3 4 0x0102030405060708 9 10)
        `shouldBe` B.pack (concatMap number [1 .. 4] <> [1 .. 8] <> concatMap number [9, 10])
      B.length (encode (TokBalVal 1 2 3 4 5)) `shouldBe` 40

  describe "of balances" $ do
    prop "adds the differences to the balance, each number modulo 2^64, from zero if there is none" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genBalVal] <*> listOf genBalVal) $ \(existing, records) ->
        ioProperty $
          fullOf balanceOperator (encode <$> existing) (map encode records)
            `shouldReturn` Just (encode (foldl addBalVal (fromMaybe def existing) records))
    prop "makes one record of several, which does what they did" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genBalVal] <*> listOf1 (listOf1 genBalVal)) $
        \(existing, parts) -> ioProperty $ do
          combined <- mapM (partialOf balanceOperator . map encode) parts
          map (fmap B.length) combined `shouldBe` map (const (Just 56)) parts
          combined `shouldBe` map (Just . encode . foldl1 addBalVal) parts
          one <- fullOf balanceOperator (encode <$> existing) (map encode (concat parts))
          fullOf balanceOperator (encode <$> existing) [r | Just r <- combined] `shouldReturn` one
    prop "gives the same bytes in any order of the records, and in any grouping of them" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genBalVal] <*> listOf1 genBalVal) $ \(existing, records) ->
        forAll ((,) <$> shuffle records <*> grouping records) $ \(shuffled, groups) -> ioProperty $ do
          let wanted = Just (encode (foldl addBalVal (fromMaybe def existing) records))
          fullOf balanceOperator (encode <$> existing) (map encode shuffled) `shouldReturn` wanted
          combined <- mapM (partialOf balanceOperator . map encode) groups
          fullOf balanceOperator (encode <$> existing) [r | Just r <- combined] `shouldReturn` wanted
    it "takes a number down by its two's complement" $ do
      let had =
            BalVal {confirmed = 5000, unconfirmed = 0, utxo = 2, txs = 7, received = 9000, newest = 70, second = 60}
          spent = (def :: BalVal) {confirmed = negate 3000, utxo = negate 1, txs = 1, newest = 80}
      fullOf balanceOperator (Just (encode had)) [encode spent]
        `shouldReturn` Just
          ( encode
              BalVal {confirmed = 2000, unconfirmed = 0, utxo = 1, txs = 8, received = 9000, newest = 80, second = 70}
          )
    it "keeps the two largest distinct places of the heads, with 0 for those that are missing" $ do
      let records hs = [(def :: BalVal) {newest = n, second = s} | (n, s) <- hs]
          cases =
            [ ([], (0, 0)),
              ([(5, 0)], (5, 0)),
              ([(5, 0), (5, 0)], (5, 0)),
              ([(5, 3), (5, 3)], (5, 3)),
              ([(5, 3), (9, 0)], (9, 5)),
              ([(9, 0), (5, 3)], (9, 5)),
              ([(5, 3), (4, 2)], (5, 4)),
              ([(5, 0), (0, 0)], (5, 0)),
              ([(0, 0), (0, 0)], (0, 0)),
              ([(maxBound, maxBound - 1), (maxBound - 1, 0)], (maxBound, maxBound - 1))
            ]
      forM_ cases $ \(hs, (n, s)) -> do
        let wanted = (def :: BalVal) {newest = n, second = s}
        fullOf balanceOperator Nothing (map encode (records hs)) `shouldReturn` Just (encode wanted)
        foldl addBalVal def (records hs) `shouldBe` wanted
    it "refuses what is not fifty-six bytes" $ do
      let good = encode (def :: BalVal)
      fullOf balanceOperator (Just good) [good] `shouldReturn` Just good
      fullOf balanceOperator (Just (B.init good)) [good] `shouldReturn` Nothing
      fullOf balanceOperator (Just good) [good, good <> "\0"] `shouldReturn` Nothing
      fullOf balanceOperator (Just good) [encode (def :: TokBalVal)] `shouldReturn` Nothing
      fullOf balanceOperator Nothing [""] `shouldReturn` Nothing
      fullOf balanceOperator (Just "") [good] `shouldReturn` Nothing
      partialOf balanceOperator [good, B.take 8 good] `shouldReturn` Nothing

  describe "of token balances" $ do
    prop "adds the differences as for a balance, but stops the amount received at 2^64 - 1" $
      forAll ((,) <$> oneof [pure Nothing, Just <$> genTokBalVal] <*> listOf genTokBalVal) $ \(existing, records) ->
        ioProperty $
          fullOf tokenOperator (encode <$> existing) (map encode records)
            `shouldReturn` Just (encode (foldl addTokBalVal (fromMaybe def existing) records))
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
      let coins = BalVal 0 0 0 0 (2 ^ (63 :: Int) - 1) 0 0
      fullOf balanceOperator Nothing (replicate 3 (encode coins))
        `shouldReturn` Just (encode (BalVal 0 0 0 0 (2 ^ (63 :: Int) - 3) 0 0))
    it "refuses the fifty-six bytes of a balance" $ do
      fullOf tokenOperator Nothing [encode (def :: BalVal)] `shouldReturn` Nothing
      partialOf tokenOperator [encode (def :: TokBalVal), encode (def :: BalVal)] `shouldReturn` Nothing
    it "takes the other numbers down by their two's complement" $ do
      let had = TokBalVal {amount = 50, nfts = 1, outputs = 2, count = 3, received = maxBound}
          spent = (def :: TokBalVal) {amount = negate 20, outputs = negate 1, count = 1}
      fullOf tokenOperator (Just (encode had)) [encode spent]
        `shouldReturn` Just (encode TokBalVal {amount = 30, nfts = 1, outputs = 1, count = 4, received = maxBound})

  describe "in a database" $ do
    -- the edges are the orders of a value written whole, a deletion, a
    -- merge and a flush to a file, around one key: every three of them,
    -- each order on a key of its own
    it "give the balances that the same writes give when each is read and written whole, in every order" $
      withDB $ \db ->
        balancesAgree db (everyThree (BalVal 5 0 1 maxBound 3 9 8) (BalVal (negate 7) 2 (negate 1) 1 maxBound 10 0))
    it "give the token balances that the same writes give when each is read and written whole, in every order" $
      withTokenDB $ \db ->
        tokensAgree db (everyThree (TokBalVal 1 0 1 1 (maxBound - 1)) (TokBalVal (negate 1) 1 0 1 2))
    prop "give the balances that the same writes give when each is read and written whole" $
      forAll (listOf (genStep genBalVal)) $ \steps -> ioProperty (withDB (`balancesAgree` steps))
    prop "give the token balances that the same writes give when each is read and written whole" $
      forAll (listOf (genStep genTokBalVal)) $ \steps -> ioProperty (withTokenDB (`tokensAgree` steps))
    it "has the operator on its column families, the one that keeps older stores out, and those of the tokens" $
      withDB $
        \db -> length (columnFamilies db.db) `shouldBe` 13

-- | The steps written to the column family of balances, then read through
-- the database and from the family, after a flush, and after compaction:
-- what the model says each key of the steps holds.
balancesAgree :: DatabaseReader -> [Step BalVal] -> IO ()
balancesAgree db steps = do
  let cf = balanceCF db.db
      wanted = model addBalVal def steps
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
tokensAgree :: DatabaseReader -> [Step TokBalVal] -> IO ()
tokensAgree db steps = do
  let wanted = model addTokBalVal def steps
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

-- | Numbers of any size, so that sums wrap around, and small ones. The
-- places of the head are of any size and small, so that heads share places.
genBalVal :: Gen BalVal
genBalVal = do
  confirmed <- number
  unconfirmed <- number
  utxo <- number
  txs <- number
  received <- number
  -- a head as the database holds it: the newest place first, and 0 for none
  (a, b) <- (,) <$> place <*> place
  let (newest, second) = if a == b then (a, 0) else (max a b, min a b)
  return BalVal {confirmed, unconfirmed, utxo, txs, received, newest, second}
  where
    number = oneof [arbitrary, fromIntegral <$> choose (0, 3 :: Int), negate . fromIntegral <$> choose (1, 3 :: Int)]
    place = oneof [arbitrary, fromIntegral <$> choose (0, 5 :: Int), pure maxBound]

-- | A list cut into parts of any size, in order: the groups of records that
-- partial merges make.
grouping :: [a] -> Gen [[a]]
grouping [] = return []
grouping xs = do
  n <- choose (1, length xs)
  rest <- grouping (drop n xs)
  return (take n xs : rest)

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

-- | The category of the token balances of the tests.
category :: TxHash
category = TxHash (sha256 ("category" :: ByteString))

tokKey :: Int -> TokBalKey
tokKey k = TokBalKey (tokenAddress (fromIntegral k)) category

holderKey :: Int -> HolderKey
holderKey k = HolderKey category (tokenAddress (fromIntegral k))

tokenAddress :: Word32 -> Address
tokenAddress i =
  fromMaybe (error "no address") . eitherToMaybe . scriptToAddressBS bchRegTest $
    "\x76\xa9\x14" <> B.take 20 (encode (sha256 (encode i))) <> "\x88\xac"

withTokenDB :: (DatabaseReader -> IO a) -> IO a
withTokenDB action = withSystemTempDirectory "haskoin-store-merge-" $ \dir -> openLayered bchRegTest dir action

address :: Word32 -> Address
address i =
  fromMaybe (error "no address") . eitherToMaybe . scriptToAddressBS btcRegTest $
    "\x76\xa9\x14" <> B.take 20 (encode (sha256 (encode i))) <> "\x88\xac"

withDB :: (DatabaseReader -> IO a) -> IO a
withDB action = withSystemTempDirectory "haskoin-store-merge-" $ \dir -> openLayered btcRegTest dir action
