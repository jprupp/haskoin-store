-- |
-- Module      : Haskoin.Store.Prepare
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a store does between finding its node ("Haskoin.Store.Start") and
-- following it ("Haskoin.Store.Manager"): it builds an empty database by
-- the bootstrap ("Haskoin.Store.Bootstrap"), in its own process, once its
-- node has the chain.
--
-- = The problem
--
-- A store that follows its node from the genesis block indexes the blocks
-- one by one: on the main network, 900,000 of them, for days. The bootstrap
-- builds the same database from the node's block files in about an hour,
-- with every core at work, and checks its coins against the node's
-- ('Haskoin.Store.Bootstrap.FromNode.coinsIndexed'). So a store that has
-- nothing builds itself that way, with the code and the checks of the
-- program @haskoin-store-bootstrap@ ("Haskoin.Store.Bootstrap.FromNode"),
-- and then follows its node from where the bootstrap ended.
--
-- = The decision ('prepareStep')
--
-- Pure, and tested whole:
--
-- * __The database has data__ (a best block): the store follows its node,
--   and never bootstraps by itself, however far behind it is. It catches
--   up, or the operator decides to build it again.
-- * __The database is empty and the node is in its initial block
--   download__: the store waits for the download to end. It is the case of
--   the store's own node, which starts with nothing: an hour of bootstrap
--   after the download is faster than indexing every block behind it. A
--   user's node that is downloading is waited for alike, for the same
--   reason.
-- * __The database is empty, the node has the chain, and the chain is no
--   longer than the margin of the bootstrap__ ('Haskoin.Store.Bootstrap.FromNode.defaultMargin'): there is
--   nothing to settle, and the store follows from the genesis block. A
--   new regtest chain is such a chain.
-- * __The database is empty and the node has a longer chain__: the
--   bootstrap, then the store follows.
--
-- The database is empty when it has no best block ('databaseState'): a
-- folder with no database, or the database of a bootstrap that stopped
-- before its end. A bootstrap that stopped, or a process killed in the
-- middle of one, is started again from its last step: each step leaves a
-- marker when its files are on the drive, and the hand-over that ends it
-- makes a new start do nothing ("Haskoin.Store.Bootstrap"). The store
-- takes over from the hand-over when it opens the database
-- ('Haskoin.Store.TipLayer.Start.takeOver').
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
-- served: the database is half built, and the web server of the store
-- starts on it only once it is whole. The member of the store's fleet does
-- not exist yet, and so takes no turn.
--
-- = Its cost
--
-- The bootstrap runs in the server's process, which keeps the arenas of
-- @malloc@ that its database and its web server are faster with. A
-- bootstrap with an arena for each thread keeps a gigabyte more than with
-- one (@cbits\/haskoin_store_memory.h@), so the arenas are limited to one
-- for its length ('withOneArena'), and given back at its end. The runtime
-- of the server keeps its own memory for new objects, larger than the
-- program's (@-A64m@ for each core, against @-A16m@): on a machine with
-- many cores and little memory, the program @haskoin-store-bootstrap@,
-- run apart, needs less.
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
    withOneArena,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, writeTVar)
import Control.Exception (Exception (..), bracket_, throwIO)
import Control.Monad (forever, void)
import Data.Foldable (find)
import Data.List.NonEmpty qualified as NE
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.C.Types (CInt (..))
import GHC.Conc (getNumProcessors)
import Haskoin (BlockHeight, Network (..))
import Haskoin.Bitcoind.Endpoint (Endpoint)
import Haskoin.Bitcoind.Rpc (ChainInfo (..), RpcError (..), call, describeRpcError, getBlockchainInfo)
import Haskoin.Bitcoind.Zmq (Topic (..), zmqConnect)
import Haskoin.Bitcoind.Zmq.Discover (ZmqDiscovery (..), describeZmqDiscovery)
import Haskoin.Store.Bootstrap
  ( Confirmed (..),
    Event (..),
    HandOver (..),
    StepName (..),
    bootstrap,
    describeFailure,
  )
import Haskoin.Store.Bootstrap.FromNode (FromNode (..), coinsIndexed, nodeSettings)
import Haskoin.Store.Database.Query.Pooled (chainRead)
import Haskoin.Store.Common (StoreRead (..))
import Haskoin.Store.Database.Reader (withLayeredReader)
import Haskoin.Store.Log (Logger, logInfo, logWarn)
import Haskoin.Store.Manager.Config (FollowNode (..))
import Haskoin.Store.Node.Topics (Subscriptions (..), discoverSubscriptions)
import System.Directory (doesDirectoryExist)
import System.FilePath ((</>))

-- | Whether the database of a store holds anything.
data DatabaseState
  = -- | no best block: no database, or the database of a bootstrap that
    -- has not ended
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
  | -- | follow its node now, from the genesis block: the chain is no longer
    -- than the margin, and the bootstrap would settle nothing
    FollowShortChain
  | -- | wait for the node's initial block download to end, and decide again
    WaitForNode
  | -- | build the database by the bootstrap, then follow
    Bootstrap
  deriving (Eq, Show)

-- | The decision, from the margin of the bootstrap, the state of the
-- database, and what the node last said. Pure: see the head of the
-- module.
prepareStep :: Int -> DatabaseState -> NodeState -> PrepareStep
prepareStep margin database node = case database of
  HasData -> FollowData
  EmptyDatabase
    | node.initialDownload -> WaitForNode
    | toInteger node.height <= toInteger margin -> FollowShortChain
    | otherwise -> Bootstrap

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

