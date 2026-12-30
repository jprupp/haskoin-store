-- | The table writer of the bootstrap ("Haskoin.Store.Bootstrap.Table"):
-- the rows that it writes from the records of the scan and the part of
-- the join, taken into a database with the families of the store, are
-- those that the store's own encoders give for the same facts, key for
-- key and value for value.
module Haskoin.Store.Bootstrap.TableSpec (spec) where

import Control.Monad (forM, forM_, replicateM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Function (on, (&))
import Data.List (nubBy, sort, sortOn)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode, putByteString, putWord32be, putWord32le, putWord64be, putWord64le, runPut)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Database.RocksDB (ColumnFamily, DB, ingestFilesCF, iterFirst, iterKey, iterNext, iterValue, withIterCF)
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import Haskoin (Address (..), TxHash, btcRegTest, ripemd160, sha256, witnessAddress)
import Haskoin.Store.Bootstrap.Table
import Haskoin.Store.Data (BlockRef (..))
import Haskoin.Store.Database.Reader
  ( DatabaseReader (..),
    addrOutCF,
    addrTxCF,
    balanceCF,
    spenderCF,
    txCF,
    withLayeredReader,
  )
import Haskoin.Store.Database.Types
  ( AddrTxKey (..),
    BalKey (..),
    BalVal (..),
    Entry (..),
    SpenderKey (..),
    SpenderVal (..),
    TxKey (..),
    encodeEntries,
    entryOf,
    spanOf,
  )
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTxHash)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "Haskoin.Store.Bootstrap.Table" $ do
  describe "txTable" $ do
    it "writes the place of each transaction under its id, as the import does" $
      property $
        forAll (listOf1 txFact) $ \facts -> ioProperty $ do
          rows <- txRows facts
          pure (rows === expectedTxs facts)
    it "keeps the later of two transactions with the same id" $ do
      tx <- generate arbitraryTxHash
      rows <- txRows [(tx, 91812, 0), (tx, 91842, 0)]
      rows `shouldBe` [(encode (TxKey tx), encode (BlockRef 91842 0))]
  describe "spenderTable" $
    it "writes the spender of each spent output under the place of the output, as the import does" $
      property $
        forAll chainOf $ \chain -> forAll (spendsOf chain) $ \part -> ioProperty $ do
          rows <- spenderRows chain part
          pure (rows === expectedSpenders chain part)
  describe "spreadFundings and addressTables" $
    it "write the history of each address, a row for each span with the amounts, and its balance, as the import does" $
      property $
        forAll chainOf $ \chain -> forAll (spendsOf chain) $ \part -> forAll (fundingsOf chain) $ \fundings ->
          ioProperty $ do
            rows <- addressRows chain part fundings
            pure (rows === expectedAddresses chain part fundings)
  describe "addrOutTable" $ do
    it "sorts variable-length key/value rows in byte order and writes a table file" $
      property $
        forAll (nubBy ((==) `on` fst) <$> listOf1 addrOutPair) $ \pairs -> ioProperty $ do
          rows <- addrOutRows pairs
          pure (rows === sortOn fst pairs)
    it "orders keys that share a prefix with the shorter key first" $ do
      let pairs = [("ab", "2"), ("a", "1"), ("", "0"), ("aa", "3")]
      addrOutRows pairs `shouldReturn` [("", "0"), ("a", "1"), ("aa", "3"), ("ab", "2")]
    it "creates no file when the buffer is empty" $
      withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
        let path = dir </> "empty.sst"
        unsafeUseAsCString B.empty $ \p ->
          addrOutTable (options "addr-out") path (castPtr p) 0 `shouldReturn` Just 0
        doesFileExist path `shouldReturn` False
    it "returns Nothing when the buffer is truncated inside a record" $
      withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
        let good = encodeAddrOutPairs [("k1", "val1"), ("k2", "val2")]
            truncated =
              [ B.take (B.length good - 1) good,
                B.take 3 good,
                B.take 5 good,
                B.take 8 good,
                runPut (putWord32be maxBound) <> "short"
              ]
        forM_ truncated $ \bad ->
          unsafeUseAsCString bad $ \p ->
            addrOutTable (options "addr-out") (dir </> "bad.sst") (castPtr p) (B.length bad) `shouldReturn` Nothing
    it "throws TableError on duplicate keys" $
      withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
        let dup = encodeAddrOutPairs [("same", "1"), ("same", "2")]
        unsafeUseAsCString dup $ \p ->
          addrOutTable (options "addr-out") (dir </> "dup.sst") (castPtr p) (B.length dup)
            `shouldThrow` \(TableError _ _) -> True
  describe "withTable" $
    it "creates no file when it is given no row" $
      withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
        let path = dir </> "empty.sst"
        (_, rows) <- withTable (options "tx") path (\_ -> pure ())
        rows `shouldBe` 0
        reopened <- withDatabase dir $ \db -> do
          ingest db txCF [path | rows > 0]
          familyRows db txCF
        reopened `shouldBe` []

