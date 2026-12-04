-- |
-- Module      : Haskoin.Store.NodeHealth
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What @\/health@ reads of the parts of a store that take its blocks and
-- its transactions from the node that it follows: the link to the node,
-- the follower, the mirror of its mempool, and whether a request asked
-- for a look at the node. A plain record of functions.
--
-- = Why a record
--
-- The web server reports on parts that it does not run: the link to the
-- node ("Haskoin.Store.Node.Link"), the follower
-- ("Haskoin.Store.Follower") and the mirror of the node's mempool
-- ("Haskoin.Store.Mirror.Run"). A record lets the manager build it in one
-- place ('Haskoin.Store.Manager.Node.followHealth') without the web server
-- knowing those parts, and lets a test of the web server give one of its
-- own.
--
-- = Until the next haskoin-store-data
--
-- The @node@ section of @\/health@ is t'NodeState', which mirrors
-- @NodeHealth@ of the next haskoin-store-data, with its JSON and its texts
-- ('nodeJSON'). The store still builds against the release that lacks it,
-- whose t'Haskoin.Store.Data.HealthCheck' has a @consensus@ field and no
-- @node@: the stop of the follower fills that field too ('consensus'), so
-- that the type's own 'Haskoin.Store.Data.isOK' fails the health while
-- the store does not follow its node. When the store takes the next
-- release, t'NodeState' gives way to its @NodeHealth@, and 'consensus' to
-- its field @following@.
--
-- The body of @\/health@ is made in one place, 'healthBody': the JSON of
-- the present t'Haskoin.Store.Data.HealthCheck', with what that type
-- forces and the next one lacks taken out (@peers@, @consensus@,
-- @warnings@, and @sources@ and @sourced@ of @mempool@), and the @node@
-- section put in, with @ok@ and @text@ of the whole as the next type
-- works them out. Stage 6 replaces it with the JSON of the next type.
module Haskoin.Store.NodeHealth
  ( NodeHealth (..),
    NodeState (..),
    following,
    nodeOK,
    nodeJSON,
    nodeProblems,
    healthOK,
    healthBody,
  )
where

import Control.Concurrent.STM (STM)
import Data.Aeson (Value, object, toJSON, (.=))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Store.Data
  ( BlockHealth (..),
    ConsensusHealth,
    DatabaseHealth (..),
    HealthCheck (..),
    MempoolHealth (..),
    DatabaseWrites (..),
    blocksText,
    databaseText,
    isOK,
    lastBlockText,
    redisText,
  )

-- | What the health of a store says of the parts that take its blocks and
-- its transactions from its node, read when a check runs or a request
-- comes.
data NodeHealth = NodeHealth
  { -- | how the store stands with its node, the @node@ section of
    -- @\/health@
    node :: !(IO NodeState),
    -- | the stop of the follower, as the @consensus@ field of the present
    -- t'Haskoin.Store.Data.HealthCheck' says it: sound while the store
    -- follows its node, with why it stopped otherwise. Stage 6 maps it
    -- onto @following@ of the @node@ section, and removes it
    consensus :: !(STM ConsensusHealth),
    -- | how the mempool stands with the node's (@mempool@ of @\/health@)
    mempool :: !(STM MempoolHealth),
    -- | the transactions of the node's mempool that the mirror asked for
    -- and has not taken in yet (@pending-txs@ of @\/health@)
    pending :: !(STM Int),
    -- | a request of @\/health@ came: the store probes its link
    -- ('Haskoin.Store.Node.Link.nodeAsked'), and answers without waiting
    -- for it. Only a request calls it, never a clock: the health that the
    -- web server works out by itself does not
    asked :: !(IO ())
  }

-- | How a store stands with its node: four checks, each one word that
-- says what true means, and two facts of how the store is set up with
-- it. The same fields, with the same meaning, as @NodeHealth@ of the next
-- haskoin-store-data, and why the follower stopped, for the text.
data NodeState = NodeState
  { -- | the node answers its JSON-RPC: its last call answered
    rpc :: !Bool,
    -- | the subscription to the ZeroMQ messages of the node is made
    zmq :: !Bool,
    -- | the node is out of its initial block download, as it last said
    synced :: !Bool,
    -- | the store runs the node itself: never yet
    embedded :: !Bool,
    -- | the store reads the block files of its node and keeps none of its
    -- own
    shared :: !Bool,
    -- | why the follower stopped, while it is stopped, in one sentence for
    -- an operator: @following@ of the section is that it is not
    -- ('following')
    stop :: !(Maybe Text)
  }
  deriving (Eq, Show)

-- | Whether the store follows its node's chain: its follower has not
-- stopped.
following :: NodeState -> Bool
following n = isNothing n.stop

-- | Whether the node passes its checks: it answers, its messages arrive,
-- it has the chain of the network, and the store follows it. The two
-- facts decide nothing.
nodeOK :: NodeState -> Bool
nodeOK n = n.rpc && n.zmq && n.synced && following n

