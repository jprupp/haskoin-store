-- | A sediment folder built by the bootstrap ("Haskoin.Store.Bootstrap") is,
-- table for table, what the steps of the chain from the genesis block give
-- ("Haskoin.Store.Database.StepSpec"), at its end and after the steps of the
-- later blocks: on made-up chains of block files, of Bitcoin and of Bitcoin
-- Cash, with coinbases and payments to every kind of script, outputs spent
-- in their own block and later, and addresses paid and spent many times.
-- The bootstrap ends at any block, the tip too. The rows of the histories,
-- with the amounts of their entries, have spans of 8 numbers, so that a
-- chain crosses many spans and a block crosses spans. The tests against
-- real nodes are in "Haskoin.Store.StartSpec".
module Haskoin.Store.Bootstrap.EqualSpec (spec, chainOf, chainPaying, ceilingChain) where

import Control.Exception (bracket)
import Control.Monad (foldM, forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode, putBE, runPut)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.List (sort)
import Data.Map.Strict qualified as M
import Data.Maybe (fromJust)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin
  ( Block (..),
    BlockHeader (..),
    ChainFamily (..),
    KnownNetwork,
    LockTime (..),
    NFToken (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    encodeTokenPrefix,
    finalSequence,
    genesisBlock,
    headerHash,
    hexToTxHash,
    nullOutPoint,
    ripemd160,
    setFasterBlocksTime,
    sha256,
    splitTokenData,
    txHash,
  )
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader, readUndoData)
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode)
import Haskoin.Store.Bootstrap (Bootstrapped (..), Build (..), Folder (..), buildFolder)
import Haskoin.Store.Database.PlainChain (chainFrom, expectedSubsidies)
import Haskoin.Store.Database.Records qualified as R
import Haskoin.Store.Database.Schema (addressesName, coinsName, spendersName, tokensName, txidsName, txsName)
import Haskoin.Store.Database.Schema qualified as Schema
import Haskoin.Store.Database.Step (StepInput (..), blockStep)
import Haskoin.Store.Database.StepSpec (Model (..), apply, emptyModel, locate, records, sameTables)
import Haskoin.Store.Database.Types (BlockFileVal (..))
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.NodeFiles.Coin (isCoin)
import Haskoin.Store.Prepared (prepareBlock)
import Sediment (ArraySpec (..), RunSpec (..), Schema (..))
import Sediment qualified as S
import Sediment.Handle (Opened (..), View (..))
import Sediment.Manifest.Typed (Manifest (..), SlotsEntry (..))
import Sediment.Seeded (Seed, keyed128)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Test.QuickCheck

