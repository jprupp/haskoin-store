-- | The first build of a store's folder from a copy of the block files of
-- a Bitcoin node, with no block index beside them: a snapshot of
-- @blocks@ taken from a running node, as for the measure of the bootstrap
-- on mainnet (docs/bootstrap.md).
--
-- > haskoin-store-snapshot BLOCKS DB BUILD PROCESSORS END [MEMORY_MIB]
--
-- The store's own bootstrap ("Haskoin.Store.Bootstrap", 'bootstrapFolder')
-- asks the node for its best block and finds the node's folder by its block
-- index. A snapshot has no index, and the node has gone on since it was
-- taken. So this program maps the files of BLOCKS itself and builds with
-- 'buildFolder', as the store would, to END:
--
-- * @HEIGHT:HASH@, a block that the node named: it must be the block of
--   that height on the best chain of the files;
-- * @tip-100@, 100 blocks below the tip of the best chain of the files, for
--   a part of the files.
--
-- It does not talk to the node. So the count and the amount of the coins
-- at the end are printed, and not checked: compare them with the node's
-- @gettxoutsetinfo@ at that block.
--
-- DB is the folder that it builds and BUILD its temporary files. It plans
-- with PROCESSORS processors (give +RTS -N the same) and MEMORY_MIB
-- mebibytes, or without MEMORY_MIB with the store's own rule
-- ('folderMemory'), read as it starts. Each step is printed with the
-- seconds since the start.
module Main (main) where

import Control.Exception (displayException, evaluate)
import Control.Monad (when)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTime)
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex, hexToBlockHash)
import Haskoin.Network.Constants (btc)
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Bootstrap (Bootstrapped (..), Build (..), Folder (..), buildFolder, folderMemory)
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

-- | The block that the build ends at.
data End
  = -- | that block, at that height
    Named !BlockHeight !BlockHash
  | -- | 100 blocks below the tip of the best chain of the files
    BelowTip

data Options = Options
  { blocks :: FilePath,
    db :: FilePath,
    build :: FilePath,
    processors :: Int,
    end :: End,
    -- | in mebibytes; none: the store's own rule
    memory :: Maybe Int
  }

usage :: String
usage = "usage: haskoin-store-snapshot BLOCKS DB BUILD PROCESSORS (HEIGHT:HASH | tip-100) [MEMORY_MIB]"

options :: [String] -> Either String Options
options = \case
  [b, d, t, n, e] -> make b d t n e Nothing
  [b, d, t, n, e, m] -> number "MEMORY_MIB" m >>= make b d t n e . Just
  _ -> Left usage
  where
    make b d t n e m = do
      processors <- number "PROCESSORS" n
      end <- endOption e
      pure Options {blocks = b, db = d, build = t, processors, end, memory = m}
    number name s = maybe (Left (name <> " is not a number: " <> s)) Right (readMaybe s)
    endOption = \case
      "tip-100" -> Right BelowTip
      e -> case break (== ':') e of
        (h, ':' : x) -> Named <$> number "HEIGHT" h <*> maybe (Left ("not a block hash: " <> x)) Right (hexToBlockHash (T.pack x))
        _ -> Left ("END is HEIGHT:HASH or tip-100, not " <> e)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  o <- getArgs >>= either stop pure . options
  start <- getMonotonicTime
  let say :: Text -> IO ()
      say t = getMonotonicTime >>= \now -> printf "[%8.0f s] %s\n" (now - start) (T.unpack t)
  files <- raiseOpenFiles
  say ("open files allowed: " <> T.pack (show files))
  endHash <- endOf o say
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
          checkCoins = \h at (count, amount) -> do
            say . T.pack $
              printf "coins after block %d %s: %d coins of %d satoshis (not checked: no node)" h (T.unpack (hex at)) count amount
            mapM_ (say . T.pack) (excluded count amount)
            pure (Right ()),
          tell = say . ("step: " <>)
        }
  say ("done: block " <> T.pack (show done.height) <> " " <> hex done.hash <> ", " <> T.pack (show done.coins) <> " coins")

-- | The block that the build ends at, on the best chain of the files. The
-- map of the files is dropped before the build, which makes its own.
endOf :: Options -> (Text -> IO ()) -> IO BlockHash
endOf o say = do
  say ("mapping the files of " <> T.pack o.blocks <> " for their best chain")
  reader <- openNodeReader btc o.blocks >>= either (stop . displayException) pure
  survey <- surveyFolder (2 * o.processors) reader >>= either (stop . describeSurveyError) pure
  closeBlockReader reader
  let chain = bestChain survey.tree survey.pairing
  tip <- maybe (stop "the files hold no chain") pure (chainTip chain)
  say ("the files' best chain ends at block " <> T.pack (show tip.block.height) <> " " <> hex tip.block.hash)
  height <- case o.end of
    Named h _ -> pure h
    BelowTip -> pure (tip.block.height - 100)
  when (height <= 1025) . stop $
    printf "the build would end at height %d: too short for a build" height
  found <- maybe (stop ("the best chain of the files has no block " <> show height)) pure (chainBlock chain height)
  hash <- evaluate found.block.hash
  case o.end of
    Named _ named
      | named /= hash ->
          stop (printf "block %d of the files' best chain is %s, not %s" height (T.unpack (hex hash)) (T.unpack (hex named)))
    _ -> pure ()
  say ("building to block " <> T.pack (show height) <> " " <> hex hash)
  pure hash

-- | What of the coins a node leaves out of @gettxoutsetinfo@, and the count
-- to compare with it. The store's coins are already those of a node's set
-- ("Haskoin.Store.Bootstrap.Coins", @blockCoins@): they leave out the
-- genesis block, outputs that can never be spent (@isCoin@: a script that
-- starts with @OP_RETURN@ or is over 10,000 bytes) and the coinbases of
-- blocks 91722 and 91812, which those of 91880 and 91842 replaced
-- (@isBip30Unspendable@). So nothing is subtracted again, and the store
-- does not count what it leaves out.
excluded :: Int -> Integer -> [String]
excluded count amount =
  [ printf "store's total: %d coins of %d satoshis, already without the coins below" count amount,
    "excluded already, not counted: the genesis coinbase (height 0)",
    "excluded already, not counted: outputs whose script starts with OP_RETURN (0x6a)",
    "excluded already, not counted: scripts over 10,000 bytes",
    "excluded already, not counted: the coinbases of blocks 91722 and 91812 (BIP30)",
    printf "comparable to gettxoutsetinfo: %d coins of %d satoshis" count amount
  ]

hex :: BlockHash -> Text
hex = blockHashToHex

stop :: String -> IO a
stop message = hPutStrLn stderr message >> exitFailure
