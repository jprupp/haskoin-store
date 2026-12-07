-- |
-- Module      : Haskoin.Store.ResolveSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The decision of what a store follows, whole: every network given or
-- none, against every outcome of the look for the user's node and every
-- answer of a node given, with and without peers ("Haskoin.Store.Resolve").
-- The table of each is the rule of the module's head written out case by
-- case, so that a change of the code that changes a case shows here.
module Haskoin.Store.ResolveSpec (spec) where

import Data.Aeson (Value, object, (.=))
import Data.List.NonEmpty (nonEmpty)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (Network (..), allNets)
import Haskoin.Bitcoind.Config
  ( Chain (..),
    ConfigError (..),
    ConfigProblem (..),
    NodeNetwork (..),
    chainName,
    chainOfName,
    chainsOf,
  )
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Local
  ( Environment (..),
    LocalNode,
    NodeFacts (..),
    NotRunning (..),
    Platform (..),
    Probe (..),
    findLocalNode,
  )
import Haskoin.Bitcoind.Rpc (Credentials (..), NodeKind (..), RpcConfig (..), RpcError (..), password)
import Haskoin.Store.Container.Node (Peer, parsePeer)
import Haskoin.Store.Container.RedisChoice (RedisChoice (..), RedisProblem (..))
import Haskoin.Store.Resolve
import Test.Hspec

