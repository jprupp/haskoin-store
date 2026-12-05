-- |
-- Module      : Haskoin.Store.Bootstrap.FromNode
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The settings of a bootstrap ("Haskoin.Store.Bootstrap") from a node that
-- runs: its best block, its blocks folder found and checked as the store
-- finds and checks it ("Haskoin.Store.Node.Locate"), the flush of its
-- files, and the count of its coins to check against.
--
-- Two callers build a store by the bootstrap, and both come here, so that
-- they read the same files with the same checks and leave the same
-- folders: the program @haskoin-store-bootstrap@, for an operator who runs
-- it apart, and the store itself, which builds an empty database this way
-- before it follows its node ("Haskoin.Store.Prepare").
module Haskoin.Store.Bootstrap.FromNode
  ( FromNode (..),
    defaultMargin,
    nodeSettings,
    coinsIndexed,
  )
where

import Data.Maybe (fromMaybe)
import Haskoin (Network (..))
import Haskoin.Bitcoind.Rpc (RpcConfig, call)
import Haskoin.Store.Bootstrap (Settings (..), Source (..))
import Haskoin.Store.Bootstrap.Node (nodeBestBlock, nodeCoinsOf, nodeFlush, nodeLogPath)
import Haskoin.Store.Node.Locate
  ( Ask (..),
    Decision (..),
    SharedFolder (..),
    describeDecision,
    locateFiles,
  )
import Haskoin.Store.Node.Rpc (describeCallFailure, getTxOutSetInfoAt)
import Data.Text qualified as T
import System.Directory (canonicalizePath)
import System.FilePath ((</>))

-- | The blocks below the node's best block where a bootstrap ends, unless
-- told otherwise (@--margin@ of @haskoin-store-bootstrap@): the blocks
-- above it come to the store from the node as it follows, and a
-- reorganisation of them changes nothing that the bootstrap settled.
defaultMargin :: Int
defaultMargin = 100

-- | What a bootstrap from a node is given.
data FromNode = FromNode
  { net :: !Network,
    -- | the RPC of the node
    rpc :: !RpcConfig,
    -- | the node's blocks folder, when it is known (@--node-blocks@, the
    -- folder of the user's node that its files name, or that of the
    -- store's own node); without it, the folder that the node's log path
    -- points to
    blocksFolder :: !(Maybe FilePath),
    -- | the folder of the network in the data directory of the store
    -- (@DIR\/NET@), where the database and the settled files go
    folder :: !FilePath,
    -- | the folder of the temporary files; without it, @bootstrap@ in
    -- 'folder'
    buildDir :: !(Maybe FilePath),
    processors :: !(Maybe Int),
    memory :: !(Maybe Int),
    -- | the blocks below the best block where the bootstrap ends
    margin :: !Int,
    keepTemporary :: !Bool
  }

-- | The settings of a bootstrap from a node, or why it cannot be made, in
-- a sentence for the operator: the node does not name its best block or
-- its log, or its blocks folder is not one that the store can read
-- ('describeDecision' says what to do). The best block is asked before
-- the files are read, so that the chain of the bootstrap is the node's.
nodeSettings :: FromNode -> IO (Either String Settings)
nodeSettings from =
  nodeBestBlock from.rpc >>= \case
    Left e -> pure (Left ("The node did not name its best block: " <> e))
    Right best ->
      nodeLogPath from.rpc >>= \case
        Left e -> pure (Left ("The node did not answer getrpcinfo: " <> e))
        Right logPath ->
          locateFiles Ask {network = from.net, logPath, blocksFolder = from.blocksFolder} best >>= \case
            Share shared -> do
              blocks <- canonicalizePath shared.blocks
              index <- canonicalizePath shared.index
              pure . Right $
                Settings
                  { net = from.net,
                    source = NodeFolder SharedFolder {blocks, index} (nodeFlush from.rpc),
                    indexDir = from.folder </> "settled",
                    buildDir = fromMaybe (from.folder </> "bootstrap") from.buildDir,
                    dbDir = from.folder </> "db",
                    processors = from.processors,
                    memory = from.memory,
                    margin = from.margin,
                    bestBlock = Just best,
                    nodeCoins = Just (nodeCoinsOf from.rpc),
                    keepTemporary = from.keepTemporary
                  }
            decision -> pure (Left (describeDecision decision))

-- | Whether the node can count its coins after a block of the past, which
-- the check of a bootstrap asks at its end: @gettxoutsetinfo none 0@,
-- which a node answers only with its index of coin statistics
-- (@-coinstatsindex=1@), even while that index is still being built. Asked
-- before a bootstrap starts, so that a node without the index stops it at
-- once, with what to do, rather than after an hour of work.
coinsIndexed :: RpcConfig -> IO (Either String ())
coinsIndexed rpc =
  call rpc (getTxOutSetInfoAt 0) >>= \case
    Right _ -> pure (Right ())
    Left e ->
      pure . Left . unwords $
        [ "The node cannot count its coins at a height of the past:",
          T.unpack (describeCallFailure ["gettxoutsetinfo"] e) <> ".",
          "A store with an empty database builds it by the bootstrap, which checks its coins against the node's",
          "index of coin statistics. Add coinstatsindex=1 to the node's bitcoin.conf and start the node again:",
          "it builds the index in the background."
        ]
