-- | The bootstrap against the real nodes, in Podman: a regtest chain with
-- spends in and across blocks, a reorganisation and, on Bitcoin Cash,
-- tokens, taken from the files of the node while it runs, and compared
-- with what the node says of its own coins and with a replay.
module Haskoin.Store.Bootstrap.NodeSpec
  ( spec,

    -- * For the end-to-end test and the store that takes over
    withNode,
    varied,
    tokens,
    copyBlocks,
    asked,
    settingsIn,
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
import Data.Maybe (isJust, listToMaybe)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeight,
    ChainFamily (..),
    Network (..),
    TxHash,
    blockHashToHex,
    headerHash,
    hexToTxHash,
  )
import Haskoin.Store.Database.Types (TokBalVal (..))
import Haskoin.Store.Bootstrap
import Haskoin.Store.Bootstrap.Model
import Haskoin.Store.Bootstrap.Node (commitmentAnswer)
import Haskoin.Store.Bootstrap.Rest (restNode)
import Haskoin.Store.Bootstrap.Spent (Mismatch (..))
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Settled.RegtestData (changeByte)
import Haskoin.Store.NodeFiles (Place (..))
import Data.ByteString qualified as B
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Test.Hspec
import Test.Podman
import Text.Printf (printf)

spec :: Spec
spec = forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
  describe ("bootstrap from the files of " <> name kind) $
    it "finds the coins that the node has, and names a damaged undo record" $
      withNode kind $ \p node -> do
        let net = nodeNetwork kind
        category <- varied kind node
        withSystemTempDirectory "haskoin-store-bootstrap" $ \dir -> do
          copyBlocks p kind (dir </> "node")
          let settings = settingsIn net (dir </> "store") (asked net node)
          handOver <- either (fail . describeFailure) pure =<< fromCopy (dir </> "node") settings (\_ -> pure ())
          handOver.confirmed `shouldBe` ByNode
          blocks <- chainOf net (dir </> "node")
          model <- either fail pure (replay net handOver.height blocks)
          handOver.commitment `shouldBe` commitmentOf net model
          inDb <- coinsOfDb net settings.dbDir
          (length inDb, sort inDb == Map.toAscList model) `shouldBe` (Map.size model, True)
          -- the state of the adaptive block size limit after the end
          -- block, as the node gives it (none on Bitcoin)
          header <- rpc node "getblockheader" [String (blockHashToHex handOver.hash)]
          let number k v = case field k v of
                Just (Number n) -> Just (round n)
                _ -> Nothing
              nodeAbla = do
                state <- field "ablastate" header
                (,,) <$> number "blocksize" state <*> number "epsilon" state <*> number "beta" state
          (handOver.abla, isJust nodeAbla) `shouldBe` (nodeAbla, net.chain == BitcoinCash)
          -- on Bitcoin Cash, the tokens: 1,000 made to one address and
          -- sent on to the same, in two transactions
          forM_ category $ \c -> do
            (holders, txs, outputs) <- tokensOfDb net settings.dbDir c
            map snd holders `shouldBe` [TokBalVal {amount = 1000, nfts = 0, outputs = 1, count = 2, received = 2000}]
            (txs, outputs) `shouldBe` (2, 1)
          -- the same chain through the REST interface of the node: the
          -- same hand-over, and the same settled files byte for byte, but
          -- for the table of blocks, which says where each block is in
          -- files that are laid out differently
          let rest = (settingsIn net (dir </> "rest") (asked net node))
                {source = NodeRest (restNode node.manager "http://test:test@localhost") 4}
          viaRest <- either (fail . describeFailure) pure =<< bootstrap rest (\_ -> pure ())
          viaRest `shouldBe` handOver
          let settled out = do
                names <- filter (/= "blocks.dat") . sort <$> listDirectory (dir </> out </> "index")
                mapM (\file -> (,) file <$> B.readFile (dir </> out </> "index" </> file)) names
          fromFiles <- settled "store"
          fromRest <- settled "rest"
          (map fst fromRest, fromRest == fromFiles) `shouldBe` (map fst fromFiles, True)
          -- an undo record that lies about who made an output, with a
          -- right checksum: the bootstrap stops and names the spend (the
          -- flag, as a record with another amount is seldom as long)
          copyFolder (dir </> "node") (dir </> "lying")
          let other (Utxo out h c) = Utxo out h (not c)
          (lied, spender) <- plantUndo net (dir </> "lying") handOver.height other
          fromCopy (dir </> "lying") (settingsIn net (dir </> "lied") Nothing) (\_ -> pure ()) >>= \case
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
              again = (settingsIn net (dir </> "damaged") (asked net node)) {bestBlock = best}
          fromCopy (dir </> "node") again (\_ -> pure ()) >>= \case
            Right _ -> expectationFailure "a damaged undo record was taken"
            Left failure ->
              describeFailure failure `shouldSatisfy` \said -> any (`isInfixOf` said) (hashAt height blocks)
          lower <- fromCopy (dir </> "node") (settingsIn net (dir </> "lower") (asked net node)) (\_ -> pure ())
          fmap (\h -> h.height < height) lower `shouldBe` Right True
  where
    hashAt height blocks = [T.unpack (blockHashToHex (headerHash b.header)) | (h, b) <- blocks, h == height]
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | A node with the index of the statistics of its coins, which answers
-- for a height of the past, and its REST interface.
withNode :: NodeKind -> (Pod -> Node -> IO ()) -> IO ()
withNode kind go =
  withPod (pod "bootstrap" [indexed]) {readyWithin = 120} $ \p -> do
    node <- nodeOf kind p
    waitRpc node
    ensureWallet node
    go p node
  where
    c = nodeContainer kind
    indexed = c {command = c.command <> ["-coinstatsindex=1", "-rest=1"]}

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

-- | The folder of the blocks of the node, copied to this machine while
-- the node runs. Its data directory is in memory, so it is first copied
-- to the file system of the container, which @podman cp@ reads.
copyBlocks :: Pod -> NodeKind -> FilePath -> IO ()
copyBlocks p kind to = do
  _ <- exec p container' ["rm", "-rf", staged]
  _ <- exec p container' ["cp", "-r", "/chain/regtest/blocks", staged]
  void (podman ["cp", containerName p container' <> ":" <> staged, to])
  where
    staged = "/tmp/copy-out"
    container' = (nodeContainer kind).name

-- | The question to the node about its coins, asked again while its index
-- is behind.
asked :: Network -> Node -> Maybe (BlockHeight -> BlockHash -> IO (Either String Text))
asked net node = Just (go (60 :: Int))
  where
    kind = case net.chain of
      Bitcoin -> "muhash"
      BitcoinCash -> "ecmh"
    go n height hash = do
      answer <- try (rpc node "gettxoutsetinfo" [String kind, toJSON height]) :: IO (Either SomeException Value)
      case answer of
        Right v -> pure (commitmentAnswer kind hash (Right v))
        Left e
          | n > 0 -> threadDelay 500000 >> go (n - 1) height hash
          | otherwise -> pure (Left (show e))

settingsIn ::
  Network ->
  FilePath ->
  Maybe (BlockHeight -> BlockHash -> IO (Either String Text)) ->
  Settings
settingsIn net out nodeCommitment =
  Settings
    { net,
      -- a copy of the node's folder, which 'fromCopy' makes
      source = OwnFiles,
      blocksDir = out </> "blocks",
      indexDir = out </> "index",
      buildDir = out </> "build",
      dbDir = out </> "db",
      processors = Just 2,
      memory = Nothing,
      margin = 3,
      bestBlock = Nothing,
      nodeCommitment,
      keepTemporary = False
    }
