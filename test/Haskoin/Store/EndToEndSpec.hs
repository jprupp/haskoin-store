-- | The whole that the store is built for, against a real node of each
-- chain in Podman:
--
-- 1. a regtest node makes a chain with payments, a reorganisation and, on
--    Bitcoin Cash, tokens, and an output that is left unspent;
-- 2. @haskoin-store-bootstrap@ builds a store from a copy of the node's
--    @blocks@ folder ('bootstrap');
-- 3. a store starts on that database ("Haskoin.Store.TipLayer.Start"),
--    and a second store syncs the same chain from the genesis block over
--    P2P only;
-- 4. the node mines on: a block that spends the output that the bootstrap
--    settled, more blocks, and a reorganisation above the bootstrap;
-- 5. both stores follow the node over P2P, validating every block, and
--    every route of the API is asked of both: they must answer alike.
--
-- It waits for the tip layer (a store that starts on a bootstrap and
-- spends a settled output) and for the readers of the settled files (the
-- history below the end height of the bootstrap): until both are in, what
-- it reports is their to-do list.
module Haskoin.Store.EndToEndSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Monad (forM, forM_, void)
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
import Data.List (nub, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHeight)
import Haskoin.Node (Logger)
import Haskoin.Store (StoreConfig (..), withStore)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.NodeSpec (asked, copyBlocks, settingsIn, varied)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.IntegrationSpec (Server, getJSON, grantedBy, listening, storeConfig, webConfig, withTestLog)
import Haskoin.Store.Web (runWebSocket)
import System.FilePath ((</>))
import Test.Hspec
import Test.Podman

spec :: Spec
spec = do
  usable <- runIO podmanUsable
  case usable of
    Left why ->
      describe "The store from a bootstrap to the tip" $
        it "answers as a store synced over P2P" (pendingWith why)
    Right () -> forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
      describe ("The store from a bootstrap to the tip, on " <> name kind) $
        it "answers every route as a store synced over P2P, after a spend of a settled output and a reorganisation" $
          endToEnd kind
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

