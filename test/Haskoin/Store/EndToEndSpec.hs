-- | The whole that the store is built for, against a real node of each
-- chain in Podman:
--
-- 1. a regtest node makes a chain with payments, a reorganisation and, on
--    Bitcoin Cash, tokens, an output that is left unspent, and payments to
--    an extended public key of the test;
-- 2. @haskoin-store-bootstrap@ builds a store from a copy of the node's
--    @blocks@ folder ('bootstrap');
-- 3. a store starts on that database ("Haskoin.Store.TipLayer.Start"),
--    and a second store follows the same node from the genesis block;
--    once both have the best block, each is followed on @\/events@;
-- 4. the node mines on: a block that spends the output that the bootstrap
--    settled, more payments to the extended key, on Bitcoin Cash new
--    tokens, more blocks, and a reorganisation above the bootstrap; then
--    transactions that stay in its pool;
-- 5. both stores follow the node, by its RPC and its ZeroMQ socket, and
--    every route of the API is asked of both: blocks, transactions,
--    addresses, the extended key, the pool and tokens (made below and
--    above the end height of the bootstrap). They must answer alike, and
--    they must have sent the same events.
--
-- The time of a transaction of the pool is the node's, so two stores agree
-- on it. The comparison holds also because the abandoned blocks of the
-- reorganisation are empty: a transaction that a move puts back into the
-- pool has the time of that move, by the clock of each store, and would
-- differ by the moment between the two moves ("Haskoin.Store.Mirror.Run").
module Haskoin.Store.EndToEndSpec (spec, valkey, valkeyURL) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Monad (forM, forM_, void, when)
import Data.Aeson (Value (..), decodeStrict, object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (intercalate, isInfixOf, nub, sort, sortOn)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Haskoin (BlockHeight, Network, XPubKey, addrToText, deriveXPubKey, makeXPrvKey, xPubExport)
import Haskoin.Store.Log (Logger)
import Haskoin.Store (StoreConfig (..), settledConfig, withStore)
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.NodeSpec (liveSettings, tokens, varied)
import Haskoin.Store.Common (childKey, deriveFunction)
import Haskoin.Store.Data (DeriveType (..))
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Valkey (redisContainer)
import Haskoin.Store.IntegrationSpec
  ( Server (..),
    difference,
    getJSON,
    listening,
    storeConfig,
    webConfig,
    withTestLog,
  )
import Haskoin.Store.Web (runWebSocket)
import Network.HTTP.Client (brRead, parseRequest, responseBody, withResponse)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import Test.Hspec
import Test.Podman

spec :: Spec
spec = do
  usable <- runIO podmanReady
  case usable of
    Left why ->
      describe "The store from a bootstrap to the tip" $
        it "answers as a store that followed its node from the genesis block" (pendingWith why)
    Right () -> forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
      describe ("The store from a bootstrap to the tip, on " <> name kind) $
        it
          ( unwords
              [ "answers every route as a store that followed its node from the genesis block,",
                "after a spend of a settled output and a reorganisation"
              ]
          )
          (endToEnd kind)
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | The extended public key of the test, and its address at a place of
-- one of its two chains (0 to receive, 1 for change).
data XKey = XKey {text :: !String, at :: !(Word32 -> Word32 -> IO Text)}

xkeyOf :: Network -> NodeKind -> IO XKey
xkeyOf net kind = do
  prv <- either fail pure (makeXPrvKey (C8.pack ("haskoin-store end-to-end " <> show kind)))
  let pub = deriveXPubKey prv
  pure XKey {text = T.unpack (xPubExport net pub), at = addressAt pub}
  where
    addressAt :: XPubKey -> Word32 -> Word32 -> IO Text
    addressAt pub chain i =
      maybe (fail "no address of the extended key") pure $
        childKey pub chain >>= (`childKey` i) >>= addrToText net . deriveFunction net DeriveNormal

endToEnd :: NodeKind -> IO ()
endToEnd kind = withPod (pod "end-to-end" containers) {readyWithin = 120} $ \p -> do
  node <- nodeOf kind p
  waitRpc node
  ensureWallet node
  let net = nodeNetwork kind
  xkey <- xkeyOf net kind
  void (varied kind node)
  miner <- getNewAddress node
  -- an output that the bootstrap settles and that the tip spends
  kept <- getNewAddress node
  keptTx <- sendTo node kept 50000000
  -- the extended key paid below the end height of the bootstrap
  forM_ [(0, 0), (0, 1), (0, 2), (1, 0)] $ \(ch, i) -> xkey.at ch i >>= \a -> sendTo node a 2000000
  void (generateTo node 8 miner)
  withSystemTempDirectory "haskoin-store-end-to-end" $ \dir -> do
    -- the node's folder, read in place, as the store that follows it
    -- reads it
    settings <- liveSettings net node (dir </> "boot")
    handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
    withTestLog $ \logger recent -> do
      -- each store is a fleet of its own, with a Valkey of its own: a
      -- store without one answers 503 to every route
      let config d fleet = storeConfig net logger d (valkeyURL p fleet) node
          booted =
            (config (dir </> "boot-store") "redis-boot")
              { db = settings.dbDir,
                settled = Just (settledConfig settings.indexDir)
              }
          synced = config (dir </> "genesis-store") "redis-genesis"
      serving logger booted $ \fromBoot -> serving logger synced $ \fromGenesis -> do
        -- both stores at the same block before the events are followed
        start <- bestBlockHash node
        waitFor fromBoot start "the store started on the bootstrap"
        waitFor fromGenesis start "the store that followed from the genesis block"
        following fromBoot $ \bootEvents -> following fromGenesis $ \genesisEvents -> do
          -- the tip: the settled output spent, the extended key paid
          -- again, tokens, more blocks, and a branch of two blocks left
          -- for one of three
          -- each transaction in the pools of both stores before a block
          -- has it, so that both send the same events
          --
          -- and each block at the fleet tip of both stores before a
          -- transaction comes after it. A store takes a transaction that
          -- is good at its fleet tip, and its event comes before those of
          -- the blocks that the tip has still to move through: the
          -- history of its own fleet. Two fleets apart then tell a
          -- transaction that came while one of them was behind on two
          -- sides of a block, and both are right. One run on Bitcoin
          -- Cash told a payment of the tokens before two blocks on one
          -- store and after them on the other. A transaction that comes
          -- too early for a fleet tip behind its node waits for the tip
          -- to move ("Haskoin.Store.Fleet.Member.deferPremature"), and
          -- comes after the blocks
          let inPools = do
                txids <- rawMempool node
                waitPool recent fromBoot txids "the store started on the bootstrap"
                waitPool recent fromGenesis txids "the store that followed from the genesis block"
              atTip = do
                best <- bestBlockHash node
                waitFor fromBoot best "the store started on the bootstrap"
                waitFor fromGenesis best "the store that followed from the genesis block"
          spendOutput node keptTx kept
          inPools
          void (generateTo node 1 miner)
          atTip
          forM_ [(0, 3), (0, 0)] $ \(ch, i) -> xkey.at ch i >>= \a -> sendTo node a 3000000
          inPools
          void (generateTo node 3 miner)
          atTip
          when (kind == BitcoinCashNode) (void (tokens node) >> inPools >> void (generateTo node 1 miner))
          left <- generateTo node 2 miner
          forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
          -- no transaction until the node's branch has more work than the
          -- one it left: the stores are still on that one, ahead of their
          -- node, and take no transaction from its pool until they follow
          other <- getNewAddress node
          void (generateTo node 3 other)
          best <- bestBlockHash node
          waitFor fromBoot best "the store started on the bootstrap"
          waitFor fromGenesis best "the store that followed from the genesis block"
          -- the pool: transactions that no block has
          pooledTo <- sequence [xkey.at 0 4, xkey.at 1 1, getNewAddress node]
          pooled <- forM pooledTo (\a -> sendTo node a 400000)
          waitPool recent fromBoot pooled "the store started on the bootstrap"
          waitPool recent fromGenesis pooled "the store that followed from the genesis block"
          xaddresses <- sequence [xkey.at ch i | (ch, n) <- [(0, 6), (1, 2)], i <- [0 .. n - 1]]
          paths <- routesOf node handOver.height xkey.text xaddresses
          results <- forM paths $ \path -> do
            a <- getJSON fromBoot path
            b <- getJSON fromGenesis path
            pure (path, a, b)
          let differing = [r | r@(_, a, b) <- results, a /= b || fst a /= 200]
          hPutStrLn stderr $
            unwords
              [ name',
                show (length paths),
                "routes,",
                show (length differing),
                "different or not 200"
              ]
          forM_ (take 30 differing) $ \(path, a, b) ->
            hPutStrLn stderr ("  " <> path <> ": " <> show (fst a, fst b) <> " " <> difference "" (snd a) (snd b))
          -- the events of the tip and the pool, once the last of them is
          -- surely sent
          threadDelay 2000000
          evA <- bootEvents
          evB <- genesisEvents
          hPutStrLn stderr (unwords [name', show (length evA), "and", show (length evB), "events"])
          when (evA /= evB) $ do
            hPutStrLn stderr "  events of the store on the bootstrap:"
            forM_ evA (\e -> hPutStrLn stderr ("    " <> take 200 (show e)))
            hPutStrLn stderr "  events of the store that followed from the genesis block:"
            forM_ evB (\e -> hPutStrLn stderr ("    " <> take 200 (show e)))
          -- a short list: never the values of the answers whole
          [describe' r | r <- take 20 differing] `shouldBe` []
          let (arrivedA, arrivedB) = (concurrent evA, concurrent evB)
          (length evA, take 3 [(a, b) | (a, b) <- zip arrivedA arrivedB, a /= b]) `shouldBe` (length evB, [])
          length evA `shouldSatisfy` (> 0)
  where
    c = nodeContainer kind
    indexed = c {command = c.command <> ["-coinstatsindex=1"]}
    containers = [indexed, valkey "redis-boot", valkey "redis-genesis"]
    name' = show kind <> ":"
    describe' (path, (sa, a), (sb, b)) =
      path <> ": " <> show sa <> " / " <> show sb <> ": " <> take 300 (difference "" a b)

-- | Events as two stores must agree on them: the transactions between two
-- blocks in one order, by their event, and the blocks where they are.
--
-- @\/events@ says what entered the pool of a store as it entered. Two
-- stores that each have a pool of their own, as these do, hear of
-- transactions that a node takes at once in the order that each hears
-- them over ZeroMQ and reads them, which need not be the same, and take
-- them in that order: one run of the end-to-end test on Bitcoin
-- Cash had two wallet payments in one order on one store and in the other
-- on the other, all else equal. The routes of the pool do not depend on
-- it: they give transactions of the same time in the order of their ids.
concurrent :: [Value] -> [Value]
concurrent evs = case break isBlock evs of
  (txs, []) -> sortOn show txs
  (txs, b : rest) -> sortOn show txs <> [b] <> concurrent rest
  where
    isBlock = \case
      Object o -> KeyMap.lookup "type" o == Just (String "block")
      _ -> False

-- | The events of a store (@\/events@), followed while an action runs; the
-- action is given the events so far, oldest first.
following :: Server -> (IO [Value] -> IO a) -> IO a
following server go = do
  seen <- newIORef []
  request <- parseRequest (server.url <> "/events")
  let reading body rest = do
        chunk <- brRead body
        if B.null chunk
          then pure ()
          else do
            let (complete, rest') = B.breakEnd (== 10) (rest <> chunk)
            forM_ (C8.lines complete) $ \line ->
              forM_ (decodeStrict line) $ \v -> modifyIORef' seen (v :)
            reading body rest'
  withAsync (withResponse request server.manager (\r -> reading (responseBody r) B.empty)) $ \_ ->
    go (reverse <$> readIORef seen)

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

-- | Wait until a store has every one of some transactions in its pool, for
-- two minutes.
waitPool :: IO [String] -> Server -> [Text] -> String -> IO ()
waitPool recent server txids what = go (240 :: Int)
  where
    go n = do
      (_, m) <- getJSON server "/mempool"
      let ours = case m of
            Array ts -> [t | String t <- foldr (:) [] ts]
            _ -> []
      if all (`elem` ours) txids
        then pure ()
        else
          if n <= 0
            then do
              -- what the stores said of the pool, both in one log
              said <- recent
              forM_ [l | l <- said, any (`isInfixOf` l) ["eeper", "ool", "Tx", "tx", "nbox"]] (hPutStrLn stderr)
              expectationFailure $
                what <> " does not have the transactions " <> show txids <> " of the pool: " <> take 300 (show m)
            else threadDelay 500000 >> go (n - 1)

-- | Each block of the best chain of a node: its height, its hash and its
-- transactions as the node decodes them.
blocksOf :: Node -> IO [(Int, Text, [Value])]
blocksOf node = do
  best <- bestBlockHash node
  tip <- rpc node "getblock" [String best]
  height <- maybe (fail "no height") pure (field "height" tip >>= number)
  forM [0 .. height] $ \h -> do
    hash <-
      rpc node "getblockhash" [toJSON h] >>= \case
        String t -> pure t
        other -> fail ("no hash of a block: " <> take 100 (show other))
    block <- rpc node "getblock" [String hash, Number 2]
    pure (h, hash, [t | Just (Array ts) <- [field "tx" block], t <- foldr (:) [] ts])
  where
    number :: Value -> Maybe Int
    number (Number n) = Just (round n)
    number _ = Nothing

-- | The categories of the tokens of the outputs of a transaction.
categoriesOf :: Value -> [Text]
categoriesOf tx = [cat | out <- outputsOf tx, Just cat <- [field "tokenData" out >>= textField "category"]]

-- | The outputs of a transaction as the node decodes it.
outputsOf :: Value -> [Value]
outputsOf tx = [out | Just (Array outs) <- [field "vout" tx], out <- foldr (:) [] outs]

-- | Every route to compare: each block by height and by hash, each
-- transaction of the blocks and of the pool, the history, balance and
-- unspent outputs of each address of the wallet and of the extended key,
-- in the native API and in that of Blockchain.info, the extended key, the
-- pool, and each category of tokens.
routesOf :: Node -> BlockHeight -> String -> [Text] -> IO [String]
routesOf node settledHeight xpub xaddresses = do
  blocks <- blocksOf node
  pool <- rawMempool node
  received <- rpc node "listreceivedbyaddress" [Number 0, Bool True]
  let wallet = [a | Array rs <- [received], r <- foldr (:) [] rs, Just a <- [textField "address" r]]
      addresses = sort (nub (wallet <> xaddresses))
      txs = [t | (_, _, ts) <- blocks, Just t <- map (textField "txid") ts] <> pool
      categories = nub [cat | (_, _, ts) <- blocks, cat <- concatMap categoriesOf ts]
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
            "/address/" <> str a <> "/tokens",
            "/blockchain/rawaddr/" <> str a,
            "/blockchain/balance?active=" <> str a,
            "/blockchain/unspent?active=" <> str a
          ]
        | a <- addresses
        ]
      <> [ "/xpub/" <> xpub,
           "/xpub/" <> xpub <> "/transactions",
           "/xpub/" <> xpub <> "/transactions?limit=2&offset=1",
           "/xpub/" <> xpub <> "/transactions/full",
           "/xpub/" <> xpub <> "/balances",
           "/xpub/" <> xpub <> "/unspent",
           "/blockchain/xpub/" <> xpub,
           "/blockchain/multiaddr?active=" <> xpub,
           "/blockchain/balance?active=" <> xpub,
           "/blockchain/unspent?active=" <> xpub
         ]
      <> [ "/mempool",
           "/blockchain/unconfirmed-transactions",
           "/transactions?txids=" <> intercalate "," (map str pool)
         ]
      <> concat
        [ [ "/token/" <> str cat <> "/holders",
            "/token/" <> str cat <> "/unspent",
            "/token/" <> str cat <> "/transactions"
          ]
        | cat <- categories
        ]
