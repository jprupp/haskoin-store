-- | The test that decides whether the API over the settled files is the
-- API of the store (@docs\/settled-api.md@), against the real nodes, in
-- Podman.
--
-- A regtest node makes a varied chain. Its block files are bootstrapped,
-- three blocks below its best block, and a store takes over there: its
-- history is in the settled files and its last blocks in the tip layer. A
-- second store syncs the same chain from the node over the peer-to-peer
-- protocol, the old way. Each store has a Valkey of its own and a web
-- server. Every route is asked of both, for every block, transaction and
-- address of the chain, and the JSON of the two answers must be the same,
-- but for the differences listed in 'expectedDifference', each with its
-- reason.
module Haskoin.Store.SettledApiSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Monad (forM, forM_, void, when)
import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Containers.ListUtils (nubOrd)
import Data.List (intercalate, isPrefixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store (Store, StoreConfig (..), runWebSocket, settledConfig, withStore)
import Haskoin.Store.Bootstrap (Settings (indexDir), describeFailure)
import Haskoin.Store.Bootstrap.Model (fromCopy)
import Haskoin.Store.Bootstrap.NodeSpec (asked, copyBlocks, settingsIn, varied)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withRamDir, withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.Integration.Valkey qualified as Valkey
import Haskoin.Store.IntegrationSpec (Server, arr, difference, getJSON, grantedBy, listening, storeConfig, webConfig)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import Test.Hspec
import Test.Podman

spec :: Spec
spec = do
  usable <- runIO podmanReady
  forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
    describe ("the API of a bootstrapped store of " <> name kind) $
      it "answers every route as a store synced over the peer-to-peer protocol" $
        case usable of
          Left why -> pendingWith why
          Right () -> compareStores kind
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | The two stores of one node, and the comparison of every route.
compareStores :: NodeKind -> IO ()
compareStores kind = do
  let net = nodeNetwork kind
      c = nodeContainer kind
      indexed = c {command = c.command <> ["-coinstatsindex=1", "-rest=1"]}
  withPod (pod "settled-api" [redisContainer, indexed]) {readyWithin = 120} $ \p ->
    withPod (pod "settled-api-cache" [redisContainer]) {readyWithin = 60} $ \q -> do
      node <- nodeOf kind p
      waitRpc node
      ensureWallet node
      void (varied kind node)
      withSystemTempDirectory "haskoin-store-settled-api" $ \dir -> do
        copyBlocks p kind (dir </> "node")
        let out = dir </> "store"
            settings = (settingsIn net out (asked net node)) {indexDir = out </> "settled"}
        void (either (fail . describeFailure) pure =<< fromCopy (dir </> "node") settings (\_ -> pure ()))
        withRamDir $ \synced -> do
          let quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}
              granted = grantedBy True kind
              old = storeConfig net quiet synced (Valkey.redisURL p) node.peer granted
              new =
                (storeConfig net quiet (out </> "db") (Valkey.redisURL q) node.peer granted)
                  { blocks = out </> "blocks",
                    settled = Just (settledConfig (out </> "settled"))
                  }
          withServed quiet old $ \oldServer -> withServed quiet new $ \newServer -> do
            best <- bestBlockHash node
            waitBest oldServer best
            waitBest newServer best
            paths <- routesOf node
            results <- forM paths $ \path -> do
              a <- getJSON oldServer path
              b <- getJSON newServer path
              pure (path, a, b)
            let differing = [(path, a, b) | (path, a, b) <- results, a /= b]
                unexpected = [r | r@(path, _, _) <- differing, not (expectedDifference kind path)]
            hPutStrLn stderr $
              unwords
                [ show (length paths),
                  "routes compared,",
                  show (length differing),
                  "different,",
                  show (length unexpected),
                  "not expected,",
                  show (length [() | (_, a, b) <- results, fst a == 200, fst b == 200]),
                  "answered 200 by both"
                ]
            forM_ (take 10 differing) $ \(path, a, b) ->
              hPutStrLn stderr ("  " <> path <> ": " <> show (fst a, fst b) <> " " <> difference "" (snd a) (snd b))
            when (null paths) $ expectationFailure "no route was compared"
            -- a route that both stores refuse compares nothing
            forM_ [path | (path, a, b) <- results, fst a /= 200, fst a == fst b] $ \path ->
              hPutStrLn stderr ("  not 200 on either: " <> path)
            case unexpected of
              [] -> pure ()
              _ ->
                expectationFailure . intercalate "\n" $
                  [ path <> ": status " <> show (fst a, fst b) <> ", " <> difference "" (snd a) (snd b)
                  | (path, a, b) <- take 20 unexpected
                  ]

