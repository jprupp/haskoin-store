-- | Where the block files of the store's node are, and whether the store
-- can read them ("Haskoin.Store.Node.Locate"): the pure decision, every
-- rule of it, and the check of folders made from the regtest data of
-- Bitcoin Core. The check of a real node's folder, from the log path that
-- the node gives, is in "Haskoin.Store.SharedNodeSpec", on the node that
-- it kills.
module Haskoin.Store.Node.LocateSpec (spec) where

import Control.Exception (finally)
import Control.Monad (forM_)
import Data.ByteString qualified as B
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, blockHashToHex, headerHash, hexToBlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Node.Locate
import Haskoin.Store.NodeFiles (GenesisMismatch (..))
import Haskoin.Store.Settled.RegtestData (NodeBlock (..), loadChain, regtestFiles, withFolderOf)
import System.Directory (createDirectory, createDirectoryIfMissing, createFileLink, removeFile, renameFile)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import Test.Hspec

spec :: Spec
spec = do
  planSpec
  probeSpec

-- | Every input of 'plan' that the tests try ('everyInput').
data Inputs = Inputs
  { logged :: Maybe FilePath,
    folder :: Maybe FilePath
  }
  deriving (Show)

everyInput :: [Inputs]
everyInput =
  Inputs
    <$> [Nothing, Just "/var/lib/node/regtest/debug.log", Just "/srv/log/debug.log"]
    <*> [Nothing, Just "/srv/blocks"]

askOf :: Inputs -> Ask 'BtcRegTest
askOf i =
  Ask
    { network = btcRegTest,
      logPath = i.logged,
      blocksFolder = i.folder
    }

planSpec :: Spec
planSpec = describe "plan and afterProbe" $ do
  it "check a folder that the user gave" $
    let wrong i = case plan (askOf i {folder = Just "/srv/blocks"}) of
          Check c -> not (c.blocks == "/srv/blocks" && c.given && take 1 c.indexes == ["/srv/blocks/index"])
          Decided _ -> True
     in filter wrong everyInput `shouldSatisfy` null
  it "guess the folder from the node's log, and refuse a node without one" $
    let wrong i = case (i.logged, plan (askOf i {folder = Nothing})) of
          (Just _, Check c) -> c.given
          (Nothing, Decided (Refuse (NotFound Nothing))) -> False
          _ -> True
     in filter wrong everyInput `shouldSatisfy` null
  it "guesses the blocks folder beside the log, and its index inside it" $
    plan (Ask btcRegTest (Just "/var/lib/node/regtest/debug.log") Nothing)
      `shouldBe` Check
        Candidate
          { blocks = "/var/lib/node/regtest/blocks",
            indexes = ["/var/lib/node/regtest/blocks/index"],
            given = False
          }
  it "looks for the index of a folder that the user gave beside the log too, for -blocksdir" $
    plan (Ask btcRegTest (Just "/data/regtest/debug.log") (Just "/big/blocks"))
      `shouldBe` Check
        Candidate
          { blocks = "/big/blocks",
            indexes = ["/big/blocks/index", "/data/regtest/blocks/index"],
            given = True
          }
  it "reads a usable folder and refuses every other probe" $ do
    let shared = SharedFolder {blocks = "/b", index = "/b/index"}
    afterProbe (Usable shared) `shouldBe` Share shared
    afterProbe (Missing "/b") `shouldBe` Refuse (NotFound (Just "/b"))
    afterProbe (Unreadable "/b" "denied") `shouldBe` Refuse (CannotRead "/b" "denied")
    afterProbe (NotTheNode "/b" NoFirstFile) `shouldBe` Refuse (OtherFolder "/b" NoFirstFile)
  it "tells the operator what to do when it refuses, with no files of the store's own to fall back to" $
    forM_ [NotFound Nothing, CannotRead "/b" "denied", OtherFolder "/b" (NoIndex ["/b/index"])] $ \r ->
      describeDecision (Refuse r) `shouldSatisfy` \said ->
        all (`T.isInfixOf` T.pack said) ["--node-blocks", "the node's user", "-sysperms", "keeps none of its own"]
          && not ("--own-blocks" `T.isInfixOf` T.pack said)

