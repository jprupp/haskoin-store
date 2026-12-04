-- |
-- Module      : Main
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- @haskoin-store-bootstrap@: the bootstrap build of a store from the
-- blocks of a node ("Haskoin.Store.Bootstrap", @docs\/bootstrap.md@), with
-- its progress on the standard error and, with @--bench@, the cost of each
-- step on the standard output. Each option can be given by an
-- environment variable instead ('options').
--
-- A program of its own, and not a command of @haskoin-store@, for one
-- reason: it links @cbits\/haskoin_store_one_arena.c@, which gives the
-- whole process one arena of @malloc@. The steps take and free buffers of
-- tens of megabytes from every core, and with an arena for each thread
-- the process keeps a gigabyte of them. The server is faster with the
-- arenas of the C library, and must not be given that setting.
module Main (main) where

import Control.Monad (forM_, when)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (intercalate)
import Data.Char (toLower)
import Data.Maybe (fromMaybe)
import Haskoin (Network (..), allNets, netByName)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Node (nodeBestBlock, nodeCommitmentOf, nodeFlush, nodeLogPath)
import Haskoin.Store.Node.Locate
  ( Ask (..),
    Decision (Share),
    Reach (..),
    SharedFolder (..),
    describeDecision,
    locateFiles,
  )
import Haskoin.Node (withConnection)
import Haskoin.Store.Bootstrap.Peers (peerSource, phaseName)
import Haskoin.Store.Bootstrap.Rest (restNode)
import Haskoin.Store.Settled.Build.FirstBuild qualified as Build
import Haskoin.Store.Settled.Build.Addresses (AddressesCost (..))
import Haskoin.Store.Settled.Build.Addresses qualified as Addresses
import Haskoin.Store.Settled.Build.Scan (ScanCost (..), Scanned (..))
import Haskoin.Store.Settled.Build.Spenders (Spent (..), SpendersCost (..))
import Haskoin.Store.Settled.Build.Txids (TxidsCost (..))
import Haskoin.Store.Settled.Build.Txids qualified as Txids
import Data.ByteString.Char8 qualified as C
import Network.HTTP.Client (defaultManagerSettings, host, newManager, parseRequest)
import System.Directory (canonicalizePath)
import Haskoin.Store.NodeRpc (nodeSession)
import Options.Applicative
import System.Environment (getEnvironment)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | What the command line gives.
data Options = Options
  { net :: !Network,
    nodeBlocks :: !(Maybe FilePath),
    nodeRest :: !(Maybe String),
    peers :: ![String],
    discover :: !Bool,
    dir :: !FilePath,
    blocksDir :: !(Maybe FilePath),
    buildDir :: !(Maybe FilePath),
    cores :: !(Maybe Int),
    memory :: !(Maybe Int),
    margin :: !Int,
    rpc :: !(Maybe String),
    rpcSocket :: !(Maybe FilePath),
    keep :: !Bool,
    bench :: !Bool
  }

