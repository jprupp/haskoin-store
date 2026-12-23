-- | Tests of "Haskoin.Store.Database.Step": that the step of each block has
-- all that the import of RocksDB writes of it.
--
-- The check is a difference between two imports of the same chain. One is
-- the import of today ("Haskoin.Store.Database.Rocks.Logic"), into RocksDB. The other
-- applies the steps of the blocks to a model of the tables: arrays of
-- bytes, a map of the slots, a map of the index and maps of the runs, each
-- record combined into the one before with the combine of its run
-- ("Haskoin.Store.Database.Schema"). After the chain, what RocksDB holds is
-- put in the layout of the folder, key by key, and it must be the model:
-- balances, rows of histories, unspent outputs of addresses, tokens,
-- spenders, the numbers of the txids, the records of the transactions and
-- those of the blocks.
--
-- The outputs that a block spends are found in the model as the store
-- will find them: the txid in the index, confirmed in @ids@, the place of
-- the output from @txs@ and @blocks@, and an empty slot in @spenders@.
module Haskoin.Store.Database.StepSpec
  ( spec,

    -- * The model of a folder, for "Haskoin.Store.Bootstrap.EqualSpec"
    Model (..),
    emptyModel,
    apply,
    locate,
    records,
    sameTables,
  )
where

import Control.Monad (foldM, forM, forM_, unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (Serial, decode, encode)
import Data.List (find, nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (fromJust)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store.BlockFiles (readUndoData)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Haskoin.Store.Database.Records qualified as R
import Haskoin.Store.Database.Rocks.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader
  ( DatabaseReader (..),
    addrOutCF,
    addrTxCF,
    balanceCF,
    catOutCF,
    catTxCF,
    holderCF,
    spenderCF,
    tokBalCF,
    txCF,
  )
import Haskoin.Store.Database.Rocks.TxSlots (readRecords, recordId, recordPlace)
import Haskoin.Store.Database.Schema
import Haskoin.Store.Database.Schema qualified as Schema
import Haskoin.Store.Database.Step (Source (..), StepInput (StepInput, source), blockStep)
import Haskoin.Store.Database.Types qualified as T
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Prepared (ImportException (..), PreparedBlock, prepareBlock)
import Haskoin.Store.RocksHistories
import Haskoin.Store.Settled.Files.Spenders (Spender (..))
import Haskoin.Store.TestBlocks (coinbaseTx, nextBlock, script)
import Sediment.Schema (Step (..), StepId (..))
import Test.Hspec
import Test.QuickCheck

spec :: Spec
spec = describe "blockStep" $ do
  forM_ [SomeNetwork btcRegTest, SomeNetwork bchRegTest] $ \(SomeNetwork net) ->
    it ("gives what the import writes to RocksDB, for a chain of payments on " <> net.name) $
      property . forAll chain $ \plans -> ioProperty $ do
        (expected, found) <- compareImports net (paymentBlocks net plans)
        return (either (`counterexample` False) (const (property True)) (sameTables expected found))
  it "gives what the import writes to RocksDB, for tokens of Bitcoin Cash" $ do
    (expected, found) <- compareImports bchRegTest tokenBlocks
    sameTables expected found `shouldBe` Right ()
    -- the chain moved tokens: the run of the tokens has records
    fmap M.size (M.lookup tokensName found.runs) `shouldSatisfy` maybe False (> 0)
  it "gives what the import writes to RocksDB, for a long chain of spends inside one block" $ do
    (expected, found) <- compareImports btcRegTest (chained 300)
    sameTables expected found `shouldBe` Right ()
  it "fails as an orphan for an output that the folder does not have" $ do
    let blocks = spending [[OutPoint (coinbaseHash 1) 0]]
    withSteps btcRegTest blocks $ \_ _ steps -> do
      (inp, pb, node) <- lastOf steps
      refusal (blockStep (withSource (const Nothing) inp) pb node)
        `shouldBe` Just (OrphanInput (OutPoint (coinbaseHash 1) 0))
      either (const False) (const True) (blockStep inp pb node) `shouldBe` True
  it "fails as an orphan for an output that a block spends twice" $ do
    let blocks = spending [[OutPoint (coinbaseHash 1) 0, OutPoint (coinbaseHash 2) 0]]
    withSteps btcRegTest blocks $ \_ _ steps -> do
      (inp, pb, node) <- lastOf steps
      let same _ = inp.source (OutPoint (coinbaseHash 1) 0)
      refusal (blockStep (withSource same inp) pb node) `shouldBe` Just (OrphanInput (OutPoint (coinbaseHash 2) 0))
  it "says what is wrong with an undo record that does not fit the block" $ do
    let blocks = spending [[OutPoint (coinbaseHash 1) 0, OutPoint (coinbaseHash 2) 0]]
    withSteps btcRegTest blocks $ \_ _ steps -> do
      (inp, pb, node) <- lastOf steps
      let refused undo = maybe "" show (refusal (blockStep (withUndo undo inp) pb node))
          spenders = concatMap (map (show . txHash) . drop 1 . (.txs)) blocks
          StepInput _ _ _ _ _ _ _ undoRecord _ = inp
      full <- maybe (fail "the block has no undo record") return undoRecord
      refused Nothing `shouldContain` "a block that spends coins has no undo data"
      refused (Just (B.dropEnd 1 full)) `shouldContain` "the undo data ends early"
      -- a record of one transaction, which spends nothing
      refused (Just "\1\0") `shouldContain` ("0 coins for the 2 inputs of transaction " <> concat spenders)
  where
    lastOf xs = if null xs then fail "no blocks" else return (last xs)
    refusal = either Just (const Nothing)

-- | The input of a step with another way to find the outputs it spends.
withSource :: (OutPoint -> Maybe Source) -> StepInput n -> StepInput n
withSource f (StepInput net keyed spanBits first firstOutput subsidy places undo _) =
  StepInput net keyed spanBits first firstOutput subsidy places undo f

-- | The input of a step with another undo record.
withUndo :: Maybe ByteString -> StepInput n -> StepInput n
withUndo undo (StepInput net keyed spanBits first firstOutput subsidy places _ source) =
  StepInput net keyed spanBits first firstOutput subsidy places undo source

-- | The id of the coinbase of a height.
coinbaseHash :: BlockHeight -> TxHash
coinbaseHash h = txHash (coinbaseTx h :: Tx 'BtcRegTest)

-- | The genesis block, two blocks of a coinbase, and a block with a
-- transaction for each list of outputs, which it spends.
spending :: [[OutPoint]] -> [Block 'BtcRegTest]
spending spends = map fst (scanl next (genesisBlock @'BtcRegTest, genesisNode btcRegTest) bodies)
  where
    next (_, node) = nextBlock node.height node.header
    bodies = [[], [], [Tx 1 [TxIn o "" (Sequence maxBound) | o <- os] [TxOut (Satoshi 1000) script] [] (LockTime 0) | os <- spends]]

-- | The genesis block, two blocks of a coinbase, and a block of @k@
-- transactions: the first spends the coinbase of height 1, each of the
-- others the only output of the one before it.
chained :: Int -> [Block 'BtcRegTest]
chained k = map fst (scanl next (genesisBlock @'BtcRegTest, genesisNode btcRegTest) [[], [], txs])
  where
    next (_, node) = nextBlock node.height node.header
    spend o = Tx 1 [TxIn o "" (Sequence maxBound)] [TxOut (Satoshi 1000) script] [] (LockTime 0)
    txs = go (OutPoint (coinbaseHash 1) 0) k
    go _ 0 = []
    go o n = let t = spend o in t : go (OutPoint (txHash t) 0) (n - 1 :: Int)

-------------------------------------------------------------------------------
-- The model of the folder
-------------------------------------------------------------------------------

-- | The tables of a folder, plainly: each array as its bytes, the slots of
-- @spenders@ that are filled, how many there are and their bound, the
-- entries of the index (newest last), and each run as a map.
data Model = Model
  { arrays :: !(Map Name ByteString),
    slots :: !(Map Word64 ByteString),
    grown :: !Word64,
    bound :: !Word64,
    index :: !(Map ByteString [ByteString]),
    runs :: !(Map Name (Map ByteString ByteString))
  }
  deriving (Eq, Show)

-- | A folder with nothing in it.
emptyModel :: Model
emptyModel = Model M.empty M.empty 0 0 M.empty M.empty

-- | Apply a step as the library would: an error for a slot filled twice or
-- out of the table, which no step may do.
apply :: Schema -> Model -> Step -> Model
apply schema m s =
  Model
    { arrays = foldl (\a (name, bytes) -> M.insertWith (flip (<>)) name bytes a) m.arrays s.appended,
      slots = foldl fill m.slots [(i, r) | (_, fs) <- s.fills, (i, r) <- fs],
      grown = size',
      bound = maybe m.bound snd (find ((== spendersName) . fst) s.bounds),
      index = foldl (\ix (k, v) -> M.insertWith (flip (<>)) k [v] ix) m.index [e | (_, es) <- s.entries, e <- es],
      runs = foldl applyRun m.runs [(name, r) | (name, rs) <- s.records, r <- rs]
    }
  where
    size' = m.grown + sum [n | (_, n) <- s.grown]
    fill sl (i, r)
      | i >= size' = error ("a fill of slot " <> show i <> " past the table")
      | M.member i sl = error ("slot " <> show i <> " filled twice")
      | otherwise = M.insert i r sl
    applyRun rs (name, (k, v)) =
      let combine = case find (\r -> r.name == name) schema.runs of
            Just r -> r.combine
            Nothing -> error ("no run " <> show name)
          old = M.findWithDefault M.empty name rs
          new = case M.lookup k old of
            Nothing -> v
            Just o -> combine k o v
       in M.insert name (if B.null new then M.delete k old else M.insert k new old) rs

-- | Record @i@ of an array of records of a size.
record :: Model -> Name -> Int -> Word64 -> Maybe ByteString
record m name size i = do
  bytes <- M.lookup name m.arrays
  let r = B.take size (B.drop (fromIntegral i * size) bytes)
  if B.length r == size then Just r else Nothing

-- | How many records an array has.
records :: Model -> Name -> Int -> Word64
records m name size = maybe 0 (\b -> fromIntegral (B.length b `div` size)) (M.lookup name m.arrays)

-- | The records of the blocks.
blockRecords :: Model -> [R.BlockRecord]
blockRecords m =
  [ either error id (R.decodeBlockRecord r)
  | i <- [0 .. records m blocksName R.blockRecordSize - 1],
    Just r <- [record m blocksName R.blockRecordSize i]
  ]

-- | Where an unspent output is, found in the model as the store finds it.
locate :: Model -> OutPoint -> Maybe Source
locate m o = do
  payloads <- M.lookup (R.txidKey o.hash) m.index
  n <- either (const Nothing) Just . R.decodeTxNumber =<< lastOf payloads
  ident <- record m idsName 32 (fromIntegral n)
  unless' (ident == R.encodeTxId o.hash)
  r <- either (const Nothing) Just . R.decodeTxRecord =<< record m txsName R.txRecordSize (fromIntegral n)
  b <- find (\b -> b.first <= fromIntegral n && fromIntegral n < b.first + fromIntegral b.count) (blockRecords m)
  let position = fromIntegral n - b.first
      end
        | position + 1 < fromIntegral b.count =
            (.firstOutput) . either error id . R.decodeTxRecord . fromJust $ record m txsName R.txRecordSize (fromIntegral n + 1)
        | otherwise = b.outputCount
  unless' (r.firstOutput + o.index < end)
  let output = b.firstOutput + fromIntegral r.firstOutput + fromIntegral o.index
  unless' (not (M.member output m.slots))
  return Source {number = n, output}
  where
    lastOf xs = if null xs then Nothing else Just (last xs)
    unless' c = if c then Just () else Nothing

-------------------------------------------------------------------------------
-- The two imports
-------------------------------------------------------------------------------

-- | The keyed hash of the tests: SHA-256 stands for SipHash.
keyedHash :: ByteString -> ByteString
keyedHash = encode . sha256

-- | Bits of a span: few, so that blocks cross many spans.
bits :: Int
bits = 3

-- | Import the blocks (the genesis block first) into RocksDB with the
-- import of today, and as steps into a model, and give the model of what
-- RocksDB holds and the model of the steps.
compareImports :: (KnownNetwork n) => Network n -> [Block n] -> IO (Model, Model)
compareImports net blocks =
  withSteps net blocks $ \db model _ -> (,model) <$> fromRocks net db blocks

-- | Import the blocks into RocksDB and, through their steps, into a model,
-- then give the action the database, the model, and the input of each step
-- with its prepared block and node.
withSteps ::
  forall n a.
  (KnownNetwork n) =>
  Network n ->
  [Block n] ->
  (DatabaseReader n -> Model -> [(StepInput n, PreparedBlock n, BlockNode)] -> IO a) ->
  IO a
withSteps net blocks action =
  withSystemTempDirectory "haskoin-store-step-" $ \dir ->
    openLayered net dir $ \db0 -> do
      let db = db0 {spanBits = bits}
          schema = Schema.tables (net.name == bchRegTest.name)
      (model, _, inputs) <- foldM (step db schema) (emptyModel, Nothing, []) blocks
      action db model (reverse inputs)
  where
    step db schema (m, parent, done) block = do
      let node = case parent of
            Nothing -> genesisNode net
            Just p -> BlockNode block.header (p.height + 1) 0
      importWritten net db block node >>= either (fail . show) return
      let h = headerHash block.header
      places <- getBlockFileVal db h >>= maybe (fail "no places") return
      undo <- case places.undo of
        Nothing -> return Nothing
        Just at -> case db.blockFiles of
          Nothing -> fail "no block files"
          Just bf -> readUndoData bf at block.header.prev >>= either fail (return . Just)
      bh <- Q.getBlockHead db h >>= maybe (fail "no head") return
      pb <- prepareBlock net block
      let input =
            StepInput
              net
              keyedHash
              bits
              (records m txsName R.txRecordSize)
              m.grown
              bh.subsidy
              places
              undo
              (locate m)
      s <- either (fail . show) return (blockStep input pb node)
      unless (s.id == StepId {height = node.height, hash = encode h}) $ fail "the step of another block"
      return (apply schema m s, Just node, (input, pb, node) : done)

-- | What RocksDB holds, in the layout of the folder.
fromRocks :: forall n. (KnownNetwork n) => Network n -> DatabaseReader n -> [Block n] -> IO Model
fromRocks net db blocks = do
  heads <- forM blocks $ \b -> do
    let h = headerHash b.header
    bh <- Q.getBlockHead db h >>= maybe (fail "no head") return
    places <- getBlockFileVal db h >>= maybe (fail "no places") return
    return (h, b, bh, places)
  let firstOf = M.fromList [(bh.height, bh.first) | (_, _, bh, _) <- heads]
      number = \case
        BlockRef {height, position} -> fromIntegral (firstOf M.! height) + position
        r -> error ("a place in the mempool: " <> show r)
      -- the output number of each output, from the blocks alone
      txOutputs = [(fromIntegral n :: Word32, length tx.outputs) | (n, tx) <- zip [0 :: Int ..] (concatMap (.txs) blocks)]
      outputOf = M.fromList (zip [(n, i) | (n, k) <- txOutputs, i <- [0 .. fromIntegral k - 1 :: Word32]] [0 :: Word64 ..])
      key = R.addressKey keyedHash
      decodeOr :: (Serial a) => String -> ByteString -> a
      decodeOr what bytes = either (\e -> error (what <> ": " <> e)) id (decode bytes)
      tokenDump cf
        | net.name == bchRegTest.name = dump db (cf db.db)
        | otherwise = return []
  balances <- dump db (balanceCF db.db)
  rows <- dump db (addrTxCF db.db)
  outs <- dump db (addrOutCF db.db)
  spenders <- dump db (spenderCF db.db)
  txids <- dump db (txCF db.db)
  tokBals <- tokenDump tokBalCF
  holders <- tokenDump holderCF
  catTxs <- tokenDump catTxCF
  catOuts <- tokenDump catOutCF
  let addresses =
        [ (R.balanceKey (key a), R.encodeBalance (decodeOr "balance" v))
        | (k, v) <- balances,
          let T.BalKey a = decodeOr @(T.BalKey n) "balance key" k
        ]
          <> [ (R.rowKey (key a) sp, v)
             | (k, v) <- rows,
               T.AddrTxKey a sp <- [decodeOr @(T.AddrTxKey n) "row key" k]
             ]
      coins =
        [ (R.coinKey (key a) (number br) op.index, R.encodeCoin a op.hash amount s)
        | (k, v) <- outs,
          T.AddrOutKey a br op <- [decodeOr @(T.AddrOutKey n) "output key" k],
          let R.OutVal amount s = decodeOr "output" v
        ]
      tokenRuns =
        [ (R.tokensKey (R.TokBalOf (key a) c), R.encodeTokBal (decodeOr "token balance" v))
        | (k, v) <- tokBals,
          T.TokBalKey a c <- [decodeOr @(T.TokBalKey n) "token key" k]
        ]
          <> [ (R.tokensKey (R.HolderOf c (R.addressBytes a)), R.encodeTokBal (decodeOr "holder" v))
             | (k, v) <- holders,
               T.HolderKey c a <- [decodeOr @(T.HolderKey n) "holder key" k]
             ]
          <> [ (R.tokensKey (R.CatTxOf c (number t.block)), R.catTxMarker)
             | (k, _) <- catTxs,
               T.CatTxKey c t <- [decodeOr @T.CatTxKey "category tx key" k]
             ]
          <> [ (R.tokensKey (R.CatOutOf c (number br) op.index), R.encodeOutVal (decodeOr "category output" v))
             | (k, v) <- catOuts,
               T.CatOutKey c br op <- [decodeOr @T.CatOutKey "category output key" k]
             ]
      slots =
        M.fromList
          [ (outputOf M.! (number br, i), R.encodeSpender Spender {tx = number s.block, input = s.index})
          | (k, v) <- spenders,
            T.SpenderKey br i <- [decodeOr @T.SpenderKey "spender key" k],
            let s = decodeOr @T.SpenderVal "spender" v
          ]
      index =
        M.fromList
          [ (R.txidKey h, [R.encodeTxNumber (number (decodeOr "tx ref" v))])
          | (k, v) <- txids,
            T.TxKey h <- [decodeOr @T.TxKey "tx key" k]
          ]
  txRecords <- forM heads $ \(_, b, bh, _) -> do
    bytes <- readRecords db.slots bh.slot bh.count
    let firsts = scanl (+) 0 (map (length . (.outputs)) b.txs)
    forM (zip [0 .. length b.txs - 1] firsts) $ \(i, fo) ->
      case (recordPlace bytes i, recordId bytes i) of
        (Just (offset, coins'), Just h) ->
          return (R.encodeTxRecord R.TxRecord {offset, coins = coins', firstOutput = fromIntegral fo}, R.encodeTxId h)
        _ -> fail "no record of a transaction"
  let firstOutputs = scanl (+) 0 [sum (map (length . (.outputs)) b.txs) | b <- blocks]
      blockRecord ((h, b, bh, places), fo) =
        R.encodeBlockRecord
          R.BlockRecord
            { header = bh.header,
              hash = h,
              work = bh.work,
              size = bh.size,
              weight = bh.weight,
              count = fromIntegral bh.count,
              first = bh.first,
              firstOutput = fromIntegral fo,
              outputCount = fromIntegral (sum (map (length . (.outputs)) b.txs)),
              outputs = bh.outputs,
              fee = bh.fee,
              subsidy = bh.subsidy,
              block = places.block,
              undo = places.undo
            }
      allTxs = concat txRecords
      txCount = fromIntegral (length allTxs)
  return
    Model
      { arrays =
          M.fromList
            [ (blocksName, B.concat (map blockRecord (zip heads firstOutputs))),
              (txsName, B.concat (map fst allTxs)),
              (idsName, B.concat (map snd allTxs))
            ],
        slots,
        grown = fromIntegral (last firstOutputs),
        bound = txCount,
        index,
        runs =
          M.fromList $
            [(addressesName, M.fromList addresses), (coinsName, M.fromList coins)]
              <> [(tokensName, M.fromList tokenRuns) | not (null tokenRuns)]
      }

-- | The model of RocksDB and that of the steps are the same, or the first
-- part that differs.
sameTables :: Model -> Model -> Either String ()
sameTables expected found
  | expected == found = Right ()
  | d : _ <- differences = Left d
  | otherwise = Left "they differ"
  where
    differences =
      [ "array " <> show name <> " differs"
      | name <- nub (M.keys expected.arrays <> M.keys found.arrays),
        M.lookup name expected.arrays /= M.lookup name found.arrays
      ]
        <> ["spenders: " <> firstDiff expected.slots found.slots | expected.slots /= found.slots]
        <> ["size of spenders: " <> show (expected.grown, found.grown) | expected.grown /= found.grown]
        <> ["bound of spenders: " <> show (expected.bound, found.bound) | expected.bound /= found.bound]
        <> ["txids: " <> firstDiff expected.index found.index | expected.index /= found.index]
        <> [ "run " <> show name <> ": " <> firstDiff (runOf expected) (runOf found)
           | name <- nub (M.keys expected.runs <> M.keys found.runs),
             let runOf m = M.findWithDefault M.empty name m.runs,
             runOf expected /= runOf found
           ]
    firstDiff :: (Ord k, Show k, Eq v, Show v) => Map k v -> Map k v -> String
    firstDiff a b = case [(k, M.lookup k a, M.lookup k b) | k <- nub (M.keys a <> M.keys b), M.lookup k a /= M.lookup k b] of
      (k, x, y) : _ -> "at " <> show k <> ": RocksDB " <> show x <> ", steps " <> show y
      [] -> "no difference"

-------------------------------------------------------------------------------
-- Chains
-------------------------------------------------------------------------------

-- | What the transactions of a block do, before the coins that they spend
-- are known: for each, the picks of the coins that it spends and the
-- scripts that it pays to, by their positions in lists that the run
-- knows.
type Plan = [([Int], [Int])]

-- | Up to 12 blocks of up to three payments each.
chain :: Gen [Plan]
chain = choose (1, 12) >>= (`vectorOf` plan)
  where
    plan = choose (0, 3) >>= \m -> vectorOf m payment
    payment = (,) <$> few <*> few
    few = choose (1, 3) >>= (`vectorOf` choose (0, 1000))

-- | The genesis block and blocks of the plans, each paying the coins that
-- the blocks before it and the payments before it in the block left:
-- payments in a block spend outputs of the same block too.
paymentBlocks :: forall n. (KnownNetwork n) => Network n -> [Plan] -> [Block n]
paymentBlocks net plans = genesisBlock @n : go (genesisNode net) [] plans
  where
    go _ _ [] = []
    go parent coins (pays : rest) =
      let (txs, left) = paying coins pays
          (block, node) = nextBlock parent.height parent.header txs
          coinbase = coinbaseTx node.height :: Tx n
          made = [(OutPoint (txHash coinbase) 0, 5000000000)]
       in block : go node (left <> made) rest
    scripts
      | net.segWit = [script, p2sh 0x33, script, "\x00\x14" <> B.replicate 20 0x44, "\x51\x20" <> B.replicate 32 0x55, "\x6a\x01\x01"]
      | otherwise = [script, p2sh 0x33, script, "\x76\xa9\x14" <> B.replicate 20 0x66 <> "\x88\xac", "\x6a\x01\x01"]
    p2sh b = "\xa9\x14" <> B.replicate 20 b <> "\x87"
    paying coins [] = ([], coins)
    paying coins ((picks, paid) : rest)
      | null usable = paying coins rest
      | otherwise =
          let spent = nub [usable !! (i `mod` length usable) | i <- picks]
              paidIn = sum (map snd spent)
              each = (paidIn - 1000) `div` fromIntegral (length paid)
              outs = [TxOut (Satoshi each) (scripts !! (i `mod` length scripts)) | i <- paid]
              tx = Tx 2 [TxIn p "" (Sequence maxBound) | (p, _) <- spent] outs [] (LockTime 0)
              made = [(OutPoint (txHash tx) i, o.value.get) | (i, o) <- zip [0 ..] outs, B.take 1 o.script /= "\x6a"]
              (more, left) = paying ([c | c <- coins, c `notElem` spent] <> made) rest
           in (tx : more, left)
      where
        usable = filter ((> 10000) . snd) coins :: [(OutPoint, Word64)]

-- | A chain of Bitcoin Cash that moves tokens. Two categories, each the
-- id of the coinbase whose output 0 its first transaction spends: the
-- first made in one block and moved in the next; the second made and
-- moved in one block, so that an output of tokens is made and spent within
-- it, and moved in part to a script of no address (a pay to a public
-- key).
tokenBlocks :: [Block 'BchRegTest]
tokenBlocks = genesisBlock @'BchRegTest : map fst (drop 1 built)
  where
    built = scanl (\(_, node) txs -> nextBlock node.height node.header txs) (genesisBlock @'BchRegTest, genesisNode bchRegTest) bodies
    bodies = [[], [], [mint1], [move1], [mint2, move2]]
    coinbaseOf h = txHash (coinbaseTx h :: Tx 'BchRegTest)
    c1 = coinbaseOf 1
    c2 = coinbaseOf 2
    alice = "\x76\xa9\x14" <> B.replicate 20 0x11 <> "\x88\xac"
    bob = "\x76\xa9\x14" <> B.replicate 20 0x22 <> "\x88\xac"
    holding t lock = fromJust (encodeTokenPrefix t) <> lock
    minted c = TokenData c (TokenAmount 1000) (Just (NFToken MintingCapability "\x01"))
    pay ins outs = Tx 1 [TxIn p "" (Sequence maxBound) | p <- ins] outs [] (LockTime 0)
    mint1 = pay [OutPoint c1 0] [TxOut (Satoshi 1000) (holding (minted c1) alice), TxOut (Satoshi 2000) bob]
    move1 =
      pay
        [OutPoint (txHash mint1) 0, OutPoint (txHash mint1) 1]
        [ TxOut (Satoshi 600) (holding (TokenData c1 (TokenAmount 400) Nothing) bob),
          TxOut (Satoshi 400) (holding (TokenData c1 (TokenAmount 600) (minted c1).nft) alice)
        ]
    mint2 = pay [OutPoint c2 0] [TxOut (Satoshi 3000) (holding (minted c2) bob)]
    move2 =
      pay
        [OutPoint (txHash mint2) 0]
        [ TxOut (Satoshi 1000) (holding (TokenData c2 (TokenAmount 600) Nothing) alice),
          TxOut (Satoshi 500) (holding (TokenData c2 (TokenAmount 400) Nothing) ("\x21\x02" <> B.replicate 32 0x77 <> "\xac")),
          TxOut (Satoshi 1000) (holding (TokenData c2 (TokenAmount 0) (minted c2).nft) bob)
        ]
