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
-- answer of a node given ("Haskoin.Store.Resolve").
-- The table of each is the rule of the module's head written out case by
-- case, so that a change of the code that changes a case shows here.
module Haskoin.Store.ResolveSpec (spec) where

import Data.Bytewise.Json (Value, object, (.=))
import Data.Either (isLeft)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (SomeNetwork (..), allNets, bchChip, bchRegTest, setFasterBlocksTime)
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
import Haskoin.Store.RedisChoice (RedisChoice (..), RedisProblem (..))
import Haskoin.Store.Resolve
import Test.Hspec

spec :: Spec
spec = do
  local <- runIO localNode
  other <- runIO otherNode
  describe "The networks of the store and of the nodes" $ do
    it "match one to one, both ways, for every network of the store" $
      mapM_ (\net -> ((.name) <$> (networkOfNode =<< nodeNetworkFor net)) `shouldBe` Just net.name) allNets
    it "leave out signet and scalenet, which the store does not index" $
      mapM_
        (\n -> networkOfNode n `shouldBe` Nothing)
        [NodeNetwork BitcoinCore Signet, NodeNetwork BitcoinCashNode Scalenet]
    it "give chipnet its own network, which testnet4 shares the genesis block and the magic with" $ do
      ((.name) <$> networkOfNode (NodeNetwork BitcoinCashNode Chipnet)) `shouldBe` Just "bchchip"
      ((.name) <$> networkOfNode (NodeNetwork BitcoinCashNode Testnet4)) `shouldBe` Just "bchtest4"
      nodeNetworkFor (SomeNetwork bchChip) `shouldBe` Just (NodeNetwork BitcoinCashNode Chipnet)
    it "are named by a node's chain as getblockchaininfo names it" $
      mapM_
        (\n -> (chainName n >>= chainOfName n.kind) `shouldBe` Just n.chain)
        allNodeNetworks
  describe "The first step" $ do
    it "is the look for the user's node, given nothing" $
      firstStep noArguments `shouldBe` LookLocally
    it "is the look for the user's node, given only a network" $
      mapM_ (\n -> firstStep noArguments {network = n} `shouldBe` LookLocally) givenNetworks
    it "asks the node given what it is, whatever the network given" $
      mapM_
        (\n -> firstStep noArguments {network = n, node = Just given} `shouldBe` AskGiven given)
        givenNetworks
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
        [(noArguments {network = n}, look) | n <- givenNetworks, look <- looks local]
    it "follows a Bitcoin Cash Node found with no network given, on Bitcoin Cash: the node decides" $
      afterLook noArguments (Found local (facts BitcoinCashNode "main"))
        `shouldBe` Right (NodeNetwork BitcoinCashNode Main, FollowFound local)
    it "never overrides a network given: a node of another is refused" $
      afterLook
        noArguments {network = Just (NodeNetwork BitcoinCore Main)}
        (Found local (facts BitcoinCashNode "main"))
        `shouldBe` Left
          (OtherNetwork (Just local) (facts BitcoinCashNode "main") (NodeNetwork BitcoinCore Main))
    it "refuses to start when nothing runs, and says where it looked" $
      mapM_
        (\n -> afterLook noArguments {network = n} (NothingRuns local) `shouldBe` Left (NodeMissing local))
        givenNetworks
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
      redisPlan 6379 (Right (UserRedis "redis://example:7000/2")) `shouldBe` Right "redis://example:7000/2"
    it "is the one found on the default port, by its address, an IPv6 one in brackets" $ do
      redisPlan 6379 (Right (FoundRedis "127.0.0.1" 6379)) `shouldBe` Right "redis://127.0.0.1:6379"
      redisPlan 6379 (Right (FoundRedis "::1" 6379)) `shouldBe` Right "redis://[::1]:6379"
    it "is missing when nothing listens there, and the store does not start" $
      redisPlan 6390 (Right NoRedis) `shouldBe` Left (RedisMissing 6390)
    it "is refused when what is on the default port cannot be used" $
      redisPlan 6379 (Left (DefaultSilent "127.0.0.1" 6379))
        `shouldBe` Left (RedisRefused (DefaultSilent "127.0.0.1" 6379))
  describe "The time of the one-minute blocks" $ do
    it "is read as seconds from 0 to 2^32 - 1, and any other number is refused" $ do
      fasterBlocksTimeOf 1794744000 `shouldBe` Right 1794744000
      fasterBlocksTimeOf 0 `shouldBe` Right 0
      fasterBlocksTimeOf 4294967295 `shouldBe` Right 4294967295
      mapM_ (\t -> fasterBlocksTimeOf t `shouldSatisfy` isLeft) [-1, 4294967296]
    it "is taken by Bitcoin Cash regtest, which then has it" $ do
      (.fasterBlocksTime) <$> withFasterBlocksTime (Just 1234) (SomeNetwork bchRegTest) `shouldBe` Right (Just 1234)
      whole <$> withFasterBlocksTime (Just 1234) (SomeNetwork bchRegTest)
        `shouldBe` Right (show (setFasterBlocksTime 1234 bchRegTest))
    it "is refused by every other network, in words that name the option and the network" $
      mapM_
        ( \net -> case withFasterBlocksTime (Just 1234) net of
            Left why -> do
              why `shouldSatisfy` T.isInfixOf "--upgrade2027-activation-time"
              why `shouldSatisfy` T.isInfixOf (T.pack net.name)
            Right _ -> expectationFailure (net.name <> " took a time")
        )
        [n | n <- allNets, n.name /= "bchreg"]
    it "leaves the network as it is when none is given" $
      mapM_ (\net -> whole <$> withFasterBlocksTime Nothing net `shouldBe` Right (whole net)) allNets
  describe "Each refusal" $ do
    it "names the ways out" $
      mapM_
        (\r -> describeRefusal r `shouldSatisfy` \t -> any (`T.isInfixOf` t) ["--node-rpc", "--redis-url", "--net"])
        (refusals local)
    it "of a missing node or Redis says what to set, and names the section of the README of the pod" $ do
      let node = describeRefusal (NodeMissing local)
          redis = describeRefusal (RedisMissing 6390)
      mapM_ (\t -> t `shouldSatisfy` T.isInfixOf podSection) [node, redis]
      node `shouldSatisfy` T.isInfixOf "--node-rpc (or NODE_RPC)"
      redis `shouldSatisfy` T.isInfixOf "--redis-url (or REDIS_URL)"
      redis `shouldSatisfy` T.isInfixOf "6390"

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

-- | Every field of a network, to compare two networks whole: a
-- t'SomeNetwork' is equal to another by its name alone.
whole :: SomeNetwork -> String
whole (SomeNetwork net) = show net

givenNetworks :: [Maybe NodeNetwork]
givenNetworks = Nothing : map Just allNodeNetworks

allNodeNetworks :: [NodeNetwork]
allNodeNetworks = [NodeNetwork k c | k <- [BitcoinCore, BitcoinCashNode], c <- chainsOf k]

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
  NothingRuns l -> Left (NodeMissing l)
  Unusable l CredentialsRefused -> Left (LocalCredentialsRefused l)
  Unusable l (Unreadable p why) -> Left (LocalUnreadable l p why)
  Unusable l p -> Left (LocalProbeFailed l p)
  Found l f -> case said f of
    Nothing -> Left (UnknownNetwork (Just l) f)
    Just s
      | Just w <- g.network, w /= s -> Left (OtherNetwork (Just l) f w)
      | f.pruned -> Left (Pruned (Just l) f)
      | not (isJust (networkOfNode s)) -> Left (UnknownNetwork (Just l) f)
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
  [ NodeMissing local,
    RedisMissing 6379,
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
  Given {network = Nothing, node = Nothing}
