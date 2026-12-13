-- |
-- Module      : Haskoin.Store.Node.TopicsSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where a store hears the node that it follows, from what the node lists
-- in @getzmqnotifications@ ("Haskoin.Store.Node.Topics"): the topics it
-- needs, those it does without, and several addresses.
module Haskoin.Store.Node.TopicsSpec (spec) where

import Data.Either (isLeft)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Bitcoind.Endpoint (Endpoint (..))
import Haskoin.Bitcoind.Rpc (NodeKind (..), ZmqNotification (..))
import Haskoin.Bitcoind.Zmq (Topic (..))
import Haskoin.Bitcoind.Zmq.Discover (MissingTopics (..), ZmqDiscovery (..))
import Haskoin.Store.Node.Topics
import Test.Hspec

spec :: Spec
spec = do
  describe "The topics that a store needs" $ do
    it "are hashblock and sequence of Bitcoin Core" $
      neededTopics BitcoinCore `shouldBe` HashBlock :| [Sequence]
    it "are hashblock and hashtx of Bitcoin Cash Node, with hashds wanted" $ do
      neededTopics BitcoinCashNode `shouldBe` HashBlock :| [HashTx]
      wantedTopics BitcoinCashNode `shouldBe` [HashDs]
  describe "The addresses of a node" $ do
    it "are one, with every topic, when the node publishes all at one" $
      subscriptionsOf BitcoinCore Nothing (at "tcp://127.0.0.1:28332" ["hashblock", "hashtx", "sequence"])
        `shouldBe` Right
          Subscriptions
            { addresses = (TcpEndpoint "127.0.0.1" 28332, [HashBlock, Sequence]) :| [],
              without = Nothing
            }
    it "are each address, with its topics, when the node publishes them apart" $ do
      let notes =
            at "tcp://127.0.0.1:28332" ["hashblock"]
              <> at "tcp://127.0.0.1:28333" ["hashtx", "sequence"]
      fmap (.addresses) (subscriptionsOf BitcoinCore Nothing notes)
        `shouldBe` Right
          ((TcpEndpoint "127.0.0.1" 28332, [HashBlock]) :| [(TcpEndpoint "127.0.0.1" 28333, [Sequence])])
    it "take an address that listens on every interface at the loopback" $
      fmap
        (.addresses)
        (subscriptionsOf BitcoinCashNode Nothing (at "tcp://0.0.0.0:28332" ["hashblock", "hashtx", "hashds"]))
        `shouldBe` Right ((TcpEndpoint "127.0.0.1" 28332, [HashBlock, HashTx, HashDs]) :| [])
    it "leave out a topic that the store does not hear, hashtx of Bitcoin Core too" $
      fmap
        (.addresses)
        (subscriptionsOf BitcoinCore Nothing (at "ipc:///run/z.sock" ["hashblock", "hashtx", "sequence", "rawtx"]))
        `shouldBe` Right ((UnixEndpoint "/run/z.sock", [HashBlock, Sequence]) :| [])
  describe "A node without a topic that the store needs" $ do
    it "is refused, with the topic missing and the lines to add" $
      let conf = Just "/home/u/.bitcoin/bitcoin.conf"
       in case subscriptionsOf BitcoinCore conf (at "tcp://127.0.0.1:28332" ["hashblock", "hashtx"]) of
            Left (ZmqMissing m) -> do
              m.missing `shouldBe` [Sequence]
              m.advice `shouldSatisfy` T.isInfixOf "zmqpubsequence=tcp://127.0.0.1:28332"
            other -> expectationFailure ("Not refused for its missing topic: " <> show other)
    it "is refused when it publishes nothing" $
      subscriptionsOf BitcoinCashNode Nothing [] `shouldSatisfy` isLeft
  describe "A Bitcoin Cash Node without hashds" $
    it "is followed, with the line that would add it" $
      case subscriptionsOf BitcoinCashNode Nothing (at "tcp://127.0.0.1:28332" ["hashblock", "hashtx"]) of
        Right s -> do
          s.addresses `shouldBe` (TcpEndpoint "127.0.0.1" 28332, [HashBlock, HashTx]) :| []
          s.without `shouldSatisfy` maybe False (T.isInfixOf "zmqpubhashds=")
          s.without `shouldSatisfy` isJust
        Left e -> expectationFailure ("Refused: " <> show e)

-- | What a node lists for topics published at one address, each as
-- @getzmqnotifications@ reads it: the topic after @pub@.
at :: Text -> [Text] -> [ZmqNotification]
at address = map (\t -> ZmqNotification {kind = t, address, highWaterMark = Nothing})
