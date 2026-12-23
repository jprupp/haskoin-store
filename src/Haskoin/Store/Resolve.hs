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
-- A store depends on a full node and on a Redis, and starts neither: it
-- follows those that it is told of, or finds those that already run on
-- its machine, and otherwise stops with an error that says what is
-- missing and what to set:
--
-- * __The node.__ A node given (@--node-rpc@) is followed. Else the store
--   looks where the user's own @bitcoin-cli@ would, with no argument
--   ("Haskoin.Bitcoind.Local"): the default data directory of the user who
--   runs it, its @bitcoin.conf@ and its cookie. A node that answers there
--   is followed. When nothing runs there, the store does not start
--   ('NodeMissing'). Anything else that answers is an error that says
--   what it is and what to do: credentials refused, files that the
--   store's user cannot read, a node of another chain or network, a
--   pruned node; so is a @bitcoin.conf@ that the node would not start
--   with.
-- * __Redis.__ An address given (@--redis-url@) is used as it is. Else a
--   Redis that answers on the default port is used, and one that cannot
--   be used is an error ("Haskoin.Store.RedisChoice"); when nothing
--   listens there, the store does not start ('RedisMissing').
--
-- Both refusals name the section of the README that describes a Podman
-- pod with the node, Valkey and the store ('podSection').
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
-- the two ways out.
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
--   the store does not start ('NodeMissing');
-- * nothing answers and some reading failed: nothing runs if the other
--   kind read the files, since a file that one node refuses is the other
--   node's; when both kinds refuse the files, the error of Bitcoin Core's
--   reading, since no node starts with them.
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
    fasterBlocksTimeOf,
    withFasterBlocksTime,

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
    redisPlan,

    -- * Refusals
    Refusal (..),
    describeRefusal,
    podSection,
  )
where

import Data.Bytewise.Json (Value (..))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Foldable (toList)
import Data.List (find, nubBy)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Haskoin (SChain (..), SomeNetwork (..), knownChain, netByName, setFasterBlocksTime)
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
import Haskoin.Store.RedisChoice (RedisChoice (..), RedisProblem)

-- | What the user gave that decides what the store follows.
data Given = Given
  { -- | the network (@--net@), or none: then the node's
    network :: !(Maybe NodeNetwork),
    -- | the node to follow (@--node-rpc@)
    node :: !(Maybe RpcConfig)
  }
  deriving (Eq, Show)

-- | The time that the user gave with @--upgrade2027-activation-time@, in
-- seconds since the epoch, as the field of the network holds it: one that
-- does not fit in 32 bits (a negative one, or one past the year 2106) is
-- refused, not cut.
fasterBlocksTimeOf :: Integer -> Either Text Word32
fasterBlocksTimeOf t
  | t < 0 || t > fromIntegral (maxBound :: Word32) =
      Left . T.unwords $
        [ "--upgrade2027-activation-time (UPGRADE2027_ACTIVATION_TIME):",
          T.pack (show t),
          "is not a time in seconds since the epoch, from 0 to",
          T.pack (show (maxBound :: Word32)) <> "."
        ]
  | otherwise = Right (fromIntegral t)

-- | The network with the time of its one-minute blocks that the user gave.
-- Bitcoin Cash regtest is the one network that takes it, as the one network
-- whose node is given a time (@-upgrade2027activationtime@ of Bitcoin Cash
-- Node), for a test that must reach the switch of the blocks. Any other
-- network is refused: a store that took another time than its node's
-- would price blocks wrongly without a word. With no time given, the
-- network as it is.
--
-- The network is still the one chosen at run time here: the store opens it
-- ('Haskoin.withNetwork') once it has its time.
withFasterBlocksTime :: Maybe Word32 -> SomeNetwork -> Either Text SomeNetwork
withFasterBlocksTime Nothing net = Right net
withFasterBlocksTime (Just t) (SomeNetwork net)
  | net.name == "bchreg", SBitcoinCash <- knownChain net = Right (SomeNetwork (setFasterBlocksTime t net))
  | otherwise =
      Left . T.unwords $
        [ "--upgrade2027-activation-time (UPGRADE2027_ACTIVATION_TIME) is for Bitcoin Cash regtest (bchreg) only,",
          "and the network is",
          T.pack net.name <> ".",
          "Leave it out: the network has the time that its node has."
        ]