-- | A transaction at a height and a position.
type TxFact = (TxHash, Word32, Word32)

txFact :: Gen TxFact
txFact = (,,) <$> arbitraryTxHash <*> choose (0, 2000000) <*> choose (0, 20000)

-- | The record of the scan of a transaction: its id, then the inverted
-- height and position.
txRecord :: TxFact -> ByteString
txRecord (tx, h, p) = encode tx <> runPut (putWord32be (maxBound - h) >> putWord32be (maxBound - p))

-- | What the import leaves under 'TxKey': the place of the transaction, the
-- later one where two have the same id.
expectedTxs :: [TxFact] -> [(ByteString, ByteString)]
expectedTxs facts =
  sort
    [ (encode (TxKey tx), encode (BlockRef h p))
    | (tx, (h, p)) <- Map.toList (Map.fromListWith max [(tx, (h, p)) | (tx, h, p) <- facts])
    ]

txRows :: [TxFact] -> IO [(ByteString, ByteString)]
txRows facts =
  withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
    let path = dir </> "tx.sst"
        records = B.concat (sort (map txRecord facts))
    rows <- unsafeUseAsCString records $ \p -> txTable (options "tx") path (castPtr p) (length facts)
    withDatabase dir $ \db -> do
      ingest db txCF [path | rows > 0]
      found <- familyRows db txCF
      length found `shouldBe` rows
      pure found

-- | A chain: for each height, the count of outputs of each of its
-- transactions.
type Chain = [[Int]]

chainOf :: Gen Chain
chainOf = do
  heights <- choose (1, 6)
  replicateM heights (listOf1 (choose (1, 4)) >>= \txs -> pure (take 5 txs))

-- | The rank of the first transaction of each height, then the count.
txStarts :: Chain -> [Word64]
txStarts = scanl (+) 0 . map (fromIntegral . length)

-- | The rank of the first output of each height, then the count.
outputStarts :: Chain -> [Word64]
outputStarts = scanl (+) 0 . map (fromIntegral . sum)

-- | The spender of each output of the chain, in its order: the number of a
-- transaction and the index of its input, or nothing.
spendsOf :: Chain -> Gen [Maybe (Word32, Word32)]
spendsOf chain = do
  let txs = fromIntegral (last (txStarts chain)) :: Word32
  forM [1 .. sum (map sum chain)] $ \_ ->
    -- a spender is never the coinbase of the first block, which spends
    -- nothing: its place is what the spread writes for no spender
    if txs < 2
      then pure Nothing
      else frequency [(1, pure Nothing), (2, (\s i -> Just (s, i)) <$> choose (1, txs - 1) <*> choose (0, 3000))]

-- | The place of the transaction of a number.
placeOf :: Chain -> Word32 -> BlockRef
placeOf chain n =
  let firsts = txStarts chain
      h = length (takeWhile (<= fromIntegral n) (drop 1 firsts))
   in BlockRef (fromIntegral h) (n - fromIntegral (firsts !! h))

-- | Each output of the chain with the place of its transaction and its
-- index there, in the order of the chain.
outputsOf :: Chain -> [(BlockRef, Word32)]
outputsOf chain =
  [ (BlockRef (fromIntegral h) (fromIntegral p), fromIntegral i)
  | (h, txs) <- zip [0 :: Int ..] chain,
    (p, outs) <- zip [0 :: Int ..] txs,
    i <- [0 .. outs - 1]
  ]

expectedSpenders :: Chain -> [Maybe (Word32, Word32)] -> [(ByteString, ByteString)]
expectedSpenders chain part =
  sort
    [ (encode (SpenderKey ref i), encode SpenderVal {block = placeOf chain s, index = input})
    | ((ref, i), Just (s, input)) <- zip (outputsOf chain) part
    ]

spenderRows :: Chain -> [Maybe (Word32, Word32)] -> IO [(ByteString, ByteString)]
spenderRows chain part =
  withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
    let path = dir </> "spender.sst"
        partBytes = runPut . forM_ part $ \case
          Nothing -> putWord32le maxBound >> putWord32le maxBound
          Just (s, i) -> putWord32le s >> putWord32le i
        -- the second four bytes of a place: where the outputs of the
        -- transaction start in its block
        places = runPut . forM_ chain $ \txs ->
          forM_ (init (scanl (+) 0 txs)) $ \first -> putWord32le 0 >> putWord32le (fromIntegral first)
        firsts = VS.fromList (txStarts chain)
    rows <- unsafeUseAsCString partBytes $ \pp -> unsafeUseAsCString places $ \pl ->
      spenderTable
        (options "spender")
        path
        (castPtr pp)
        0
        firsts
        (VS.fromList (outputStarts chain))
        (castPtr pl)
        firsts
    withDatabase dir $ \db -> do
      ingest db spenderCF [path | rows > 0]
      found <- familyRows db spenderCF
      length found `shouldBe` rows
      pure found

