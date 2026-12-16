-- |
-- Module      : Haskoin.Store.QuadletSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The Quadlet files of the Podman pods, @quadlet\/NET\/@, read as text and
-- checked against the table of the networks (@nix\/networks@) and what
-- @docs\/pod.md@ promises of them: the ports that each pod publishes, and
-- no other, none shared by two networks; one image, followed by its major
-- series; the store's start and its refusal of a database; one set of files
-- for a user and for root. That the files are those that
-- @scripts\/generate-quadlet@ writes, and that Quadlet's own dry run takes
-- them, are checks of the flake (@nix\/pod-checks.nix@).
module Haskoin.Store.QuadletSpec (spec) where

import Control.Monad (forM_)
import Data.Char (isSpace)
import Data.List (isPrefixOf, isSuffixOf, nub, sort)
import Data.Maybe (fromMaybe)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Test.Hspec

-- | A row of the table of the networks.
data Row = Row
  { name :: String,
    chain :: String,
    peers :: Int,
    rpc :: Int,
    rpcInside :: Int,
    api :: Int,
    public :: Bool
  }
  deriving (Show)

-- | A file's entries: its section and key, and the value.
type Entries = [((String, String), String)]

-- | A network and its files, by name.
type Pod = (Row, [(FilePath, Entries)])

spec :: Spec
spec = beforeAll pods $ describe "The Quadlet files of the pods" $ do
  it "are one folder for each network of the table, with its pod, three containers and three volumes" $ \ps -> do
    folders <- sort <$> listDirectory "quadlet"
    folders `shouldBe` sort [r.name | (r, _) <- ps]
    forM_ ps $ \(r, fs) ->
      sort (map fst fs)
        `shouldBe` sort
          [ "haskoin-" <> r.name <> s
          | s <-
              [".pod", "-node.container", "-valkey.container", "-store.container"]
                <> ["-node.volume", "-store.volume", "-sockets.volume"]
          ]
  it "publish the node's peers and the store's API, on 127.0.0.1 on regtest, and the RPC on 127.0.0.1" $ \ps ->
    forM_ ps $ \(r, fs) -> do
      let at port = if r.public then show port else "127.0.0.1:" <> show port
      (r.name, sort (values "Pod" "PublishPort" (file r fs ".pod")))
        `shouldBe` ( r.name,
                     sort
                       [ at r.peers <> ":" <> show r.peers,
                         at r.api <> ":3000",
                         "127.0.0.1:" <> show r.rpc <> ":" <> show r.rpcInside
                       ]
                   )
  it "never publish one host port twice, so that every pod can run at once" $ \ps -> do
    let ports = [snd (hostPort p) | (r, fs) <- ps, p <- values "Pod" "PublishPort" (file r fs ".pod")]
    length (nub ports) `shouldBe` length ports
  it "publish nothing from a container, and give each container the pod of its network" $ \ps ->
    forM_ (containers ps) $ \(r, f, e) -> do
      (f, values "Container" "PublishPort" e) `shouldBe` (f, [])
      (f, values "Container" "Network" e) `shouldBe` (f, [])
      (f, values "Container" "Pod" e) `shouldBe` (f, ["haskoin-" <> r.name <> ".pod"])
  it "run the one image at its major series, updated from the registry" $ \ps ->
    forM_ (containers ps) $ \(_, f, e) -> do
      (f, values "Container" "Image" e) `shouldBe` (f, ["ghcr.io/jprupp/haskoin-store:3"])
      (f, values "Container" "AutoUpdate" e) `shouldBe` (f, ["registry"])
  it "mount only volumes of their own folder, with no :U or :z, and no user namespace" $ \ps ->
    forM_ ps $ \(r, fs) -> do
      forM_ [(f, e) | (f, e) <- fs, ".container" `isSuffixOf` f] $ \(f, e) ->
        forM_ (values "Container" "Volume" e) $ \v -> do
          let (unit, rest) = break (== ':') v
              options = drop 1 (dropWhile (/= ':') (drop 1 rest))
          (f, unit `elem` map fst fs, ".volume" `isSuffixOf` unit) `shouldBe` (f, True, True)
          (f, options `elem` ["", "ro"]) `shouldBe` (f, True)
          (f, values "Container" "UserNS" e) `shouldBe` (f, [])
      (r.name, values "Pod" "UserNS" (file r fs ".pod")) `shouldBe` (r.name, [])
  it "use pasta for IPv4 and IPv6, and start the pod with the user's or the machine's services" $ \ps ->
    forM_ ps $ \(r, fs) -> do
      let pod = file r fs ".pod"
      (r.name, values "Pod" "Network" pod) `shouldBe` (r.name, ["pasta:--host-lo-to-ns-lo"])
      (r.name, values "Install" "WantedBy" pod) `shouldBe` (r.name, ["default.target"])
  it "run each program with its network's file and data, Valkey and ZeroMQ on sockets of the pod" $ \ps ->
    forM_ ps $ \(r, fs) -> do
      let conf = "-conf=/etc/haskoin/" <> r.name <> "/bitcoin.conf"
      values "Container" "Exec" (file r fs "-node.container")
        `shouldBe` [unwords ["bitcoind-" <> r.chain, conf, "-datadir=/home/haskoin/.bitcoin"]]
      values "Container" "Exec" (file r fs "-valkey.container") `shouldBe` ["valkey-server /etc/haskoin/valkey.conf"]
      values "Container" "Exec" (file r fs "-store.container") `shouldBe` ["haskoin-store --net " <> r.name]
      values "Container" "Environment" (file r fs "-store.container")
        `shouldBe` ["REDIS_URL=unix:/sockets/valkey.sock", "REPLACE_OLD_DATABASE=true"]
  it "start the store once it accepts its database, and never restart it once it refuses one" $ \ps ->
    forM_ ps $ \(r, fs) -> do
      let store = file r fs "-store.container"
      (r.name, values "Container" "Notify" store) `shouldBe` (r.name, ["true"])
      (r.name, values "Service" "RestartPreventExitStatus" store) `shouldBe` (r.name, ["78"])
      (r.name, values "Container" "Volume" store)
        `shouldSatisfy` (any (":/home/haskoin/.bitcoin:ro" `isSuffixOf`) . snd)