-- | The command line, with the environment as the default of each option.
--
-- Every option has an environment variable, named as those of
-- @haskoin-store@ are: the long name in capitals, dashes as underscores
-- (@--node-rpc@ is @NODE_RPC@), and named in its help. A container or a
-- unit file can then give the whole configuration without a command line,
-- and a secret such as the password in the URL of the RPC stays out of the
-- list of processes. The command line wins. A switch is turned on by
-- @true@, @yes@, @on@ or @1@, and off by @false@, @no@, @off@ or @0@; the
-- command line can only turn it on. @PEER@ is a list separated by commas
-- or spaces, used when no @--peer@ is given. An empty variable counts as
-- unset. A value that does not parse stops the program with its name, and
-- is not taken as unset, as the server does: a mistyped size or network
-- should not silently become the default.
options :: [(String, String)] -> Either String (Parser Options)
options environment = do
  net <- var "NET" network
  nodeBlocks <- var "NODE_BLOCKS" Right
  nodeRest <- var "NODE_REST" Right
  peers <- fromMaybe [] <$> var "PEER" (Right . items)
  discover <- var "DISCOVER" bool
  dir <- var "DIR" Right
  blocksDir <- var "BLOCKS_DIR" Right
  buildDir <- var "BUILD_DIR" Right
  cores <- var "CORES" number
  memory <- var "MEMORY" size
  margin <- var "MARGIN" number
  rpc <- var "NODE_RPC" Right
  rpcSocket <- var "NODE_RPC_SOCKET" Right
  keep <- var "KEEP" bool
  bench <- var "BENCH" bool
  pure $
    Options
      <$> option
        (eitherReader network)
        ( long "net"
            <> metavar (intercalate "|" (map (.name) allNets))
            <> foldMap value net
            <> helpEnv "NET" "Network of the node"
        )
      <*> optionOr
        nodeBlocks
        ( strOption
            ( long "node-blocks"
                <> metavar "DIR"
                <> helpEnv
                  "NODE_BLOCKS"
                  ( unwords
                      [ "The blocks folder of a node on this machine, read in place: nothing is copied, and the",
                        "store then reads the same files. Needs --node-rpc. Without it, the block files already",
                        "in the store's folder"
                      ]
                  )
            )
        )
      <*> optionOr
        nodeRest
        ( strOption
            ( long "node-rest"
                <> metavar "URL"
                <> helpEnv
                  "NODE_REST"
                  "The REST interface of the node (-rest=1), such as http://127.0.0.1:8332, instead of its files"
            )
        )
      <*> ( (\given -> if null given then peers else given)
              <$> many
                ( strOption
                    ( long "peer"
                        <> metavar "HOST:PORT"
                        <> helpEnv
                          "PEER"
                          ( unwords
                              [ "A peer of the network to take the blocks from, instead of a node",
                                "(repeat for more; the variable is a list separated by commas or spaces)"
                              ]
                          )
                    )
                )
          )
      <*> switchOr
        discover
        (long "discover" <> helpEnv "DISCOVER" "Take the blocks from peers of the network found on its seeds")
      <*> strOption
        ( long "dir"
            <> metavar "DIR"
            <> foldMap value dir
            <> helpEnv "DIR" "Data directory of the store, as --dir of haskoin-store"
        )
      <*> optionOr
        blocksDir
        ( strOption
            ( long "blocks-dir"
                <> metavar "DIR"
                <> helpEnv "BLOCKS_DIR" "Folder of the store's block files (default: DIR/NET/blocks)"
            )
        )
      <*> optionOr
        buildDir
        ( strOption
            ( long "build-dir"
                <> metavar "DIR"
                <> helpEnv "BUILD_DIR" "Folder of the temporary files, removed at the end (default: DIR/NET/bootstrap)"
            )
        )
      <*> optionOr
        cores
        (option auto (long "cores" <> metavar "N" <> helpEnv "CORES" "Cores to use (default: all)"))
      <*> optionOr
        memory
        ( option
            (eitherReader size)
            ( long "memory"
                <> metavar "SIZE"
                <> helpEnv "MEMORY" "Memory to use, such as 24G (default: half of what is available)"
            )
        )
      <*> option
        auto
        ( long "margin"
            <> metavar "BLOCKS"
            <> value (fromMaybe 100 margin)
            <> showDefault
            <> helpEnv "MARGIN" "Blocks below the best block of the files where the bootstrap ends"
        )
      <*> optionOr
        rpc
        ( strOption
            ( long "node-rpc"
                <> metavar "URL"
                <> helpEnv
                  "NODE_RPC"
                  "RPC of the node, such as http://user:password@127.0.0.1:8332, to check the coins against"
            )
        )
      <*> optionOr
        rpcSocket
        (strOption (long "node-rpc-socket" <> metavar "PATH" <> helpEnv "NODE_RPC_SOCKET" "Unix socket of that RPC"))
      <*> switchOr keep (long "keep" <> helpEnv "KEEP" "Keep the temporary files at the end")
      <*> switchOr bench (long "bench" <> helpEnv "BENCH" "Print the cost of each step at the end")
  where
    network name = maybe (Left ("unknown network " <> name)) Right (netByName name)
    number text = maybe (Left ("not a number: " <> text)) Right (readMaybe text)
    bool text = case map toLower text of
      t
        | t `elem` ["true", "yes", "on", "1"] -> Right True
        | t `elem` ["false", "no", "off", "0"] -> Right False
        | otherwise -> Left ("not true or false: " <> text)
    items = words . map (\c -> if c == ',' then ' ' else c)
    -- the value of a variable, Nothing when it is unset or empty
    var :: String -> (String -> Either String a) -> Either String (Maybe a)
    var name parse = case lookup name environment of
      Nothing -> Right Nothing
      Just "" -> Right Nothing
      Just text -> either (\e -> Left (name <> ": " <> e)) (Right . Just) (parse text)
    optionOr fallback parser = (Just <$> parser) <|> pure fallback
    switchOr fallback = flag (fromMaybe False fallback) True

