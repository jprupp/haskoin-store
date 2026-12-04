-- | The bootstrap against the real nodes, in Podman: a regtest chain with
-- spends in and across blocks, a reorganisation and, on Bitcoin Cash,
-- tokens, read from the files of the node in place while it runs, and
-- compared with what the node says of its own coins and with a replay.
module Haskoin.Store.Bootstrap.NodeSpec
  ( spec,

    -- * For the end-to-end test and the store that takes over
    withNode,
    varied,
    tokens,
    copyBlocks,
    asked,
    settingsIn,
    liveSettings,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, try)
import Control.Monad (forM_, replicateM, replicateM_, void)
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
import Data.List (isInfixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Maybe (listToMaybe)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeight,
    Network (..),
    TxHash,
    blockHashToHex,
    headerHash,
    hexToTxHash,
  )
import Haskoin.Store.Database.Types (TokBalVal (..))
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Bootstrap.Node (coinsAnswer, nodeFlush)
import Haskoin.Store.Bootstrap.Spent (Mismatch (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Settled.RegtestData (changeByte)
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeRpc (nodeSession)

import System.Directory (canonicalizePath)
import System.Process (callProcess)
import System.FilePath ((</>))
import Test.Hspec
import Test.Podman
import Text.Printf (printf)

spec :: Spec
spec = forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
  describe ("bootstrap from the files of " <> name kind) $
    it "finds the coins that the node has, and names a damaged undo record" $
      withNode kind $ \_ node -> do
        let net = nodeNetwork kind
        category <- varied kind node
        withSystemTempDirectory "haskoin-store-bootstrap" $ \dir -> do
          settings <- liveSettings net node (dir </> "store")
          handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
          handOver.confirmed `shouldBe` ByNode
          -- a copy of the node's folder, which the tests below damage
          copyBlocks node (dir </> "node")
          blocks <- chainOf net (dir </> "node")
          model <- either fail pure (replay net handOver.height blocks)
          (handOver.coins, handOver.amount) `shouldBe` countOf model
          inDb <- coinsOfDb net settings.dbDir
          (length inDb, sort inDb == Map.toAscList model) `shouldBe` (Map.size model, True)
          -- on Bitcoin Cash, the tokens: 1,000 made to one address and
          -- sent on to the same, in two transactions
          forM_ category $ \c -> do
            (holders, txs, outputs) <- tokensOfDb net settings.dbDir c
            map snd holders `shouldBe` [TokBalVal {amount = 1000, nfts = 0, outputs = 1, count = 2, received = 2000}]
            (txs, outputs) `shouldBe` (2, 1)
          -- an undo record that lies about who made an output, with a
          -- right checksum: the bootstrap stops and names the spend (the
          -- flag, as a record with another amount is seldom as long)
          copyFolder (dir </> "node") (dir </> "lying")
          let other (Utxo out h c) = Utxo out h (not c)
          (lied, spender) <- plantUndo net (dir </> "lying") handOver.height other
          bootstrap (settingsIn net (dir </> "lying") (dir </> "lied") Nothing) (\_ -> pure ()) >>= \case
            Left (SpentDiffers _ found) ->
              map (\m -> (m.height, m.tx, m.input)) found `shouldBe` [(lied, spender, 0)]
            unnamed ->
              expectationFailure ("the false record was not named: " <> either describeFailure (const "taken") unnamed)
          -- a byte of the undo data of a block changed: the bootstrap
          -- stops, and says which block
          places <- undoPlacesOf net (dir </> "node")
          (height, place) <- case [x | x@(h, at) <- places, h <= handOver.height, at.size > 1] of
            [] -> fail "no block with undo data"
            found -> pure (last found)
          changeByte (dir </> "node" </> printf "rev%05d.dat" place.file) (place.offset + place.size - 1)
          -- With the best block of the node, as the program asks it. Without
          -- it, the chain of the files ends below the damaged block, and
          -- the bootstrap ends lower: right, and not what was asked.
          let best = headerHash . (.header) . snd <$> listToMaybe (reverse blocks)
              again = (settingsIn net (dir </> "node") (dir </> "damaged") (asked net node)) {bestBlock = best}
          bootstrap again (\_ -> pure ()) >>= \case
            Right _ -> expectationFailure "a damaged undo record was taken"
            Left failure ->
              describeFailure failure `shouldSatisfy` \said -> any (`isInfixOf` said) (hashAt height blocks)
          lower <- bootstrap (settingsIn net (dir </> "node") (dir </> "lower") (asked net node)) (\_ -> pure ())
          fmap (\h -> h.height < height) lower `shouldBe` Right True
  where
    hashAt height blocks = [T.unpack (blockHashToHex (headerHash b.header)) | (h, b) <- blocks, h == height]
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | A node with the index of the statistics of its coins, which answers
-- for a height of the past.
withNode :: NodeKind -> (Pod -> Node -> IO ()) -> IO ()
withNode kind go =
  withPod (pod "bootstrap" [indexed]) {readyWithin = 120} $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    ensureWallet node
    go p node
  where
    c = nodeContainer kind
    indexed = c {command = c.command <> ["-coinstatsindex=1"]}

-- | A chain with coinbases that mature, payments within a block and
-- across blocks, a branch that the node leaves, and tokens on Bitcoin
-- Cash.
varied :: NodeKind -> Node -> IO (Maybe TxHash)
varied kind node = do
  miner <- getNewAddress node
  void (generateTo node 120 miner)
  replicateM_ 4 $ do
    addresses <- replicateM 3 (getNewAddress node)
    forM_ addresses (\a -> sendTo node a 150000)
    void (sendMany node [(a, 70000) | a <- addresses])
    void (generateTo node 1 miner)
  -- a branch of two blocks that the node leaves for a longer one
  left <- generateTo node 2 miner
  forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
  other <- getNewAddress node
  void (sendTo node other 990000)
  void (generateTo node 4 other)
  category <-
    if kind == BitcoinCashNode
      then Just <$> tokens node <* generateTo node 1 miner
      else pure Nothing
  void (generateTo node 6 miner)
  pure category

-- | Tokens made and moved once, both in one block. Gives their category.
tokens :: Node -> IO TxHash
tokens node = do
  coins <- rpc node "listunspent" []
  to <- getNewAddress node
  let large c = case field "amount" c of
        Just (Number n) -> n >= 1
        _ -> False
  coin <- case [c | Array cs <- [coins], c <- foldr (:) [] cs, field "vout" c == Just (Number 0), large c] of
    c : _ -> pure c
    [] -> fail "the wallet has no first output"
  let amount less = case field "amount" coin of
        Just (Number n) -> Number (n - less)
        _ -> Null
      holding less =
        object
          [ Key.fromText to
              .= object
                [ "amount" .= amount less,
                  "tokenData" .= object ["category" .= field "txid" coin, "amount" .= ("1000" :: Text)]
                ]
          ]
      spending txid = toJSON [object ["txid" .= txid, "vout" .= (0 :: Int)]]
      publish raw = do
        signed <- rpc node "signrawtransactionwithwallet" [raw]
        hex <- maybe (fail "no signed transaction") pure (textField "hex" signed)
        rpc node "sendrawtransaction" [String hex]
  genesis <- rpc node "createrawtransaction" [spending (field "txid" coin), toJSON [holding 0.001]] >>= publish
  void (rpc node "createrawtransaction" [spending genesis, toJSON [holding 0.002]] >>= publish)
  case field "txid" coin of
    Just (String t) | Just c <- hexToTxHash t -> pure c
    _ -> fail "no id of the first output"

-- | A copy of the blocks folder of the node, with its block index, made
-- while the node runs, for a test that changes it or that reads it after
-- the node moved on. The node's own folder is read in place, never
-- written.
copyBlocks :: Node -> FilePath -> IO ()
copyBlocks node to = callProcess "cp" ["-r", node.blocks, to]

-- | The question to the node about its coins, asked again while its index
-- is behind.
asked :: Network -> Node -> Maybe (BlockHeight -> BlockHash -> IO (Either String (Int, Integer)))
asked _ node = Just (go (60 :: Int))
  where
    go n height hash = do
      answer <- try (rpc node "gettxoutsetinfo" [String "none", toJSON height]) :: IO (Either SomeException Value)
      case answer of
        Right v -> pure (coinsAnswer hash (Right v))
        Left e
          | n > 0 -> threadDelay 500000 >> go (n - 1) height hash
          | otherwise -> pure (Left (show e))

-- | The settings of a bootstrap from a folder that no node writes while
-- it runs ('stillFolder'): a copy of a node's folder, read in place.
settingsIn ::
  Network ->
  FilePath ->
  FilePath ->
  Maybe (BlockHeight -> BlockHash -> IO (Either String (Int, Integer))) ->
  Settings
settingsIn net blocks out nodeCoins =
  Settings
    { net,
      source = stillFolder blocks,
      indexDir = out </> "index",
      buildDir = out </> "build",
      dbDir = out </> "db",
      processors = Just 2,
      memory = Nothing,
      margin = 3,
      bestBlock = Nothing,
      nodeCoins,
      keepTemporary = False
    }

-- | The settings of a bootstrap from the folder of a running node, read in
-- place, with the flush of the node at its end, as the program makes them:
-- the store that follows the node then reads the same files.
liveSettings :: Network -> Node -> FilePath -> IO Settings
liveSettings net node out = do
  session <- nodeSession (Just node.rpcSocket)
  -- the paths as the program records them, which a store that follows
  -- the node must find again
  blocks <- canonicalizePath node.blocks
  let folder = SharedFolder {blocks, index = blocks </> "index"}
  return (settingsIn net blocks out (asked net node)) {source = NodeFolder folder (nodeFlush session node.url)}