spec :: Spec
spec = do
  local <- runIO localNode
  other <- runIO otherNode
  describe "The default network" $ do
    it "is the largest, which today is Bitcoin: Bitcoin Core on main" $
      defaultNetwork `shouldBe` NodeNetwork BitcoinCore Main
    it "is the store's network btc" $
      (.name) <$> networkOfNode defaultNetwork `shouldBe` Just "btc"
  describe "The networks of the store and of the nodes" $ do
    it "match one to one, both ways, for every network of the store" $
      mapM_ (\net -> ((.name) <$> (networkOfNode =<< nodeNetworkFor net)) `shouldBe` Just net.name) allNets
    it "leave out signet, scalenet and chipnet, which the store does not index" $
      mapM_
        (\n -> networkOfNode n `shouldBe` Nothing)
        [NodeNetwork BitcoinCore Signet, NodeNetwork BitcoinCashNode Scalenet, NodeNetwork BitcoinCashNode Chipnet]
    it "are named by a node's chain as getblockchaininfo names it" $
      mapM_
        (\n -> (chainName n >>= chainOfName n.kind) `shouldBe` Just n.chain)
        allNodeNetworks
  describe "The first step" $ do
    it "is the look for the user's node, given nothing" $
      firstStep noArguments `shouldBe` LookLocally
    it "is the look for the user's node, given only a network or peers" $
      mapM_
        (\g -> firstStep g `shouldBe` LookLocally)
        [noArguments {network = n, peers = ps} | n <- givenNetworks, ps <- peerSets]
    it "asks the node given what it is, without peers, whatever the network given" $
      mapM_
        (\n -> firstStep noArguments {network = n, node = Just given} `shouldBe` AskGiven given)
        givenNetworks
    it "refuses peers with a node given" $
      mapM_
        ( \(n, ps) ->
            firstStep noArguments {network = n, node = Just given, peers = ps}
              `shouldBe` Refuse (PeersForeign ps Nothing)
        )
        [(n, ps) | n <- givenNetworks, ps <- peerSets, not (null ps)]
    it "refuses the credentials of a published RPC with a node given, after the peers" $ do
      firstStep noArguments {node = Just given, published = True} `shouldBe` Refuse (PublishedForeign Nothing)
      firstStep noArguments {node = Just given, published = True, peers = peers1}
        `shouldBe` Refuse (PeersForeign peers1 Nothing)
    it "publishes the RPC of the store's own node, with --own-node or when nothing runs" $ do
      firstStep noArguments {ownNode = True, published = True} `shouldBe` Decided defaultNetwork (RunOwn Nothing)
      afterLook noArguments {published = True} (NothingRuns local) `shouldBe` Right (defaultNetwork, RunOwn Nothing)
    it "refuses --own-node with a node given, whatever else is given" $
      mapM_
        (\g -> firstStep g `shouldBe` Refuse OwnNodeAndGiven)
        [ Given {network = n, node = Just given, ownNode = True, peers = ps, published = False}
        | n <- givenNetworks,
          ps <- peerSets
        ]
    it "runs the store's own node with --own-node, of the network given or the default, with the peers given" $
      mapM_
        ( \(n, ps) ->
            firstStep noArguments {network = n, ownNode = True, peers = ps}
              `shouldBe` Decided (maybe defaultNetwork id n) (RunOwn (nonEmpty ps))
        )
        [(n, ps) | n <- givenNetworks, ps <- peerSets]
  describe "The look with no network given, from both readings of the files" $ do
    let core = Read BitcoinCore local
        cash = Read BitcoinCashNode other
        refusedBy k = ReadingRefused k (ConfigError "bitcoin.conf" (Just 3) HashInPassword)
        notRunning = NotRunning (CannotConnect "refused")
        bch = facts BitcoinCashNode "chip"
    it "takes the one node that answers, of either reading" $ do
      lookOfReadings [core notRunning, cash (Answering bch)] `shouldBe` Right (Found other bch)
      lookOfReadings [core (OtherNode bch), refusedBy BitcoinCashNode] `shouldBe` Right (Found local bch)
    it "takes one node reached by both readings, with the reading of its own kind" $
      lookOfReadings [core (OtherNode bch), Read BitcoinCashNode local (Answering bch)]
        `shouldBe` Right (Found local bch)
    it "refuses two different nodes, and names both" $
      lookOfReadings [core (Answering (facts BitcoinCore "main")), cash (Answering bch)]
        `shouldBe` Left (TwoNodes local (facts BitcoinCore "main") other bch)
    it "says what answers and cannot be followed" $
      lookOfReadings [core notRunning, cash CredentialsRefused] `shouldBe` Right (Unusable other CredentialsRefused)
    it "finds nothing running when no reading reaches a node" $ do
      lookOfReadings [core notRunning, cash notRunning] `shouldBe` Right (NothingRuns local)
      lookOfReadings [refusedBy BitcoinCore, cash notRunning] `shouldBe` Right (NothingRuns other)
    it "refuses files that both nodes refuse, with Bitcoin Core's reason" $
      lookOfReadings [refusedBy BitcoinCore, refusedBy BitcoinCashNode]
        `shouldBe` Right (LookRefused (ConfigError "bitcoin.conf" (Just 3) HashInPassword))
  describe "After the look for the user's node" $ do
    it "follows the table, for every network given or none and every outcome" $
      mapM_
        (\(g, look) -> (g, look, afterLook g look) `shouldBe` (g, look, lookTable g look))
        [ (noArguments {network = n, peers = ps, published = pub}, look)
        | n <- givenNetworks,
          ps <- peerSets,
          pub <- [False, True],
          look <- looks local
        ]
    it "follows a Bitcoin Cash Node found with no network given, on Bitcoin Cash: the node decides" $
      afterLook noArguments (Found local (facts BitcoinCashNode "main"))
        `shouldBe` Right (NodeNetwork BitcoinCashNode Main, FollowFound local)
    it "never overrides a network given: a node of another is refused" $
      afterLook
        noArguments {network = Just (NodeNetwork BitcoinCore Main)}
        (Found local (facts BitcoinCashNode "main"))
        `shouldBe` Left
          (OtherNetwork (Just local) (facts BitcoinCashNode "main") (NodeNetwork BitcoinCore Main))
    it "runs the store's own node on the default network when nothing runs and none is given" $
      afterLook noArguments (NothingRuns local) `shouldBe` Right (defaultNetwork, RunOwn Nothing)
  describe "After the node given said what it is" $
    it "follows the table, for every network given or none and every answer" $
      mapM_
        (\(g, f) -> (g, f, afterGiven g given f) `shouldBe` (g, f, givenTable g f))
        [(noArguments {network = n, node = Just given}, f) | n <- givenNetworks, f <- allFacts]
  describe "A node loaded from an assumeutxo snapshot" $ do
    it "is not followed while it has not checked the snapshot" $
      unvalidatedSnapshot (chainstates [background, snapshot False])
        `shouldBe` Just "000000000000000000011b4e4f6c4b5b0e0f1e2d3c4b5a69788796a5b4c3d2e1"
    it "is followed once it has, or with no snapshot" $ do
      unvalidatedSnapshot (chainstates [snapshot True]) `shouldBe` Nothing
      unvalidatedSnapshot (chainstates [background]) `shouldBe` Nothing
  describe "The Redis" $ do
    it "is the one given, as given" $
      redisPlan (Right (UserRedis "redis://example:7000/2")) `shouldBe` Right (UseRedis "redis://example:7000/2")
    it "is the one found on the default port, by its address, an IPv6 one in brackets" $ do
      redisPlan (Right (FoundRedis "127.0.0.1" 6379)) `shouldBe` Right (UseRedis "redis://127.0.0.1:6379")
      redisPlan (Right (FoundRedis "::1" 6379)) `shouldBe` Right (UseRedis "redis://[::1]:6379")
    it "is the store's own Valkey when nothing listens there" $
      redisPlan (Right OwnValkey) `shouldBe` Right RunValkey
    it "is refused when what is on the default port cannot be used" $
      redisPlan (Left (DefaultSilent "127.0.0.1" 6379)) `shouldBe` Left (RedisRefused (DefaultSilent "127.0.0.1" 6379))
  describe "Podman" $
    it "is needed only for a container to start" $
      mapM_
        (\(n, r) -> needsPodman n r `shouldBe` (isOwn n || r == RunValkey))
        [ (n, r)
        | n <- [FollowGiven given, FollowFound local, RunOwn Nothing, RunOwn (nonEmpty peers1)],
          r <- [UseRedis "redis://x:1", RunValkey]
        ]
  describe "Each refusal" $
    it "names the ways out" $
      mapM_
        ( \r ->
            describeRefusal r `shouldSatisfy` \t ->
              any (`T.isInfixOf` t) ["--node-rpc", "--own-node", "--peer"]
        )
        (refusals local)
  where
    isOwn = \case
      RunOwn _ -> True
      _ -> False

