-- |
-- Module      : Haskoin.Store.Manager.Files
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where a store reads its blocks, decided at its start: the files of the
-- node that it follows, read where they are (@docs\/shared-files.md@).
--
-- = The problem
--
-- The owner's rule: a store reads the block files of a node on its
-- machine, and keeps none of its own; a node whose files it cannot read,
-- or that it cannot find, is an error that says what to do.
-- "Haskoin.Store.Node.Locate" holds the rule. This module asks the node
-- what the rule needs ('decideFiles'), and starts the watch of the node's
-- files for the follower ('startShared').
--
-- = When
--
-- 'decideFiles' runs before the database is opened, since the database
-- opens the folder that it decides, and checks that it is the one that
-- the database recorded ('Haskoin.Store.Database.BlockIndex.settleBlockMode').
-- It asks the node's RPC for its log path and its best block, again every
-- @rpcWait@ while the node does not answer, as the link does.
module Haskoin.Store.Manager.Files
  ( blockModeOf,
    decideFiles,
    startShared,
  )
where

import Control.Exception (throwIO)
import Control.Monad (guard)
import Data.Text qualified as T
import Haskoin (KnownNetwork, Network)
import Haskoin.Bitcoind.Rpc (RpcInfo (..), getBestBlockHash, getRpcInfo, one)
import Haskoin.Store.Database.BlockIndex
  ( MainPlaces (..),
    databaseName,
    firstToCheck,
    getLeftForGood,
    mainPlaces,
    readerFolder,
  )
import Haskoin.Store.Database.Folder (settledStep)
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockFileVal (..), BlockMode (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Node.Checked (Checked (..), readChecked)
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink, rpcBatch)
import Haskoin.Store.Node.Locate
  ( Ask (..),
    Decision (..),
    SharedFolder (..),
    describeDecision,
    locateFiles,
  )
import Haskoin.Store.Node.Rpc (askingAgain, firstOnly, untilAnswered)
import Haskoin.Store.Node.Shared (Shared, openShared)
import Haskoin.Store.Node.Spends (storeSpends)
import Haskoin.Store.Node.Watch (Known (..), RecordedPlaces (..), describeWatchFailure, openWatchFolder)
import Haskoin.Store.Startup (StartupError (..))
import Sediment (StepId (..))
import System.Directory (canonicalizePath)

-- | What the database records of the node's folder.
blockModeOf :: SharedFolder -> BlockMode
blockModeOf shared = SharedFilesMode shared.blocks shared.index

-- | The node's folder that the store reads: see the head of the module.
-- Throws a t'StartupError' that says what the operator can do when the
-- rule refuses.
decideFiles :: Network n -> Logger -> Maybe FilePath -> LinkConfig n -> IO SharedFolder
decideFiles net logger blocksFolder lc = do
  (logPath, best) <- askNode
  decision <- locateFiles Ask {network = net, logPath, blocksFolder} best
  logAt LevelInfo logger (T.pack (describeDecision decision))
  case decision of
    Refuse _ -> throwIO (StartupError (T.pack (describeDecision decision)))
    Share shared -> do
      blocks <- canonicalizePath shared.blocks
      index <- canonicalizePath shared.index
      return SharedFolder {blocks, index}
  where
    -- the log path, if the node gives one, and the best block, asked again
    -- every rpcWait while the node does not answer
    askNode = do
      link <- newNodeLink lc
      tell <- firstOnly $ \why ->
        logAt LevelWarn logger . T.unwords $
          [ "The node does not answer, and the store needs it to decide where to read its blocks:",
            why <> ".",
            askingAgain lc.rpcWait
          ]
      untilAnswered lc.rpcWait tell $
        tryAny (rpcBatch link ((,) <$> one getRpcInfo <*> one getBestBlockHash)) >>= \case
          Right (info, Right hash) -> return (Right (logPathOf info, hash))
          Right (_, Left e) -> throwIO (StartupError (unexpected e))
          Left e -> return (Left (T.pack (show e)))
    -- a node whose getrpcinfo the store cannot read gives no log path:
    -- the folder must then be given (--node-blocks)
    logPathOf = \case
      Right info -> Just (T.unpack info.logPath)
      Left _ -> Nothing
    unexpected e = "The node's answer to getbestblockhash cannot be read: " <> T.pack (take 300 (show e))

-- | The watch of the node's files for the follower
-- ("Haskoin.Store.Node.Shared"), from the first block file that the
-- database says may not be left for good
-- ('Haskoin.Store.Database.BlockIndex.getLeftForGood'): the bootstrap
-- writes it, and the follower moves it up as the node flushes. The watch
-- walks and keeps the records of the files from it only: a few files on a
-- main network, whatever the length of the chain. A database without it,
-- one that followed from the genesis block, has every file walked.
-- A folder that was reindexed, replaced or cut, or of another network, is
-- a t'StartupError' that says to build the store again.
--
-- The watch is given the places of the store's chain in those files too,
-- if the folder of the network says that they were checked and in which
-- instance of the node (@knownPlaces@). If that one still runs, the
-- watch takes them as they are, and the follower has nothing to check.
--
-- The watch is given the spent coins of the database
-- ('Haskoin.Store.Node.Spends.storeSpends') because the checksum of an
-- undo record does not tell whose it is: it hashes the parent's hash and
-- the undo data, so the record of a sibling of the block, of the same
-- parent, passes too. Only the coins that the block spends, compared with
-- those of each record, pick the block's own.
startShared :: (KnownNetwork n) => Network n -> FilePath -> SharedFolder -> DatabaseReader n -> IO (Shared n)
startShared net networkFolder shared db = do
  folder <- openWatchFolder net shared.blocks shared.index >>= either (refuse . describeWatchFailure) return
  reader <- maybe (refuse "The database was opened without the node's block files") return db.blockFiles
  low <-
    getLeftForGood db >>= \case
      Just n -> pure n
      -- a database that followed from the genesis block: every file
      Nothing -> pure 0
  known <- knownPlaces networkFolder low db
  openShared folder low known reader (storeSpends db) >>= either (refuse . describeWatchFailure) return
  where
    refuse :: String -> IO a
    refuse = throwIO . StartupError . T.pack

-- | The places of the blocks that a check of the store's chain looks at,
-- from the first block file that may not be left for good, with the
-- instance of the node in which they were checked: 'Nothing' if the
-- folder of the network does not say it of this database
-- ("Haskoin.Store.Node.Checked"). What it says is of a step of the files:
-- where these are older, it was written after what they hold.
knownPlaces :: FilePath -> Int -> DatabaseReader n -> IO (Maybe Known)
knownPlaces networkFolder low db = do
  said <- readChecked networkFolder
  chain <- mainPlaces db
  settled <- settledStep (readerFolder db)
  return $ do
    checked <- said
    main <- chain
    files <- settled
    (hash, _) <- main.placesAt checked.height
    guard (checked.database == databaseName db && checked.hash == hash && checked.height <= files.height)
    places <- mapM main.placesAt [firstToCheck main low .. main.height]
    return Known {run = checked.run, places = [RecordedPlaces {block = v.block, undo = v.undo} | (_, v) <- places]}