-- | Each test is a group of its own, so that each runs in a process of its
-- own (@slow-specs@ of haskell-dev): each builds a folder at every case.
spec :: Spec
spec = do
  folderOn btcRegTest
  folderOn bchRegTest
  describe "The bootstrap into a sediment folder of a chain with tokens" $
    it "builds the folder that the steps of a chain with many tokens give" $
      property . forAll tokenChain $ \blocks ->
        forAll (choose (1, length blocks)) $ \end -> ioProperty (sameFolder bchRegTest blocks end)
  describe "The bootstrap across the switch of Bitcoin Cash to one-minute blocks" $ do
    it "gives each block of Bitcoin Cash the subsidy of its ticks, where the chain switches to one-minute blocks" $
      -- the switch at the median time past of any block of the chain, or
      -- after it
      property . forAll (chainOf bchRegTest) $ \blocks ->
        forAll (choose (0, length blocks + 2)) $ \k ->
          forAll (choose (1, length blocks)) $ \end ->
            let time = bchRegTest.genesisHeader.timestamp + 600 * fromIntegral k
             in ioProperty (sameFolder (setFasterBlocksTime time bchRegTest) blocks end)
  describe "The bootstrap into a sediment folder of a category whose tokens received pass 2^64 - 1" $
    it "builds the folder of tokens that the steps give when the amount received passes 2^64 - 1" $
      once . ioProperty $
        conjoin <$> sequence [sameFolder bchRegTest ceilingChain end | end <- [1, 2, 4, 6, 7]]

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
-- in each. The address keys of the steps use the seed of the folder's
-- manifest.
sameFolder :: forall n. (KnownNetwork n) => Network n -> [[Tx n]] -> Int -> IO Property
sameFolder net txss end =
  withSystemTempDirectory "haskoin-store-folder-" $ \dir -> do
    let folder = dir </> "blocks"
    writer <- newChainWriter net folder maxBlockFileSize
    let genesis = genesisBlock @n
    genesisPlaces <- writeChainBlock writer 0 genesis
    written <- forM (chainFrom 600 (genesisNode net) txss) $ \(block, node) ->
      (block,node,) <$> writeChainBlock writer node.height block
    createDirectory (dir </> "index")
    B.writeFile (dir </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (dir </> "index" </> "000003.log") "log"
    let chain = (genesis, genesisNode net, genesisPlaces) : written
        (early, late) = splitAt (end + 1) chain
        (_, endNode, _) = last early
        paid = expectedSubsidies net [n.header.timestamp | (_, n, _) <- chain]
        schema = Schema.tables (net.chain == BitcoinCash)
        path = dir </> "folder"
        -- the runs that the whole chain fills, so that none is the same
        -- because both are empty: its last coinbase pays an address and is
        -- never spent, and a chain of tokens fills the tokens
        filled =
          [addressesName, coinsName]
            <> [ tokensName
               | net.chain == BitcoinCash,
                 any (any (B.isPrefixOf "\xef" . (.script)) . (.outputs)) (concat txss)
               ]
    counted <- newIORef Nothing
    done <-
      buildFolder
        Folder {keep = 100}
        Build
          { net,
            shared = SharedFolder {blocks = folder, index = dir </> "index"},
            end = headerHash endNode.header,
            dbDir = path,
            buildDir = dir </> "build",
            spanBits,
            processors = 2,
            memory = 256 * 1024 * 1024,
            checkCoins = \_ _ ours -> Right () <$ writeIORef counted (Just ours),
            tell = \_ -> pure ()
          }
    done.height `shouldBe` endNode.height
    let coins = coinsOf net [b.txs | (b, _, _) <- drop 1 early]
    readIORef counted `shouldReturn` Just (length coins, sum (map toInteger coins))
    done.coins `shouldBe` length coins
    reader <- openNodeReader net folder >>= either (fail . show) pure
    (built, manifestSeed) <- folderModel path schema
    let keyed = keyed128 manifestSeed
        steps what m blocks =
          foldM (stepOf what reader keyed schema) m [(b, n, p, paid !! fromIntegral n.height) | (b, n, p) <- blocks]
    stepped <- steps "the steps up to the end" emptyModel early
    builtLate <- steps "the steps after the bootstrap" built late
    whole <- steps "the steps after the end" stepped late
    closeBlockReader reader
    let verdict what = either (\d -> counterexample (what <> ": " <> d) False) (const (property True))
    pure $
      verdict "at the end of the bootstrap" (sameTables (sorted stepped) (sorted built))
        .&&. verdict "after the later blocks" (sameTables (sorted whole) (sorted builtLate))
        .&&. counterexample
          "a run of the folder is empty"
          (all (not . M.null) [M.findWithDefault M.empty name builtLate.runs | name <- filled])
  where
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
      s <-
        either (\e -> fail (what <> ", block " <> show node.height <> ": " <> show e)) pure =<< blockStep input pb node
      pure (apply schema m s)

-- | The amounts of the coins that a node has after some blocks, all of the
-- chain but the first: of every output that can be spent and that none of
-- them spends.
coinsOf :: Network n -> [[Tx n]] -> [Word64]
coinsOf net txss =
  M.elems . M.withoutKeys made $ Set.fromList [input.outpoint | tx <- concat txss, input <- tx.inputs]
  where
    made =
      M.fromList
        [ (OutPoint (txHash tx) i, o.value.get)
        | tx <- concat txss,
          (i, o) <- zip [0 ..] tx.outputs,
          isCoin net o.script
        ]

-- | The tables of a sediment folder as a model, and the seed of its manifest.
folderModel :: FilePath -> Schema -> IO (Model, Seed)
folderModel path schema = do
  sediment <-
    S.open path schema S.Options {keep = 100, foldEvery = 100, joinAbove = maxBound} >>= either (fail . show) pure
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
    txs <- table S.arrayTable txsName
    txids <- table S.indexTable txidsName
    keys <- forM [0 .. S.count v txs - 1] $ \n ->
      S.element v txs n 1 >>= either fail (pure . R.txidKey . (.txid)) . R.decodeTxRecord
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
    pure
      ( Model
          { arrays = M.fromList arrays,
            slots = M.fromList [(i, x) | (i, Just x) <- zip [0 ..] filled],
            grown,
            bound,
            index,
            runs = M.fromList [(n, m) | (n, m) <- runs, not (M.null m)]
          },
        v.opened.manifest.seed
      )
  S.close sediment
  pure model

-- | A chain of Bitcoin Cash where the whole supply of a category, 2^63 - 1
-- tokens, goes from one address to another and back, and comes to the first
-- three times in all: its amount received stops at 2^64 - 1 in the sixth
-- block. Every coinbase pays an address.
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
  chainPaying count 4 pkh scripts

-- | A made-up chain of so many blocks, whose transactions have at most so
-- many outputs, to any of some scripts, and whose last coinbase pays the
-- script given.
chainPaying :: Int -> Int -> ByteString -> [ByteString] -> Gen [[Tx n]]
chainPaying count most unspent scripts = go (1, []) count
  where
    go _ 0 = pure []
    go (height, coins) n = do
      -- the last coinbase, never spent, pays an address, so that the
      -- unspent outputs of an address (addr-out) are never empty; the
      -- others pay any script but a null data one
      reward <- if n == 1 then pure unspent else elements (filter (not . burns) scripts)
      let coinbase =
            Tx
              1
              [TxIn nullOutPoint (heightBytes height <> "\x00") finalSequence]
              [TxOut (Satoshi 5000000000) reward]
              []
              (LockTime 0)
      -- the outputs of the coinbase are spent in later blocks only
      (txs, left) <- payments coins (3 :: Int)
      rest <- go (height + 1, left <> outputsOf coinbase) (n - 1 :: Int)
      pure ((coinbase : txs) : rest)
    outputsOf tx =
      [(OutPoint (txHash tx) i, o.value.get) | (i, o) <- zip [0 ..] tx.outputs, not (burns o.script)]
    payments coins 0 = pure ([], coins)
    payments coins n = do
      let usable = filter (\(_, v) -> v > 10000) coins
      if null usable
        then pure ([], coins)
        else do
          k <- choose (1, min 3 (length usable))
          spent <- take k <$> shuffle usable
          outs <- choose (1, most)
          paid <- vectorOf outs (elements scripts)
          let paidIn = sum (map snd spent)
              each = (paidIn - 1000) `div` fromIntegral outs
              tx =
                Tx 2 [TxIn p "" finalSequence | (p, _) <- spent] [TxOut (Satoshi each) s | s <- paid] [] (LockTime 0)
              left = filter (`notElem` spent) coins
          (more, final) <- payments (left <> outputsOf tx) (n - 1)
          pure (tx : more, final)

-- | Whether no input can spend an output with this script: it starts with
-- @OP_RETURN@, after its tokens if it holds some.
burns :: ByteString -> Bool
burns script = B.isPrefixOf "\x6a" (either (const script) snd (splitTokenData script))

-- | A made-up chain of Bitcoin Cash where most outputs hold tokens of two
-- categories, fungible or not or both, of three addresses, of a script with
-- no address, and of one that can never be spent. So few scripts give the
-- same category to the same address several times in a transaction, and
-- transactions that spend and make the same tokens.
tokenChain :: Gen [[Tx 'BchRegTest]]
tokenChain = do
  count <- choose (4, 16)
  scripts <- vectorOf 10 $ do
    category <- elements ["11", "22"]
    amount <- elements [0, 1, 70000]
    nft <- elements [Nothing, Just (NFToken MintingCapability ""), Just (NFToken NoCapability "\x01\x02")]
    let token = TokenData {category = category32 category, amount = TokenAmount amount, nft}
        paid = elements [pays 1, pays 2, "\xaa\x20" <> B.replicate 32 3 <> "\x87", "\x51", "\x6a\x01\x01"]
    maybe id (<>) (encodeTokenPrefix token) <$> paid
  chainPaying count 6 (pays 1) (pays 1 : pays 2 : scripts)
  where
    pays n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
    category32 = fromJust . hexToTxHash . mconcat . replicate 32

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
