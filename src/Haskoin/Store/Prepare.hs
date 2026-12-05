-- |
-- Module      : Haskoin.Store.Prepare
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a store does between finding its node ("Haskoin.Store.Start") and
-- following it ("Haskoin.Store.Manager"): with an empty database, it waits
-- until its node has the chain.
--
-- = The problem
--
-- A store with an empty database follows its node from the genesis block,
-- and indexes the blocks one by one. A node that is still in its initial
-- block download has only part of the chain, and says nothing while it
-- downloads; a store that started on it would follow a chain that grows
-- under it for hours. So the store waits for the download to end, then
-- follows.
--
-- The bootstrap ("Haskoin.Store.Bootstrap") once built an empty database
-- here from the node's block files. It wrote files that the store no
-- longer reads, and the store does not call it: a store whose folder holds
-- them is refused, with what to do ('prepare').
--
-- = The decision ('prepareStep')
--
-- Pure, and tested whole:
--
-- * __The database has data__ (a best block): the store follows its node.
-- * __The database is empty and the node is in its initial block
--   download__: the store waits for the download to end. It is the case of
--   the store's own node, which starts with nothing, and of a new regtest
--   node, whose chain is its genesis block alone.
-- * __The database is empty and the node has the chain__: the store
--   follows it from the genesis block.
--
-- = The wait, by events
--
-- The node says nothing when its download ends. It says when it takes a
-- block (@hashblock@ over ZeroMQ), and its download ends only with a block.
-- So the store subscribes to that topic and asks @getblockchaininfo@
-- once, then again after each block that it hears, one call at a time
-- however many blocks came meanwhile. While the node does not answer, or
-- its socket is closed, it asks again every @rpcWait@, as
-- @bitcoin-cli -rpcwait@ does ("Haskoin.Store.Node.Link"). The download
-- also ends when the node finishes loading blocks from its own files
-- (@-reindex@), with no new block: the store then waits for the next one.
--
-- = What the store says meanwhile
--
-- What the store does is a t'Preparing', which the caller serves on
-- @\/health@ ("Haskoin.Store.Web.Preparing") and logs. Nothing else is
-- served. The member of the store's fleet does not exist yet, and so takes
-- no turn.
module Haskoin.Store.Prepare
  ( -- * The decision
    DatabaseState (..),
    NodeState (..),
    PrepareStep (..),
    prepareStep,

    -- * Running it
    PrepareConfig (..),
    Preparing (..),
    PrepareFailed (..),
    databaseState,
    prepare,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Exception (Exception (..), throwIO)
import Control.Monad (forever, void, when)
import Data.Foldable (find)
import Data.List.NonEmpty qualified as NE
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHeight, Network (..))
import Haskoin.Bitcoind.Endpoint (Endpoint)
import Haskoin.Bitcoind.Rpc (ChainInfo (..), RpcError (..), call, describeRpcError, getBlockchainInfo)
import Haskoin.Bitcoind.Zmq (Topic (..), zmqConnect)
import Haskoin.Bitcoind.Zmq.Discover (ZmqDiscovery (..), describeZmqDiscovery)
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Database.Reader (withLayeredReader)
import Haskoin.Store.Log (Logger, logInfo)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Node.Topics (Subscriptions (..), discoverSubscriptions)
import System.Directory (doesDirectoryExist)
import System.FilePath ((</>))

-- | Whether the database of a store holds anything.
data DatabaseState
  = -- | no best block: no database, or one that the store never followed
    -- a block into
    EmptyDatabase
  | -- | a best block
    HasData
  deriving (Eq, Show, Enum, Bounded)

-- | What the node said of its chain (@getblockchaininfo@).
data NodeState = NodeState
  { initialDownload :: !Bool,
    -- | the height of its best block
    height :: !BlockHeight
  }
  deriving (Eq, Show)

-- | What the store does before it follows its node: see the head of the
-- module.
data PrepareStep
  = -- | follow its node now: the database has data
    FollowData
  | -- | follow its node now, from the genesis block
    FollowFromGenesis
  | -- | wait for the node's initial block download to end, and decide again
    WaitForNode
  deriving (Eq, Show)

-- | The decision, from the state of the database and what the node last
-- said. Pure: see the head of the module.
prepareStep :: DatabaseState -> NodeState -> PrepareStep
prepareStep database node = case database of
  HasData -> FollowData
  EmptyDatabase
    | node.initialDownload -> WaitForNode
    | otherwise -> FollowFromGenesis

-- | What the store is doing, for @\/health@ and the log.
data Preparing = Preparing
  { -- | what the store does, in a sentence
    doing :: !Text,
    -- | the node answered its last call
    rpc :: !Bool,
    -- | the node was out of its initial block download at its last answer
    synced :: !Bool,
    -- | the height of the node's best header at its last answer
    headers :: !(Maybe BlockHeight)
  }
  deriving (Eq, Show)

-- | Why the store does not start, in a sentence for the operator: its
-- folder holds the files of a bootstrap, or its node publishes no block.
newtype PrepareFailed = PrepareFailed Text
  deriving (Eq, Show)

instance Exception PrepareFailed where
  displayException (PrepareFailed why) = T.unpack why

