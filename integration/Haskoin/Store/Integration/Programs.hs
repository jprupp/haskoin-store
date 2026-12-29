-- |
-- Module      : Haskoin.Store.Integration.Programs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The programs that the tests and the benchmarks run, found or got by
-- "Testbed": the nodes, Valkey, and the tools of the test of HTTPS.
--
-- Under Nix the flake of jprupp\/haskoin names its own builds: the nodes and
-- Valkey in a variable each, since the version matters and both nodes are
-- called @bitcoind@, and the tools on the @PATH@. Under Stack testbed gets the
-- same packages of the same flake with Podman, at the commit below; to run a
-- program of your own instead, set its variable.
module Haskoin.Store.Integration.Programs
  ( bitcoinCore,
    bitcoinCashNode,
    valkey,
    openssl,
    curl,
  )
where

import Testbed (Program, flake, inVariable)

-- | Bitcoin Core's @bitcoind@.
bitcoinCore :: Program
bitcoinCore = inVariable "HASKOIN_TEST_BITCOIND" (haskoin "bitcoind" "bitcoind")

-- | Bitcoin Cash Node's @bitcoind@.
bitcoinCashNode :: Program
bitcoinCashNode = inVariable "HASKOIN_TEST_BCHN" (haskoin "bitcoin-cash-node" "bitcoind")

-- | The server of Valkey, which speaks the protocol of Redis.
valkey :: Program
valkey = inVariable "HASKOIN_TEST_VALKEY" (haskoin "valkey" "valkey-server")

-- | The command @openssl@, which makes the certificate of the test of HTTPS.
openssl :: Program
openssl = haskoin "openssl" "openssl"

-- | The command @curl@, a client of HTTPS that is not ours.
curl :: Program
curl = haskoin "curl" "curl"

-- | A package of the flake of jprupp\/haskoin, and a command of it. A new
-- version of a program is a new commit here, one of the master of that
-- repository (its @scripts\/check-nix-pins@ compares
-- the versions with those of the flake as it is).
haskoin :: String -> String -> Program
haskoin package = flake ("github:jprupp/haskoin/965c62c3b7e1327c584b839f6ebcda009cc8c20f#" <> package)