-- | The help of an option, with the environment variable that sets its
-- default, as @haskoin-store@ shows it.
helpEnv :: String -> String -> Mod f a
helpEnv name text = help (text <> " [env: " <> name <> "]")

-- | A size such as @512M@ or @24G@, in bytes.
size :: String -> Either String Int
size text = case span (`elem` ['0' .. '9']) text of
  (digits, unit) | Just n <- readMaybe digits, Just factor <- lookup unit units -> Right (n * factor)
  _ -> Left ("not a size: " <> text)
  where
    units = [("", 1), ("K", 1024), ("M", 1024 ^ (2 :: Int)), ("G", 1024 ^ (3 :: Int))]

main :: IO ()
main = do
  environment <- getEnvironment
  parser <- case options environment of
    Left e -> hPutStrLn stderr ("Bad environment variable " <> e) >> exitFailure
    Right parser -> pure parser
  opts <- execParser (info (parser <**> helper) (fullDesc <> progDesc "Bootstrap a Haskoin Store from a node"))
  session <- nodeSession opts.rpcSocket
  costs <- newIORef []
  scans <- newIORef Nothing
  -- the lines of --bench on the threads of the steps after the scan
  threads <- newIORef []
  manager <- newManager defaultManagerSettings
  -- The chain of the node, when it can be asked: before its files are read
  best <- case opts.rpc of
    Nothing -> pure Nothing
    Just url ->
      nodeBestBlock session url >>= \case
        Right hash -> pure (Just hash)
        Left e -> hPutStrLn stderr ("The node did not name its best block: " <> e) >> exitFailure
  -- A node's folder, read in place: checked to be the node's, as the store
  -- checks it, and the node made to flush once the steps have read it
  inPlace <- case (opts.nodeBlocks, opts.rpc, best) of
    (Nothing, _, _) -> pure Nothing
    (Just path, Just url, Just hash) -> do
      logPath <- nodeLogPath session url >>= either (\e -> stop ("The node did not answer getrpcinfo: " <> e)) pure
      reach <- either stop pure (reachOf opts.rpcSocket url)
      let ask = Ask {network = opts.net, reach, logPath, blocksFolder = Just path, ownFiles = False}
      locateFiles ask hash >>= \case
        Share shared -> do
          blocks <- canonicalizePath shared.blocks
          index <- canonicalizePath shared.index
          pure (Just (NodeFolder SharedFolder {blocks, index} (nodeFlush session url)))
        decision -> stop (describeDecision decision)
    (Just _, _, _) ->
      stop . unwords $
        [ "--node-blocks (or NODE_BLOCKS) needs --node-rpc (or NODE_RPC):",
          "the folder is read in place while the node runs"
        ]
  let base = opts.dir </> opts.net.name
      settings =
        Settings
          { net = opts.net,
            source = case (inPlace, opts.nodeRest) of
              (Just folder, _) -> folder
              (Nothing, Just url) -> NodeRest (restNode manager url) 16
              (Nothing, Nothing)
                | opts.discover || not (null opts.peers) ->
                    NodePeers (peerSource withConnection opts.peers opts.discover)
                | otherwise -> OwnFiles,
            blocksDir = fromMaybe (base </> "blocks") opts.blocksDir,
            indexDir = base </> "settled",
            buildDir = fromMaybe (base </> "bootstrap") opts.buildDir,
            dbDir = base </> "db",
            processors = opts.cores,
            memory = opts.memory,
            margin = opts.margin,
            bestBlock = best,
            nodeCommitment = nodeCommitmentOf opts.net session <$> opts.rpc,
            keepTemporary = opts.keep
          }
      say = hPutStrLn stderr
      tell = \case
        Progress step done total
          | done == total || done `mod` max 1 (total `div` 20) == 0 ->
              say (printf "%s: %d of %d" (show step) done total)
        PeersProgress phase done total
          | done == total || done `mod` max 1 (total `div` 100) == 0 ->
              let (name, unit) = phaseName phase
               in say (printf "TakeStep %s: %d of %d %s" name done total unit)
        StepDone step (Just cost) -> do
          modifyIORef' costs ((step, cost) :)
          say (printf "%s: done in %.1f s" (show step) cost.seconds)
        StepDone step Nothing -> say (show step <> ": already done")
        EndHeight height hash -> say ("The bootstrap ends at block " <> show height <> ", " <> show hash)
        Hashed commitment coins -> say (printf "%d coins, which hash to %s" coins (show commitment))
        Checked confirmed -> say ("The commitment of the coins: " <> show confirmed)
        Building (Build.Complete _ _ (Build.ScanDone scanned)) -> modifyIORef' scans (<> scanned.cost)
        Building (Build.Complete _ _ (Build.SpendersDone Spent {cost = Just c})) ->
          modifyIORef' threads . (:) $
            printf "spenders threads: read %.1f s, index %.1f s, join %.1f s, bits %.1f s, write %.1f s; \
                   \table %.1f s, end %.1f s; %d ranges, %d at once, largest %.0f MB"
              c.reading c.indexing c.joining c.packing c.writing c.tabling c.finishing c.ranges c.mostAtOnce
              (mb (fromIntegral c.largestTask))
        Building (Build.Complete _ _ (Build.TxidsDone Txids.Written {cost = Just c})) ->
          modifyIORef' threads . (:) $
            printf "txids threads: read %.1f s, count %.1f s, spread %.1f s, sort %.1f s, table %.1f s, \
                   \write %.1f s; passes: count %.1f s, spread %.1f s, sort %.1f s, end %.1f s; %d groups"
              c.reading c.counting c.spreading c.sorting c.tabling c.writing c.countPass c.spreadPasses
              c.sortPasses c.finishing c.groups
        Building (Build.Complete _ _ (Build.AddressesDone Addresses.Written {cost = Just c})) ->
          modifyIORef' threads . (:) $
            printf "addresses threads: read %.1f s, mark %.1f s, sort %.1f s, pack %.1f s, wait %.1f s, \
                   \table %.1f s, write %.1f s; start %.1f s, end %.1f s; %d buckets, %d at once, \
                   \largest %.0f MB"
              c.reading c.marking c.sorting c.packing c.waiting c.tabling c.writing c.starting c.finishing
              c.buckets c.mostAtOnce (mb (fromIntegral c.largestBucket))
        _ -> pure ()
  result <- bootstrap settings tell
  when opts.bench $ do
    measured <- reverse <$> readIORef costs
    printf "%-24s %10s %10s %12s %12s %10s %10s\n" ("step" :: String) ("seconds" :: String) ("cpu s" :: String)
      ("read MB" :: String) ("written MB" :: String) ("peak MB" :: String) ("heap GB" :: String)
    forM_ measured $ \(step, cost) ->
      printf "%-24s %10.1f %10.1f %12.1f %12.1f %10.1f %10.1f\n" (show step) cost.seconds cost.cpuSeconds
        (mb cost.readBytes) (mb cost.writtenBytes) (mb cost.peakMemory) (mb cost.allocatedBytes / 1024)
    -- where the threads of the scan spent their time: seconds summed over
    -- the threads, so that reads that wait for the drive show
    readIORef scans >>= mapM_ (\c ->
      printf "scan threads: read %.1f s, unmask %.1f s, kernel %.1f s, route %.1f s, write %.1f s; end %.1f s\n"
        c.reading c.unmasking c.scanning c.routing c.writing c.finishing)
    readIORef threads >>= mapM_ putStrLn . reverse
  case result of
    Left failure -> say (describeFailure failure) >> exitFailure
    Right done -> do
      putStrLn (printf "height %d, %d coins, commitment %s" done.height done.coins (show done.commitment))
      when (done.confirmed == Unconfirmed) . putStrLn $
        unwords
          [ "The coins are UNVERIFIED: this version pins no commitment at that height,",
            "and no node was asked (--node-rpc). They are what the blocks say, and nobody agreed."
          ]
  where
    mb :: Integer -> Double
    mb n = fromIntegral n / 1048576
    stop message = hPutStrLn stderr message >> exitFailure
    -- how the RPC is reached, for the rule of "Haskoin.Store.Node.Locate"
    reachOf socket url = case socket of
      Just path -> Right (ReachSocket path)
      Nothing -> case parseRequest url of
        Just req -> Right (ReachHost (C.unpack (host req)))
        Nothing -> Left ("The URL of the node's RPC cannot be read: " <> url)
