-- | The fold of a store against the first build: a store takes over from
-- a bootstrap of the regtest chain of the tests, imports the blocks above
-- its end height, and folds some of them. Its settled files must then say
-- what the files of a bootstrap to the new fold height say, and a fold
-- that stops must leave the files of before, or, stopped after its batch,
-- the files of after. On the files of both nodes, two folds one on the
-- other must say what bootstraps to their heights say. The unspent outputs of such
-- a store are those of a store that imported the whole chain.
module Haskoin.Store.TipLayer.FoldSpec (spec) where

import Control.Exception (ErrorCall (..), bracket, throwIO, try)
import Control.Monad (foldM_, forM, forM_, replicateM_, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.List (isInfixOf, sort)
import Data.Maybe (isNothing)
import Data.Map.Strict qualified as Map
import Haskoin
  ( Block (..),
    Network,
    Tx (..),
    TxOut (..),
    btcRegTest,
    genesisBlock,
    headerHash,
  )
import Haskoin.Store.BlockNode (BlockNode (..), headerWork)
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model (chainOf, placesOf, stillFolder)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.Bootstrap.NodeSpec (copyBlocks, varied, withNode)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), unspentCF, withLayeredReader)
import Haskoin.Store.Database.Types (SettledVal (..))
import Haskoin.Store.Database.Writer (runWriter)
import Haskoin.Store.Histories (dump)
import Haskoin.Store.Integration.Node (NodeKind (..), generateTo, getNewAddress, nodeNetwork, sendTo)
import Haskoin.Store.Logic (importBlock, importBlockAt, initBest)
import Haskoin.Store.Settled.Build.Drive (readDecoded)
import Haskoin.Store.Settled.Files.Address.Join (joinData)
import Haskoin.Store.Settled.Files.Address.Record (Kind (..), decodeRecord, encodeRecord, recordFrame)
import Haskoin.Store.Settled.Files.Blocks
  ( BlockEntry (..),
    blockAt,
    blockCount,
    entrySize,
    heightOfHash,
    ownBlocks,
    settledOutputCount,
    settledTxCount,
  )
import Haskoin.Store.Settled.Files.Manifest
  ( Manifest (..),
    SortedFile (..),
    SortedFiles (..),
    decodeManifest,
    fileNameText,
  )
import Haskoin.Store.Settled.Files.Spenders (decodeSpenders, spenderSize)
import Haskoin.Store.Settled.Files.Txids (txidSize)
import Haskoin.Store.Settled.Files.Txs (txPlaceSize)
import Haskoin.Store.Settled.Fold (FoldStep (..), foldFiles, journalPath, manifestOf, removeGeneration, settleStart)
import Haskoin.Store.Settled.Generations
  ( NoGeneration (..),
    closeGenerations,
    forgetGeneration,
    generationAt,
    newGenerations,
  )
import Haskoin.Store.Settled.Read (Generation (..), rawBlock, settledTop)
import Haskoin.Store.Settled.Read.Index (Index (..))
import Haskoin.Store.Settled.RegtestData (regtestFiles, withFolderOf)
import Haskoin.Store.TipLayer.Fold
  ( SettledConfig (..),
    checkSettledConfig,
    foldDatabase,
    foldFacts,
    foldStore,
    finishJoin,
    foldedBlocks,
    prepareJoin,
    settledConfig,
  )
import Haskoin.Store.TipLayer.Start (takeOver)
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import Test.Hspec

-- | The settings of a bootstrap of the regtest chain from a folder of
-- block files, read in place.
settingsIn :: FilePath -> FilePath -> Int -> Settings
settingsIn = settingsOn btcRegTest

-- | The settings of a bootstrap from a folder of block files that no node
-- writes while it runs, read in place, into a folder of its own.
settingsOn :: Network -> FilePath -> FilePath -> Int -> Settings
settingsOn net blocks out margin =
  Settings
    { net,
      source = stillFolder blocks,
      indexDir = out </> "settled",
      buildDir = out </> "build",
      dbDir = out </> "db",
      processors = Just 2,
      memory = Nothing,
      margin,
      bestBlock = Nothing,
      nodeCoins = Nothing,
      keepTemporary = False
    }