-- | What the store does first.
data FirstStep
  = -- | ask the node given what it is, and decide with 'afterGiven'
    AskGiven !RpcConfig
  | -- | look for the user's node, and decide with 'afterLook'
    LookLocally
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
  deriving (Eq, Show)

-- | Why the store does not start. Each says what the user can do
-- ('describeRefusal').
data Refusal
  = -- | no node was given, and none runs where the user's @bitcoin-cli@
    -- would find it: where the store looked
    NodeMissing !LocalNode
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
  | -- | no Redis was set, and none answers on the default port: the port
    RedisMissing !Int
  deriving (Eq, Show)

-- | What the store does first, from what was given: see the head of the
-- module. Pure.
firstStep :: Given -> FirstStep
firstStep g = maybe LookLocally AskGiven g.node

-- | The decision once the user's node was looked for. Pure.
afterLook :: Given -> Look -> Either Refusal (NodeNetwork, NodePlan)
afterLook g = \case
  LookRefused e -> Left (LocalConfigBroken e)
  NothingRuns local -> Left (NodeMissing local)
  Unusable local probe -> Left $ case probe of
    CredentialsRefused -> LocalCredentialsRefused local
    Unreadable path why -> LocalUnreadable local path why
    _ -> LocalProbeFailed local probe
  Found local facts -> (,FollowFound local) <$> networkSaid g (Just local) facts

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
-- it: signet and scalenet it does not.
networkOfNode :: NodeNetwork -> Maybe SomeNetwork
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
      (BitcoinCashNode, Chipnet) -> Just "bchchip"
      (BitcoinCashNode, Regtest) -> Just "bchreg"
      _ -> Nothing

-- | The node's network of a network of haskoin-core, if a node of the
-- store runs it: the inverse of 'networkOfNode'.
nodeNetworkFor :: SomeNetwork -> Maybe NodeNetwork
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

-- | The address of the Redis to use, as the store reads it, from the
-- choice of 'Haskoin.Store.RedisChoice.chooseRedis' on a port. Pure.
redisPlan :: Int -> Either RedisProblem RedisChoice -> Either Refusal String
redisPlan port = \case
  Left problem -> Left (RedisRefused problem)
  Right (UserRedis url) -> Right (T.unpack url)
  Right (FoundRedis host found) -> Right ("redis://" <> bracketed host <> ":" <> show found)
  Right NoRedis -> Left (RedisMissing port)
  where
    bracketed h = if ':' `elem` h then "[" <> h <> "]" else h

-- | The section of the README that describes a Podman pod with the node,
-- Valkey and the store: what the refusals of a missing node or Redis
-- point to.
podSection :: Text
podSection = "\"Running in a Podman pod\""

-- | A refusal in words for the user: what was found, and the ways out.
describeRefusal :: Refusal -> Text
describeRefusal = \case
  NodeMissing l ->
    T.unwords
      [ "No node was given, and none runs where bitcoin-cli would find it: nothing answers at",
        where' l <> ".",
        "The store follows a full node of this machine, Bitcoin Core or Bitcoin Cash Node,",
        "and does not start one.",
        "Start the node with its ZeroMQ topics (the README, \"The node\"),",
        "or give --node-rpc (or NODE_RPC) for the node to follow.",
        "The README,",
        podSection <> ",",
        "describes a Podman pod with the node, Valkey and the store."
      ]
  RedisMissing port ->
    T.unwords
      [ "No Redis was set, and none answers on port",
        T.pack (show port),
        "of this machine (127.0.0.1 or ::1), the default port of Redis.",
        "The store keeps the tip, the mempool and the xpub cache of its fleet in Redis,",
        "and does not start one.",
        "Start Redis or Valkey on that port, or give --redis-url (or REDIS_URL) for the one to use.",
        "The README,",
        podSection <> ",",
        "describes a Podman pod with the node, Valkey and the store."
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
        "and Bitcoin Cash Node on main, test, test4, chip and regtest.",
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
    wayOut = "Give --node-rpc (or NODE_RPC) for the node to follow."
    where' l =
      T.pack (describeEndpoint l.rpc.endpoint)
        <> maybe "" (\p -> " (" <> T.pack p <> ")") (configPath l.configFile)
    credentialsOf l = case configPath l.configFile of
      Just p -> "its configuration " <> T.pack p
      Nothing -> "its cookie"
