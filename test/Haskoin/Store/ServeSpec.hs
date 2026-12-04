-- |
-- Module      : Haskoin.Store.ServeSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store as a peer of real nodes (@docs\/full-node.md@), on both chains.
--
-- A pod holds two nodes of the network and a store. The first, the
-- source, is the peer that the store connects to and syncs from, as
-- every store does. The second, the follower, starts with an empty chain
-- and has one peer: it connects to the store, inbound, and nothing else
-- (@-connect@). So everything that it gets, it gets from the store:
--
-- 1. the store syncs from the source;
-- 2. the follower syncs the whole chain from the store: the headers, then
--    every block, from the store's own block files;
-- 3. a block found at the tip reaches the follower through the store,
--    as a compact block on Bitcoin Core;
-- 4. a transaction of the source reaches the mempool of the follower
--    through the store;
-- 5. the follower bans nothing, keeps the store connected, and writes no
--    misbehaviour of it in its log. It does not whitelist the store: it
--    judges it as any peer.
--
-- The pod has no network, and a container may not connect to a socket
-- of the tests (SELinux). So the follower connects to a relay of the pod
-- on a TCP port, which then makes a Unix socket in the folder of the pod;
-- the listener of the store connects to that socket, and takes the
-- connection as one that it accepted ('relayed').
--
-- The same is asked of a store started on a bootstrap of the source's
-- block files ("Haskoin.Store.Bootstrap", "Haskoin.Store.TipLayer.Start"):
-- its own block files hold every block of the main chain, settled ones
-- included, so it serves the whole chain too.
--
-- An invalid block that a peer offers is refused and its header marked
-- through the node in "Haskoin.Store.ValidationSpec" (@oracleTest@,
-- @reorgTest@), against a scripted peer.
module Haskoin.Store.ServeSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Char (toLower)
import Data.List (isInfixOf)
import Haskoin (hexToBlockHash)
import Haskoin.Node (Listener, withConnection)
import Haskoin.Store
  ( Peering (..),
    Store (..),
    StoreConfig (..),
    settledConfig,
    withStore,
  )
import Haskoin.Store.Bootstrap (Settings (..), describeFailure)
import Haskoin.Store.Bootstrap.Model (fromCopy)
import Haskoin.Store.Bootstrap.NodeSpec (asked, copyBlocks, settingsIn, varied)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Haskoin.Store.Integration.Valkey qualified as Valkey
import Haskoin.Store.IntegrationSpec (arr, grantedBy, storeConfig, withTestLog)
import Network.Socket (SockAddr (SockAddrUnix))
import System.Directory (doesPathExist)
import System.FilePath (takeDirectory, (</>))
import Test.Hspec
import Test.Podman
  ( Address (..),
    ContainerSpec (..),
    Pod,
    PodSpec (..),
    address,
    bridgeImage,
    container,
    logs,
    pod,
    socketInside,
    withPod,
  )

spec :: Spec
spec =
  describe "Haskoin.Store.Serve" $
    forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
      describe ("A real node that connects to the store, " <> show kind) $ do
        it "syncs the chain from it, takes a block and a transaction through it, and flags nothing" $
          serveTest kind False
        it "syncs the whole chain from a store started on a bootstrap, and flags nothing" $
          serveTest kind True