-- | What 'prepare' needs.
data PrepareConfig = PrepareConfig
  { net :: !Network,
    -- | the folder of the network in the data directory (@DIR\/NET@)
    folder :: !FilePath,
    -- | the node, as the start found or started it
    node :: !FollowNode,
    -- | the wait between two calls while the node does not answer
    rpcWait :: !Int,
    logger :: !Logger,
    -- | told each change of what the store does
    report :: !(Preparing -> IO ())
  }

-- | Whether the database in the folder of a network has data: see the
-- head of the module. The database is opened and closed again, before the
-- store opens it.
databaseState :: Network -> FilePath -> IO DatabaseState
databaseState net folder = do
  let dir = folder </> "db"
  exists <- doesDirectoryExist dir
  if not exists
    then pure EmptyDatabase
    else
      withLayeredReader net 20 20 dir True Nothing Nothing Nothing Nothing Nothing Nothing $ \reader ->
        maybe EmptyDatabase (const HasData) <$> (chainRead reader).getBestBlock

-- | Make the database of the store ready to follow its node: nothing when
-- it has data; otherwise wait for the node's download to end. Throws
-- t'PrepareFailed', with what to do, for a folder that holds the files of
-- a bootstrap: the database that a bootstrap leaves holds the coins of its
-- end block and no best block, and a store that followed from the genesis
-- block on top of it would count those coins twice.
prepare :: PrepareConfig -> IO ()
prepare cfg = do
  bootstrapped <- doesDirectoryExist (cfg.folder </> "settled")
  when bootstrapped . throwIO . PrepareFailed . T.unwords $
    [ "The folder of the store holds the files of a bootstrap (" <> T.pack (cfg.folder </> "settled") <> "),",
      "which this store no longer reads: it keeps every index in its database, from the genesis block.",
      "Build it again: stop it, delete the folders db and settled of its network, and start it."
    ]
  databaseState cfg.net cfg.folder >>= \case
    HasData -> logInfo cfg.logger "The database has data: the store follows its node from its best block"
    EmptyDatabase -> do
      logInfo cfg.logger "The database is empty: the store asks its node whether it has the chain"
      cfg.report Preparing {doing = "asking its node for its chain", rpc = False, synced = False, headers = Nothing}
      endpoint <- hashBlockAt cfg
      fresh <- newTVarIO True
      withAsync (hear endpoint fresh) $ \_ -> decide fresh
  where
    -- every block that the node takes, and every new subscription, makes
    -- the store ask again
    hear endpoint fresh = forever $ do
      void (zmqConnect cfg.net endpoint [HashBlock] (\_ -> atomically (writeTVar fresh True)))
      threadDelay cfg.rpcWait
    decide fresh = do
      atomically (readTVar fresh >>= check >> writeTVar fresh False)
      call cfg.node.rpc getBlockchainInfo >>= \case
        Left e -> do
          let why = describeRpcError e
          cfg.report (unanswered why)
          threadDelay cfg.rpcWait
          atomically (writeTVar fresh True)
          decide fresh
        Right info -> do
          let state = NodeState {initialDownload = info.initialBlockDownload, height = info.blocks}
              said doing =
                Preparing {doing, rpc = True, synced = not info.initialBlockDownload, headers = Just info.headers}
          case prepareStep EmptyDatabase state of
            FollowData -> pure ()
            WaitForNode -> do
              cfg.report . said . T.unwords $
                [ "waiting for its node's initial block download to end, at block",
                  T.pack (show info.blocks),
                  "of",
                  T.pack (show info.headers),
                  "headers, before it follows it"
                ]
              decide fresh
            FollowFromGenesis ->
              logInfo cfg.logger . T.unwords $
                [ "The node's chain has",
                  T.pack (show info.blocks),
                  "blocks: the store follows it from the genesis block"
                ]

-- | Where the node publishes @hashblock@: from the addresses that the
-- start found, or asked of the node as the store asks it when it follows
-- ("Haskoin.Store.Node.Topics"). A node that publishes no block is refused
-- here as it would be there; one that does not answer is asked again
-- every @rpcWait@.
hashBlockAt :: PrepareConfig -> IO Endpoint
hashBlockAt cfg = case cfg.node.zmq of
  Just addresses -> pick addresses
  Nothing ->
    discoverSubscriptions cfg.node.rpc cfg.node.configFile >>= \case
      Right subs -> pick subs.addresses
      Left (ZmqRpcFailed e@(RpcCannotConnect _)) -> again (describeRpcError e)
      Left (ZmqRpcFailed e@(RpcWarmingUp _ _)) -> again (describeRpcError e)
      Left e ->
        throwIO . PrepareFailed $
          "The store cannot ask its node where it publishes over ZeroMQ: " <> describeZmqDiscovery e
  where
    pick addresses = case find ((HashBlock `elem`) . snd) (NE.toList addresses) of
      Just (endpoint, _) -> pure endpoint
      Nothing -> throwIO (PrepareFailed "The node publishes no hashblock over ZeroMQ, which the store needs")
    again why = do
      cfg.report (unanswered why)
      threadDelay cfg.rpcWait
      hashBlockAt cfg

-- | What the store says while its node does not answer its RPC.
unanswered :: Text -> Preparing
unanswered why =
  Preparing {doing = "waiting for its node to answer: " <> why, rpc = False, synced = False, headers = Nothing}