quiet :: Logger
quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}

-- | A store on the folders of a bootstrap: its database, which reads the
-- block files where the bootstrap read them.
withStoreOf :: Settings -> (DatabaseReader -> IO a) -> IO a
withStoreOf settings go =
  withLayeredReader settings.net 20 20 settings.dbDir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader ->
    bracket (openNodeReader settings.net (blocksOf settings) >>= either throwIO pure) closeBlockReader $ \files ->
      go reader {blockFiles = Just files}

-- | The folder of block files that a bootstrap read.
blocksOf :: Settings -> FilePath
blocksOf settings = (sourceFolder settings.source).blocks

-- | The store takes over from a bootstrap, and imports the blocks of the
-- chain above its end height, without validation: each with the work of
-- its chain, and with the places of its records in the files that the
-- bootstrap read, as the follower of a store imports them.
follow :: DatabaseReader -> Settings -> [(a, Block)] -> IO SettledVal
follow db settings blocks = do
  places <- placesOf db.net (blocksOf settings)
  taken <- runWriter db.net db quiet (`takeOver` settings.indexDir) >>= maybe (fail "nothing to take over") return
  top <- Q.getBlock db taken.hash >>= maybe (fail "no block of the end height") return
  let above = drop 1 (dropWhile ((/= taken.hash) . headerHash . (.header)) (map snd blocks))
      step (height, work) block = do
        let work' = work + headerWork block.header
            node = BlockNode {header = block.header, height = height + 1, work = work'}
        at <- maybe (fail "a block of the chain has no place in the files") return $
          Map.lookup (headerHash block.header) places
        _ <- runWriter db.net db quiet (\w -> importBlockAt w block node at)
        return (height + 1, work')
  foldM_ step (top.height, top.work) above
  return taken

-- | The settled files of a folder, as one generation names them: the flat
-- files up to their counts, the records of the ids, and the base record
-- of each address, joined from the base and the recent file.
data Said = Said
  { blocks :: !ByteString,
    txs :: !ByteString,
    spenders :: !ByteString,
    txids :: ![ByteString],
    addresses :: !(Map.Map ByteString ByteString)
  }
  deriving (Eq)

said :: FilePath -> Manifest -> IO Said
said folder m = do
  let file name = B.readFile (folder </> fileNameText name)
      sorted files = (,) <$> file files.base.records <*> maybe (pure B.empty) (file . (.records)) files.recent
      framed bytes
        | B.null bytes = return []
        | otherwise = do
            (key, size) <- either fail return (recordFrame bytes)
            when (size <= 0) (fail "an address record of no size")
            ((key, B.take size bytes) :) <$> framed (B.drop size bytes)
      chunks size bytes = if B.null bytes then [] else B.take size bytes : chunks size (B.drop size bytes)
  blocks <- B.take (entrySize * (fromIntegral m.height + 1)) <$> file m.blocks
  txs <- B.take (txPlaceSize * fromIntegral m.txCount) <$> file m.txs
  spenders <- B.take (spenderSize * fromIntegral m.outputCount) <$> file m.spenders
  (idsBase, idsRecent) <- sorted m.txids
  (addrBase, addrRecent) <- sorted m.addresses
  base <- Map.fromList <$> framed addrBase
  recent <- Map.fromList <$> framed addrRecent
  both <- forM (Map.toList (Map.unionWith const (Map.map Left base) (Map.map Right recent))) $ \(key, _) ->
    fmap (key,) . either fail return $ case (Map.lookup key base, Map.lookup key recent) of
      (Just b, Just r) -> ofBoth b r
      (Just b, Nothing) -> Right b
      (Nothing, Just r) -> onlyRecent r
      (Nothing, Nothing) -> Left "no record"
  let txids = sort (chunks txidSize idsBase <> chunks txidSize idsRecent)
  return Said {blocks, txs, spenders, txids, addresses = Map.fromList both}

-- | The base record of an address that only the recent file has.
onlyRecent :: ByteString -> Either String ByteString
onlyRecent recent = decodeRecord Recent recent >>= encodeRecord Base . fst

-- | The base record that says what the two records of an address say.
ofBoth :: ByteString -> ByteString -> Either String ByteString
ofBoth base recent = do
  (old, _) <- decodeRecord Base base
  (new, _) <- decodeRecord Recent recent
  encodeRecord Base =<< joinData old new

-- | Which parts of what two folders say differ: small, for a failure.
differing :: Said -> Said -> [String]
differing a b =
  ["blocks.dat" | a.blocks /= b.blocks]
    <> ["txs.dat" | a.txs /= b.txs]
    <> ["spenders.dat" | a.spenders /= b.spenders]
    <> ["txids" | a.txids /= b.txids]
    <> ["addresses" | a.addresses /= b.addresses]

manifestAt :: FilePath -> Integer -> IO Manifest
manifestAt folder generation =
  readDecoded decodeManifest (manifestOf folder (fromInteger generation)) >>= maybe (fail "no manifest") return

spec :: Spec
spec = describe "the fold of a store" $ do
  it "is configured with a depth of 100 blocks at least, and a fold of one block at least" $ do
    let cfg = settledConfig "settled"
        accepted c = either (const False) (const True) (checkSettledConfig c)
    (cfg.depth, cfg.every) `shouldBe` (144, 6)
    map accepted [cfg, cfg {depth = 100}, cfg {depth = 99}, cfg {depth = 0}, cfg {every = 1}, cfg {every = 0}]
      `shouldBe` [True, True, False, False, True, False]
  it "starts from a bootstrap with the unspent outputs, key for key, of a store that imported the whole chain" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      chain <- chainOf btcRegTest node
      let lower = settingsIn node (out </> "lower") 125
      _ <- either (fail . describeFailure) pure =<< bootstrap lower (\_ -> pure ())
      taken <- withStoreOf lower $ \db -> follow db lower chain >> dump db (unspentCF db.db)
      let none = Nothing
      whole <- withLayeredReader btcRegTest 20 20 (out </> "whole") True none none none none none none $
        \db -> do
          _ <- runWriter btcRegTest db quiet initBest
          let step (height, work) block = do
                let work' = work + headerWork block.header
                    n = BlockNode {header = block.header, height = height + 1, work = work'}
                _ <- runWriter btcRegTest db quiet (\w -> importBlock w block n)
                return (height + 1, work')
          foldM_ step (0, headerWork (genesisBlock btcRegTest).header) [b | (h, b) <- chain, h > 0]
          dump db (unspentCF db.db)
      -- the chain has outputs that are no coins: the data outputs of the
      -- coinbases, which neither store keeps
      let dataOutputs = [() | (_, b) <- chain, tx <- b.txs, o <- tx.outputs, B.take 1 o.script == B.singleton 0x6a]
      length dataOutputs `shouldSatisfy` (> 100)
      (length taken, length whole) `shouldBe` (length whole, length taken)
      (taken == whole) `shouldBe` True
  it "leaves settled files that say what a first build to the new fold height says" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      chain <- chainOf btcRegTest node
      let lower = settingsIn node (out </> "lower") 125
          higher = settingsIn node (out </> "higher") 20
      first <- either (fail . describeFailure) pure =<< bootstrap lower (\_ -> pure ())
      second <- either (fail . describeFailure) pure =<< bootstrap higher (\_ -> pure ())
      new <- withStoreOf lower $ \db -> do
        _ <- follow db lower chain
        foldStore btcRegTest db quiet lower.indexDir second.height (\_ -> pure ())
      (new.generation, new.height, new.hash) `shouldBe` (1, second.height, second.hash)
      (first.height + 105) `shouldBe` second.height
      -- the folded blocks hold payments, and not coinbases alone
      let payments = sum [length b.txs - 1 | (h, b) <- chain, h > first.height, h <= second.height]
      payments `shouldSatisfy` (> 200)
      folded <- manifestAt lower.indexDir 1 >>= said lower.indexDir
      built <- manifestAt higher.indexDir 0 >>= said higher.indexDir
      differing folded built `shouldBe` []
      doesFileExist (journalPath lower.indexDir) `shouldReturn` False
      -- requests open both generations, the later one on the tables of
      -- the first; the first is closed when it is retired, and its files
      -- then go
      gens <- newGenerations btcRegTest lower.indexDir (blocksOf lower)
      g0 <- generationAt gens 0
      g1 <- generationAt gens 1
      (settledTop g0, settledTop g1) `shouldBe` ((first.height, first.hash), (second.height, second.hash))
      forgetGeneration gens 0
      removeGeneration lower.indexDir 0
      g1' <- generationAt gens 1
      settledTop g1' `shouldBe` (second.height, second.hash)
      rawBlock g1' second.hash >>= \case
        Right (Just bytes) -> B.length bytes `shouldSatisfy` (> 80)
        _ -> expectationFailure "the later generation does not read its last block"
      try (generationAt gens 0) >>= \case
        Left (Unopened 0 _) -> pure ()
        Left e -> expectationFailure ("not the failure expected: " <> show e)
        Right _ -> expectationFailure "a generation whose files are gone was opened"
      closeGenerations gens
      -- a start on the new generation keeps its files, and drops the
      -- manifest of the one before
      _ <- settleStart lower.indexDir 1 >>= either fail return
      again <- manifestAt lower.indexDir 1 >>= said lower.indexDir
      differing again built `shouldBe` []
      doesFileExist (manifestOf lower.indexDir 0) `shouldReturn` False
  forM_ [minBound .. maxBound :: FoldStep] $ \stop ->
    it ("that stops after " <> show stop <> " leaves the files of before, and folds again") $
      withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
        chain <- chainOf btcRegTest node
        let lower = settingsIn node (out </> "lower") 125
            higher = settingsIn node (out </> "higher") 20
        _ <- either (fail . describeFailure) pure =<< bootstrap lower (\_ -> pure ())
        second <- either (fail . describeFailure) pure =<< bootstrap higher (\_ -> pure ())
        earlier <- manifestAt lower.indexDir 0 >>= said lower.indexDir
        names <- sort <$> listDirectory lower.indexDir
        withStoreOf lower $ \db -> do
          _ <- follow db lower chain
          let stopping step = when (step == stop) (throwIO (ErrorCall "stopped"))
          stopped <- try (foldStore btcRegTest db quiet lower.indexDir second.height stopping)
          fmap (const ()) stopped `shouldBe` Left (ErrorCall "stopped")
          -- the database is on the generation of before
          fmap (.generation) <$> Q.getSettled db `shouldReturn` Just 0
          _ <- settleStart lower.indexDir 0 >>= either fail return
          undone <- manifestAt lower.indexDir 0 >>= said lower.indexDir
          differing undone earlier `shouldBe` []
          sort <$> listDirectory lower.indexDir `shouldReturn` names
          -- the whole files, not only what the manifest counts
          forM_ ["blocks.dat", "txs.dat", "spenders.dat"] $ \name -> do
            size <- B.length <$> B.readFile (lower.indexDir </> name)
            let counted = case name of
                  "blocks.dat" -> B.length earlier.blocks
                  "txs.dat" -> B.length earlier.txs
                  _ -> B.length earlier.spenders
            (name, size) `shouldBe` (name, counted)
          new <- foldStore btcRegTest db quiet lower.indexDir second.height (\_ -> pure ())
          new.generation `shouldBe` 1
        folded <- manifestAt lower.indexDir 1 >>= said lower.indexDir
        built <- manifestAt higher.indexDir 0 >>= said higher.indexDir
        differing folded built `shouldBe` []
  -- A generation holds its table of blocks in memory: 228 bytes a block,
  -- 0.22 GB on mainnet. Requests open each generation that a fold makes,
  -- while the views of the last blocks keep the one before open: a whole
  -- table each made the live heap of a store grow by one chain's worth at
  -- each fold that a request saw, until the old generations retired.
  it "opens each generation after a fold on the table of blocks of the one before, with the folded blocks only" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      chain <- chainOf btcRegTest node
      let lower = settingsIn node (out </> "lower") 125
      first <- either (fail . describeFailure) pure =<< bootstrap lower (\_ -> pure ())
      withStoreOf lower $ \db -> do
        _ <- follow db lower chain
        forM_ [1 .. 5 :: Int] $ \k ->
          foldStore btcRegTest db quiet lower.indexDir (first.height + 21 * fromIntegral k) (\_ -> pure ())
      gens <- newGenerations btcRegTest lower.indexDir (blocksOf lower)
      opened <- forM [0 .. 5] (generationAt gens)
      -- the table of generation 0, read whole, is the base of every later
      -- one, which holds only the blocks above it
      map (ownBlocks . (.index.blocks)) opened
        `shouldBe` (fromIntegral first.height + 1) : [21 * k | k <- [1 .. 5]]
      -- and answers as the same generation opened alone, which reads its
      -- table whole
      alone <- newGenerations btcRegTest lower.indexDir (blocksOf lower)
      whole <- generationAt alone 5
      let answers g =
            let t = g.index.blocks
                heights = [0 .. fromIntegral (blockCount t)]
             in ( blockCount t,
                  [(\e -> (headerHash e.header, e.firstTx, e.txCount)) <$> blockAt t h | h <- heights],
                  [heightOfHash t (headerHash b.header) | (_, b) <- chain],
                  (settledTxCount t, settledOutputCount t)
                )
      forM_ (reverse (take 1 (reverse opened))) $ \shared ->
        answers shared == answers whole `shouldBe` True
      ownBlocks whole.index.blocks `shouldBe` blockCount whole.index.blocks
      closeGenerations gens
      closeGenerations alone
  it "folds five times in a row, then joins the recent files into the base files of a bootstrap" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      chain <- chainOf btcRegTest node
      let lower = settingsIn node (out </> "lower") 125
          higher = settingsIn node (out </> "higher") 20
      first <- either (fail . describeFailure) pure =<< bootstrap lower (\_ -> pure ())
      second <- either (fail . describeFailure) pure =<< bootstrap higher (\_ -> pure ())
      joined <- withStoreOf lower $ \db -> do
        _ <- follow db lower chain
        forM_ [1 .. 5 :: Int] $ \k ->
          foldStore btcRegTest db quiet lower.indexDir (first.height + 21 * fromIntegral k) (\_ -> pure ())
        folded <- Q.getSettled db >>= maybe (fail "no settled files") pure
        (folded.generation, folded.height) `shouldBe` (5, second.height)
        gens <- newGenerations btcRegTest lower.indexDir (blocksOf lower)
        g5 <- generationAt gens 5
        names <- prepareJoin lower.indexDir folded g5.index
        new <- finishJoin btcRegTest db quiet names
        closeGenerations gens
        (new.generation, new.height, new.hash) `shouldBe` (6, folded.height, folded.hash)
        pure new
      m6 <- manifestAt lower.indexDir (toInteger joined.generation)
      (isNothing m6.txids.recent, isNothing m6.addresses.recent) `shouldBe` (True, True)
      -- the base files of the join are those of the bootstrap, byte for byte
      mB <- manifestAt higher.indexDir 0
      let base dir files = B.readFile (dir </> fileNameText files.base.records)
      sameIds <- (==) <$> base lower.indexDir m6.txids <*> base higher.indexDir mB.txids
      sameAddresses <- (==) <$> base lower.indexDir m6.addresses <*> base higher.indexDir mB.addresses
      (sameIds, sameAddresses) `shouldBe` (True, True)
      differing <$> said lower.indexDir m6 <*> said higher.indexDir mB >>= (`shouldBe` [])
      -- once the generations before are retired, their files go, the base
      -- of the bootstrap too, and the joined generation still opens
      forM_ [0 .. 5] (removeGeneration lower.indexDir)
      left <- sort <$> listDirectory lower.indexDir
      filter (`elem` ["txids", "addresses", "manifest"]) left `shouldBe` []
      [n | n <- left, "-recent-" `isInfixOf` n] `shouldBe` []
      gens <- newGenerations btcRegTest lower.indexDir (blocksOf lower)
      g6 <- generationAt gens 6
      settledTop g6 `shouldBe` (second.height, second.hash)
      closeGenerations gens
  it "that stops after its batch, before its journal goes, keeps the new generation at the next start" $
    withFolderOf regtestFiles $ \node -> withFolderOf [] $ \out -> do
      chain <- chainOf btcRegTest node
      let lower = settingsIn node (out </> "lower") 125
          higher = settingsIn node (out </> "higher") 20
      _ <- either (fail . describeFailure) pure =<< bootstrap lower (\_ -> pure ())
      second <- either (fail . describeFailure) pure =<< bootstrap higher (\_ -> pure ())
      withStoreOf lower $ \db -> do
        _ <- follow db lower chain
        -- 'foldStore' without its last step
        manifest <- manifestAt lower.indexDir 0
        _ <- runWriter btcRegTest db quiet $ \wr -> do
          blocks <- foldedBlocks wr second.height
          facts <- foldFacts wr lower.indexDir manifest blocks
          _ <- foldFiles lower.indexDir 0 manifest facts [] (\_ -> pure ()) >>= either fail pure
          foldDatabase wr second.height
        fmap (.generation) <$> Q.getSettled db `shouldReturn` Just 1
      doesFileExist (journalPath lower.indexDir) `shouldReturn` True
      _ <- settleStart lower.indexDir 1 >>= either fail return
      doesFileExist (journalPath lower.indexDir) `shouldReturn` False
      folded <- manifestAt lower.indexDir 1 >>= said lower.indexDir
      built <- manifestAt higher.indexDir 0 >>= said higher.indexDir
      differing folded built `shouldBe` []
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    it ("on the files of " <> nameOf kind <> ", folds twice as bootstraps to the two heights say") $
      withNode kind $ \_ n -> do
        let net = nodeNetwork kind
        _ <- varied kind n
        miner <- getNewAddress n
        -- payments in the blocks of each fold, from settled coins
        replicateM_ 3 $ do
          to <- getNewAddress n
          replicateM_ 3 (void (sendTo n to 120000))
          void (generateTo n 15 miner)
        withFolderOf [] $ \out -> do
          -- a copy of the node's folder, which no flush moves on while
          -- the bootstraps read it
          copyBlocks n (out </> "node")
          chain <- chainOf net (out </> "node")
          let at margin = settingsOn net (out </> "node") (out </> show margin) margin
              (a, b, c) = (at 40, at 25, at 8)
              boot settings =
                either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
          _ <- boot a
          toB <- boot b
          toC <- boot c
          (once, first', twice) <- withStoreOf a $ \db -> do
            _ <- follow db a chain
            once <- foldStore net db quiet a.indexDir toB.height (\_ -> pure ())
            first' <- manifestAt a.indexDir 1 >>= said a.indexDir
            twice <- foldStore net db quiet a.indexDir toC.height (\_ -> pure ())
            pure (once, first', twice)
          (once.generation, once.height, twice.generation, twice.height) `shouldBe` (1, toB.height, 2, toC.height)
          m1 <- manifestAt a.indexDir 1
          after1 <- said a.indexDir m1
          second' <- manifestAt a.indexDir 2 >>= said a.indexDir
          builtB <- manifestAt b.indexDir 0 >>= said b.indexDir
          builtC <- manifestAt c.indexDir 0 >>= said c.indexDir
          (differing first' builtB, differing second' builtC) `shouldBe` ([], [])
          -- the second fold wrote in place the spenders of outputs of the
          -- first generation: a reader of it reads them as none, the
          -- count of its transactions being below them
          let readAs bytes = decodeSpenders m1.txCount bytes
          (readAs after1.spenders == readAs builtB.spenders) `shouldBe` True
          (after1.spenders == builtB.spenders) `shouldBe` False
  where
    nameOf BitcoinCore = "Bitcoin Core"
    nameOf BitcoinCashNode = "Bitcoin Cash Node"