-- | A node of the user's, as the look finds it in a home with nothing in
-- it: the values of its fields do not matter here, only that it is one.
localNode :: IO LocalNode
localNode =
  findLocalNode env (NodeNetwork BitcoinCore Main) >>= \case
    Right n -> return n
    Left e -> fail ("No node of the defaults in an empty home: " <> show e)
  where
    env = Environment {home = Just "/nonexistent/haskoin-store-resolve-spec", workingDirectory = "/", platform = Unix}

-- | Another node of the user's, at another port: as Bitcoin Cash Node
-- reads the files of 'localNode'.
otherNode :: IO LocalNode
otherNode =
  findLocalNode env (NodeNetwork BitcoinCashNode Chipnet) >>= \case
    Right n -> return n
    Left e -> fail ("No node of the defaults in an empty home: " <> show e)
  where
    env = Environment {home = Just "/nonexistent/haskoin-store-resolve-spec", workingDirectory = "/", platform = Unix}

-- | The node given (@--node-rpc@).
given :: RpcConfig
given = RpcConfig {endpoint = TcpEndpoint "127.0.0.1" 8332, credentials = UserPassword "u" (password "p")}

givenNetworks :: [Maybe NodeNetwork]
givenNetworks = Nothing : map Just allNodeNetworks

allNodeNetworks :: [NodeNetwork]
allNodeNetworks = [NodeNetwork k c | k <- [BitcoinCore, BitcoinCashNode], c <- chainsOf k]

peers1 :: [Peer]
peers1 = either (error . show) (: []) (parsePeer "192.0.2.1:8333")

peerSets :: [[Peer]]
peerSets = [[], peers1]

facts :: NodeKind -> Text -> NodeFacts
facts kind chain =
  NodeFacts
    { kind = Just kind,
      subversion = "/test/",
      version = 1,
      chain,
      pruned = False,
      initialBlockDownload = False
    }

-- | Every answer that matters: each network of each node, a chain that no
-- node names, a node that is neither, and a pruned node.
allFacts :: [NodeFacts]
allFacts =
  [facts n.kind name | n <- allNodeNetworks, Just name <- [chainName n]]
    <> [ facts BitcoinCore "nowhere",
         unknownKind,
         (facts BitcoinCore "main") {pruned = True},
         (facts BitcoinCashNode "test4") {pruned = True}
       ]

-- | A node that is neither Bitcoin Core nor Bitcoin Cash Node.
unknownKind :: NodeFacts
unknownKind =
  NodeFacts
    { kind = Nothing,
      subversion = "/other/",
      version = 1,
      chain = "main",
      pruned = False,
      initialBlockDownload = False
    }

