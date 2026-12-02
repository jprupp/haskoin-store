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
-- step on the standard output.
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
import Data.Maybe (fromMaybe)
import Haskoin (Network (..), allNets, netByName)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Node (nodeBestBlock, nodeCommitmentOf)
import Haskoin.Node (withConnection)
import Haskoin.Store.Bootstrap.Peers (peerSource)
import Haskoin.Store.Bootstrap.Rest (restNode)
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Haskoin.Store.NodeRpc (nodeSession)
import Options.Applicative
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

options :: Parser Options
options =
  Options
    <$> option
      (eitherReader network)
      (long "net" <> metavar (intercalate "|" (map (.name) allNets)) <> help "Network of the node")
    <*> optional
      ( strOption
          ( long "node-blocks"
              <> metavar "DIR"
              <> help "The blocks folder of the node; without it, the block files already in the store's folder"
          )
      )
    <*> optional
      ( strOption
          ( long "node-rest"
              <> metavar "URL"
              <> help "The REST interface of the node (-rest=1), such as http://127.0.0.1:8332, instead of its files"
          )
      )
    <*> many
      ( strOption
          ( long "peer"
              <> metavar "HOST:PORT"
              <> help "A peer of the network to take the blocks from, instead of a node (repeat for more)"
          )
      )
    <*> switch (long "discover" <> help "Take the blocks from peers of the network found on its seeds")
    <*> strOption (long "dir" <> metavar "DIR" <> help "Data directory of the store, as --dir of haskoin-store")
    <*> optional
      ( strOption
          (long "blocks-dir" <> metavar "DIR" <> help "Folder of the store's block files (default: DIR/NET/blocks)")
      )
    <*> optional
      ( strOption
          ( long "build-dir"
              <> metavar "DIR"
              <> help "Folder of the temporary files, removed at the end (default: DIR/NET/bootstrap)"
          )
      )
    <*> optional (option auto (long "cores" <> metavar "N" <> help "Cores to use (default: all)"))
    <*> optional
      ( option
          (eitherReader size)
          (long "memory" <> metavar "SIZE" <> help "Memory to use, such as 24G (default: half of what is available)")
      )
    <*> option
      auto
      ( long "margin"
          <> metavar "BLOCKS"
          <> value 100
          <> showDefault
          <> help "Blocks below the best block of the files where the bootstrap ends"
      )
    <*> optional
      ( strOption
          ( long "node-rpc"
              <> metavar "URL"
              <> help "RPC of the node, such as http://user:password@127.0.0.1:8332, to check the coins against"
          )
      )
    <*> optional
      (strOption (long "node-rpc-socket" <> metavar "PATH" <> help "Unix socket of that RPC, if it has one"))
    <*> switch (long "keep" <> help "Keep the temporary files at the end")
    <*> switch (long "bench" <> help "Print the cost of each step at the end")
  where
    network name = maybe (Left ("unknown network " <> name)) Right (netByName name)

-- | A size such as @512M@ or @24G@, in bytes.
size :: String -> Either String Int
size text = case span (`elem` ['0' .. '9']) text of
  (digits, unit) | Just n <- readMaybe digits, Just factor <- lookup unit units -> Right (n * factor)
  _ -> Left ("not a size: " <> text)
  where
    units = [("", 1), ("K", 1024), ("M", 1024 ^ (2 :: Int)), ("G", 1024 ^ (3 :: Int))]

main :: IO ()
main = do
  opts <- execParser (info (options <**> helper) (fullDesc <> progDesc "Bootstrap a Haskoin Store from a node"))
  session <- nodeSession opts.rpcSocket
  costs <- newIORef []
  manager <- newManager defaultManagerSettings
  -- The chain of the node, when it can be asked: before its files are taken
  best <- case opts.rpc of
    Nothing -> pure Nothing
    Just url ->
      nodeBestBlock session url >>= \case
        Right hash -> pure (Just hash)
        Left e -> hPutStrLn stderr ("The node did not name its best block: " <> e) >> exitFailure
  let base = opts.dir </> opts.net.name
      settings =
        Settings
          { net = opts.net,
            source = case (opts.nodeBlocks, opts.nodeRest) of
              (Just path, _) -> NodeFolder path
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
        StepDone step (Just cost) -> do
          modifyIORef' costs ((step, cost) :)
          say (printf "%s: done in %.1f s" (show step) cost.seconds)
        StepDone step Nothing -> say (show step <> ": already done")
        EndHeight height hash -> say ("The bootstrap ends at block " <> show height <> ", " <> show hash)
        Hashed commitment coins -> say (printf "%d coins, which hash to %s" coins (show commitment))
        Checked confirmed -> say ("The commitment of the coins: " <> show confirmed)
        _ -> pure ()
  result <- bootstrap settings tell
  when opts.bench $ do
    measured <- reverse <$> readIORef costs
    printf "%-24s %10s %12s %12s %10s\n" ("step" :: String) ("seconds" :: String) ("read MB" :: String)
      ("written MB" :: String) ("peak MB" :: String)
    forM_ measured $ \(step, cost) ->
      printf "%-24s %10.1f %12.1f %12.1f %10.1f\n" (show step) cost.seconds (mb cost.readBytes)
        (mb cost.writtenBytes) (mb cost.peakMemory)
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