-- | Why the store does not start: the node cannot be bootstrapped from,
-- or the bootstrap stopped, in a sentence for the operator. A bootstrap
-- that stopped keeps its files, and the next start goes on from its last
-- step.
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
    -- | the blocks below the node's best block where a bootstrap ends
    margin :: !Int,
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
-- it has data; otherwise check the node's block files at once, as the
-- bootstrap reads them, then wait for the node's download to end, and
-- build the database by the bootstrap when the chain is long enough.
-- Throws t'PrepareFailed', with what to do: a store that cannot read its
-- node's files is refused before it waits, not after.
prepare :: PrepareConfig -> IO ()
prepare cfg =
  databaseState cfg.net cfg.folder >>= \case
    HasData -> logInfo cfg.logger "The database has data: the store follows its node from its best block"
    EmptyDatabase -> do
      logInfo cfg.logger "The database is empty: the store asks its node whether it has the chain"
      cfg.report Preparing {doing = "asking its node for its chain", rpc = False, synced = False, headers = Nothing}
      endpoint <- hashBlockAt cfg
      -- the node's files checked as the bootstrap and the store read
      -- them, at once: a store that could not read them is refused now,
      -- not after the node's initial download
      _ <- settingsOrFail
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
          case prepareStep cfg.margin EmptyDatabase state of
            FollowData -> pure ()
            WaitForNode -> do
              cfg.report . said . T.unwords $
                [ "waiting for its node's initial block download to end, at block",
                  T.pack (show info.blocks),
                  "of",
                  T.pack (show info.headers),
                  "headers, before it builds its database by the bootstrap"
                ]
              decide fresh
            FollowShortChain ->
              logInfo cfg.logger . T.unwords $
                [ "The node's chain has",
                  T.pack (show info.blocks),
                  "blocks, no more than the margin of the bootstrap:",
                  "the store follows it from the genesis block"
                ]
            Bootstrap -> build (said "building its database by the bootstrap")
    build said = do
      cfg.report said
      coinsIndexed cfg.node.rpc >>= either (throwIO . PrepareFailed . T.pack) pure
      settings <- settingsOrFail
      logInfo cfg.logger "The store builds its database by the bootstrap from its node's block files"
      withOneArena (bootstrap settings (tell said)) >>= \case
        Left failure ->
          throwIO . PrepareFailed . T.pack $
            "The bootstrap stopped, and keeps its files for the next start: " <> describeFailure failure
        Right done ->
          logInfo cfg.logger . T.unwords $
            [ "The bootstrap ended at block",
              T.pack (show done.height) <> ",",
              "with",
              T.pack (show done.coins),
              "coins,",
              case done.confirmed of
                ByNode -> "counted alike by the node"
                Unconfirmed -> "not checked against the node"
            ]
    settingsOrFail =
      nodeSettings
        FromNode
          { net = cfg.net,
            rpc = cfg.node.rpc,
            blocksFolder = cfg.node.blocks,
            folder = cfg.folder,
            buildDir = Nothing,
            processors = Nothing,
            memory = Nothing,
            margin = cfg.margin,
            keepTemporary = False
          }
        >>= either (throwIO . PrepareFailed . T.pack) pure
    tell said = \case
      Progress step done total ->
        cfg.report
          said
            { doing =
                T.unwords
                  [ "building its database by the bootstrap:",
                    stepName step,
                    T.pack (show done),
                    "of",
                    T.pack (show total)
                  ]
            }
      StepDone step _ -> logInfo cfg.logger ("Bootstrap: " <> stepName step <> " done")
      EndHeight height _ -> logInfo cfg.logger ("Bootstrap: it ends at block " <> T.pack (show height))
      Checked ByNode -> logInfo cfg.logger "Bootstrap: the node counts the same coins"
      Checked Unconfirmed -> logWarn cfg.logger "Bootstrap: the coins were not checked against the node"
      _ -> pure ()
    stepName = \case
      FlushStep -> "the flush of the node's files"
      BuildStep step -> "the settled files, " <> T.toLower (T.pack (show step))
      CoinsStep -> "the coins"
      CheckStep -> "the check of the coins"
      LoadStep -> "the load of the coins"
      IndexStep -> "the index of the blocks"
      TokensStep -> "the tokens"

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

foreign import ccall unsafe "haskoin_store_arena_max"
  c_arenaMax :: CInt -> IO CInt

-- | What the store says while its node does not answer its RPC.
unanswered :: Text -> Preparing
unanswered why =
  Preparing {doing = "waiting for its node to answer: " <> why, rpc = False, synced = False, headers = Nothing}

-- | Run an action with one arena of @malloc@ for the whole process, and
-- the arenas of the C library again after: see the head of the module.
-- After, the most is glibc's own default for a 64-bit machine, eight for
-- each core (@NARENAS_FROM_NCORES@ in @malloc\/arena.c@). Arenas that the
-- process made before keep serving the threads that use them.
withOneArena :: IO a -> IO a
withOneArena action = do
  cores <- getNumProcessors
  bracket_ (void (c_arenaMax 1)) (void (c_arenaMax (fromIntegral (8 * cores)))) action
