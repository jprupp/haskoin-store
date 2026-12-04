-- | Whether the store shares its node's block files
-- ("Haskoin.Store.Node.Locate"): the pure decision, every rule of it,
-- and the check of folders made from the regtest data of Bitcoin Core.
-- The check of a real node's folder, from the log path that the node
-- gives, is in "Haskoin.Store.Node.WatchNodeSpec".
module Haskoin.Store.Node.LocateSpec (spec) where

import Control.Exception (finally)
import Control.Monad (forM_)
import Data.ByteString qualified as B
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, hexToBlockHash)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Node.Locate
import Haskoin.Store.Settled.RegtestData (NodeBlock (..), loadChain, regtestFiles, withFolderOf)
import System.Directory (createDirectory, createDirectoryIfMissing, removeFile, renameFile)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Arbitrary (..), elements, oneof)

spec :: Spec
spec = do
  localSpec
  planSpec
  probeSpec

-- | Every input of 'plan' that the tests try.
data Inputs = Inputs
  { via :: Reach,
    logged :: Maybe FilePath,
    folder :: Maybe FilePath,
    own :: Bool
  }
  deriving (Show)

instance Arbitrary Inputs where
  arbitrary =
    Inputs
      <$> oneof [ReachSocket <$> elements ["/run/node/rpc.sock"], ReachHost <$> elements hosts]
      <*> elements [Nothing, Just "/var/lib/node/regtest/debug.log", Just "/srv/log/debug.log"]
      <*> elements [Nothing, Just "/srv/blocks"]
      <*> arbitrary
    where
      hosts = ["localhost", "127.0.0.1", "::1", "node.example", "10.1.2.3"]

askOf :: Inputs -> Ask
askOf i =
  Ask
    { network = btcRegTest,
      reach = i.via,
      logPath = i.logged,
      blocksFolder = i.folder,
      ownFiles = i.own
    }

localSpec :: Spec
localSpec = describe "isLocal" $ do
  it "takes a Unix socket and the loopback hosts as local" $
    forM_ (ReachSocket "/run/rpc.sock" : map ReachHost local) $ \r ->
      (r, isLocal r) `shouldBe` (r, True)
  it "takes every other host as remote" $
    forM_ (map ReachHost remote) $ \r ->
      (r, isLocal r) `shouldBe` (r, False)
  where
    local = ["localhost", "localhost.", "127.0.0.1", "127.1.2.3", "::1", "[::1]", "0:0:0:0:0:0:0:1", "0.0.0.0"]
    remote =
      [ "node.example",
        "10.0.0.1",
        "192.168.1.1",
        "128.0.0.1",
        "127.0.0.1.example",
        "127.0.0.256",
        "127.0.0",
        "[::2]",
        ""
      ]

planSpec :: Spec
planSpec = describe "plan and afterProbe" $ do
  prop "keep files of the store's own whenever --own-blocks is given, reading nothing" $ \i ->
    plan (askOf i {own = True}) == Decided (OwnFiles Overridden)
  prop "check a folder that the user gave, local node or not" $ \i ->
    case plan (askOf i {own = False, folder = Just "/srv/blocks"}) of
      Check c -> c.blocks == "/srv/blocks" && c.given && take 1 c.indexes == ["/srv/blocks/index"]
      Decided _ -> False
  prop "keep files of the store's own for a remote node, and never guess its folder" $ \i ->
    let ask = askOf i {own = False, folder = Nothing}
     in isLocal i.via || plan ask == Decided (OwnFiles NodeRemote)
  prop "guess the folder of a local node from its log, and refuse a local node without one" $ \i ->
    let ask = askOf i {own = False, folder = Nothing}
     in not (isLocal i.via) || case (i.logged, plan ask) of
          (Just _, Check c) -> not c.given
          (Nothing, Decided (Refuse (NotFound Nothing))) -> True
          _ -> False
  it "guesses the blocks folder beside the log, and its index inside it" $
    plan (Ask btcRegTest (ReachHost "localhost") (Just "/var/lib/node/regtest/debug.log") Nothing False)
      `shouldBe` Check
        Candidate
          { blocks = "/var/lib/node/regtest/blocks",
            indexes = ["/var/lib/node/regtest/blocks/index"],
            given = False
          }
  it "looks for the index of a folder that the user gave beside the log too, for -blocksdir" $
    plan (Ask btcRegTest (ReachSocket "/s") (Just "/data/regtest/debug.log") (Just "/big/blocks") False)
      `shouldBe` Check
        Candidate
          { blocks = "/big/blocks",
            indexes = ["/big/blocks/index", "/data/regtest/blocks/index"],
            given = True
          }
  it "shares a usable folder and refuses every other probe" $ do
    let shared = SharedFolder {blocks = "/b", index = "/b/index"}
    afterProbe (Usable shared) `shouldBe` Share shared
    afterProbe (Missing "/b") `shouldBe` Refuse (NotFound (Just "/b"))
    afterProbe (Unreadable "/b" "denied") `shouldBe` Refuse (CannotRead "/b" "denied")
    afterProbe (NotTheNode "/b" NoGenesis) `shouldBe` Refuse (OtherFolder "/b" NoGenesis)
  it "tells the user what to do when it refuses" $
    forM_ [NotFound Nothing, CannotRead "/b" "denied", OtherFolder "/b" (NoIndex ["/b/index"])] $ \r ->
      describeDecision (Refuse r) `shouldSatisfy` \said ->
        all (`T.isInfixOf` T.pack said) ["--node-blocks", "--own-blocks"]

probeSpec :: Spec
probeSpec = describe "probeFolder and locateFiles" $ do
  it "share the folder of a local node, found from its log" $
    withDataDir $ \dir best -> do
      let ask = Ask btcRegTest (ReachHost "127.0.0.1") (Just (dir </> "regtest" </> "debug.log")) Nothing False
          blocks = dir </> "regtest" </> "blocks"
      locateFiles ask best `shouldReturn` Share SharedFolder {blocks, index = blocks </> "index"}
  it "refuse a folder without the node's best block" $
    withDataDir $ \dir _ -> do
      let other = fromMaybe (error "hash") (hexToBlockHash (T.replicate 64 "2"))
      probeFolder btcRegTest other (candidateIn dir) `shouldReturn` NotTheNode (blocksIn dir) (NoBestBlock other)
  it "refuse a folder whose first file is another" $
    withDataDir $ \dir best -> do
      renameFile (blocksIn dir </> "blk00001.dat") (blocksIn dir </> "blk00000.dat")
      probeFolder btcRegTest best (candidateIn dir) `shouldReturn` NotTheNode (blocksIn dir) NoGenesis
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
