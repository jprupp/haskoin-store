-- | A database built by the bootstrap ("Haskoin.Store.Bootstrap") is the
-- database of a store that followed the same chain from the genesis
-- block, key for key and value for value, in every column family: on
-- made-up chains of block files, of Bitcoin and of Bitcoin Cash, with
-- coinbases and payments to every kind of script, outputs spent in their
-- own block and later, and addresses paid and spent many times. The
-- bootstrap ends at any block, the tip too, and the blocks after it are
-- imported one by one, as the follower does. Then a reorganisation of any
-- depth takes blocks back, those that the bootstrap wrote too, and takes
-- in a branch: the two databases are still the same, also for an amount
-- of tokens received that passes 2^64 - 1. The rows of the histories, with
-- the amounts of their entries, have spans of 8 numbers, so that a chain
-- crosses many spans and a block crosses spans. The tests against real
-- nodes are in "Haskoin.Store.StartSpec". A sediment folder built by the
-- bootstrap is, table for table, what the steps of the chain from the
-- genesis block give ("Haskoin.Store.Database.StepSpec"), at its end and
-- after the steps of the later blocks.
module Haskoin.Store.Bootstrap.EqualSpec (spec, chainOf, ceilingChain) where

import Control.Exception (bracket)
import Control.Monad (foldM, forM, forM_, replicateM_, void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.Int (Int64)
import Data.List (sort)
import Data.Map.Strict qualified as M
import Data.Maybe (fromJust, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Database.RocksDB (columnFamilies, iterEntry, iterFirst, iterNext, withIter, withIterCF)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    ChainFamily (..),
    KnownNetwork,
    LockTime (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    TokenData (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    buildMerkleRoot,
    encodeTokenPrefix,
    finalSequence,
    genesisBlock,
    headerHash,
    nullOutPoint,
    ripemd160,
    setFasterBlocksTime,
    sha256,
    txHash,
  )
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader, readUndoData)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Bootstrap (Bootstrapped (..), Build (..), Folder (..), addressSeedTag, build, buildFolder)
import Haskoin.Store.Common (nextSubsidy)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Database.Records qualified as R
import Haskoin.Store.Database.Rocks.Logic (importBlockAt, initBest, revertBlock)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Reader (DatabaseReader (..), withLayeredReader)
import Haskoin.Store.Database.Rocks.Writer (getBestBlock, runWriterReport)
import Haskoin.Store.Database.Schema (addressesName, coinsName, idsName, spendersName, tokensName, txidsName, txsName)
import Haskoin.Store.Database.Schema qualified as Schema
import Haskoin.Store.Database.Step (StepInput (..), blockStep)
import Haskoin.Store.Database.StepSpec (Model (..), apply, emptyModel, locate, records, sameTables)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Prepared (prepareBlock)
import Sediment (ArraySpec (..), RunSpec (..), Schema (..))
import Sediment qualified as S
import Sediment.Handle (Opened (..), View (..))
import Sediment.Manifest.Typed (Manifest (..), SlotsEntry (..))
import Sediment.Seeded (keyed128, newSeed, seedHex)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck

-- | Each test is a group of its own, so that each runs in a process of its
-- own (@slow-specs@ of haskell-dev): each writes two databases at every case.
spec :: Spec
spec = do
  equalOn btcRegTest
  equalOn bchRegTest
  folderOn btcRegTest
  folderOn bchRegTest
  describe "The bootstrap across the switch of Bitcoin Cash to one-minute blocks" $ do
    it "gives each block of Bitcoin Cash the subsidy of its ticks, where the chain switches to one-minute blocks" $
      -- the switch at the median time past of any block of the chain, or
      -- after it; the branch of the reorganisation has blocks two hours
      -- apart, and switches earlier than the chain that it replaces
      property . forAll (chainOf bchRegTest) $ \blocks ->
        forAll (choose (0, length blocks + 2)) $ \k ->
          forAll (choose (1, length blocks)) $ \end -> forAll (choose (0, length blocks)) $ \back ->
            let time = bchRegTest.genesisHeader.timestamp + 600 * fromIntegral k
             in ioProperty (sameDatabases (setFasterBlocksTime time bchRegTest) 7200 blocks end back)
  describe "The bootstrap of a category whose tokens received pass 2^64 - 1" $
    it "gives the amount of tokens received that the import gives when it passes 2^64 - 1, and after a revert" $
      once . ioProperty $
        conjoin <$> sequence [sameDatabases bchRegTest 600 ceilingChain end back | end <- [1, 4, 7], back <- [0, 2, 7]]
  describe "The bootstrap into a sediment folder of a category whose tokens received pass 2^64 - 1" $
    it "builds the folder of tokens that the steps give when the amount received passes 2^64 - 1" $
      once . ioProperty $
        conjoin <$> sequence [sameFolder bchRegTest ceilingChain end | end <- [1, 2, 4, 6, 7]]

-- | A chain of Bitcoin Cash where the whole supply of a category, 2^63 - 1
-- tokens, goes from one address to another and back, and comes to the first
-- three times in all: its amount received stops at 2^64 - 1 in the sixth
-- block. Every coinbase pays an address.
equalOn :: (KnownNetwork n) => Network n -> Spec
equalOn net =
  describe ("The bootstrap on " <> net.name) $
    it ("builds the database of a store that followed the chain, and takes back what it built, on " <> net.name) $
      property . forAll (chainOf net) $ \blocks ->
        forAll (choose (1, length blocks)) $ \end -> forAll (choose (0, length blocks)) $ \back ->
          ioProperty (sameDatabases net 600 blocks end back)

-- | The bootstrap into a sediment folder: what the steps of the chain from
-- the genesis block give, table for table, at the end of the bootstrap,
-- and after the steps of the blocks after it.
folderOn :: (KnownNetwork n) => Network n -> Spec
folderOn net =
  describe ("The bootstrap into a sediment folder on " <> net.name) $
    it ("builds the folder that the steps of the chain give, on " <> net.name) $
      property . forAll (chainOf net) $ \blocks ->
        forAll (choose (1, length blocks)) $ \end -> ioProperty (sameFolder net blocks end)

-- | The chain written to block files, bootstrapped into a sediment folder
-- up to the block of a height, and taken from the genesis block as steps
-- into a model ("Haskoin.Store.Database.StepSpec"): the two are the same
-- at the end of the bootstrap, and after the steps of the later blocks
-- in each. The folder has the tags of the store, the seed of its address
-- keys among them.
sameFolder :: forall n. (KnownNetwork n) => Network n -> [[Tx n]] -> Int -> IO Property
sameFolder net txss end =
  withSystemTempDirectory "haskoin-store-folder-" $ \dir -> do
    let folder = dir </> "blocks"
    writer <- newChainWriter net folder maxBlockFileSize
    let genesis = genesisBlock @n
    genesisPlaces <- writeChainBlock writer 0 genesis
    (_, written) <-
      foldM
        ( \(parent, acc) txs -> do
            let header =
                  mineHeader $
                    BlockHeader
                      0x20000000
                      (headerHash parent.header)
                      (merkle txs)
                      (parent.header.timestamp + 600)
                      parent.header.bits
                block = Block header txs
                node = BlockNode {header, height = parent.height + 1, work = parent.work + headerWork header}
            places <- writeChainBlock writer node.height block
            pure (node, acc <> [(block, node, places)])
        )
        (genesisNode net, [])
        txss
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    seed <- newSeed
    let chain = (genesis, genesisNode net, genesisPlaces) : written
        (early, late) = splitAt (end + 1) chain
        (_, endNode, _) = last early
        paid = expectedSubsidies net [n.header.timestamp | (_, n, _) <- chain]
        keyed = keyed128 seed
        schema = Schema.tables (net.chain == BitcoinCash)
        path = dir </> "folder"
        -- the runs that the whole chain fills, so that none is the same
        -- because both are empty: its last coinbase pays an address and is
        -- never spent, and a chain of tokens fills the tokens
        filled =
          [addressesName, coinsName]
            <> [tokensName | net.chain == BitcoinCash, any (any (B.isPrefixOf "\xef" . (.script)) . (.outputs)) (concat txss)]
    done <-
      buildFolder
        Folder {seed, keep = 100}
        Build
          { net,
            shared = SharedFolder {blocks = folder, index = dir </> "index"},
            end = headerHash endNode.header,
            dbDir = path,
            buildDir = dir </> "build",
            cached = False,
            spanBits,
            processors = 2,
            memory = 256 * 1024 * 1024,
            checkCoins = \_ _ _ -> pure (Right ()),
            tell = \_ -> pure ()
          }
    done.height `shouldBe` endNode.height
    reader <- openNodeReader net folder >>= either (fail . show) pure
    let steps what m blocks = foldM (stepOf what reader keyed schema) m [(b, n, p, paid !! fromIntegral n.height) | (b, n, p) <- blocks]
    stepped <- steps "the steps up to the end" emptyModel early
    (built, seedTag) <- folderModel path schema
    builtLate <- steps "the steps after the bootstrap" built late
    whole <- steps "the steps after the end" stepped late
    closeBlockReader reader
    let verdict what = either (\d -> counterexample (what <> ": " <> d) False) (const (property True))
    pure $
      verdict "at the end of the bootstrap" (sameTables (sorted stepped) (sorted built))
        .&&. verdict "after the later blocks" (sameTables (sorted whole) (sorted builtLate))
        .&&. seedTag === Just (seedHex seed)
        .&&. counterexample "a run of the folder is empty" (all (not . M.null) [M.findWithDefault M.empty name builtLate.runs | name <- filled])
  where
    merkle txs = either error id (buildMerkleRoot (map txHash txs))
    spanBits = 3
    -- the payloads of a key of the index in one order: the steps give them
    -- in the order of the numbers, the folder in that of its tiers; and no
    -- run that has no keys
    sorted :: Model -> Model
    sorted m =
      Model
        { arrays = m.arrays,
          slots = m.slots,
          grown = m.grown,
          bound = m.bound,
          index = fmap sort m.index,
          runs = M.filter (not . M.null) m.runs
        }
    stepOf what reader keyed schema m (block, node, places, subsidy) = do
      undo <- forM places.undo $ \at -> readUndoData reader at block.header.prev >>= either fail pure
      pb <- prepareBlock net block
      let input =
            StepInput
              { net,
                keyed,
                spanBits,
                first = records m txsName R.txRecordSize,
                firstOutput = m.grown,
                subsidy,
                places,
                undo,
                source = locate m
              }
      s <- either (\e -> fail (what <> ", block " <> show node.height <> ": " <> show e)) pure (blockStep input pb node)
      pure (apply schema m s)

-- | The tables of a sediment folder as a model, and its tag of the seed of
-- the address keys.
folderModel :: FilePath -> Schema -> IO (Model, Maybe ByteString)
folderModel path schema = do
  sediment <- S.open path schema S.Options {keep = 100, foldEvery = 100, joinAbove = maxBound} >>= either (fail . show) pure
  model <- bracket (S.current sediment) S.release $ \v -> do
    let table :: (S.Sediment -> S.Name -> Maybe t) -> S.Name -> IO t
        table get name = maybe (fail ("no table " <> show name)) pure (get sediment name)
    arrays <- forM schema.arrays $ \a -> do
      t <- table S.arrayTable a.name
      (a.name,) <$> S.element v t 0 (fromIntegral (S.count v t))
    spenders <- table S.slotsTable spendersName
    let grown = S.slotCount v spenders
    filled <- S.slot v spenders 0 (fromIntegral grown)
    bound <- case [e.bound | e <- v.opened.manifest.slots, e.name == spendersName] of
      [b] -> pure b
      _ -> fail "no bound of the spenders"
    ids <- table S.arrayTable idsName
    txids <- table S.indexTable txidsName
    idBytes <- S.element v ids 0 (fromIntegral (S.count v ids))
    keys <- forM [B.take 32 (B.drop at idBytes) | at <- [0, 32 .. B.length idBytes - 32]] $ \bytes ->
      either fail (pure . R.txidKey) (R.decodeTxId bytes)
    -- the candidates of a key that are its own, as the store confirms
    -- them: the index is a hash index, and gives others too
    let own k payload = case R.decodeTxNumber payload of
          Right n -> drop (fromIntegral n) keys `startsWith` k
          Left _ -> False
        startsWith xs k = take 1 xs == [k]
    index <- M.fromList <$> forM keys (\k -> (k,) . filter (own k) <$> S.candidates v txids k)
    runs <- forM schema.runs $ \r -> do
      t <- table S.runTable r.name
      next <- S.range v t (B.replicate r.keySize 0)
      let pull acc = next >>= maybe (pure acc) (\(k, x) -> pull (M.insert k x acc))
      (r.name,) <$> pull M.empty
    let tag = S.tag v addressSeedTag
    pure
      ( Model
          { arrays = M.fromList arrays,
            slots = M.fromList [(i, x) | (i, Just x) <- zip [0 ..] filled],
            grown,
            bound,
            index,
            runs = M.fromList [(n, m) | (n, m) <- runs, not (M.null m)]
          },
        tag
      )
  S.close sediment
  pure model

-- | A chain of Bitcoin Cash that moves one category of tokens, whose
-- amount received passes 2^64 - 1, between two addresses.
ceilingChain :: [[Tx 'BchRegTest]]
ceilingChain = [coinbase h : maybe [] pure (lookup h moves) | h <- [1 .. 7]]
  where
    coinbase :: Int -> Tx 'BchRegTest
    coinbase h =
      Tx
        1
        [TxIn nullOutPoint (heightBytes h <> "\x00") finalSequence]
        [TxOut (Satoshi 5000000000) (pay 0x77)]
        []
        (LockTime 0)
    pay n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
    category = txHash (coinbase 1)
    token = TokenData category (TokenAmount (2 ^ (63 :: Int) - 1)) Nothing
    holding n = fromJust (encodeTokenPrefix token) <> pay n
    move p n = Tx 2 [TxIn p "" finalSequence] [TxOut (Satoshi 4000000000) (holding n)] [] (LockTime 0)
    genesis = move (OutPoint category 0) 0x11
    chain = scanl (\prev n -> move (OutPoint (txHash prev) 0) n) genesis [0x22, 0x11, 0x22, 0x11]
    moves = zip [2 ..] chain

-- | A height in eight bytes, the most significant first.
heightBytes :: Int -> ByteString
heightBytes h = runPut (putBE (fromIntegral h :: Int64))

-- | The made-up chain: the transactions of each block after the genesis
-- block, the coinbase first.
chainOf :: Network n -> Gen [[Tx n]]
chainOf net = do
  count <- choose (8, 30)
  -- a script that has an address on every network, for the last coinbase
  pkh <- ("\x76\xa9\x14" <>) . (<> "\x88\xac") . B.pack <$> vectorOf 20 arbitrary
  scripts <- (pkh :) <$> vectorOf 5 (scriptOf net)
  let go _ 0 = pure []
      go (height, coins) n = do
        -- the last coinbase, never spent, pays an address, so that the
        -- unspent outputs of an address (addr-out) are never empty; the
        -- others pay any script but a null data one
        reward <- if n == 1 then pure pkh else elements (filter ((/= "\x6a") . B.take 1) scripts)
        let coinbase =
              Tx
                1
                [TxIn nullOutPoint (heightBytes height <> "\x00") finalSequence]
                [TxOut (Satoshi 5000000000) reward]
                []
                (LockTime 0)
        -- the outputs of the coinbase are spent in later blocks only
        (txs, left) <- payments scripts coins (3 :: Int)
        rest <- go (height + 1, left <> outputsOf coinbase) (n - 1 :: Int)
        pure ((coinbase : txs) : rest)
  go (1, []) count
  where
    outputsOf tx =
      [(OutPoint (txHash tx) i, o.value.get) | (i, o) <- zip [0 ..] tx.outputs, B.take 1 o.script /= "\x6a"]
    payments _ coins 0 = pure ([], coins)
    payments scripts coins n = do
      let usable = filter (\(_, v) -> v > 10000) coins
      if null usable
        then pure ([], coins)
        else do
          k <- choose (1, min 3 (length usable))
          spent <- take k <$> shuffle usable
          outs <- choose (1, 4)
          paid <- vectorOf outs (elements scripts)
          let paidIn = sum (map snd spent)
              each = (paidIn - 1000) `div` fromIntegral outs
              tx =
                Tx 2 [TxIn p "" finalSequence | (p, _) <- spent] [TxOut (Satoshi each) s | s <- paid] [] (LockTime 0)
              left = filter (`notElem` spent) coins
          (more, final) <- payments scripts (left <> outputsOf tx) (n - 1)
          pure (tx : more, final)

-- | An output script: of every kind that has an address on the network,
-- and some that have none.
scriptOf :: Network n -> Gen ByteString
scriptOf net = do
  bytes <- B.pack <$> vectorOf 32 arbitrary
  let h20 = encode (ripemd160 bytes)
      h32 = encode (sha256 bytes)
  elements $
    [ "\x76\xa9\x14" <> h20 <> "\x88\xac",
      "\xa9\x14" <> h20 <> "\x87",
      "\x21\x02" <> h32 <> "\xac",
      "\x6a\x04" <> B.take 4 bytes
    ]
      <> case net.bech32Prefix of
        Just _ -> ["\x00\x14" <> h20, "\x00\x20" <> h32, "\x51\x20" <> h32]
        Nothing -> ["\xaa\x20" <> h32 <> "\x87"]

-- | The chain written to block files, followed from the genesis block into
-- one database, and bootstrapped into another up to the block of a height,
-- with the blocks after it imported: every family of the two is the same.
-- Then each takes back so many blocks, and takes in a branch of one block
-- more, of coinbases alone, its blocks so many seconds apart: every family
-- is still the same. The blocks of the chain are ten minutes apart. The
-- subsidy of each block of the followed chain, at its tip and after the
-- reorganisation, is the one that its ticks give ('expectedSubsidies'), and
-- so is that of the block after its best block, whatever its time.
sameDatabases :: forall n. (KnownNetwork n) => Network n -> Word32 -> [[Tx n]] -> Int -> Int -> IO Property
sameDatabases net branchStep txss end back =
  withSystemTempDirectory "haskoin-store-equal-" $ \dir -> do
    let folder = dir </> "blocks"
    writer <- newChainWriter net folder maxBlockFileSize
    let genesis = genesisBlock @n
    _ <- writeChainBlock writer 0 genesis
    (_, written) <-
      foldM
        ( \(parent, acc) txs -> do
            let header =
                  mineHeader $
                    BlockHeader
                      0x20000000
                      (headerHash parent.header)
                      (merkle txs)
                      (parent.header.timestamp + 600)
                      parent.header.bits
                block = Block header txs
                node = BlockNode {header, height = parent.height + 1, work = parent.work + headerWork header}
            places <- writeChainBlock writer node.height block
            pure (node, acc <> [(block, node, places)])
        )
        (genesisNode net, [])
        txss
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    let importAll db blocks = forM_ blocks $ \(block, node, places) ->
          runWriterReport net db quiet (\wr -> void (importBlockAt wr block node places))
        (early, late) = splitAt end written
        (_, endNode, _) = last early
        -- take back so many blocks, and take in a branch
        reorganise branch db = do
          replicateM_ back $ runWriterReport net db quiet $ \wr ->
            getBestBlock wr >>= maybe (error "no best block") (revertBlock wr)
          importAll db branch
    -- the bootstrap, before the node writes the branch
    done <-
      build
        Build
          { net,
            shared = SharedFolder {blocks = folder, index = dir </> "index"},
            end = headerHash endNode.header,
            dbDir = dir </> "built",
            buildDir = dir </> "build",
            cached = False,
            spanBits,
            processors = 2,
            memory = 256 * 1024 * 1024,
            checkCoins = \_ _ _ -> pure (Right ()),
            tell = \_ -> pure ()
          }
    -- the branch: blocks that build on the block below the last so many,
    -- written after the chain, as a node writes the blocks of a branch
    let forkAt = length written - back
        forkNode = case drop (forkAt - 1) written of
          (_, n, _) : _ | forkAt > 0 -> n
          _ -> genesisNode net
    (_, branch) <-
      foldM
        ( \(parent, acc) () -> do
            let height = parent.height + 1
                tag = heightBytes (fromIntegral height) <> "\x01"
                coinbase = Tx 1 [TxIn nullOutPoint tag finalSequence] [TxOut (Satoshi 5000000000) pkh] [] (LockTime 0)
                header =
                  mineHeader $
                    BlockHeader
                      0x20000000
                      (headerHash parent.header)
                      (merkle [coinbase])
                      (parent.header.timestamp + branchStep)
                      parent.header.bits
                block = Block header [coinbase]
                node = BlockNode {header, height, work = parent.work + headerWork header}
            places <- writeChainBlock writer node.height block
            pure (node, acc <> [(block, node, places)])
        )
        (forkNode, [])
        (replicate (back + 1) ())
    reader <- openNodeReader net folder >>= either (fail . show) pure
    let open :: FilePath -> (DatabaseReader n -> IO a) -> IO a
        open path action =
          withLayeredReader net 20 path Nothing Nothing $ \db ->
            action db {blockFiles = Just reader, spanBits}
    ((followed, paidAtTip), (followedAfter, paidAfter)) <- open (dir </> "followed") $ \db -> do
      _ <- runWriterReport net db quiet initBest
      importAll db written
      atTip <- (,) <$> families db <*> subsidies net db
      reorganise branch db
      (atTip,) <$> ((,) <$> families db <*> subsidies net db)
    built <- do
      done.height `shouldBe` endNode.height
      open (dir </> "built") $ \db -> do
        importAll db late
        atTip <- families db
        reorganise branch db
        (atTip,) <$> families db
    closeBlockReader reader
    -- the chain fills every family of the chain, so that none is equal
    -- because both are empty
    let filled = ["tx", "addr-tx", "addr-out", "balance", "unspent", "spender", "block", "height", "number"]
    let (builtBefore, builtAfter) = built
    pure $
      counterexample
        ("an empty family: " <> show [n | (n, rows) <- builtBefore, n `elem` filled, null rows])
        (all (\(n, rows) -> n `notElem` filled || not (null rows)) builtBefore)
        .&&. counterexample (firstDifference followed builtBefore) (followed == builtBefore)
        .&&. counterexample
          ("after the reorganisation:\n" <> firstDifference followedAfter builtAfter)
          (followedAfter == builtAfter)
        .&&. paidAtTip === expectedSubsidies net (timesOf (genesisNode net : [n | (_, n, _) <- written]) <> [maxBound])
        .&&. counterexample
          "after the reorganisation"
          ( paidAfter
              === expectedSubsidies
                net
                ( timesOf (genesisNode net : [n | (_, n, _) <- take forkAt written] <> [n | (_, n, _) <- branch])
                    <> [maxBound]
                )
          )
  where
    merkle txs = either error id (buildMerkleRoot (map txHash txs))
    timesOf nodes = [n.header.timestamp | n <- nodes]
    quiet = Logger {level = LevelError, source = "", priorities = False, push = \_ -> pure ()}
    pkh = "\x76\xa9\x14" <> B.replicate 20 0x77 <> "\x88\xac"
    -- spans of 8 numbers, so that the histories of a chain of 8 to 30
    -- blocks cross many spans, and blocks cross spans
    spanBits = 3

-- | The subsidy of each block of the main chain of a database, from the
-- genesis block to its best block, then that of the block after it, which
-- @\/blockchain\/q\/bcperblock@ gives ('nextSubsidy').
subsidies :: (KnownNetwork n) => Network n -> DatabaseReader n -> IO [Word64]
subsidies net db = do
  best <- Q.getBestBlock db >>= maybe (error "no best block") (fmap fromJust . Q.getBlock db)
  paid <- forM [0 .. best.height] $ \h -> do
    found <- mapM (Q.getBlock db) =<< Q.getBlocksAtHeight db h
    case [bd.subsidy.get | Just bd <- found, bd.main] of
      [one] -> pure one
      other -> error ("blocks of the main chain at height " <> show h <> ": " <> show (length other))
  next <- nextSubsidy net (chainRead db) best
  pure (paid <> [next])

-- | The subsidy of each block of a chain of regtest, from the times of its
-- blocks, stated without the functions of haskoin-core: 50 coins up to the
-- first block whose median time past (of the eleven blocks up to it) is at
-- or after the switch of the network, that one included, and 5 coins, a
-- tenth, after it. A chain of the tests is shorter than the 150 blocks of a
-- halving of regtest.
expectedSubsidies :: Network n -> [Word32] -> [Word64]
expectedSubsidies net times
  | length times > 150 = error "a chain longer than a halving of regtest"
  | otherwise = [if maybe False (h >) switched then 500000000 else 5000000000 | h <- [0 .. length times - 1]]
  where
    mtp h =
      let window = take (min h 10 + 1) (drop (h - min h 10) times)
       in sort window !! (length window `div` 2)
    switched = case net.fasterBlocksTime of
      Nothing -> Nothing
      Just time -> listToMaybe [h | h <- [0 .. length times - 1], mtp h >= time]

-- | Every key and value of every column family, the default one too, but
-- for three keys of the default family that the import does not write:
-- the version of the database and the folder of the node's files, which
-- the start of a store writes, and the first block file that is not left
-- for good, which the follower writes as the watch sees flushes and the
-- bootstrap at its end.
families :: DatabaseReader n -> IO [(Text, [(ByteString, ByteString)])]
families db = do
  defaults <- filter ((`notElem` started) . fst) <$> withIter db.db (\iter -> iterFirst iter >> go iter)
  named <- forM (zip db.familyNames (columnFamilies db.db)) $ \(name, cf) ->
    (name,) <$> withIterCF db.db cf (\iter -> iterFirst iter >> go iter)
  pure (("default", defaults) : named)
  where
    started = map B.singleton [0x0a, 0x1a, 0x1d]
    go iter =
      iterEntry iter >>= \case
        Nothing -> pure []
        Just e -> iterNext iter >> (e :) <$> go iter

-- | What differs first between the families of two databases.
firstDifference :: [(Text, [(ByteString, ByteString)])] -> [(Text, [(ByteString, ByteString)])] -> String
firstDifference a b =
  case [(name, x, y) | ((name, xs), (_, ys)) <- zip a b, xs /= ys, let (x, y) = differ xs ys] of
    [] -> "no difference"
    (name, x, y) : _ -> unlines ["family " <> T.unpack name, "followed: " <> show x, "built:    " <> show y]
  where
    differ xs ys = case dropWhile (uncurry (==)) (zip xs ys) of
      (x, y) : _ -> (Just x, Just y)
      [] -> (drop (length ys) xs `at` 0, drop (length xs) ys `at` 0)
    at l i = case drop i l of
      e : _ -> Just e
      [] -> Nothing
