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

import Control.Concurrent (threadDelay)
import Control.Exception (throwIO)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Haskoin (Network)
import Haskoin.Bitcoind.Rpc (RpcInfo (..), getBestBlockHash, getRpcInfo, one)
import Haskoin.Store.Bootstrap (HandOver (..), readHandOver)
import Haskoin.Store.Database.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockMode (..), SettledVal (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink, rpcBatch)
import Haskoin.Store.Node.Locate
  ( Ask (..),
    Decision (..),
    SharedFolder (..),
    describeDecision,
    locateFiles,
  )
import Haskoin.Store.Node.Shared (Shared, openShared, settledOf)
import Haskoin.Store.Node.Spends (storeSpends)
import Haskoin.Store.Node.Watch (describeWatchFailure, openWatchFolder)
import Haskoin.Store.Startup (StartupError (..))
import System.Directory (canonicalizePath)

-- | What the database records of the node's folder.
blockModeOf :: SharedFolder -> BlockMode
blockModeOf shared = SharedFilesMode shared.blocks shared.index

-- | The node's folder that the store reads: see the head of the module.
-- Throws a t'StartupError' that says what the operator can do when the
-- rule refuses.
decideFiles :: Network -> Logger -> Maybe FilePath -> LinkConfig -> IO SharedFolder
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
      said <- newIORef False
      let go =
            tryAny (rpcBatch link ((,) <$> one getRpcInfo <*> one getBestBlockHash)) >>= \case
              Right (info, Right hash) -> return (logPathOf info, hash)
              Right (_, Left e) -> throwIO (StartupError (unexpected e))
              Left e -> do
                already <- readIORef said
                if already
                  then return ()
                  else do
                    writeIORef said True
                    logAt LevelWarn logger . T.unwords $
                      [ "The node does not answer, and the store needs it to decide where to read its blocks:",
                        T.pack (show e) <> ".",
                        "Asking again every",
                        T.pack (show (lc.rpcWait `div` 1000)),
                        "ms"
                      ]
                threadDelay lc.rpcWait
                go
      go
    -- a node whose getrpcinfo the store cannot read gives no log path:
    -- the folder must then be given (--node-blocks)
    logPathOf = \case
      Right info -> Just (T.unpack info.logPath)
      Left _ -> Nothing
    unexpected e = "The node's answer to getbestblockhash cannot be read: " <> T.pack (take 300 (show e))

-- | The watch of the node's files for the follower, from the settled
-- block ("Haskoin.Store.Node.Shared"): the one that the database names,
-- or else, at the first start on a bootstrap, the end block of the
-- bootstrap, which its hand-over in the folder of the settled files names
-- and which the store takes over at its end height right after
-- ("Haskoin.Store.TipLayer.Start"). The watch keeps records only above
-- that block. Without it, the watch walked and kept every record of every
-- file of the node: on the testnet4 of Bitcoin Cash, 335,000 blocks, and
-- with them 1.2 GB of the heap after a catch-up of 100 blocks. A folder
-- that was reindexed, replaced or cut, or of another network, is a
-- t'StartupError' that says to bootstrap again.
startShared :: Network -> SharedFolder -> Maybe FilePath -> DatabaseReader -> IO Shared
startShared net shared settledFolder db = do
  folder <- openWatchFolder net shared.blocks shared.index >>= either (refuse . describeWatchFailure) return
  reader <- maybe (refuse "The database was opened without the node's block files") return db.blockFiles
  hash <-
    Q.getSettled db >>= \case
      Just s -> return (Just s.hash)
      Nothing -> maybe (return Nothing) (fmap (fmap (.hash)) . readHandOver) settledFolder
  settled <- case hash of
    Nothing -> return []
    Just h ->
      getBlockFileVal db h
        >>= maybe (refuse "The database lacks the places of its settled block in the node's files") (return . pure)
        . fmap (settledOf h)
  openShared folder reader (storeSpends db) settled >>= either (refuse . describeWatchFailure) return
  where
    refuse :: String -> IO a
    refuse = throwIO . StartupError . T.pack