looks :: LocalNode -> [Look]
looks local =
  [ LookRefused (ConfigError "bitcoin.conf" (Just 3) HashInPassword),
    NothingRuns local,
    Unusable local CredentialsRefused,
    Unusable local (Unreadable "/home/u/.bitcoin/.cookie" "permission denied"),
    Unusable local (ProbeFailed (RpcCannotConnect "a reset"))
  ]
    <> map (Found local) allFacts

-- | The rule after the look, written out.
lookTable :: Given -> Look -> Either Refusal (NodeNetwork, NodePlan)
lookTable g = \case
  LookRefused e -> Left (LocalConfigBroken e)
  NothingRuns _ -> Right (maybe defaultNetwork id g.network, RunOwn (nonEmpty g.peers))
  Unusable l CredentialsRefused -> Left (LocalCredentialsRefused l)
  Unusable l (Unreadable p why) -> Left (LocalUnreadable l p why)
  Unusable l p -> Left (LocalProbeFailed l p)
  Found l f -> case said f of
    Nothing -> Left (UnknownNetwork (Just l) f)
    Just s
      | Just w <- g.network, w /= s -> Left (OtherNetwork (Just l) f w)
      | f.pruned -> Left (Pruned (Just l) f)
      | not (isJust (networkOfNode s)) -> Left (UnknownNetwork (Just l) f)
      | not (null g.peers) -> Left (PeersForeign g.peers (Just l))
      | g.published -> Left (PublishedForeign (Just l))
      | otherwise -> Right (s, FollowFound l)

-- | The rule after a node given answered, written out.
givenTable :: Given -> NodeFacts -> Either Refusal (NodeNetwork, NodePlan)
givenTable g f = case said f of
  Nothing -> Left (UnknownNetwork Nothing f)
  Just s
    | Just w <- g.network, w /= s -> Left (OtherNetwork Nothing f w)
    | f.pruned -> Left (Pruned Nothing f)
    | not (isJust (networkOfNode s)) -> Left (UnknownNetwork Nothing f)
    | otherwise -> Right (s, FollowGiven given)

-- | The network that a node says it runs, by the names of the nodes.
said :: NodeFacts -> Maybe NodeNetwork
said f = do
  k <- f.kind
  case [n | n <- allNodeNetworks, n.kind == k, chainName n == Just f.chain] of
    n : _ -> Just n
    [] -> Nothing

refusals :: LocalNode -> [Refusal]
refusals local =
  [ OwnNodeAndGiven,
    PeersForeign peers1 Nothing,
    PeersForeign peers1 (Just local),
    PublishedForeign Nothing,
    PublishedForeign (Just local),
    LocalConfigBroken (ConfigError "bitcoin.conf" Nothing HashInPassword),
    LocalCredentialsRefused local,
    LocalUnreadable local "/x" "denied",
    OtherNetwork Nothing (facts BitcoinCore "main") (NodeNetwork BitcoinCashNode Main),
    OtherNetwork (Just local) (facts BitcoinCore "main") (NodeNetwork BitcoinCashNode Main),
    UnknownNetwork Nothing (facts BitcoinCore "signet"),
    Pruned (Just local) (facts BitcoinCore "main"),
    SnapshotUnvalidated (Just local) "00",
    LocalProbeFailed local (NotRunning (CannotConnect "refused")),
    TwoNodes local (facts BitcoinCore "main") local (facts BitcoinCashNode "main")
  ]

-- | An answer of @getchainstates@, as Bitcoin Core 32 gives it.
chainstates :: [Value] -> Value
chainstates cs = object ["headers" .= (900000 :: Int), "chainstates" .= cs]

-- | The chain state from the genesis block, which checks a snapshot.
background :: Value
background = object ["blocks" .= (512000 :: Int), "validated" .= True]

-- | The chain state of a snapshot, checked or not.
snapshot :: Bool -> Value
snapshot validated =
  object
    [ "blocks" .= (900000 :: Int),
      "snapshot_blockhash" .= ("000000000000000000011b4e4f6c4b5b0e0f1e2d3c4b5a69788796a5b4c3d2e1" :: Text),
      "validated" .= validated
    ]

-- | A store started with no argument.
noArguments :: Given
noArguments =
  Given {network = Nothing, node = Nothing, ownNode = False, peers = [], published = False}