-- | An output of the chain that pays to an address: its number in the
-- chain, the address, and the amount.
type Funding = (Int, Address, Word64)

fundingsOf :: Chain -> Gen [Funding]
fundingsOf chain = do
  addresses <- vectorOf 4 addressGen
  fmap concat . forM [0 .. sum (map sum chain) - 1] $ \n ->
    frequency [(1, pure []), (3, (\a v -> [(n, a, v)]) <$> elements addresses <*> choose (0, 21000000 * 100000000))]

addressGen :: Gen Address
addressGen = do
  bytes <- B.pack <$> vectorOf 32 arbitrary
  oneof
    [ pure (PubKeyAddress (ripemd160 bytes)),
      pure (ScriptAddress (ripemd160 bytes)),
      pure (WitnessPubKeyAddress (ripemd160 bytes)),
      pure (WitnessScriptAddress (sha256 bytes)),
      (\v n -> maybe (error "a witness address") id (witnessAddress v (B.take n bytes)))
        <$> choose (1, 16)
        <*> choose (2, 32),
      pure (Script32Address (sha256 bytes))
    ]

-- | The compact form of an address, 44 bytes: its tag, and for a witness
-- of a version above 0 the version and the length in one byte each.
compact :: Address -> ByteString
compact a = B.take 44 (body <> B.replicate 44 0)
  where
    body = case a of
      WitnessAddress v d -> B.pack [0x04, v, fromIntegral (B.length d)] <> d
      _ -> encode a

-- | The bits of the spans of the histories in these tests: 8 numbers a
-- span, so that the histories of a chain of a few blocks cross spans.
bits :: Int
bits = 3

-- | The fee of a transaction by its number: 0 for the first, and from 1
-- byte to 8 bytes for the others.
feeOf :: Word64 -> Word64
feeOf number = number * number * 6700417 * (2 ^ (8 * (number `mod` 7)))

expectedAddresses :: Chain -> [Maybe (Word32, Word32)] -> [Funding] -> [(ByteString, ByteString)]
expectedAddresses chain part fundings =
  sort $
    -- a row for each address and span, with the entries of its numbers,
    -- newest first
    [ (encode (AddrTxKey a sp), encodeEntries bits es)
    | (a, numbers) <- Map.toList entries,
      (sp, es) <- Map.toList (Map.fromListWith (<>) [(spanOf bits e.number, [e]) | e <- numbers])
    ]
      <> [(encode (BalKey a), encode b) | (a, b) <- Map.toList balances]
  where
    outputs = outputsOf chain
    firsts = txStarts chain
    numberOf (BlockRef h p) = firsts !! fromIntegral h + fromIntegral p
    numberOf _ = error "a place of the pool"
    spenderOf n = fst <$> (part !! n)
    -- what each transaction pays to and spends from each address, in the
    -- order of their numbers
    entries =
      Map.map (\m -> [entryOf number paid spent (feeOf number) | (number, (paid, spent)) <- Map.toList m])
        . Map.fromListWith (Map.unionWith add2)
        $ concat
          [ (a, Map.singleton (numberOf (fst (outputs !! n))) (v, 0))
              : [(a, Map.singleton (fromIntegral s) (0, v)) | Just s <- [spenderOf n]]
          | (n, a, v) <- fundings
          ]
    add2 (p1, s1) (p2, s2) = (p1 + p2, s1 + s2)
    balances =
      Map.fromListWith
        add
        [ (a, BalVal {confirmed = unspent v, unconfirmed = 0, utxo = unspent 1, txs = 0, received = v})
        | (n, a, v) <- fundings,
          let unspent x = maybe x (const 0) (spenderOf n)
        ]
        & Map.mapWithKey (\a b -> b {txs = fromIntegral (length (Map.findWithDefault [] a entries))})
    add x y =
      BalVal
        { confirmed = x.confirmed + y.confirmed,
          unconfirmed = 0,
          utxo = x.utxo + y.utxo,
          txs = 0,
          received = x.received + y.received
        }