-- | The test, on a store that syncs from the source, or on one started on a
-- bootstrap of the source's block files.
serveTest :: NodeKind -> Bool -> IO ()
serveTest kind booted =
  withPod (pod "serve" containers) {readyWithin = 120} $ \p -> do
    let net = nodeNetwork kind
    source <- nodeOf kind p
    waitRpc source
    ensureWallet source
    miner <- getNewAddress source
    if booted then void (varied kind source) else void (generateTo source 120 miner)
    next <- nodeAt 1 kind p
    waitRpc next
    withRamDir $ \dir -> withTestLog $ \logger _ -> do
      let plain = storeConfig net logger (dir </> "store") (Valkey.redisURL p) source.peer (grantedBy True kind)
      base <-
        if booted
          then do
            copyBlocks p kind (dir </> "node")
            let settings = settingsIn net (dir </> "boot") (asked net source)
            void (either (fail . describeFailure) pure =<< fromCopy (dir </> "node") settings (\_ -> pure ()))
            return
              plain
                { db = settings.dbDir,
                  blocks = settings.blocksDir,
                  settled = Just (settledConfig settings.indexDir)
                }
          else return plain
      let cfg = base {peering = Peering {serve = True, listen = [relayed p], maxInbound = 4, v2Transport = False}}
      withStore cfg $ \store -> do
        -- 1. the store syncs from the source, as before
        tip <- bestBlockHash source
        waitUntil 180 "the store to have the chain of the source" $
          (== hexToBlockHash tip) <$> Q.getBestBlock store.db
        -- 2. the follower syncs the chain from the store, its one peer
        waitUntil 180 "the follower to sync from the store" ((== tip) <$> bestBlockHash next)
        peersOf next >>= (`shouldBe` 1) . length
        -- 3. a block at the tip
        mined <- generateTo source 1 miner
        waitUntil 60 "the follower to have the new block" ((== last mined) <$> bestBlockHash next)
        when (kind == BitcoinCore) $ do
          compact <- received next "cmpctblock"
          compact `shouldSatisfy` (> 0)
        -- 4. a transaction of the source, through the store
        payee <- getNewAddress source
        txid <- sendTo source payee 100000
        waitUntil 90 "the follower to have the transaction" (elem txid <$> rawMempool next)
        -- 5. nothing held against the store
        banned <- rpc next "listbanned" []
        length (arr banned) `shouldBe` 0
        peersOf next >>= (`shouldBe` 1) . length
        said <- map toLower <$> logs p (follower kind).name
        ("misbehav" `isInfixOf` said, "discourag" `isInfixOf` said) `shouldBe` (False, False)
  where
    c = nodeContainer kind
    -- the bootstrap asks the source for its coin statistics and reads its
    -- REST interface
    indexed = c {command = c.command <> ["-coinstatsindex=1", "-rest=1"]}
    containers = [Valkey.redisContainer, indexed, follower kind, relay]
    peersOf n = arr <$> rpc n "getpeerinfo" []
    -- the bytes of a kind of message that a node received from its peers
    received n command = do
      peers <- peersOf n
      return $
        sum
          [ x
          | Object o <- peers,
            Just (Object per) <- [KeyMap.lookup "bytesrecv_per_msg" o],
            Just (Number x) <- [KeyMap.lookup (Key.fromString command) per]
          ]

-- | The follower: the second node of the pod, which judges the store as a
-- stranger (no whitelist) and connects to it alone, through the relay.
follower :: NodeKind -> ContainerSpec
follower kind =
  c
    { command =
        filter (/= "-whitelist=0.0.0.0/0") c.command
          <> ["-connect=127.0.0.1:" <> show relayPort, "-debug=net"]
    }
  where
    c = nodeContainerAt 1 kind

-- | The port of the relay in the pod.
relayPort :: Int
relayPort = 28444

-- | The socket that the relay makes for the follower's connection of this
-- number, counted from 1: a new name for each, so that the listener of the
-- store never mistakes the socket of the next connection for the one that
-- it had ('relayed').
relaySocket :: String -> String
relaySocket n = "inbound-" <> n

-- | The relay: it waits for a node of the pod on 'relayPort', and only
-- then makes the Unix socket of the connection ('relaySocket') in the
-- folder of the pod, joins the two, and starts again with the next
-- number when they end.
relay :: ContainerSpec
relay =
  (container "relay" bridgeImage)
    { memory = Just "64m",
      entrypoint = Just "sh",
      command =
        [ "-c",
          "n=0; while :; do n=$((n+1)); socat TCP-LISTEN:"
            <> show relayPort
            <> ",reuseaddr,bind=127.0.0.1 UNIX-LISTEN:"
            <> socketInside (relaySocket "$n")
            <> ",mode=777,unlink-early; done"
        ]
    }

-- | A listener of the store that takes each connection of the relay, in
-- order: it waits for the socket of the next one to appear, and hands over
-- a connection to it as one that it accepted.
--
-- The relay once made the same socket for every connection, and the
-- listener waited for it to go before it took the next. When the store
-- closed a connection, as it does the first one of Bitcoin Core, which
-- tries the encrypted transport, the node connected again at once, and
-- the relay made the socket again within the 20 ms between two looks of
-- the listener. The listener then waited for ever for a socket to go,
-- and the follower got nothing from the store: once in a loaded run.
relayed :: Pod -> Listener
relayed p handler = go (1 :: Int)
  where
    go n = do
      let path = dir </> (relaySocket (show n) <> ".sock")
          sa = SockAddrUnix path
      appears path
      handler sa (withConnection sa)
      go (n + 1)
    dir = case address p "p2p" of
      UnixSocket p2p -> takeDirectory p2p
      _ -> error "the peer-to-peer endpoint of the source is not a socket"
    appears path = do
      there <- doesPathExist path
      unless there (threadDelay 20000 >> appears path)

waitUntil :: Int -> String -> IO Bool -> IO ()
waitUntil secs what check = go (secs * 4)
  where
    go n = do
      ok <- check
      unless ok $ do
        when (n <= (0 :: Int)) $ expectationFailure ("Gave up waiting for " <> what)
        threadDelay 250000
        go (n - 1)