endToEnd :: NodeKind -> IO ()
endToEnd kind = withPod (pod "end-to-end" [indexed, valkey "redis-boot", valkey "redis-p2p"]) {readyWithin = 120} $ \p -> do
  node <- nodeOf kind p
  waitRpc node
  ensureWallet node
  let net = nodeNetwork kind
  varied kind node
  miner <- getNewAddress node
  -- an output that the bootstrap settles and that the tip spends
  kept <- getNewAddress node
  keptTx <- sendTo node kept 50000000
  void (generateTo node 8 miner)
  withSystemTempDirectory "haskoin-store-end-to-end" $ \dir -> do
    copyBlocks p kind (dir </> "node")
    let settings = settingsIn net (dir </> "node") (dir </> "boot") (asked net node)
    handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
    withTestLog $ \logger _ -> do
      -- each store is a fleet of its own, with a Valkey of its own: a
      -- store without one answers 503 to every route
      let config d fleet = storeConfig net logger d (valkeyURL p fleet) node.peer (grantedBy True kind)
          booted =
            (config (dir </> "boot-store") "redis-boot")
              { db = settings.dbDir,
                blocks = settings.blocksDir,
                settled = Just settings.indexDir
              }
          synced = config (dir </> "p2p-store") "redis-p2p"
      serving logger booted $ \fromBoot -> serving logger synced $ \fromP2P -> do
        -- the tip: the settled output spent, more blocks, and a branch of
        -- two blocks left for one of three
        spendOutput node keptTx kept
        void (generateTo node 1 miner)
        void (generateTo node 3 miner)
        left <- generateTo node 2 miner
        forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
        other <- getNewAddress node
        void (sendTo node other 1000000)
        void (generateTo node 3 other)
        best <- bestBlockHash node
        waitFor fromBoot best "the store started on the bootstrap"
        waitFor fromP2P best "the store synced over P2P"
        paths <- routesOf node handOver.height
        differing <- fmap concat . forM paths $ \path -> do
          a <- getJSON fromBoot path
          b <- getJSON fromP2P path
          pure [describe' path a b | a /= b || fst a /= 200]
        -- a short list: never the values of the answers whole
        take 40 differing `shouldBe` []
  where
    c = nodeContainer kind
    indexed = c {command = c.command <> ["-coinstatsindex=1", "-rest=1"]}
    describe' path (sa, a) (sb, b) =
      path <> ": " <> show sa <> " / " <> show sb <> ": " <> take 200 (show a) <> " / " <> take 200 (show b)

-- | A Valkey of the pod under a name of its own: 'redisContainer' on
-- another socket.
valkey :: String -> ContainerSpec
valkey name =
  redisContainer
    { name,
      command = [if arg == socketInside "redis" then socketInside name else arg | arg <- redisContainer.command],
      endpoints = [Native name]
    }

-- | The URL of a Valkey of the pod, as the store reads it.
valkeyURL :: Pod -> String -> String
valkeyURL p name = case address p name of
  UnixSocket path -> "unix:" <> path
  TcpPort host port -> "redis://" <> host <> ":" <> show port

-- | A store on a configuration, with its web server, while an action runs.
serving :: Logger -> StoreConfig -> (Server -> IO a) -> IO a
serving logger cfg go =
  withStore cfg $ \store -> listening $ \(sock, server) ->
    withAsync (runWebSocket (webConfig logger store) sock) $ \a -> link a >> go server

-- | Spend an output of the wallet, by its transaction and address, in a
-- transaction of its own.
spendOutput :: Node -> Text -> Text -> IO ()
spendOutput node txid owner = do
  coins <- rpc node "listunspent" [Number 0, Number 9999999, toJSON [owner]]
  coin <- case [c | Array cs <- [coins], c <- foldr (:) [] cs, textField "txid" c == Just txid] of
    x : _ -> pure x
    [] -> fail "the kept output is not in the wallet"
  to <- getNewAddress node
  let amount = case field "amount" coin of
        Just (Number n) -> Number (n - 0.001)
        _ -> Null
      inputs = toJSON [object ["txid" .= txid, "vout" .= field "vout" coin]]
      outputs = object [Key.fromText to .= amount]
  raw <- rpc node "createrawtransaction" [inputs, outputs]
  signed <- rpc node "signrawtransactionwithwallet" [raw]
  hex <- maybe (fail "no signed transaction") pure (textField "hex" signed)
  void (rpc node "sendrawtransaction" [String hex])

-- | Wait until a store has a block as its best, for four minutes.
waitFor :: Server -> Text -> String -> IO ()
waitFor server hash what = go (480 :: Int)
  where
    go n = do
      (_, b) <- getJSON server "/block/best?notx=true"
      if textField "hash" b == Just hash
        then pure ()
        else
          if n <= 0
            then expectationFailure (what <> " did not reach block " <> T.unpack hash <> ": " <> take 300 (show b))
            else threadDelay 500000 >> go (n - 1)

-- | Every route to compare: each block by height and by hash, each
-- transaction, and the history, balance and unspent outputs of each
-- address of the wallet, in the native API and in that of Blockchain.info.
routesOf :: Node -> BlockHeight -> IO [String]
routesOf node settledHeight = do
  best <- bestBlockHash node
  tip <- rpc node "getblock" [String best]
  height <- maybe (fail "no height") pure (field "height" tip >>= number)
  blocks <- forM [0 .. height] $ \h -> do
    hash <-
      rpc node "getblockhash" [toJSON h] >>= \case
        String t -> pure t
        other -> fail ("no hash of a block: " <> take 100 (show other))
    block <- rpc node "getblock" [String hash]
    pure (h, hash, [t | Just (Array ts) <- [field "tx" block], String t <- foldr (:) [] ts])
  received <- rpc node "listreceivedbyaddress" [Number 0, Bool True]
  let addresses = sort (nub [a | Array rs <- [received], r <- foldr (:) [] rs, Just a <- [textField "address" r]])
      txs = concat [ts | (_, _, ts) <- blocks]
      str = T.unpack
  pure $
    ["/block/best", "/blockchain/latestblock", "/block/heights?heights=" <> show settledHeight]
      <> concat
        [ ["/block/height/" <> show h, "/block/" <> str hash, "/block/" <> str hash <> "/raw"]
        | (h, hash, _) <- blocks
        ]
      <> concat [["/transaction/" <> str t, "/transaction/" <> str t <> "/raw"] | t <- txs]
      <> concat
        [ [ "/address/" <> str a <> "/transactions?limit=1000",
            "/address/" <> str a <> "/transactions/full?limit=1000",
            "/address/" <> str a <> "/balance",
            "/address/" <> str a <> "/unspent?limit=1000",
            "/blockchain/rawaddr/" <> str a,
            "/blockchain/balance?active=" <> str a,
            "/blockchain/unspent?active=" <> str a
          ]
        | a <- addresses
        ]
  where
    number :: Value -> Maybe Int
    number (Number n) = Just (round n)
    number _ = Nothing
