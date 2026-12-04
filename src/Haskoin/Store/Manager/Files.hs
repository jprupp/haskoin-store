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
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Haskoin (Network, hexToBlockHash)
import Haskoin.Store.Database.BlockIndex (getBlockFileVal)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Database.Types (BlockMode (..), SettledVal (..))
import Haskoin.Store.Exception (tryAny)
import Haskoin.Store.Log (LogLevel (..), Logger, logAt)
import Haskoin.Store.Node.Link (LinkConfig (..), newNodeLink, rpcCalls)
import Haskoin.Store.Node.Locate
  ( Ask (..),
    Decision (..),
    SharedFolder (..),
    describeDecision,
    locateFiles,
  )
import Haskoin.Store.Node.Shared (Shared, openShared, settledOf)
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
            tryAny (rpcCalls link [("getrpcinfo", []), ("getbestblockhash", [])]) >>= \case
              Right [info, Right (A.String best)]
                | Just hash <- hexToBlockHash best -> return (logPathOf info, hash)
              Right answers -> throwIO (StartupError (unexpected answers))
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
    logPathOf = \case
      Right (A.Object o) | Just (A.String p) <- KeyMap.lookup "logpath" o -> Just (T.unpack p)
      _ -> Nothing
    unexpected answers =
      "The node's answers to getrpcinfo and getbestblockhash cannot be read: " <> T.pack (take 300 (show answers))

-- | The watch of the node's files for the follower, from the settled
-- block of the database if it has one ("Haskoin.Store.Node.Shared"). A
-- folder that was reindexed, replaced or cut, or of another network, is a
-- t'StartupError' that says to bootstrap again.
startShared :: Network -> SharedFolder -> DatabaseReader -> IO Shared
startShared net shared db = do
  folder <- openWatchFolder net shared.blocks shared.index >>= either (refuse . describeWatchFailure) return
  reader <- maybe (refuse "The database was opened without the node's block files") return db.blockFiles
  settled <-
    Q.getSettled db >>= \case
      Nothing -> return []
      Just s ->
        getBlockFileVal db s.hash
          >>= maybe (refuse "The database lacks the places of its settled block in the node's files") (return . pure)
          . fmap (settledOf s.hash)
  openShared folder reader settled >>= either (refuse . describeWatchFailure) return
  where
    refuse :: String -> IO a
    refuse = throwIO . StartupError . T.pack
