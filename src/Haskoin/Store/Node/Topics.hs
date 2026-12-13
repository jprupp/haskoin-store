-- |
-- Module      : Haskoin.Store.Node.Topics
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The ZeroMQ topics that a store needs of the node that it follows, and
-- where to hear them, asked of the node itself.
--
-- = Why ask the node
--
-- The store is given no address of ZeroMQ: the node knows where it
-- publishes, after its command line, its files and its failures to bind,
-- and says so in @getzmqnotifications@
-- ("Haskoin.Bitcoind.Zmq.Discover"). So a user sets nothing twice, and a
-- store never waits on a socket that does not exist.
--
-- = Which topics
--
-- * __Needed__ ('neededTopics'): @hashblock@ on both nodes, @hashtx@ on
--   Bitcoin Cash Node, and @sequence@ on Bitcoin Core, by which the mirror
--   of the node's mempool hears what enters and leaves it
--   (@docs\/mempool-mirror.md@), and the follower each block connected or
--   disconnected. A node that
--   publishes one of them nowhere is not followed: the store stops at its
--   start with the lines to add to the node's configuration, in that
--   node's syntax ('Haskoin.Bitcoind.Zmq.Discover.zmqAdvice'). It never
--   falls back to running a node of its own.
-- * __Wanted__ ('wantedTopics'): @hashds@ on Bitcoin Cash Node, at which
--   the store reads a double-spend proof as the node takes it. Without
--   it, the proofs are read at each reading of the node's mempool
--   ("Haskoin.Store.Mirror.Run"), later: the node is followed, and the log
--   says once what adding the line gives.
--
-- = Several addresses
--
-- A node may publish its topics on several addresses, a port each, as the
-- owner's own configurations do. The store makes one connection to each
-- address that carries a topic that it hears, for those topics only
-- ('Haskoin.Store.Node.Link.subscribe'). Of an address listed for a topic
-- more than once (Bitcoin Core publishes a topic on every address given
-- for it), the first that the node lists is taken.
module Haskoin.Store.Node.Topics
  ( neededTopics,
    wantedTopics,
    Subscriptions (..),
    subscriptionsOf,
    discoverSubscriptions,
  )
where

import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Haskoin.Bitcoind.Endpoint (Endpoint)
import Haskoin.Bitcoind.Rpc
  ( NetworkInfo (..),
    NodeKind (..),
    RpcConfig,
    ZmqNotification,
    getNetworkInfo,
    getZmqNotifications,
    nodeKindOf,
    one,
    runBatch,
  )
import Haskoin.Bitcoind.Zmq (Topic (..))
import Haskoin.Bitcoind.Zmq.Discover (MissingTopics (..), ZmqDiscovery (..), zmqAdvice, zmqSockets)

-- | The topics without which a node is not followed.
--
-- Not @hashtx@ on Bitcoin Core: @sequence@ says all that the store needs
-- of its mempool and its blocks, and @hashtx@ would cost the store a
-- reading of the whole mempool at most blocks. The node publishes
-- @hashtx@ for every transaction of each block that it connects, at
-- once, and sends the topics given one address through one socket, which
-- drops what goes past a thousand messages waiting
-- (@-zmqpub…hwm@): at a block of some thousands of transactions, the
-- burst took messages of @sequence@ with it, and a loss of the topic
-- that the mirror hears is answered by a reading
-- ("Haskoin.Store.Mirror.Run"). The node sends a subscriber only the
-- topics that it subscribed to, so a topic not subscribed to never waits
-- in its socket.
neededTopics :: NodeKind -> NonEmpty Topic
neededTopics = \case
  BitcoinCore -> HashBlock :| [Sequence]
  BitcoinCashNode -> HashBlock :| [HashTx]

-- | The topics that the store hears when the node publishes them, and
-- does without otherwise.
wantedTopics :: NodeKind -> [Topic]
wantedTopics = \case
  BitcoinCore -> []
  BitcoinCashNode -> [HashDs]

-- | Where to hear a node.
data Subscriptions = Subscriptions
  { -- | each address, with the topics to hear there
    addresses :: !(NonEmpty (Endpoint, [Topic])),
    -- | for wanted topics that the node does not publish, the lines that
    -- would add them ('Haskoin.Bitcoind.Zmq.Discover.zmqAdvice')
    without :: !(Maybe Text)
  }
  deriving (Eq, Show)

-- | Where to hear a node, from what it lists: pure. The path of its
-- configuration file goes into the advice when it is known. A needed topic
-- that no address carries is 'ZmqMissing', with the lines to add.
subscriptionsOf :: NodeKind -> Maybe FilePath -> [ZmqNotification] -> Either ZmqDiscovery Subscriptions
subscriptionsOf kind conf notes = do
  needed <- zmqSockets kind conf notes (NE.toList (neededTopics kind))
  pairs <- traverse (\t -> maybe (missing t) (Right . (t,)) (Map.lookup t needed)) (neededTopics kind)
  let found =
        [ (t, e)
        | t <- wantedTopics kind,
          Right m <- [zmqSockets kind conf notes [t]],
          Just e <- [Map.lookup t m]
        ]
      absent = [t | t <- wantedTopics kind, t `notElem` map fst found]
      grouped = NE.groupAllWith1 snd (pairs `appendList` found)
  return
    Subscriptions
      { addresses = fmap (\g -> (snd (NE.head g), NE.toList (fmap fst g))) grouped,
        without = if null absent then Nothing else Just (zmqAdvice kind conf notes absent [])
      }
  where
    appendList (x :| xs) ys = x :| (xs <> ys)
    -- a topic that the node's list had a moment ago, and the map lacks
    missing t =
      Left . ZmqMissing $
        MissingTopics {node = kind, missing = [t], unsupported = [], advice = zmqAdvice kind conf notes [t] []}

-- | Where to hear the node at this RPC, asked of it in one request
-- (@getnetworkinfo@, for which node it is, and @getzmqnotifications@); or
-- why not.
discoverSubscriptions :: RpcConfig -> Maybe FilePath -> IO (Either ZmqDiscovery Subscriptions)
discoverSubscriptions cfg conf =
  runBatch cfg ((,) <$> one getNetworkInfo <*> one getZmqNotifications) >>= \case
    Left e -> return (Left (ZmqRpcFailed e))
    Right (Left e, _) -> return (Left (ZmqRpcFailed e))
    Right (_, Left e) -> return (Left (ZmqRpcFailed e))
    Right (Right info, Right notes) -> return $ case nodeKindOf info of
      Nothing -> Left (ZmqUnknownNode info.subversion)
      Just kind -> subscriptionsOf kind conf notes
