-- |
-- Module      : Haskoin.Store.QuadletSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The units of the Podman pods, as @containers\/pod\/install@ writes them
-- (its @--units DIR@ writes them into a folder and does nothing else), for
-- every network, in both targets: a user install, in the user's rootless
-- Podman, and a system install (@--system@), in the Podman of root as units
-- of the machine's systemd, its programs run as the system user
-- haskoin-store; and the units of the pod packages. Read as text, they are checked for what the README
-- promises of the pods, without running one. That they run, and what the
-- images that Nix builds hold (the files of the node and of Valkey, which
-- @nix\/settings.nix@ writes), is checked by @scripts\/pod-test@, by hand
-- before a release.
--
-- The installer runs once for the whole spec, in a temporary folder: no
-- Podman, no systemd, a few milliseconds.
module Haskoin.Store.QuadletSpec (spec) where

import Control.Monad (forM, forM_, unless)
import Data.ByteString.Char8 qualified as C8
import Data.Char (isDigit, isSpace)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, nub, sort, (\\))
import Data.Maybe (fromMaybe)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import System.Directory (createDirectory, doesDirectoryExist, listDirectory)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode, readProcessWithExitCode)
import Test.Hspec

spec :: Spec
spec = beforeAll installed $ do
  describe "Each pod, on each network, in each mode" $ do
    it "publishes the node's peer port, its RPC on 127.0.0.1 alone, and the store's port, and nothing else" $
      \us -> sequence_ [publishes p | p <- pods us]
    it "publishes the peers' port and the store's on 127.0.0.1 alone on regtest, on every interface elsewhere" $
      \us -> forM_ (pods us) $ \p -> do
        let rpc = rpcOf p
            others = [q.ip | q <- published p, q.inside /= rpc]
            local = p.net.flag == "-regtest"
        (label p, others) `shouldBe` (label p, replicate 2 (if local then Just "127.0.0.1" else Nothing))
    it "lets no container publish a port or leave the network of the pod" $ \us ->
      forM_ (containers us) $ \(name, u) -> do
        (name, values "Container" "PublishPort" u) `shouldBe` (name, [])
        (name, values "Container" "Network" u) `shouldBe` (name, [])
        (name, length (values "Container" "Pod" u)) `shouldBe` (name, 1)
    it "gives each program the file that Nix wrote for it, its data folder, and nothing else" $
      \us -> mapM_ programs (pods us)
    it "runs its network's image in each container, which names the network to the store" $
      \us -> mapM_ onNetwork (pods us)
    it "starts with the line by which the uninstaller knows the installer's files" $ \us ->
      forM_ [(show m, f, u) | (m, files) <- us, (f, u) <- files] $ \(m, f, u) ->
        (m, f, take 1 (lines u)) `shouldBe` (m, f, ["# Written by containers/pod/install of haskoin-store."])
  describe "Every pod of a user install, in rootless Podman" $ do
    it "maps the containers' user 1001 to the user who runs it" $ \us ->
      forM_ (podsOf User us) $ \p ->
        (label p, values "Pod" "UserNS" (unit p ".pod")) `shouldBe` (label p, ["keep-id:uid=1001,gid=1001"])
    it "delivers the published RPC to the pod's loopback, where the node listens, and has no bridge" $ \us ->
      forM_ (podsOf User us) $ \p -> do
        (label p, final "Pod" "Network" (unit p ".pod")) `shouldBe` (label p, Just "pasta:--host-lo-to-ns-lo")
        (label p, [f | (f, _) <- p.files, ".network" `isSuffixOf` f]) `shouldBe` (label p, [])
  describe "Every pod of a system install, in the Podman of root" $ do
    it "has no user namespace and the network of the pods, and is the service haskoin-NETWORK" $ \us ->
      forM_ (podsOf System us) $ \p -> do
        (label p, values "Pod" "UserNS" (unit p ".pod")) `shouldBe` (label p, [])
        (label p, values "Pod" "Network" (unit p ".pod")) `shouldBe` (label p, ["haskoin-store.network"])
        (label p, values "Pod" "ServiceName" (unit p ".pod")) `shouldBe` (label p, [podName p])
    it "shares one network, a bridge of its own that the firewall can name, and a user install has none" $ \us -> do
      forM_ [m | (m, _) <- us, m /= User, m /= UserReplace] $ \m -> do
        let net = entries <$> lookup "haskoin-store.network" (fromMaybe [] (lookup m us))
        n <- maybe (fail (show m <> " has no haskoin-store.network")) return net
        (m, values "Network" "NetworkName" n) `shouldBe` (m, ["haskoin-store"])
        (m, values "Network" "Options" n) `shouldBe` (m, ["com.docker.network.bridge.name=haskoin-store"])
        -- the limit of a Linux interface name
        (m, all ((<= 15) . length . drop 1 . dropWhile (/= '=')) (values "Network" "Options" n)) `shouldBe` (m, True)
        -- no resolver of Podman's on the gateway, which ufw would drop
        (m, values "Network" "DisableDNS" n) `shouldBe` (m, ["true"])
        -- the node lets in the gateway of the network, from which the published RPC arrives
        let gateway = values "Network" "Gateway" n
            subnet = values "Network" "Subnet" n
            node = [t | (f, t) <- fromMaybe [] (lookup m us), "-node.container" `isSuffixOf` f]
        (m, length gateway, length subnet) `shouldBe` (m, 1, 1)
        forM_ node $ \t ->
          (m, all (`elem` words (concat (values "Container" "Exec" (entries t)))) ["-rpcallowip=" <> g | g <- gateway])
            `shouldBe` (m, True)
        -- not the default network's range
        (m, any ("10.88." `isPrefixOf`) (gateway <> subnet)) `shouldBe` (m, False)
      forM_ [User, UserReplace] $ \m ->
        (m, "haskoin-store.network" `elem` map fst (fromMaybe [] (lookup m us))) `shouldBe` (m, False)
    it "runs its three containers as haskoin-store, by the ids of a drop-in for all of them" $ \us ->
      forM_ (podsOf System us) $ \p -> do
        -- the example ids of --units with no user haskoin-store
        let ids = unit p "-.container.d/user.conf"
        (label p, values "Container" "User" ids, values "Container" "Group" ids)
          `shouldBe` (label p, ["999"], ["999"])
        (label p, [e.section <> "/" <> e.key | e <- ids])
          `shouldBe` (label p, ["Container/User", "Container/Group"])
    it "gives the node's and the store's own volumes to that user at each start" $ \us ->
      forM_ (podsOf System us) $ \p -> do
        values "Container" "Volume" (unit p "-node.container") `shouldBe` [podName p <> "-node.volume:/data:U"]
        values "Container" "Volume" (unit p "-store.container")
          `shouldSatisfy` elem (podName p <> "-store.volume:/home/haskoin/.haskoin-store:U")
  describe "Starting at boot" $ do
    it "is with the user's services in a user install, and the machine's in a system install" $ \us -> do
      forM_ (podsOf User us) $ \p ->
        (p.net.name, values "Install" "WantedBy" (unit p ".pod")) `shouldBe` (p.net.name, ["default.target"])
      forM_ (podsOf System us) $ \p ->
        (p.net.name, values "Install" "WantedBy" (unit p ".pod")) `shouldBe` (p.net.name, ["multi-user.target"])
    it "differs between the two installs only in the lines tagged for one of them" $ \us ->
      forM_ allNetworks $ \n -> do
        let user = filesOf User n us
            system = filesOf System n us
            name = "haskoin-" <> n.name
            exec = "Exec=bitcoind -conf=/etc/haskoin/bitcoin.conf -datadir=/data"
            expected f
              | f == name <> ".pod" =
                  [ "UserNS=keep-id:uid=1001,gid=1001",
                    "Network=pasta:--host-lo-to-ns-lo",
                    "Network=haskoin-store.network",
                    "ServiceName=" <> name,
                    "WantedBy=default.target",
                    "WantedBy=multi-user.target"
                  ]
              | f == name <> "-node.container" =
                  [ "Volume=" <> name <> "-node.volume:/data",
                    "Volume=" <> name <> "-node.volume:/data:U",
                    exec,
                    exec <> " -rpcbind=0.0.0.0 -rpcallowip=10.89.88.1"
                  ]
              | f == name <> "-store.container" =
                  [ "Volume=" <> name <> "-store.volume:/home/haskoin/.haskoin-store",
                    "Volume=" <> name <> "-store.volume:/home/haskoin/.haskoin-store:U"
                  ]
              | otherwise = []
        sort (map fst system \\ map fst user) `shouldBe` [name <> "-.container.d/user.conf"]
        forM_ user $ \(f, u) -> do
          s <- maybe (fail ("no " <> f <> " in a system install")) return (lookup f system)
          let changed = [l | l <- nub ((lines u \\ lines s) <> (lines s \\ lines u)), not ("#" `isPrefixOf` l)]
          (n.name, f, sort changed) `shouldBe` (n.name, f, sort (expected f))
  describe "containers/pod/setup" $ do
    it "takes the packages on the releases of packaging/targets, and no other" $ \_ -> do
      setup <- lines <$> readFile "containers/pod/setup"
      table <- readFile "packaging/targets"
      let listed = takeWhile (/= "'") (drop 1 (dropWhile (/= "targets='") setup))
          built = [(f, r) | l <- lines table, not ("#" `isPrefixOf` l), [_, f, _, r, _, _, _] <- [words l]]
      sort [(f, r) | [f, r] <- map words listed] `shouldBe` sort built
    it "holds the public key of the repositories, packaging/haskoin-store.asc" $ \_ -> do
      setup <- lines <$> readFile "containers/pod/setup"
      asc <- lines <$> readFile "packaging/haskoin-store.asc"
      let begin = "-----BEGIN PGP PUBLIC KEY BLOCK-----"
          end = "-----END PGP PUBLIC KEY BLOCK-----"
          block = takeWhile (not . (end `isPrefixOf`)) . dropWhile (/= begin)
          embedded = block [if "key='" `isPrefixOf` l then drop 5 l else l | l <- setup]
      embedded `shouldBe` block asc
    it "names the key's fingerprint as docs/installing.md does" $ \_ -> do
      setup <- lines <$> readFile "containers/pod/setup"
      readme <- lines <$> readFile "docs/installing.md"
      let written = [drop 1 (dropWhile (/= '=') l) | l <- setup, "key_fingerprint=" `isPrefixOf` l]
          -- the page's line "has the fingerprint `41C5 ... 65D7`", without spaces
          shown =
            [ filter (not . isSpace) (takeWhile (/= '`') (drop 1 (dropWhile (/= '`') l)))
            | l <- readme,
              "has the fingerprint `" `isPrefixOf` l
            ]
      written `shouldBe` shown
    it "knows the networks of containers/pod/networks" $ \_ -> do
      setup <- lines <$> readFile "containers/pod/setup"
      let known = [drop 1 (dropWhile (/= '=') l) | l <- setup, "networks_known=" `isPrefixOf` l]
      map (words . filter (/= '\'')) known `shouldBe` [map (.name) allNetworks]
  describe "containers/pod/setup, piped into bash as from curl" $ do
    it "runs nothing of a download cut short, wherever it is cut" $ \_ -> do
      script <- readFile "containers/pod/setup"
      let ls = lines script
          -- each cut: before the last line, in the middle, after the key
          cuts = [length ls - 1, length ls `div` 2, length (takeWhile (not . ("key='" `isPrefixOf`)) ls) + 3]
      forM_ cuts $ \n -> do
        (_, out, _) <- piped (unlines (take n ls)) [] ["--help"]
        (n, out) `shouldBe` (n, "")
    it "prints its help, which names every option that it takes" $ \_ -> do
      (code, out, _) <- piped' ["--help"]
      code `shouldBe` ExitSuccess
      forM_
        [ "--interactive",
          "--yes",
          "--no-start",
          "--native",
          "--direct",
          "--pod",
          "--nix",
          "--system",
          "--upgrade",
          "--uninstall",
          "--full",
          "--redis",
          "--redis-auth",
          "--node-rpc",
          "--node-rpc-auth",
          "--node-blocks"
        ]
        $ \o -> (o, o `isInfixOf` out) `shouldBe` (o, True)
    it "takes the way of each machine, and says it" $ \_ ->
      forM_ ways $ \(os, machine, args, code, expected) ->
        dryRun "none" [] os machine args >>= \(got, said) ->
          (os, args, got, expected `isInfixOf` said) `shouldBe` (os, args, code, True)
    it "takes Nix where there is Nix and no package, and finds, upgrades and removes Nix's services" $ \_ ->
      forM_ nixWays $ \(os, targets, args, code, expected) ->
        dryRun "nix" targets os "x86_64" args >>= \(got, said) ->
          (os, targets, args, got, expected `isInfixOf` said) `shouldBe` (os, targets, args, code, True)
  describe "The units of a pod package" $
    it "are a system install's without the drop-in of the ids, and on Fedora without [Install]" $ \us -> do
      let network m = lookup "haskoin-store.network" (fromMaybe [] (lookup m us))
      network Package `shouldBe` network System
      network PackageNoBoot `shouldBe` network System
      forM_ allNetworks $ \n -> do
        let system = filesOf System n us
            package = filesOf Package n us
            fedora = filesOf PackageNoBoot n us
            name = "haskoin-" <> n.name
            code = filter (\l -> not ("#" `isPrefixOf` l) && not (null l)) . lines
        (n.name, map fst package) `shouldBe` (n.name, filter (/= name <> "-.container.d/user.conf") (map fst system))
        forM_ package $ \(f, t) -> do
          (n.name, f, Just t) `shouldBe` (n.name, f, lookup f system)
          let off = maybe [] code (lookup f fedora)
              expected = if f == name <> ".pod" then ["[Install]", "WantedBy=multi-user.target"] else []
          (n.name, f, code t \\ off, off \\ code t) `shouldBe` (n.name, f, expected, [])
  describe "The rules of ufw (a stand-in for ufw, which keeps the rules in a file)" $ do
    it "adds the rules of the pods with comments, once, and says so" $ \_ ->
      withUfw "active" $ \run -> do
        (_, out1, _) <- run "ufw_sync btc bch btcreg"
        (_, out2, _) <- run "ufw_sync btc bch btcreg"
        (_, listed, _) <- run "ufw show added"
        sort (rulesOf listed)
          `shouldBe` sort
            [ "ufw route allow in on haskoin-store comment 'haskoin-store-pod'",
              "ufw route allow out on haskoin-store to any port 3000 proto tcp comment 'haskoin-store-pod-api'",
              "ufw route allow out on haskoin-store to any port 8333 proto tcp comment 'haskoin-store-pod-btc'",
              "ufw route allow out on haskoin-store to any port 8433 proto tcp comment 'haskoin-store-pod-bch'"
            ]
        length (lines out1) `shouldBe` 1
        out1 `shouldSatisfy` ("ufw is on: added the rules" `isPrefixOf`)
        out2 `shouldBe` ""
    it "removes the rules of a network when its pod goes, and all of them with the last pod, ufw on or off" $ \_ ->
      forM_ ["active", "inactive"] $ \state ->
        withUfw "active" $ \run -> do
          _ <- run "ufw_sync btc bch btcreg"
          _ <- run ("ufw --stub-state " <> state)
          (_, out, _) <- run "ufw_sync btc btcreg"
          (_, listed, _) <- run "ufw show added"
          (state, "8433" `isInfixOf` listed, "8333" `isInfixOf` listed, "haskoin-store-pod-api" `isInfixOf` listed)
            `shouldBe` (state, False, True, True)
          out `shouldSatisfy` ("Removing the ufw rule" `isPrefixOf`)
          _ <- run "ufw_sync btcreg"
          (_, listed2, _) <- run "ufw show added"
          (state, rulesOf listed2) `shouldBe` (state, ["ufw route allow in on haskoin-store comment 'haskoin-store-pod'"])
          _ <- run "ufw_sync"
          (_, listed3, _) <- run "ufw show added"
          (state, rulesOf listed3) `shouldBe` (state, [])
    it "adds nothing while ufw is off, and leaves the administrator's own rules alone" $ \_ ->
      withUfw "inactive" $ \run -> do
        _ <- run "ufw route allow in on podman0 comment 'mine'"
        (_, out, _) <- run "ufw_sync btc"
        (_, listed, _) <- run "ufw show added"
        out `shouldBe` ""
        rulesOf listed `shouldBe` ["ufw route allow in on podman0 comment 'mine'"]
        _ <- run "ufw_sync"
        (_, listed2, _) <- run "ufw show added"
        rulesOf listed2 `shouldBe` ["ufw route allow in on podman0 comment 'mine'"]
  describe "All the pods together" $
    it "can run on one machine at once: no name and no port of the machine in common" $ \us -> do
      let ps = podsOf System us
          hostPorts = concatMap (map (.host) . published) ps
          names p =
            concat
              [ map ((s <> " ") <>) (values s k u)
              | (_, text) <- p.files,
                let u = entries text,
                (s, k) <- [("Pod", "PodName"), ("Container", "ContainerName"), ("Volume", "VolumeName")]
              ]
      length ps `shouldBe` length allNetworks
      sort hostPorts `shouldBe` nub (sort hostPorts)
      let allNames = concatMap names ps
      sort allNames `shouldBe` nub (sort allNames)
      forM_ ps $ \p ->
        (p.net.name, names p) `shouldSatisfy` all ((podName p `isPrefixOf`) . drop 1 . dropWhile (/= ' ')) . snd
  describe "Every container" $ do
    it "has a read-only root, no new privileges and no capabilities" $ \us ->
      forM_ (containers us) $ \(name, u) -> do
        (name, values "Container" "ReadOnly" u) `shouldBe` (name, ["true"])
        (name, values "Container" "NoNewPrivileges" u) `shouldBe` (name, ["true"])
        (name, values "Container" "DropCapability" u) `shouldBe` (name, ["all"])
        (name, values "Container" "User" u) `shouldBe` (name, [])
    it "runs an image that the installer built, never one of a registry" $ \us ->
      forM_ (containers us) $ \(name, u) -> do
        (name, values "Container" "Pull" u) `shouldBe` (name, ["never"])
        (name, values "Container" "Image" u) `shouldSatisfy` all ("localhost/haskoin-pod-" `isPrefixOf`) . snd
  describe "At boot" $
    it "each pod waits for no other service: it starts on what the installer put there" $ \us ->
      forM_ (pods us) $ \p -> do
        let pod = unit p ".pod"
        forM_ ["Wants", "After", "Requires"] $ \k ->
          (p.net.name, k, values "Unit" k pod) `shouldBe` (p.net.name, k, [])
  describe "The database at an upgrade" $
    it "is replaced, if of an older version, only with --replace-old-database" $ \us ->
      forM_ allNetworks $ \n -> do
        let on = filesOf UserReplace n us
            off = filesOf User n us
            store = "haskoin-" <> n.name <> "-store.container"
            replace fs =
              filter ("REPLACE_OLD_DATABASE=" `isPrefixOf`) $
                maybe [] (values "Container" "Environment" . entries) (lookup store fs)
        (n.name, replace on) `shouldBe` (n.name, ["REPLACE_OLD_DATABASE=true"])
        (n.name, replace off) `shouldBe` (n.name, [])
        (n.name, [f | (f, t) <- on, lookup f off /= Just t]) `shouldBe` (n.name, [store])
  describe "The node and the store" $
    it "share the node's files, read only for the store" $ \us ->
      forM_ (pods us) $ \p -> do
        let nodeVolume = podName p <> "-node.volume"
            u = if p.mode == System then ":U" else ""
        values "Container" "Volume" (unit p "-node.container") `shouldBe` [nodeVolume <> ":/data" <> u]
        values "Container" "Volume" (unit p "-store.container")
          `shouldSatisfy` elem (nodeVolume <> ":/home/haskoin/.bitcoin:ro")
  describe "Valkey" $
    it "is the only part that can be left out: no other unit requires it, and the store wants it" $ \us ->
      forM_ (pods us) $ \p -> do
        let valkey = podName p <> "-valkey"
            store = unit p "-store.container"
            others = [(f, entries t) | (f, t) <- p.files, not ((valkey <> ".") `isPrefixOf` f)]
            requiring u = concatMap (\k -> concatMap words (values "Unit" k u)) ["Requires", "BindsTo", "Requisite"]
            quadletNames u = concatMap (\k -> values "Container" k u) ["Image", "Volume", "Pod"]
        forM_ others $ \(f, u) -> do
          (f, filter (valkey `isPrefixOf`) (requiring u)) `shouldBe` (f, [])
          (f, filter (valkey `isInfixOf`) (quadletNames u)) `shouldBe` (f, [])
        concatMap words (values "Unit" "Wants" store) `shouldBe` [valkey <> ".service"]
        requiring store `shouldBe` [podName p <> "-node.service"]
  describe "The three layouts (install --redis, --node-rpc)" $ do
    it "leaves Valkey out for --redis, and gives the store its URL, the password escaped, in secrets.env" $ \_ ->
      forM_ [[], ["--system"]] $ \target ->
        withLayout (\tmp -> target <> redisElsewhere tmp) "btc" $ \(dir, fs) -> do
          let store = effective fs "btc" "haskoin-btc-store.container"
          skipped fs "btc" `shouldBe` ["haskoin-btc-valkey.container"]
          values "Container" "EnvironmentFile" store
            `shouldBe` [dir </> "haskoin-btc-store.container.d/secrets.env"]
          secrets fs `shouldBe` ["REDIS_URL=redis://:s3cret%2Fr%40dis%20%25@valkey.lan:6379"]
          mode <- fileMode (dir </> "haskoin-btc-store.container.d/secrets.env")
          mode `shouldBe` "600"
          -- the pod is the full one's but for Valkey
          values "Pod" "PublishPort" (effective fs "btc" "haskoin-btc.pod") `shouldSatisfy` ((== 3) . length)
          noPasswords fs
    it "runs the store alone for --node-rpc: no node, the blocks folder read only, the store's port alone" $ \_ ->
      forM_ [("btc", Nothing), ("btcreg", Just "127.0.0.1")] $ \(net, ip) ->
        withLayout (\tmp -> "--system" : redisElsewhere tmp <> nodeElsewhere tmp) net $ \(dir, fs) -> do
          let name = "haskoin-" <> net
              store = effective fs net (name <> "-store.container")
          sort (skipped fs net)
            `shouldBe` sort [name <> "-node.container", name <> "-node.volume", name <> "-valkey.container"]
          map ((.ip) . portOf) (values "Pod" "PublishPort" (effective fs net (name <> ".pod"))) `shouldBe` [ip]
          values "Pod" "PublishPort" (effective fs net (name <> ".pod"))
            `shouldSatisfy` all (":3000" `isSuffixOf`)
          values "Container" "Volume" store
            `shouldBe` [ name <> "-store.volume:/home/haskoin/.haskoin-store:U",
                         takeDirectory dir </> "blocks" <> ":/home/haskoin/node-blocks:ro"
                       ]
          values "Container" "Environment" store `shouldBe` ["NODE_BLOCKS=/home/haskoin/node-blocks"]
          secrets fs
            `shouldBe` [ "REDIS_URL=redis://:s3cret%2Fr%40dis%20%25@valkey.lan:6379",
                         "NODE_RPC=http://alice:p%40ss%2Fw%3Ard@node.lan:8332/"
                       ]
          noPasswords fs
    it "keeps the layout installed when given none, and --full takes it away" $ \_ ->
      withLayout (\tmp -> "--system" : redisElsewhere tmp <> nodeElsewhere tmp) "btc" $ \(dir, fs) -> do
        again <- installUnits dir ["--system", "btc"]
        again `shouldBe` fs
        back <- installUnits dir ["--system", "--full", "btc"]
        [f | (f, _) <- back, ".d/" `isInfixOf` f] `shouldBe` ["haskoin-btc-.container.d/user.conf"]
    it "refuses a password on the command line, a part missing, and a layout for two pods" $ \_ ->
      withSystemTempDirectory "layout" $ \tmp -> do
        writeFile (tmp </> "rpc.pw") "alice:secret\n"
        let refused args = do
              (code, _, err) <- readProcessWithExitCode "containers/pod/install" (["--units", tmp </> "u"] <> args) ""
              (args, code /= ExitSuccess, null err) `shouldBe` (args, True, False)
        refused ["--redis", "redis://:pw@valkey.lan:6379", "btc"]
        refused ["--redis", "redis://valkey.lan:6379", "btc", "bch"]
        refused ["--node-rpc", "http://node.lan:8332/", "btc"]
        refused
          [ "--redis",
            "redis://valkey.lan:6379",
            "--node-rpc",
            "http://alice:secret@node.lan:8332/",
            "--node-rpc-auth",
            tmp </> "rpc.pw",
            "--node-blocks",
            tmp,
            "btc"
          ]
        refused ["--redis", "redis://valkey.lan:6379", "--node-rpc", "http://node.lan:8332/", "btc"]
        refused ["--full", "--redis", "redis://valkey.lan:6379", "btc"]
    it "opens no peer port in ufw for the store alone" $ \_ ->
      withLayout (\tmp -> "--system" : redisElsewhere tmp <> nodeElsewhere tmp) "btc" $ \(dir, _) ->
        withUfw "active" $ \run -> do
          _ <- run ("system_unit_dir=" <> dir <> "; ufw_sync btc bch")
          (_, listed, _) <- run "ufw show added"
          ("8333" `isInfixOf` listed, "8433" `isInfixOf` listed) `shouldBe` (False, True)

