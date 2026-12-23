-- | The first build of a store's folder from a copy of the block files of
-- a Bitcoin node, with no block index beside them: a snapshot of
-- @blocks@ taken from a running node, as for the measure of the bootstrap
-- on mainnet (docs/bootstrap.md).
--
-- > haskoin-store-snapshot BLOCKS DB BUILD COOKIE PORT PROCESSORS [MEMORY_MIB]
--
-- The store's own bootstrap ("Haskoin.Store.Bootstrap", 'bootstrapFolder')
-- builds to 100 blocks below the node's best block, and finds the node's
-- folder by its block index. A snapshot has no index, and the node has gone
-- on since it was taken. So this program maps the files of BLOCKS itself,
-- takes the best chain of the files, and builds to 100 blocks below its
-- tip, with 'buildFolder', as the store would. It asks the node on
-- 127.0.0.1:PORT, with the cookie file COOKIE, two things only: the hash
-- of that height, which must be the block that it builds to, and the count
-- and amount of the coins after it (@gettxoutsetinfo@, which needs
-- @coinstatsindex@), which must be those of the build.
--
-- DB is the folder that it builds and BUILD its temporary files. It plans
-- with PROCESSORS processors and MEMORY_MIB mebibytes, or without
-- MEMORY_MIB with the store's own rule ('folderMemory'), read as it
-- starts. Each step is printed with the seconds since the start.
module Main (main) where

import Control.Exception (displayException, evaluate)
import Control.Monad (when)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (Credentials (..), RpcConfig (..), call, describeRpcError, getBlockHash)
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex)
import Haskoin.Network.Constants (btc)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap (Bootstrapped (..), Build (..), Folder (..), buildFolder, folderMemory)
import Haskoin.Store.Bootstrap.Node (nodeCoinsOf)
import Haskoin.Store.Bootstrap.Survey (Survey (..), describeSurveyError, surveyFolder)
import Haskoin.Store.Database.Reader (productionSpanBits)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.NodeFiles.ChainMap (ChainBlock (..), LinkedBlock (..), bestChain, chainBlock, chainTip)
import Haskoin.Store.Settled.Build.Machine (raiseOpenFiles, readMachine)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)
import Text.Printf (printf)
import Text.Read (readMaybe)

data Options = Options
  { blocks :: FilePath,
    db :: FilePath,
    build :: FilePath,
    cookie :: FilePath,
    port :: Int,
    processors :: Int,
    -- | in mebibytes; none: the store's own rule
    memory :: Maybe Int
  }

usage :: String
usage = "usage: haskoin-store-snapshot BLOCKS DB BUILD COOKIE PORT PROCESSORS [MEMORY_MIB]"

options :: [String] -> Either String Options
options = \case
  [b, d, t, c, p, n] -> make b d t c p n Nothing
  [b, d, t, c, p, n, m] -> number "MEMORY_MIB" m >>= make b d t c p n . Just
  _ -> Left usage
  where
    make b d t c p n m = do
      port <- number "PORT" p
      processors <- number "PROCESSORS" n
      pure Options {blocks = b, db = d, build = t, cookie = c, port, processors, memory = m}
    number name s = maybe (Left (name <> " is not a number: " <> s)) Right (readMaybe s)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  o <- getArgs >>= either stop pure . options
  start <- getMonotonicTime
  let say :: Text -> IO ()
      say t = getMonotonicTime >>= \now -> printf "[%8.0f s] %s\n" (now - start) (T.unpack t)
      -- The node reads the cookie file again for each call; its content
      -- is never read or shown here.
      rpc = RpcConfig {endpoint = TcpEndpoint "127.0.0.1" o.port, credentials = CookieFile o.cookie}
  files <- raiseOpenFiles
  say ("open files allowed: " <> T.pack (show files))
  (endHeight, endHash) <- endOf o say
  nodeHash <- call rpc (getBlockHash endHeight) >>= either (stop . T.unpack . describeRpcError) pure
  when (nodeHash /= endHash) . stop $
    printf "block %d of the files is %s, and the node's is %s" endHeight (T.unpack (hex endHash)) (T.unpack (hex nodeHash))
  say "the node has the same block at that height"
  memory <- maybe (folderMemory <$> readMachine o.processors Nothing) (pure . (* (1024 * 1024))) o.memory
  say ("planning with " <> T.pack (show o.processors) <> " processors and " <> T.pack (show (memory `div` (1024 * 1024))) <> " MiB")
  done <-
    buildFolder
      Folder {keep = 100}
      Build
        { net = btc,
          shared = SharedFolder {blocks = o.blocks, index = o.blocks </> "index"},
          end = endHash,
          dbDir = o.db,
          buildDir = o.build,
          spanBits = productionSpanBits,
          processors = o.processors,
          memory,
          checkCoins = \h at ours -> (>>= agrees h ours) <$> nodeCoinsOf rpc at,
          tell = say . ("step: " <>)
        }
  say ("done: block " <> T.pack (show done.height) <> " " <> hex done.hash <> ", " <> T.pack (show done.coins) <> " coins")

-- | The block that the build ends at: 100 below the tip of the best chain
-- of the files. The map of the files is dropped before the build, which
-- makes its own.
endOf :: Options -> (Text -> IO ()) -> IO (BlockHeight, BlockHash)
endOf o say = do
  say ("mapping the files of " <> T.pack o.blocks <> " for their best chain")
  reader <- openNodeReader btc o.blocks >>= either (stop . displayException) pure
  survey <- surveyFolder (2 * o.processors) reader >>= either (stop . describeSurveyError) pure
  closeBlockReader reader
  let chain = bestChain survey.tree survey.pairing
  tip <- maybe (stop "the files hold no chain") pure (chainTip chain)
  when (tip.block.height <= 1125) . stop $
    printf "the best chain of the files ends at height %d: too short for a build" tip.block.height
  let height = tip.block.height - 100
  end <- maybe (stop ("the chain has no block " <> show height)) pure (chainBlock chain height)
  hash <- evaluate end.block.hash
  say ("the files' best chain ends at block " <> T.pack (show tip.block.height) <> " " <> hex tip.block.hash)
  say ("building to block " <> T.pack (show height) <> " " <> hex hash)
  pure (height, hash)

agrees :: BlockHeight -> (Int, Integer) -> (Int, Integer) -> Either String ()
agrees h ours theirs
  | ours == theirs = Right ()
  | otherwise = Left (printf "after block %d the files hold %s and the node says %s" h (shown ours) (shown theirs))
  where
    shown (count, amount) = show count <> " coins of " <> show amount <> " satoshis"

hex :: BlockHash -> Text
hex = blockHashToHex

stop :: String -> IO a
stop message = hPutStrLn stderr message >> exitFailure