-- | A store with a web server on a Unix socket of its own.
withServed :: Logger -> StoreConfig -> (Server -> IO ()) -> IO ()
withServed logger cfg go =
  withStore cfg $ \store ->
    listening $ \(sock, server) ->
      withAsync (runWebSocket (webConfig logger (store :: Store)) sock) $ \a -> link a >> go server

-- | Wait until a store answers with the best block of the node.
waitBest :: Server -> Text -> IO ()
waitBest server best = go (480 :: Int)
  where
    go n = do
      (code, b) <- getJSON server "/block/best?notx=true"
      let hash = case b of
            Object o -> case KeyMap.lookup "hash" o of
              Just (String t) -> Just t
              _ -> Nothing
            _ -> Nothing
      if code == 200 && hash == Just best
        then pure ()
        else
          if n <= 0
            then expectationFailure ("a store did not reach the best block of the node: " <> show (code, hash))
            else threadDelay 250000 >> go (n - 1)

-- | Every route of the API, for every block, transaction and address of
-- the chain of the node, with the parameters of paging that cross the
-- fold height.
routesOf :: Node -> IO [String]
routesOf node = do
  top <- rpcInt =<< rpc node "getblockcount" []
  blocks <- forM [0 .. top] $ \h -> do
    hash <- rpcText =<< rpc node "getblockhash" [Number (fromIntegral h)]
    b <- rpc node "getblock" [String hash, Number 2]
    pure (h, hash, b)
  let txids = nubOrd [t | (_, _, b) <- blocks, tx <- arr (field' "tx" b), String t <- [field' "txid" tx]]
      addresses =
        nubOrd
          [ a
          | (_, _, b) <- blocks,
            tx <- arr (field' "tx" b),
            out <- arr (field' "vout" tx),
            String a <- [field' "address" (field' "scriptPubKey" out)]
          ]
      -- the categories of the tokens of Bitcoin Cash
      categories =
        nubOrd
          [ cat
          | (_, _, b) <- blocks,
            tx <- arr (field' "tx" b),
            out <- arr (field' "vout" tx),
            String cat <- [field' "category" (field' "tokenData" out)]
          ]
      tokenRoutes =
        concat
          [ [ "/token/" <> cat' <> "/holders",
              "/token/" <> cat' <> "/unspent",
              "/token/" <> cat' <> "/transactions",
              "/token/" <> cat' <> "/transactions?limit=1"
            ]
          | cat <- categories,
            let cat' = T.unpack cat
          ]
      times = [t | (_, _, b) <- blocks, Just t <- [toBoundedInteger' (field' "time" b)]]
      heights = [h | (h, _, _) <- blocks]
      some xs = take 40 xs
      joined xs = intercalate "," (map T.unpack xs)
      blockRoutes =
        ["/block/best", "/block/best/raw", "/block/latest", "/block/latest?notx=true"]
          <> concat
            [ [ "/block/" <> T.unpack hash,
                "/block/" <> T.unpack hash <> "?notx=true",
                "/block/" <> T.unpack hash <> "/raw",
                "/block/height/" <> show h,
                "/block/height/" <> show h <> "/raw",
                "/transactions/block/" <> T.unpack hash,
                "/transactions/block/" <> T.unpack hash <> "/raw",
                "/blockchain/rawblock/" <> T.unpack hash,
                "/blockchain/block-height/" <> show h
              ]
            | (h, hash, _) <- blocks
            ]
          <> ["/blocks?blocks=" <> joined [hash | (_, hash, _) <- some (reverse blocks)]]
          <> ["/block/heights?heights=" <> intercalate "," (map show (some (reverse heights)))]
          <> concat [["/block/time/" <> show t, "/block/mtp/" <> show t] | t <- some (reverse times)]
      txRoutes =
        concat
          [ [ "/transaction/" <> T.unpack t,
              "/transaction/" <> T.unpack t <> "/raw",
              "/transaction/" <> T.unpack t <> "/after/" <> show (max 0 (top - 2)),
              "/blockchain/rawtx/" <> T.unpack t,
              "/blockchain/q/txtotalbtcoutput/" <> T.unpack t,
              "/blockchain/q/txtotalbtcinput/" <> T.unpack t,
              "/blockchain/q/txfee/" <> T.unpack t
            ]
          | t <- txids
          ]
          <> ["/transactions?txids=" <> joined (some txids), "/transactions/raw?txids=" <> joined (some txids)]
      addressRoutes =
        concat
          [ [ "/address/" <> a' <> "/balance",
              "/address/" <> a' <> "/transactions",
              "/address/" <> a' <> "/transactions?limit=2",
              "/address/" <> a' <> "/transactions?limit=2&offset=1",
              "/address/" <> a' <> "/transactions?height=" <> show (top - 2),
              "/address/" <> a' <> "/transactions?height=" <> show (top - 5) <> "&limit=3",
              "/address/" <> a' <> "/transactions/full",
              "/address/" <> a' <> "/unspent",
              "/address/" <> a' <> "/unspent?limit=2&offset=1",
              "/address/" <> a' <> "/unspent?height=" <> show (top - 3),
              "/address/" <> a' <> "/tokens",
              "/blockchain/rawaddr/" <> a',
              "/blockchain/q/getreceivedbyaddress/" <> a',
              "/blockchain/q/getsentbyaddress/" <> a',
              "/blockchain/q/addressbalance/" <> a',
              "/blockchain/q/addressfirstseen/" <> a'
            ]
          | a <- addresses,
            let a' = T.unpack a
          ]
          <> concat
            [ [ "/address/balances?addresses=" <> joined group,
                "/address/transactions?addresses=" <> joined group,
                "/address/transactions?addresses=" <> joined group <> "&limit=5&offset=2",
                "/address/transactions/full?addresses=" <> joined group <> "&limit=5",
                "/address/unspent?addresses=" <> joined group,
                "/address/unspent?addresses=" <> joined group <> "&limit=4&offset=1",
                "/blockchain/balance?active=" <> intercalate "|" (map T.unpack group),
                "/blockchain/multiaddr?active=" <> intercalate "|" (map T.unpack group),
                "/blockchain/unspent?active=" <> intercalate "|" (map T.unpack group)
              ]
            | group <- groupsOf 4 addresses
            ]
      otherRoutes =
        [ "/mempool",
          "/blockchain/latestblock",
          "/blockchain/q/getblockcount",
          "/blockchain/q/latesthash",
          "/blockchain/q/bcperblock",
          "/blockchain/unconfirmed-transactions"
        ]
  pure (blockRoutes <> txRoutes <> addressRoutes <> tokenRoutes <> otherRoutes)
  where
    groupsOf n xs = case splitAt n xs of
      ([], _) -> []
      (g, rest) -> g : groupsOf n rest
    field' k = \case
      Object o -> maybe Null id (KeyMap.lookup (Key.fromText k) o)
      _ -> Null
    toBoundedInteger' = \case
      Number n -> Just (truncate n :: Int)
      _ -> Nothing
    rpcInt = \case
      Number n -> pure (truncate n :: Int)
      v -> fail ("not a number: " <> show v)
    rpcText = \case
      String t -> pure t
      v -> fail ("not a string: " <> show v)

-- | The routes whose answers are known to differ between a bootstrapped
-- store and a store synced over the peer-to-peer protocol, each with its
-- reason (@docs\/settled-api.md@, "What the settled files cannot answer").
expectedDifference :: NodeKind -> String -> Bool
expectedDifference kind path =
  or
    [ -- the bootstrap writes no token files: the tokens made below the end
      -- height are unknown to the token keys of the database
      kind == BitcoinCashNode && ("/token/" `isPrefixOf` path || "/tokens" `T.isSuffixOf` T.pack path)
    ]