-- | The two targets of the installer (a user install, and a system install
-- with @--system@), the user's with @--replace-old-database@, and the units
-- of the pod packages (@--system --packaged@), with @--no-boot@ on Fedora.
data Mode = User | System | UserReplace | Package | PackageNoBoot
  deriving (Eq, Show)

-- | A network of the pods: the store's name of it, its chain, and the flag
-- that the node takes for it.
data Network = Network {name :: String, chain :: Chain, flag :: String}

-- | What the spec knows of a chain, apart from the installer: its node's
-- own peer-to-peer and RPC ports, for each network's flag.
data Chain = Chain {defaults :: [(String, (Int, Int))]}

bitcoin :: Chain
bitcoin = Chain [("", (8333, 8332)), ("-regtest", (18444, 18443)), ("-testnet4", (48333, 48332))]

bitcoinCash :: Chain
bitcoinCash = Chain [("", (8333, 8332)), ("-regtest", (18444, 18443)), ("-testnet4", (28333, 28332))]

-- | Every network that the README lists, named as the store names them.
allNetworks :: [Network]
allNetworks =
  [ Network "btc" bitcoin "",
    Network "bch" bitcoinCash "",
    Network "btctest4" bitcoin "-testnet4",
    Network "bchtest4" bitcoinCash "-testnet4",
    Network "btcreg" bitcoin "-regtest",
    Network "bchreg" bitcoinCash "-regtest"
  ]