addressRows :: Chain -> [Maybe (Word32, Word32)] -> [Funding] -> IO [(ByteString, ByteString)]
addressRows chain part fundings =
  withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
    let firstOutputs = outputStarts chain
        outputs = outputsOf chain
        -- the height of each output of the chain
        heights = concat [replicate (sum txs) h | (h, txs) <- zip [0 :: Int ..] chain]
        -- the position of an output among those of its block
        inBlock n = fromIntegral n - fromIntegral (firstOutputs !! (heights !! n)) :: Word32
        records =
          B.concat
            [ runPut (putWord32be 0) <> compact a <> ref <> runPut (putWord64be v >> putWord32be o)
            | (n, a, v) <- fundings,
              let o = inBlock n
                  ref = B.drop 1 (encode (fst (outputs !! n)))
            ]
        partBytes = runPut . forM_ part $ \case
          Nothing -> putWord32le maxBound >> putWord32le maxBound
          Just (s, i) -> putWord32le s >> putWord32le i
        count = length fundings
    spread <- unsafeUseAsCString records $ \fp -> unsafeUseAsCString partBytes $ \pp ->
      allocaBytes (max 1 (count * addressRecordSize)) $ \out -> do
        _ <-
          spreadFundings
            Spread
              { partFirst = 0,
                part = castPtr pp,
                partOutputs = fromIntegral (length part),
                firstOutputs = VS.fromList firstOutputs,
                firstTxs = VS.fromList (txStarts chain),
                dropped = B.empty,
                buckets = 1
              }
            (castPtr fp)
            count
            out
        B.packCStringLen (castPtr out, count * addressRecordSize)
    let sorted =
          B.concat (sort [B.take addressRecordSize (B.drop (k * addressRecordSize) spread) | k <- [0 .. count - 1]])
        txPath = dir </> "addr-tx.sst"
        balancePath = dir </> "balance.sst"
        feesPath = dir </> "fees.dat"
    B.writeFile feesPath . runPut $
      forM_ [0 .. last (txStarts chain) - 1] (putWord64le . feeOf)
    (rows, balances) <- unsafeUseAsCString sorted $ \p ->
      addressTables
        (txPath, options "addr-tx")
        (balancePath, options "balance")
        feesPath
        (VS.fromList (txStarts chain))
        bits
        (castPtr p)
        count
    withDatabase dir $ \db -> do
      ingest db addrTxCF [txPath | rows > 0]
      ingest db balanceCF [balancePath | balances > 0]
      found <- (<>) <$> familyRows db addrTxCF <*> familyRows db balanceCF
      length found `shouldBe` rows + balances
      pure (sort found)

-- | The options of a family as the store opens it by default.
options :: String -> TableOptions
options name = maybe (error ("no family " <> name)) id (familyTable False name)

withDatabase :: FilePath -> (DB -> IO a) -> IO a
withDatabase dir action =
  withLayeredReader btcRegTest 20 (dir </> "db") Nothing Nothing $ \r ->
    action r.db

ingest :: DB -> (DB -> ColumnFamily) -> [FilePath] -> IO ()
ingest _ _ [] = pure ()
ingest db family paths = ingestFilesCF db (family db) True paths

-- | A variable-length key/value pair for 'addrOutTable'.
addrOutPair :: Gen (ByteString, ByteString)
addrOutPair = do
  k <- B.pack <$> (choose (1, 80) >>= (`vectorOf` arbitrary))
  v <- B.pack <$> (choose (0, 200) >>= (`vectorOf` arbitrary))
  pure (k, v)

encodeAddrOutPairs :: [(ByteString, ByteString)] -> ByteString
encodeAddrOutPairs pairs =
  runPut . forM_ pairs $ \(k, v) -> do
    putWord32be (fromIntegral (B.length k))
    putByteString k
    putWord32be (fromIntegral (B.length v))
    putByteString v

addrOutRows :: [(ByteString, ByteString)] -> IO [(ByteString, ByteString)]
addrOutRows pairs =
  withSystemTempDirectory "haskoin-store-table-" $ \dir -> do
    let path = dir </> "addr-out.sst"
        bytes = encodeAddrOutPairs pairs
    Just rows <-
      unsafeUseAsCString bytes $ \p ->
        addrOutTable (options "addr-out") path (castPtr p) (B.length bytes)
    withDatabase dir $ \db -> do
      ingest db addrOutCF [path | rows > 0]
      found <- familyRows db addrOutCF
      length found `shouldBe` rows
      pure found

-- | Every row of a family, in the order of the keys.
familyRows :: DB -> (DB -> ColumnFamily) -> IO [(ByteString, ByteString)]
familyRows db family =
  withIterCF db (family db) $ \iter -> do
    iterFirst iter
    let go acc =
          (,) <$> iterKey iter <*> iterValue iter >>= \case
            (Just k, Just v) -> iterNext iter >> go ((k, v) : acc)
            _ -> pure (reverse acc)
    go []