-- | The @node@ section of @\/health@: the six fields, @ok@ and a @text@
-- for people, and @stop@, why the follower stopped, exactly when
-- @following@ is false.
nodeJSON :: NodeState -> Value
nodeJSON n =
  object $
    [ "rpc" .= n.rpc,
      "zmq" .= n.zmq,
      "synced" .= n.synced,
      "following" .= following n,
      "embedded" .= n.embedded,
      "shared" .= n.shared,
      "ok" .= nodeOK n,
      "text" .= nodeText n
    ]
      <> ["stop" .= why | Just why <- [n.stop]]

-- | How the store stands with its node, for people: each of its checks,
-- then how the store is set up with it.
nodeText :: NodeState -> Text
nodeText n =
  T.unwords
    [ if n.rpc then "The node answers its RPC." else noRpcText,
      if n.zmq then "Its ZeroMQ messages arrive." else noZmqText,
      if n.synced then "It is out of its initial block download." else downloadText,
      maybe "The store follows its chain." stoppedText n.stop,
      if n.embedded then "The store runs the node itself." else "The node runs apart from the store.",
      if n.shared
        then "The store reads the node's block files and keeps none of its own."
        else "The store keeps block files of its own."
    ]

-- | What is wrong with the node of a store, for the text of the whole
-- store: only the checks that fail.
nodeProblems :: NodeState -> Text
nodeProblems n =
  T.unwords $
    [noRpcText | not n.rpc]
      <> [noZmqText | not n.zmq]
      <> [downloadText | not n.synced]
      <> [stoppedText why | Just why <- [n.stop]]

noRpcText :: Text
noRpcText = "The node does not answer its RPC: the store can read nothing more from it until it does."

noZmqText :: Text
noZmqText =
  "The store is not subscribed to the ZeroMQ messages of the node: \
  \it may miss new blocks and transactions until it is."

downloadText :: Text
downloadText =
  "The node is in its initial block download: its chain is behind the network's, and so is the store's."

stoppedText :: Text -> Text
stoppedText why = "The store stopped following the node's chain: " <> why

-- | Whether a store is healthy, as the next haskoin-store-data decides it:
-- its node passes its checks, the database keeps up with the node's
-- headers, the best header is recent, and the database takes writes. The
-- age of the last transaction and the transactions on their way say
-- something of the mempool, and decide nothing.
healthOK :: HealthCheck -> NodeState -> Bool
healthOK h n = nodeOK n && isOK h.blocks && isOK h.lastBlock && all isOK h.database

-- | The body of @\/health@, from the checks and how the store stands with
-- its node: see the head of the module.
healthBody :: HealthCheck -> NodeState -> Value
healthBody h n = case toJSON h of
  A.Object o ->
    A.Object
      . KeyMap.insert "node" (nodeJSON n)
      . KeyMap.insert "ok" (toJSON (healthOK h n))
      . KeyMap.insert "text" (A.String (healthText h n))
      . adjust "mempool" mempoolOnly
      . flip (foldr KeyMap.delete) ["peers", "consensus", "warnings"]
      $ o
  other -> other
  where
    adjust k f m = maybe m (\v -> KeyMap.insert k (f v) m) (KeyMap.lookup k m)
    mempoolOnly = \case
      A.Object m ->
        A.Object
          . KeyMap.insert "text" (A.String (mempoolText m'))
          . flip (foldr KeyMap.delete) ["sources", "sourced"]
          $ m
      other -> other
    m' = h.mempool

-- | What the health of the whole store says, for people, as the next
-- haskoin-store-data says it.
healthText :: HealthCheck -> NodeState -> Text
healthText h n
  | null problems =
      T.unwords $
        [ "The store is healthy:",
          "it has every block of its node up to height " <> T.pack (show h.blocks.headers) <> case h.redis of
            Just True -> ", and its Redis answers."
            _ -> "."
        ]
          <> [slow | Just d <- [h.database], d.writes == WritesDelayed]
          <> [syncingText | Just m <- [h.mempool], not m.synced]
  | otherwise = "The store is not healthy. " <> T.unwords problems
  where
    slow = "RocksDB delays writes while it compacts the database."
    problems =
      [nodeProblems n | not (nodeOK n)]
        <> [blocksText h.blocks | not (isOK h.blocks)]
        <> [lastBlockText h.lastBlock | not (isOK h.lastBlock)]
        <> [databaseText d | Just d <- [h.database], not (isOK d)]
        <> [redisText False | h.redis == Just False]

syncingText :: Text
syncingText = "Its mempool is not synced yet: it has not taken in all that its node has."

-- | How the store stands with the mempool of its node, for people.
mempoolText :: Maybe MempoolHealth -> Text
mempoolText Nothing = ""
mempoolText (Just m) =
  T.unwords $
    [if m.synced then "The shared mempool holds what the node's holds." else syncingText]
      <> ["It may have missed some, and is about to read the node's mempool again." | m.dirty]
      <> [ T.unwords
             [ T.pack (show m.known),
               if m.known == 1 then "transaction is" else "transactions are",
               "on the way to the shared mempool,",
               T.pack (show m.held) <> " held."
             ]
         | m.known > 0
         ]