probeSpec :: Spec
probeSpec = describe "probeFolder and locateFiles" $ do
  it "read the folder of the node, found from its log" $
    withDataDir $ \dir best -> do
      let ask = Ask btcRegTest (Just (dir </> "regtest" </> "debug.log")) Nothing
          blocks = dir </> "regtest" </> "blocks"
      locateFiles ask best `shouldReturn` Share SharedFolder {blocks, index = blocks </> "index"}
  it "refuse a folder without the node's best block" $
    withDataDir $ \dir _ -> do
      let other = fromMaybe (error "hash") (hexToBlockHash (T.replicate 64 "2"))
      probeFolder btcRegTest other (candidateIn dir) `shouldReturn` NotTheNode (blocksIn dir) (NoBestBlock other)
  it "refuse a folder whose first file is another" $
    withDataDir $ \dir best -> do
      renameFile (blocksIn dir </> "blk00001.dat") (blocksIn dir </> "blk00000.dat")
      -- with the hash found and the genesis block's, in its words
      probeFolder btcRegTest best (candidateIn dir) >>= \case
        NotTheNode at (NoGenesis how@(GenesisHashDiffers _ genesis)) -> do
          at `shouldBe` blocksIn dir
          genesis `shouldBe` headerHash btcRegTest.genesisHeader
          describeDecision (afterProbe (NotTheNode at (NoGenesis how)))
            `shouldSatisfy` T.isInfixOf (blockHashToHex genesis) . T.pack
        other -> expectationFailure ("not refused for its first block: " <> show other)
  it "refuse a folder without a first block file" $
    withDataDir $ \dir best -> do
      removeFile (blocksIn dir </> "blk00000.dat")
      probeFolder btcRegTest best (candidateIn dir) `shouldReturn` NotTheNode (blocksIn dir) NoFirstFile
  it "pass over a file that the node removed since the folder was listed" $
    withDataDir $ \dir best -> do
      -- a link to nothing is listed, and is not there when it is opened
      createFileLink "removed" (blocksIn dir </> "blk00005.dat")
      probeFolder btcRegTest best (candidateIn dir)
        `shouldReturn` Usable SharedFolder {blocks = blocksIn dir, index = blocksIn dir </> "index"}
      removeFile (blocksIn dir </> "blk00000.dat")
      createFileLink "removed" (blocksIn dir </> "blk00000.dat")
      probeFolder btcRegTest best (candidateIn dir) `shouldReturn` NotTheNode (blocksIn dir) NoFirstFile
  it "refuse a folder without a block index" $
    withDataDir $ \dir best -> do
      removeFile (blocksIn dir </> "index" </> "MANIFEST-000002")
      probeFolder btcRegTest best (candidateIn dir)
        `shouldReturn` NotTheNode (blocksIn dir) (NoIndex [blocksIn dir </> "index"])
  it "refuse a folder that is not there" $
    withDataDir $ \dir best ->
      probeFolder btcRegTest best (candidateIn (dir </> "nowhere"))
        `shouldReturn` Missing (blocksIn (dir </> "nowhere"))
  it "refuse a folder, or an index, that the store cannot read" $
    withDataDir $ \dir best -> do
      let blocks = blocksIn dir
      (setFileMode blocks 0o000 >> probeFolder btcRegTest best (candidateIn dir)) `finally` setFileMode blocks 0o755
        >>= (`shouldSatisfy` unreadable)
      (setFileMode (blocks </> "index") 0o000 >> probeFolder btcRegTest best (candidateIn dir))
        `finally` setFileMode (blocks </> "index") 0o755
        >>= (`shouldSatisfy` unreadable)
      (setFileMode (blocks </> "blk00004.dat") 0o000 >> probeFolder btcRegTest best (candidateIn dir))
        `finally` setFileMode (blocks </> "blk00004.dat") 0o644
        >>= (`shouldSatisfy` unreadable)
  where
    unreadable = \case
      Unreadable _ _ -> True
      _ -> False
    blocksIn dir = dir </> "regtest" </> "blocks"
    candidateIn dir = Candidate {blocks = blocksIn dir, indexes = [blocksIn dir </> "index"], given = True}

-- | A data directory of a regtest node made of the regtest data, with a
-- block index, and the node's best block.
withDataDir :: (FilePath -> BlockHash -> IO a) -> IO a
withDataDir action =
  withFolderOf [] $ \dir -> do
    let blocks = dir </> "regtest" </> "blocks"
    createDirectoryIfMissing True blocks
    withFolderOf regtestFiles $ \source ->
      forM_ regtestFiles $ \name -> B.readFile (source </> name) >>= B.writeFile (blocks </> name)
    createDirectory (blocks </> "index")
    B.writeFile (blocks </> "index" </> "MANIFEST-000002") "manifest"
    B.writeFile (blocks </> "index" </> "000003.log") "log"
    chain <- loadChain
    best <- case reverse chain of
      b : _ | Just h <- hexToBlockHash b.hash -> pure h
      _ -> fail "no best block"
    action dir best
