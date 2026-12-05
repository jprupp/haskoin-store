{-# LANGUAGE MultiWayIf #-}

-- |
-- Module      : Haskoin.Store.Resolve
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a store follows and where it keeps its fleet's data, decided at
-- its start from what the user gave and what the machine has: pure, so
-- that its whole table is tested (@Haskoin.Store.ResolveSpec@). The
-- effects, looking and starting, are in "Haskoin.Store.Start".
--
-- = The rule, the owner's
--
-- A store started with no argument at all finds or provides everything
-- that it needs:
--
-- * __The node.__ A node given (@--node-rpc@) is followed. Else the store
--   looks where the user's own @bitcoin-cli@ would, with no argument
--   ("Haskoin.Bitcoind.Local"): the default data directory of the user who
--   runs it, its @bitcoin.conf@ and its cookie. A node that answers there
--   is followed. Only when NOTHING runs there does the store run a node of
--   its own, in a container that it owns while it runs
--   ("Haskoin.Store.Container.Node"). Anything else that answers is an
--   error that says what it is and what to do: credentials refused, files
--   that the store's user cannot read, a node of another chain or
--   network, a pruned node; so is a @bitcoin.conf@ that the node would not
--   start with. The store does not start a second node beside one that
--   the user runs: that would be a node of 200 GB that nobody asked for,
--   whose peer-to-peer port collides with the first. @--own-node@ skips
--   the look, for a store that needs another node than the user's, such as
--   a store of Bitcoin Cash on a machine that runs Bitcoin Core in
--   @~\/.bitcoin@.
-- * __The peers.__ @--peer@ is for the store's own node only, which then
--   connects to them and to no other ('Haskoin.Store.Container.Node.P2pOnly').
--   A node of the user's has the peers of its own configuration: with
--   one, @--peer@ is an error that says so.
-- * __The published RPC.__ @NODE_RPC_USER@ and @NODE_RPC_PASSWORD@ publish
--   the RPC of the store's own node on 127.0.0.1, for the user's tools.
--   With a node of the user's they are an error: the store cannot publish
--   a node that it does not run, and its credentials for the user's node
--   are those of @--node-rpc@ or of the node's own files. Taking them as
--   the credentials of the user's node instead would give one pair of
--   variables two meanings, decided by what the store happens to find.
-- * __Redis.__ An address given (@--redis-url@) is used as it is. Else a
--   Redis that answers on the default port is used, and one that cannot
--   be used is an error; only when nothing listens there does the store
--   run its own Valkey ("Haskoin.Store.Container.RedisChoice").
--
-- Podman is needed only for a container to start ('needsPodman').
--
-- = The network
--
-- The owner's rule: a store given no network (@--net@) runs the network
-- of the node that it follows. A user who runs a Bitcoin Cash Node in the
-- default data directory runs the store for Bitcoin Cash, whatever ran
-- there before: the node that answers decides, by what it says it is (its
-- @subversion@, "Haskoin.Bitcoind.Local") and the @chain@ of its
-- @getblockchaininfo@, and nothing left by an earlier run is consulted.
-- So does the node of @--node-rpc@. A network given is never overridden:
-- a node that answers and is of another chain or network is an error, with
-- the two ways out. With no node to follow and no network given, the
-- store's own node runs 'defaultNetwork'.
--
-- = Looking with no network given
--
-- The two nodes read @bitcoin.conf@ by different rules: a file of Bitcoin
-- Cash Node with @chipnet=1@ is a file of main for Bitcoin Core, which
-- ignores the option, and one with @testnet4=1@ names port 28332 to one
-- node and 48332 to the other. So the store reads the files by both rules
-- ('Haskoin.Bitcoind.Local.findDefaultNodes'), probes each reading, and
-- decides from what answers ('lookOfReadings'):
--
-- * one node answers: that node, of the kind and chain that it says;
-- * both readings reach the same node (the same RPC): that node;
-- * two different nodes answer: an error that names both, and asks for
--   @--net@ or @--node-rpc@; the store never chooses between them;
-- * something answers and cannot be followed (credentials refused, files
--   unreadable, not a node): the error of that;
-- * nothing answers and every reading read the files: nothing runs, and
--   the store runs its own node;
-- * nothing answers and some reading failed: nothing runs if the other
--   kind read the files, since a file that one node refuses is the other
--   node's; when both kinds refuse the files, the error of Bitcoin Core's
--   reading, since no node starts with them, and a store that ran its own
--   node beside a broken configuration would hide it.
--
-- = A node loaded from a snapshot
--
-- A Bitcoin Core node given a UTXO snapshot (@loadtxoutset@, assumeutxo)
-- runs two chain states until it has checked the snapshot: one from the
-- snapshot's block up, which it uses at once, and one from the genesis
-- block, which downloads and checks the blocks below the snapshot in the
-- background. Until that ends, the node does not have the blocks below
-- the snapshot, which the store reads, one by one, from its files; and the
-- coins of its tip are the snapshot's, which no block of the node has
-- proven yet. The store takes the conservative way: such a node is not
-- followed ('SnapshotUnvalidated', from @getchainstates@ by
-- 'unvalidatedSnapshot'), and the refusal says to start the store once
-- the node has checked its snapshot. A node whose snapshot is checked has
-- every block, and is followed as any other. Bitcoin Cash Node has no
-- snapshots.
--
-- = A node that is starting
--
-- A node that answers that it is starting (the warm-up of its RPC, while
-- it loads its block index) runs, so it is not "nothing"; but it does not
-- yet say what it is. "Haskoin.Store.Start" asks it again, every second
-- as the link asks a node that is down, until it says, and logs why: the
-- decision here is made on what a node said of itself.
module Haskoin.Store.Resolve
  ( -- * What the user gave
    Given (..),
    noArguments,
    defaultNetwork,

    -- * The node
    FirstStep (..),
    firstStep,
    Look (..),
    Reading (..),
    lookOfReadings,
    afterLook,
    afterGiven,
    NodePlan (..),
    networkOfNode,
    nodeNetworkFor,
    unvalidatedSnapshot,

    -- * Redis
    RedisPlan (..),
    redisPlan,

    -- * Both
    needsPodman,

    -- * Refusals
    Refusal (..),
    describeRefusal,
  )
where

import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.List (find, nubBy)
import Data.List.NonEmpty (NonEmpty, nonEmpty)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (Network (..), netByName)
import Haskoin.Bitcoind.Config
  ( Chain (..),
    ConfigError (..),
    NodeNetwork (..),
    chainName,
    chainOfName,
    chainsOf,
    describeConfigError,
    nodeName,
  )
import Haskoin.Bitcoind.Endpoint (describeEndpoint)
import Haskoin.Bitcoind.Local (LocalNode (..), NodeFacts (..), Probe (..), configPath, describeProbe)
import Haskoin.Bitcoind.Rpc (NodeKind (..), RpcConfig (..))
import Haskoin.Store.Container.Node (Peer, peerArgument)
import Haskoin.Store.Container.RedisChoice (RedisChoice (..), RedisProblem)

-- | What the user gave that decides what the store follows.
data Given = Given
  { -- | the network (@--net@), or none: then the node's
    network :: !(Maybe NodeNetwork),
    -- | the node to follow (@--node-rpc@)
    node :: !(Maybe RpcConfig),
    -- | run the store's own node, and look for none (@--own-node@)
    ownNode :: !Bool,
    -- | the peers of the store's own node (@--peer@), and no other
    peers :: ![Peer],
    -- | credentials to publish the RPC of the store's own node with
    -- (@NODE_RPC_USER@ and @NODE_RPC_PASSWORD@)
    published :: !Bool
  }
  deriving (Eq, Show)

-- | A store started with no argument.
noArguments :: Given
noArguments =
  Given {network = Nothing, node = Nothing, ownNode = False, peers = [], published = False}

-- | The network of the store's own node when neither the user nor a node
-- says one. The owner's rule: the default is the largest network, which
-- today is Bitcoin (@btc@, Bitcoin Core on main). This is the one place
-- that says it; until this release the default of @--net@ was @bch@.
defaultNetwork :: NodeNetwork
defaultNetwork = NodeNetwork BitcoinCore Main

-- | What the store does first.
data FirstStep
  = -- | stop, for this
    Refuse !Refusal
  | -- | ask the node given what it is, and decide with 'afterGiven'
    AskGiven !RpcConfig
  | -- | look for the user's node, and decide with 'afterLook'
    LookLocally
  | -- | the store's own node, of this network, and nothing to look for
    Decided !NodeNetwork !NodePlan
  deriving (Eq, Show)

-- | What the look for the user's node found, once nothing there was
-- starting any more.
data Look
  = -- | a configuration that no node starts with
    LookRefused !ConfigError
  | -- | nothing runs there ('NotRunning')
    NothingRuns !LocalNode
  | -- | a node answers, and what it said of itself: the node wanted or
    -- another ('Answering', 'OtherNode')
    Found !LocalNode !NodeFacts
  | -- | something answers there that cannot be followed: refused
    -- credentials, unreadable files, an answer that is no node's
    -- ('CredentialsRefused', 'Unreadable', 'ProbeFailed')
    Unusable !LocalNode !Probe
  deriving (Eq, Show)

-- | One reading of the user's files, by the rules of one node, with no
-- network given ('Haskoin.Bitcoind.Local.findDefaultNodes'): refused, or
-- read, with what answers there once nothing there is starting.
data Reading
  = ReadingRefused !NodeKind !ConfigError
  | Read !NodeKind !LocalNode !Probe
  deriving (Eq, Show)

-- | The look with no network given, from the readings of both kinds,
-- Bitcoin Core's first: see the head of the module. Pure.
lookOfReadings :: [Reading] -> Either Refusal Look
lookOfReadings readings =
  case distinctAnswers of
    [(l, f)] -> Right (Found (rightReading l f) f)
    (l1, f1) : (l2, f2) : _ -> Left (TwoNodes l1 f1 l2 f2)
    [] -> case [(l, p) | Read _ l p <- readings, unusable p] of
      (l, p) : _ -> Right (Unusable l p)
      [] -> case ([l | Read _ l _ <- readings], [e | ReadingRefused _ e <- readings]) of
        (l : _, _) -> Right (NothingRuns l)
        ([], e : _) -> Right (LookRefused e)
        ([], []) -> Left (NoReading)
  where
    answers = [(l, f) | Read _ l p <- readings, Just f <- [answered p]]
    -- two readings that reach one RPC reach one node
    distinctAnswers = nubBy (\(a, _) (b, _) -> a.rpc == b.rpc) answers
    answered = \case
      Answering f -> Just f
      OtherNode f -> Just f
      _ -> Nothing
    unusable = \case
      NotRunning _ -> False
      Answering _ -> False
      OtherNode _ -> False
      _ -> True
    -- the reading of the kind that answered, when it reaches the same RPC:
    -- its data directory and blocks are read by that node's rules
    rightReading l f =
      case [l' | Read k l' _ <- readings, Just k == f.kind, l'.rpc == l.rpc] of
        l' : _ -> l'
        [] -> l

-- | What the store follows.
data NodePlan
  = -- | the node given
    FollowGiven !RpcConfig
  | -- | the user's node, found where its @bitcoin-cli@ finds it
    FollowFound !LocalNode
  | -- | a node of its own, connected to these peers alone, or to the
    -- network
    RunOwn !(Maybe (NonEmpty Peer))
  deriving (Eq, Show)

-- | Why the store does not start. Each says what the user can do
-- ('describeRefusal').
data Refusal
  = -- | @--own-node@ with @--node-rpc@
    OwnNodeAndGiven
  | -- | @--peer@ with a node of the user's: given, or found
    PeersForeign ![Peer] !(Maybe LocalNode)
  | -- | @NODE_RPC_USER@ and @NODE_RPC_PASSWORD@ with a node of the
    -- user's: given, or found
    PublishedForeign !(Maybe LocalNode)
  | -- | a @bitcoin.conf@ that the node would not start with
    LocalConfigBroken !ConfigError
  | -- | something answers where the user's node is and refuses its
    -- credentials
    LocalCredentialsRefused !LocalNode
  | -- | the cookie, or a folder on its way, cannot be read: the path, why
    LocalUnreadable !LocalNode !FilePath !Text
  | -- | a node answers, of another chain or network than the one given:
    -- the node found ('Nothing' for that of @--node-rpc@), what it said,
    -- and the network given
    OtherNetwork !(Maybe LocalNode) !NodeFacts !NodeNetwork
  | -- | a node answers that is neither Bitcoin Core nor Bitcoin Cash Node,
    -- or runs a network that the store does not index: what it said
    UnknownNetwork !(Maybe LocalNode) !NodeFacts
  | -- | the node is pruned
    Pruned !(Maybe LocalNode) !NodeFacts
  | -- | a node that runs from a snapshot that it has not checked yet: the
    -- node found ('Nothing' for that of @--node-rpc@), and the hash of the
    -- snapshot's block
    SnapshotUnvalidated !(Maybe LocalNode) !Text
  | -- | the node answered with something else
    LocalProbeFailed !LocalNode !Probe
  | -- | with no network given, two different nodes answer where the two
    -- readings of the files say: each, and what it said
    TwoNodes !LocalNode !NodeFacts !LocalNode !NodeFacts
  | -- | no reading of the files at all: a list of readings that is empty
    NoReading
  | -- | the Redis on the default port cannot be used
    RedisRefused !RedisProblem
  deriving (Eq, Show)

-- | What the store does first, from what was given: see the head of the
-- module. Pure.
firstStep :: Given -> FirstStep
firstStep g = case (g.node, g.ownNode) of
  (Just _, True) -> Refuse OwnNodeAndGiven
  (Just rpc, False)
    | not (null g.peers) -> Refuse (PeersForeign g.peers Nothing)
    | g.published -> Refuse (PublishedForeign Nothing)
    | otherwise -> AskGiven rpc
  (Nothing, True) -> Decided (ownNetwork g) (RunOwn (nonEmpty g.peers))
  (Nothing, False) -> LookLocally

-- | The network of the store's own node: the one given, or the default.
ownNetwork :: Given -> NodeNetwork
ownNetwork g = maybe defaultNetwork id g.network

-- | The decision once the user's node was looked for. Pure.
afterLook :: Given -> Look -> Either Refusal (NodeNetwork, NodePlan)
afterLook g = \case
  LookRefused e -> Left (LocalConfigBroken e)
  NothingRuns _ -> Right (ownNetwork g, RunOwn (nonEmpty g.peers))
  Unusable local probe -> Left $ case probe of
    CredentialsRefused -> LocalCredentialsRefused local
    Unreadable path why -> LocalUnreadable local path why
    _ -> LocalProbeFailed local probe
  Found local facts -> do
    net <- networkSaid g (Just local) facts
    if
      | not (null g.peers) -> Left (PeersForeign g.peers (Just local))
      | g.published -> Left (PublishedForeign (Just local))
      | otherwise -> Right (net, FollowFound local)

-- | The decision once the node given said what it is. Pure.
afterGiven :: Given -> RpcConfig -> NodeFacts -> Either Refusal (NodeNetwork, NodePlan)
afterGiven g rpc facts = (,FollowGiven rpc) <$> networkSaid g Nothing facts

-- | The network of a node that answered, checked against the network
-- given, and a node that the store can follow: not pruned.
networkSaid :: Given -> Maybe LocalNode -> NodeFacts -> Either Refusal NodeNetwork
networkSaid g local facts = do
  said <- maybe (Left (UnknownNetwork local facts)) Right (nodeNetworkSaid facts)
  case g.network of
    Just wanted | wanted /= said -> Left (OtherNetwork local facts wanted)
    _ | facts.pruned -> Left (Pruned local facts)
    _ -> case networkOfNode said of
      Nothing -> Left (UnknownNetwork local facts)
      Just _ -> Right said

-- | The node and network that a node says it runs, if it is one of the
-- two nodes and the chain is one of that node's.
nodeNetworkSaid :: NodeFacts -> Maybe NodeNetwork
nodeNetworkSaid facts = do
  kind <- facts.kind
  NodeNetwork kind <$> chainOfName kind facts.chain

-- | The network of haskoin-core of a node's network, if the store indexes
-- it: signet, scalenet and chipnet it does not.
networkOfNode :: NodeNetwork -> Maybe Network
networkOfNode (NodeNetwork kind chain) = netByName =<< name
  where
    name = case (kind, chain) of
      (BitcoinCore, Main) -> Just "btc"
      (BitcoinCore, Testnet3) -> Just "btctest"
      (BitcoinCore, Testnet4) -> Just "btctest4"
      (BitcoinCore, Regtest) -> Just "btcreg"
      (BitcoinCashNode, Main) -> Just "bch"
      (BitcoinCashNode, Testnet3) -> Just "bchtest3"
      (BitcoinCashNode, Testnet4) -> Just "bchtest4"
      (BitcoinCashNode, Regtest) -> Just "bchreg"
      _ -> Nothing

-- | The node's network of a network of haskoin-core, if a node of the
-- store runs it: the inverse of 'networkOfNode'.
nodeNetworkFor :: Network -> Maybe NodeNetwork
nodeNetworkFor net =
  find
    (\n -> fmap (.name) (networkOfNode n) == Just net.name)
    [NodeNetwork k c | k <- [BitcoinCore, BitcoinCashNode], c <- chainsOf k]

-- | The block of a snapshot that a node has not checked yet, from its
-- answer to @getchainstates@: the @snapshot_blockhash@ of a chain state
-- that is not @validated@. Pure.
unvalidatedSnapshot :: Value -> Maybe Text
unvalidatedSnapshot = \case
  Object o
    | Just (Array states) <- KeyMap.lookup "chainstates" o ->
        case [ h
             | Object c <- toList states,
               KeyMap.lookup "validated" c == Just (Bool False),
               Just (String h) <- [KeyMap.lookup "snapshot_blockhash" c]
             ] of
          h : _ -> Just h
          [] -> Nothing
  _ -> Nothing

-- | Where the store keeps its fleet's data.
data RedisPlan
  = -- | this Redis, by its address as the store reads it
    UseRedis !String
  | -- | a Valkey of its own
    RunValkey
  deriving (Eq, Show)

-- | The Redis to use, from the choice of
-- 'Haskoin.Store.Container.RedisChoice.chooseRedis'. Pure.
redisPlan :: Either RedisProblem RedisChoice -> Either Refusal RedisPlan
redisPlan = \case
  Left problem -> Left (RedisRefused problem)
  Right (UserRedis url) -> Right (UseRedis (T.unpack url))
  Right (FoundRedis host port) -> Right (UseRedis ("redis://" <> bracketed host <> ":" <> show port))
  Right OwnValkey -> Right RunValkey
  where
    bracketed h = if ':' `elem` h then "[" <> h <> "]" else h

-- | Whether a plan starts a container, and so needs Podman.
needsPodman :: NodePlan -> RedisPlan -> Bool
needsPodman n r = case (n, r) of
  (RunOwn _, _) -> True
  (_, RunValkey) -> True
  _ -> False

-- | A refusal in words for the user: what was found, and the ways out.
describeRefusal :: Refusal -> Text
describeRefusal = \case
  OwnNodeAndGiven ->
    "--own-node (or OWN_NODE) and --node-rpc (or NODE_RPC) contradict each other: \
    \give --node-rpc to follow a node of yours, or --own-node to run one of the store's own"
  PeersForeign ps found ->
    T.unwords
      [ "--peer (or PEERS) is for the store's own node, which then connects to",
        T.intercalate ", " (map (T.pack . peerArgument) ps),
        "and to no other; the store follows",
        maybe "the node of --node-rpc" (\l -> "the node that it found, " <> where' l <> ",") found,
        "whose peers are its own to set (connect= in its configuration).",
        "Leave out --peer, or give --own-node to run the store's own node with those peers."
      ]
  PublishedForeign found ->
    T.unwords
      [ "NODE_RPC_USER and NODE_RPC_PASSWORD publish the RPC of the store's own node;",
        "the store follows",
        maybe "the node of --node-rpc" (\l -> "the node that it found, " <> where' l <> ",") found,
        "which it does not run, and whose RPC is the node's own to open.",
        "Unset them, or give --own-node to run the store's own node with its RPC published."
      ]
  LocalConfigBroken e ->
    T.unwords
      [ "The configuration of the user's node cannot be used:",
        describeConfigError e <> ".",
        "The store looks for the user's node where bitcoin-cli does, and a node would not start with it.",
        wayOut
      ]
  LocalCredentialsRefused l ->
    T.unwords
      [ "Something answers at",
        where' l,
        "and refuses the credentials of",
        credentialsOf l <> ":",
        "it is not the node of that configuration, or the configuration changed since it started.",
        wayOut
      ]
  LocalUnreadable l path why ->
    T.unwords
      [ "The user's node is at",
        where' l <> ",",
        "and this user cannot read",
        T.pack path,
        "(" <> why <> "):",
        "the node runs as another user, or keeps its files from others.",
        "Let this user read the node's data directory (setfacl, as the README says), or",
        wayOut
      ]
  OtherNetwork l facts wanted ->
    T.unwords
      [ "The node that answers",
        maybe "at --node-rpc" (\x -> "at " <> where' x) l,
        "is",
        facts.subversion,
        "on",
        facts.chain <> ",",
        "and the store was given --net for",
        nodeName wanted.kind,
        "on",
        maybe "another network" id (chainName wanted) <> ".",
        "Leave out --net to follow that node on its network, or",
        wayOut
      ]
  UnknownNetwork l facts ->
    T.unwords
      [ "The node that answers",
        maybe "at --node-rpc" (\x -> "at " <> where' x) l,
        "is",
        facts.subversion,
        "on",
        facts.chain <> ":",
        "the store follows Bitcoin Core on main, test, testnet4 and regtest,",
        "and Bitcoin Cash Node on main, test, test4 and regtest.",
        wayOut
      ]
  Pruned l _ ->
    T.unwords
      [ "The node",
        maybe "of --node-rpc" (\x -> "at " <> where' x) l,
        "is pruned: it does not have every block that the store reads.",
        "Run it without prune, or",
        wayOut
      ]
  SnapshotUnvalidated l base ->
    T.unwords
      [ "The node",
        maybe "of --node-rpc" (\x -> "at " <> where' x) l,
        "runs from an assumeutxo snapshot of block",
        base,
        "that it has not checked yet: it does not have the blocks below it, which the store reads.",
        "Start the store once the node's getchainstates shows one chain state, validated; or",
        wayOut
      ]
  TwoNodes l1 f1 l2 f2 ->
    T.unwords
      [ "Two nodes answer where bitcoin-cli would look:",
        f1.subversion,
        "on",
        f1.chain,
        "at",
        where' l1 <> ",",
        "and",
        f2.subversion,
        "on",
        f2.chain,
        "at",
        where' l2 <> ".",
        "The store does not choose between them: give --net for the network to follow,",
        "or --node-rpc (or NODE_RPC) for the node."
      ]
  NoReading -> "Haskoin.Store.Resolve: the user's files were read by no node's rules"
  LocalProbeFailed l probe ->
    T.unwords
      [ "The store cannot tell what answers at",
        where' l <> ":",
        describeProbe probe <> ".",
        wayOut
      ]
  RedisRefused problem -> T.pack (show problem)
  where
    wayOut =
      "Give --node-rpc (or NODE_RPC) for the node to follow, or --own-node (or OWN_NODE) \
      \to run the store's own node in a container."
    where' l =
      T.pack (describeEndpoint l.rpc.endpoint)
        <> maybe "" (\p -> " (" <> T.pack p <> ")") (configPath l.configFile)
    credentialsOf l = case configPath l.configFile of
      Just p -> "its configuration " <> T.pack p
      Nothing -> "its cookie"