-- | The table and the files of every network.
pods :: IO [Pod]
pods = do
  rows <- map row . filter table . lines <$> readFile "nix/networks"
  mapM (\r -> (r,) <$> filesOf r) rows
  where
    table l = not (all isSpace l) && not ("#" `isPrefixOf` l)
    row l = case words l of
      [n, c, _, p, r, ri, a, pub] -> Row n c (read p) (read r) (read ri) (read a) (pub == "yes")
      _ -> error ("nix/networks: a row of eight columns, not " <> l)
    filesOf r = do
      let dir = "quadlet" </> r.name
      names <- listDirectory dir
      mapM (\f -> (f,) . entries <$> readFile (dir </> f)) names

-- | The entries of a unit file, in order: a key repeated is a list.
entries :: String -> Entries
entries = go "" . lines
  where
    go _ [] = []
    go sec (l : ls)
      | "[" `isPrefixOf` l = go (takeWhile (/= ']') (drop 1 l)) ls
      | "#" `isPrefixOf` l || all isSpace l = go sec ls
      | otherwise =
          let (k, v) = break (== '=') l
           in ((sec, k), drop 1 v) : go sec ls

values :: String -> String -> Entries -> [String]
values sec key e = [v | ((s, k), v) <- e, s == sec, k == key]

file :: Row -> [(FilePath, Entries)] -> String -> Entries
file r fs suffix = fromMaybe (error ("no file " <> f)) (lookup f fs)
  where
    f = "haskoin-" <> r.name <> suffix

containers :: [Pod] -> [(Row, FilePath, Entries)]
containers ps = [(r, f, e) | (r, fs) <- ps, (f, e) <- fs, ".container" `isSuffixOf` f]

-- | The host's side of a PublishPort=: its address, if any, and its port.
hostPort :: String -> (String, String)
hostPort v = case splitOn v of
  [ip, host, _] -> (ip, host)
  [host, _] -> ("", host)
  _ -> error ("PublishPort=" <> v)
  where
    splitOn s = case break (== ':') s of
      (a, []) -> [a]
      (a, _ : rest) -> a : splitOn rest
