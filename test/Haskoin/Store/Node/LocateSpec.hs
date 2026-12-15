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
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Integration.Image (engineReady)
import Haskoin.Store.Node.Locate
import Haskoin.Store.NodeFiles (GenesisMismatch (..))
import Haskoin.Store.Settled.RegtestData (NodeBlock (..), loadChain, regtestFiles, withFolderOf)
import System.Directory (createDirectory, createDirectoryIfMissing, findExecutable, removeFile, renameFile)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import System.Process (callProcess)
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

askOf :: Inputs -> Ask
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
  it "read a folder that the store's user may read through an access control list only, and refuse it without" $
    withAclTools . withDataDir $ \dir best -> do
      -- In the user namespace of Podman, the user of the tests is root,
      -- and user 1000 is another user of this machine: the folder goes to
      -- that user, with no access for its group or anyone else, and an
      -- entry of the access control list lets the user of the tests read
      -- it, and search its folders, as an operator lets the user of a
      -- store read the files of Bitcoin Core in spite of its umask 0077.
      -- The bits show no access for the user of the tests, which is
      -- neither the owner nor in the group: only a read can tell.
      let regtest = dir </> "regtest"
          blocks = regtest </> "blocks"
          ask = Ask btcRegTest (Just (regtest </> "debug.log")) Nothing
          unshare script = callProcess "podman" ["unshare", "sh", "-c", script]
          given =
            unwords
              [ "chown -R 1000:1000",
                regtest,
                "&& chmod -R go-rwx",
                regtest,
                "&& setfacl -R -m u:0:rX",
                regtest,
                "&& setfacl -d -m u:0:rX",
                blocks
              ]
          shared = SharedFolder {blocks, index = blocks </> "index"}
      flip finally (unshare ("setfacl -R -b " <> regtest <> " && chown -R 0:0 " <> regtest)) $ do
        unshare given
        locateFiles ask best `shouldReturn` Share shared
        -- the entries of the blocks folder taken away, its parent still
        -- searchable: the same folder cannot be read
        unshare ("setfacl -R -b " <> blocks)
        locateFiles ask best
          >>= ( `shouldSatisfy`
                  \case
                    Refuse (CannotRead _ _) -> True
                    _ -> False
              )
  where
    unreadable = \case
      Unreadable _ _ -> True
      _ -> False
    blocksIn dir = dir </> "regtest" </> "blocks"
    candidateIn dir = Candidate {blocks = blocksIn dir, indexes = [blocksIn dir </> "index"], given = True}

-- | Runs a test that needs @podman unshare@ and @setfacl@; the test fails
-- when this machine has either not. In the build of Nix (the test programs
-- given, @HASKOIN_TEST_BITCOIND@ set), whose sandbox has no Podman, it is
-- pending instead (docs/nix.md).
withAclTools :: IO () -> IO ()
withAclTools test = do
  engine <- engineReady
  acl <- findExecutable "setfacl"
  given <- lookupEnv "HASKOIN_TEST_BITCOIND"
  case (engine, acl) of
    (Left why, _)
      | Just _ <- given -> pendingWith ("needs Podman, which the build of Nix has not: " <> why)
      | otherwise -> expectationFailure ("Podman cannot run: " <> why)
    (_, Nothing) -> expectationFailure "setfacl is not on this machine"
    _ -> test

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