-- | A folder with a stand-in @ufw@ in front of the real one on the PATH,
-- which keeps its rules in a file, and a way to run commands of
-- @containers\/pod\/common.sh@ with it, as the system install does. The
-- argument is the state of the firewall, @active@ or @inactive@. The
-- stand-in knows what @ufw_sync@ uses: @status@, @show added@, a rule with a
-- comment (an identical rule is skipped), @--force route delete RULE@ (ufw's syntax for a forwarding rule), which finds
-- the rule whatever its comment, and @--stub-state STATE@.
withUfw :: String -> ((String -> IO (ExitCode, String, String)) -> IO a) -> IO a
withUfw state act = withSystemTempDirectory "ufw" $ \tmp -> do
  writeFile (tmp </> "state") state
  writeFile (tmp </> "rules") ""
  writeFile (tmp </> "ufw") $
    unlines
      [ "#!/usr/bin/env bash",
        "dir=$(dirname \"$0\"); state=$dir/state; rules=$dir/rules",
        "case \"$1\" in",
        "  status) echo \"Status: $(cat \"$state\")\"; exit 0 ;;",
        "  show) echo \"Added user rules (see 'ufw status' for running firewall):\"",
        "        if [ -s \"$rules\" ]; then cat \"$rules\"; else echo '(None)'; fi; exit 0 ;;",
        "  --stub-state) echo \"$2\" > \"$state\"; exit 0 ;;",
        "  --force) [ \"$2 $3\" = 'route delete' ] || exit 1; shift 3",
        "    grep -v -F -x -e \"$(grep -F -e \"ufw route $* comment '\" \"$rules\" | head -n 1)\" \"$rules\" > \"$rules.new\" || true",
        "    mv \"$rules.new\" \"$rules\"; exit 0 ;;",
        "esac",
        "comment=${*: -1}; rule=${*:1:$#-2}",
        "line=\"ufw $rule comment '$comment'\"",
        "grep -q -F -e \"ufw $rule comment '\" \"$rules\" || echo \"$line\" >> \"$rules\""
      ]
  _ <- readProcessWithExitCode "chmod" ["+x", tmp </> "ufw"] ""
  base <- getEnvironment
  let run cmd =
        readCreateProcessWithExitCode
          ( (proc "bash" ["-c", ". containers/pod/common.sh; system=true; " <> cmd])
              { env = Just (("PATH", tmp <> ":" <> maybe "" id (lookup "PATH" base)) : [kv | kv@(k, _) <- base, k /= "PATH"])
              }
          )
          ""
  act run

-- | The rules in the output of @ufw show added@.
rulesOf :: String -> [String]
rulesOf = filter ("ufw " `isPrefixOf`) . lines

-- | Runs a script piped into bash, as @curl ... | bash -s -- ARGS@ runs
-- it: with the environment of the tests and @ENV@ over it, and no terminal.
piped :: String -> [(String, String)] -> [String] -> IO (ExitCode, String, String)
piped script extra args = do
  base <- getEnvironment
  let env = extra <> [kv | kv@(k, _) <- base, k `notElem` map fst extra]
  readCreateProcessWithExitCode ((proc "bash" ("-s" : "--" : args)) {env = Just env}) script

-- | The script of the repository, piped.
piped' :: [String] -> IO (ExitCode, String, String)
piped' args = readFile "containers/pod/setup" >>= \s -> piped s [] args

-- | A dry run of the script piped, on a machine of the os-release text and
-- the processor given, whose Nix is the program given (@none@: no Nix),
-- with Nix's services of the networks given installed: its exit code and
-- all that it said.
dryRun :: String -> [String] -> String -> String -> [String] -> IO (ExitCode, String)
dryRun nix targets os machine args =
  withSystemTempDirectory "setup" $ \tmp -> do
    writeFile (tmp </> "os-release") os
    createDirectory (tmp </> "units")
    forM_ targets $ \net -> writeFile (tmp </> "units" </> ("haskoin-" <> net <> ".target")) ""
    script <- readFile "containers/pod/setup"
    let env =
          [ ("HOME", tmp),
            ("HASKOIN_SETUP_OS_RELEASE", tmp </> "os-release"),
            ("HASKOIN_SETUP_MACHINE", machine),
            ("HASKOIN_SETUP_NIX", nix),
            ("HASKOIN_SETUP_UNITS", tmp </> "units")
          ]
    (got, out, err) <- piped script env ("--dry-run" : args)
    return (got, out <> err)

-- | The ways with Nix on the machine (the program is never run by a dry
-- run): a release with packages takes them, one without takes Nix, the
-- options force each way; and Nix's services installed (their targets)
-- found by --upgrade and --uninstall, and kept from another way.
nixWays :: [(String, [String], [String], ExitCode, String)]
nixWays =
  [ (noble, [], [], ExitSuccess, "nix/services install btc"),
    (noble, [], ["--pod"], ExitSuccess, "fetch the source of haskoin-store"),
    (resolute, [], [], ExitSuccess, "apt-get install haskoin-store-pod-btc;"),
    (resolute, [], ["--nix", "btc", "bch"], ExitSuccess, "nix/services install btc bch"),
    (resolute, [], ["--nix", "--native"], ExitFailure 1, "one way"),
    (noble, [], ["--redis", "redis://valkey.lan", "btc"], ExitSuccess, "install --redis-url redis://valkey.lan btc"),
    (noble, ["btc", "bch"], ["--upgrade"], ExitSuccess, "built by Nix (nix/services), of btc bch"),
    (noble, ["btc", "bch"], ["--uninstall", "bch"], ExitSuccess, "nix/services uninstall bch: Nix's services go"),
    (noble, ["btc"], ["--uninstall", "--data"], ExitSuccess, "nix/services uninstall --data btc"),
    (resolute, ["btc"], ["btc"], ExitFailure 1, "btc is installed here by Nix"),
    (noble, ["btc"], ["btc"], ExitSuccess, "The store of btc is installed already")
  ]
  where
    ubuntu r = "ID=ubuntu\nPRETTY_NAME=Ubuntu\nVERSION_ID=26.04\nVERSION_CODENAME=" <> r <> "\n"
    noble = ubuntu "noble"
    resolute = ubuntu "resolute"

-- | Each way of the script, and its edges: a system and release that the
-- packages are built for, one that they are not, another family, another
-- processor, NixOS, and the native packages asked for where they exist
-- and where they do not; with the exit code and a line of what it says.
-- The machine has no Nix (nixWays has it).
ways :: [(String, String, [String], ExitCode, String)]
ways =
  [ (ubuntu "resolute", "x86_64", [], ExitSuccess, "apt-get install haskoin-store-pod-btc;"),
    ( ubuntu "resolute",
      "x86_64",
      ["btc", "bch"],
      ExitSuccess,
      "apt-get install haskoin-store-pod-btc haskoin-store-pod-bch;"
    ),
    (fedora, "x86_64", ["--no-start"], ExitSuccess, "start nothing, now or at boot"),
    ( fedora,
      "x86_64",
      ["--native", "bch"],
      ExitSuccess,
      "install haskoin-store, haskoin-bitcoin-cash-node and valkey"
    ),
    (fedora, "x86_64", ["--native", "btc", "bch"], ExitFailure 1, "the native packages run one node"),
    (ubuntu "resolute", "x86_64", ["--direct"], ExitSuccess, "fetch the source of haskoin-store"),
    (ubuntu "noble", "x86_64", [], ExitSuccess, "build for none of its release"),
    (ubuntu "resolute", "aarch64", [], ExitSuccess, "build for x86-64 alone"),
    ("ID=alpine\nPRETTY_NAME=Alpine\n", "x86_64", [], ExitSuccess, "Debian, Ubuntu and Fedora alone"),
    ("ID=alpine\nPRETTY_NAME=Alpine\n", "x86_64", ["--native"], ExitFailure 1, "No native packages here"),
    ("ID=nixos\nPRETTY_NAME=NixOS\n", "x86_64", [], ExitFailure 1, "services.haskoin-store.networks.btc"),
    ("ID=alpine\nPRETTY_NAME=Alpine\n", "x86_64", ["--nix"], ExitFailure 1, "no Nix on this machine"),
    (fedora, "x86_64", ["doge"], ExitFailure 1, "no network doge"),
    ( fedora,
      "x86_64",
      ["--redis", "redis://valkey.lan:6379", "btc"],
      ExitSuccess,
      "lay out the pod btc: the node and the store, with Valkey or Redis at redis://valkey.lan:6379"
    ),
    (fedora, "x86_64", ["--redis", "redis://valkey.lan:6379", "btc", "bch"], ExitFailure 1, "that of one pod"),
    (fedora, "x86_64", ["--native", "--redis", "redis://valkey.lan:6379"], ExitFailure 1, "the layouts are the pod's")
  ]
  where
    ubuntu r = "ID=ubuntu\nPRETTY_NAME=Ubuntu\nVERSION_ID=26.04\nVERSION_CODENAME=" <> r <> "\n"
    fedora = "ID=fedora\nPRETTY_NAME=Fedora\nVERSION_ID=45\n"

-- | The units that the installer wrote, in each mode: their names and
-- their text; a file of a drop-in folder by its path in the unit folder.
type Installed = [(Mode, [(FilePath, String)])]

-- | Runs the installer with @--units@, for every network, in both modes,
-- in the user's with @--replace-old-database@, and for a pod package
-- (@--system --packaged@).
installed :: IO Installed
installed = withSystemTempDirectory "quadlet" $ \tmp ->
  forM modes $ \(mode, flags) ->
    (,) mode <$> installUnits (tmp </> show mode) (flags <> map (.name) allNetworks)

-- | Runs the installer with @--units DIR@ and the arguments, and reads
-- what it wrote there.
installUnits :: FilePath -> [String] -> IO [(FilePath, String)]
installUnits dir args = do
  (code, out, err) <- readProcessWithExitCode "containers/pod/install" (["--units", dir] <> args) ""
  unless (code == ExitSuccess) $ fail (unlines ["the installer failed", out, err])
  names <- listDirectory dir
  paths <- fmap concat . forM (sort names) $ \f -> do
    folder <- doesDirectoryExist (dir </> f)
    if folder then map (f </>) . sort <$> listDirectory (dir </> f) else return [f]
  forM paths $ \f -> (,) f . C8.unpack <$> C8.readFile (dir </> f)

-- | The units of a network's pod in a layout, which the options (given
-- the temporary folder, which holds the files of passwords and the
-- node's blocks folder) choose: the folder of the units, and the units.
withLayout :: (FilePath -> [String]) -> String -> ((FilePath, [(FilePath, String)]) -> IO a) -> IO a
withLayout flags net act = withSystemTempDirectory "layout" $ \tmp -> do
  writeFile (tmp </> "redis.pw") "s3cret/r@dis %\n"
  writeFile (tmp </> "rpc.pw") "alice:p@ss/w:rd\n"
  createDirectory (tmp </> "blocks")
  let dir = tmp </> "units"
  fs <- installUnits dir (flags tmp <> [net])
  act (dir, fs)

redisElsewhere :: FilePath -> [String]
redisElsewhere tmp = ["--redis", "redis://valkey.lan:6379", "--redis-auth", tmp </> "redis.pw"]

nodeElsewhere :: FilePath -> [String]
nodeElsewhere tmp =
  ["--node-rpc", "http://node.lan:8332/", "--node-rpc-auth", tmp </> "rpc.pw", "--node-blocks", tmp </> "blocks"]

-- | A unit with its drop-ins, in the order that Quadlet reads them: its
-- own folder's, then the one of every container of the network.
effective :: [(FilePath, String)] -> String -> String -> [Entry]
effective fs net name =
  concat $
    [entries t | (f, t) <- fs, f == name]
      <> [entries t | (f, t) <- fs, (name <> ".d/") `isPrefixOf` f, ".conf" `isSuffixOf` f]
      <> [ entries t
         | ".container" `isSuffixOf` name,
           (f, t) <- fs,
           ("haskoin-" <> net <> "-.container.d/") `isPrefixOf` f
         ]

-- | The units that a drop-in keeps from starting, by a condition that
-- always fails.
skipped :: [(FilePath, String)] -> String -> [String]
skipped fs net =
  [ name
  | (name, _) <- fs,
    '/' `notElem` name,
    values "Unit" "ConditionPathExists" (effective fs net name) == ["!/"]
  ]

-- | The settings of the store's secrets.env.
secrets :: [(FilePath, String)] -> [String]
secrets fs =
  [ l
  | (f, t) <- fs,
    "-store.container.d/secrets.env" `isSuffixOf` f,
    l <- lines t,
    not ("#" `isPrefixOf` l)
  ]

-- | No password of withLayout in a unit or a drop-in: in secrets.env alone.
noPasswords :: [(FilePath, String)] -> Expectation
noPasswords fs =
  forM_ [(f, t) | (f, t) <- fs, not ("secrets.env" `isSuffixOf` f)] $ \(f, t) ->
    (f, any (`isInfixOf` t) ["s3cret", "p@ss", "p%40ss"]) `shouldBe` (f, False)

-- | The permissions of a file, in octal.
fileMode :: FilePath -> IO String
fileMode f = do
  (_, out, _) <- readProcessWithExitCode "stat" ["-c", "%a", f] ""
  return (filter isDigit out)

modes :: [(Mode, [String])]
modes =
  [ (User, []),
    (System, ["--system"]),
    (UserReplace, ["--replace-old-database"]),
    (Package, ["--system", "--packaged"]),
    (PackageNoBoot, ["--system", "--packaged", "--no-boot"])
  ]

-- | A pod of a network, in a mode: the units of that network alone.
data Pod = Pod {mode :: Mode, net :: Network, files :: [(FilePath, String)]}

podName :: Pod -> String
podName p = "haskoin-" <> p.net.name

filesOf :: Mode -> Network -> Installed -> [(FilePath, String)]
filesOf m n us =
  [ (f, t)
  | Just files <- [lookup m us],
    (f, t) <- files,
    any (`isPrefixOf` f) ["haskoin-" <> n.name <> ".", "haskoin-" <> n.name <> "-"]
  ]

podsOf :: Mode -> Installed -> [Pod]
podsOf m us = [Pod m n (filesOf m n us) | n <- allNetworks]

pods :: Installed -> [Pod]
pods us = podsOf User us <> podsOf System us

-- | A unit of a pod, by what follows the pod's name in its file name.
unit :: Pod -> String -> [Entry]
unit p suffix = case lookup (podName p <> suffix) p.files of
  Just t -> entries t
  Nothing -> error ("no unit " <> podName p <> suffix <> " in " <> show p.mode <> " mode")

label :: Pod -> String
label p = show p.mode <> " " <> p.net.name

-- | The containers of every pod, by mode and file name.
containers :: Installed -> [(String, [Entry])]
containers us =
  [ (show m <> " " <> f, entries t)
  | (m, files) <- us,
    (f, t) <- files,
    ".container" `isSuffixOf` f
  ]

-- | The node's Exec, its words.
nodeExec :: Pod -> [String]
nodeExec p = case final "Container" "Exec" (unit p "-node.container") of
  Just e -> words e
  Nothing -> error ("no Exec of the node of " <> label p)

-- | The pod's ports, as Podman reads @[IP:]HOST:CONTAINER@.
data Port = Port {ip :: Maybe String, host :: Int, inside :: Int}
  deriving (Eq, Show)

published :: Pod -> [Port]
published p = map portOf (values "Pod" "PublishPort" (unit p ".pod"))

portOf :: String -> Port
portOf v = case splitOn ':' v of
  [h, c] -> Port Nothing (number h) (number c)
  [i, h, c] -> Port (Just i) (number h) (number c)
  _ -> error ("a port of the form [IP:]HOST:CONTAINER, not " <> v)

-- | The node's own RPC port inside the pod: its network's default.
rpcOf :: Pod -> Int
rpcOf p = case lookup p.net.flag p.net.chain.defaults of
  Just (_, rpc) -> rpc
  Nothing -> error ("no ports of the network " <> p.net.flag)

publishes :: Pod -> Expectation
publishes p = do
  let rpc = rpcOf p
      ports = published p
      at n = [q | q <- ports, q.inside == n]
      peers = [q | q <- ports, q.inside `notElem` [rpc, 3000]]
  (label p, length ports, map (.inside) (at rpc <> at 3000)) `shouldBe` (label p, 3, [rpc, 3000])
  (label p, map (.ip) (at rpc)) `shouldBe` (label p, [Just "127.0.0.1"])
  -- the node tells its peers the port that it listens on: the same inside
  (label p, [q.host == q.inside | q <- peers]) `shouldBe` (label p, [True])

programs :: Pod -> Expectation
programs p = do
  let conf = "-conf=/etc/haskoin/bitcoin.conf"
      -- a list, which Podman runs with no shell: the image has none
      cli = Just (show ["bitcoin-cli", conf, "-datadir=/data", "getrpcinfo"])
      list = filter (/= ' ')
      -- on the pods' bridge, the RPC on every address of the pod, for the
      -- bridge's gateway alone (NAME-node.container)
      bridge = if p.mode == System then ["-rpcbind=0.0.0.0", "-rpcallowip=10.89.88.1"] else []
  (label p, nodeExec p) `shouldBe` (label p, ["bitcoind", conf, "-datadir=/data"] <> bridge)
  forM_ ["HealthCmd", "HealthStartupCmd"] $ \k ->
    (label p, k, list <$> final "Container" k (unit p "-node.container")) `shouldBe` (label p, k, cli)
  (label p, final "Container" "Exec" (unit p "-valkey.container"))
    `shouldBe` (label p, Just "valkey-server /etc/haskoin/valkey.conf")
  (label p, final "Container" "Exec" (unit p "-store.container")) `shouldBe` (label p, Just "haskoin-store")
  -- the store's settings are the image's: none in its unit, but the one
  -- of an upgrade
  let settings = values "Container" "Environment" (unit p "-store.container")
  (label p, filter (not . ("REPLACE_OLD_DATABASE=" `isPrefixOf`)) settings) `shouldBe` (label p, [])

onNetwork :: Pod -> Expectation
onNetwork p =
  forM_ ["-node", "-valkey", "-store"] $ \c ->
    (label p, c, values "Container" "Image" (unit p (c <> ".container")))
      `shouldBe` (label p, c, ["localhost/haskoin-pod-" <> p.net.name <> ":latest"])

-- | A key of a unit, in its section, with continued lines joined.
data Entry = Entry {section :: String, key :: String, value :: String}

-- | The entries of a unit file, in order.
entries :: String -> [Entry]
entries = go "" . joined . lines
  where
    joined (l : rest)
      | Just start <- stripSuffixOf "\\" l = case joined rest of
          next : more -> (start <> " " <> dropWhile isSpace next) : more
          [] -> [start]
      | otherwise = l : joined rest
    joined [] = []
    go _ [] = []
    go s (l : rest)
      | null (trim l) || "#" `isPrefixOf` l || ";" `isPrefixOf` l = go s rest
      | "[" `isPrefixOf` l = go (takeWhile (/= ']') (drop 1 l)) rest
      | otherwise = case break (== '=') l of
          (k, '=' : v) -> Entry s (trim k) (trim v) : go s rest
          _ -> error ("a line of a unit that is no key: " <> l)

-- | The values of a key, as Quadlet takes them: each line adds one, and an
-- empty one clears those before it.
values :: String -> String -> [Entry] -> [String]
values s k = foldl add []
  where
    add acc e
      | e.section /= s || e.key /= k = acc
      | null e.value = []
      | otherwise = acc <> [e.value]

-- | The value of a key that Quadlet takes once: the last one.
final :: String -> String -> [Entry] -> Maybe String
final s k u = case reverse [e.value | e <- u, e.section == s, e.key == k] of
  v : _ -> Just v
  [] -> Nothing

number :: String -> Int
number s
  | not (null s) && all isDigit s = read s
  | otherwise = error ("a number, not " <> s)

splitOn :: Char -> String -> [String]
splitOn c s = case break (== c) s of
  (a, _ : rest) -> a : splitOn c rest
  (a, []) -> [a]

stripSuffixOf :: String -> String -> Maybe String
stripSuffixOf suffix s
  | suffix `isSuffixOf` s = Just (take (length s - length suffix) s)
  | otherwise = Nothing

trim :: String -> String
trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse
