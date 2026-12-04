-- |
-- Module      : Haskoin.Store.Manager.Files
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where a store reads its blocks, decided at its start: block files of
-- its own, or the files of the node that it follows, read where they are
-- (@docs\/shared-files.md@).
--
-- = The problem
--
-- The owner's rule: a store shares the block files of a node on its
-- machine, and keeps none of its own; it keeps its own when it cannot
-- reach the node's files because the node is on another machine; a node
-- on its machine whose files it cannot read is an error, not a reason to
-- keep a second copy in silence; and @--own-blocks@ overrides the rule.
-- "Haskoin.Store.Node.Locate" holds the rule. This module asks the node
-- what the rule needs ('decideFiles'), and starts the watch of the node's
-- files for the follower ('startShared').
--
-- = When
--
-- 'decideFiles' runs before the database is opened, since the database
-- opens the folder that it decides, and checks that it is the one that
-- the database recorded ('Haskoin.Store.Database.BlockIndex.settleBlockMode').
-- When the rule needs the node (the node is on this machine, or a folder
-- was given), it asks the node's RPC for its log path and its best block,
-- again every @rpcWait@ while the node does not answer, as the link does;
-- a store of peers, a store with @--own-blocks@, and a store whose node is
-- on another machine with no folder given ask nothing.
module Haskoin.Store.Manager.Files
  ( StoreFiles (..),
    blockModeOf,
    decideFiles,
    startShared,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (throwIO)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as C
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Haskoin (Network, hexToBlockHash)
import Haskoin.Store.BlockFiles (StoreBlocks (..))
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
    Plan (..),
    Reach (..),
    SharedFolder (..),
    describeDecision,
    locateFiles,
    plan,
  )
import Haskoin.Store.Node.Shared (Shared, openShared, settledOf)
import Haskoin.Store.Node.Watch (describeWatchFailure, openWatchFolder)
import Haskoin.Store.Startup (StartupError (..))
import Network.HTTP.Client (host, parseRequest)
import System.Directory (canonicalizePath)

-- | Where the store reads its blocks.
data StoreFiles
  = -- | block files of its own, in its blocks folder (@--blocks-dir@)
    OwnStoreFiles
  | -- | the node's, read where they are, with absolute paths
    SharedStoreFiles !SharedFolder
  deriving (Eq, Show)

-- | What the database records of it.
blockModeOf :: StoreFiles -> BlockMode
blockModeOf = \case
  OwnStoreFiles -> OwnFilesMode
  SharedStoreFiles shared -> SharedFilesMode shared.blocks shared.index

-- | Where the store reads its blocks: see the head of the module. A store
-- of peers (no link) keeps files of its own. Throws a t'StartupError'
-- that names both options when the rule refuses.
decideFiles :: Network -> Logger -> Maybe FilePath -> Bool -> Maybe LinkConfig -> IO StoreFiles
decideFiles net logger blocksFolder ownFiles = \case
  Nothing -> return OwnStoreFiles
  Just lc -> do
    reach <- reachOf lc
    let ask = Ask {network = net, reach, logPath = Nothing, blocksFolder, ownFiles}
    decision <- case plan ask of
      -- the rule needs nothing of the node
      Decided d@(OwnFiles _) -> return d
      _ -> do
        (logPath, best) <- askNode lc
        locateFiles ask {logPath} best
    logAt LevelInfo logger (T.pack (describeDecision decision))
    case decision of
      OwnFiles _ -> return OwnStoreFiles
      Refuse _ -> throwIO (StartupError (T.pack (describeDecision decision)))
      Share shared -> do
        blocks <- canonicalizePath shared.blocks
        index <- canonicalizePath shared.index
        return (SharedStoreFiles SharedFolder {blocks, index})
  where
    reachOf lc = case lc.socket of
      Just path -> return (ReachSocket path)
      Nothing -> case parseRequest lc.url of
        Just req -> return (ReachHost (C.unpack (host req)))
        Nothing -> throwIO (StartupError ("The URL of the node's RPC cannot be read: " <> T.pack lc.url))
    -- the log path, if the node gives one, and the best block, asked again
    -- every rpcWait while the node does not answer
    askNode lc = do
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
  reader <- case db.blockFiles of
    Just (NodeBlocks r) -> return r
    _ -> refuse "The database was opened without the node's block files"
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
