-- | A store that starts from a bootstrap, against the real nodes, in
-- Podman: the files of a node are bootstrapped to an end height, and a
-- store then takes over there and follows the node over the peer-to-peer
-- protocol, through payments that spend settled outputs and through a
-- reorganisation. Its coins, and the hash that it carries of them, must be
-- those that the node says it has.
module Haskoin.Store.TipLayer.StartSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, unless, void, when)
import Data.Aeson (Value (..))
import Data.Map.Strict qualified as Map
import Data.Serialize (decode)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin (BlockHash, BlockHeight, Network (..), blockHashToHex, commitmentToHex, hexToBlockHash)
import Haskoin.Node (LogLevel (..), Logger (..), withConnection)
import Haskoin.Store
import Haskoin.Store.Bootstrap (HandOver (height, hash), Settings (indexDir), bootstrap, describeFailure)
import Haskoin.Store.Bootstrap.Coins (isCoin)
import Haskoin.Store.Bootstrap.Model (coinsOfDb, commitmentOf)
import Haskoin.Store.Bootstrap.NodeSpec (asked, copyBlocks, settingsIn, varied, withNode)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Validate.State (getCoinHash)
import Haskoin.Validation.UtxoHash (UtxoHash, utxoCommitment)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
  describe ("a store that starts from a bootstrap of " <> name kind) $
    it "follows the node from the end height, through spends of settled outputs and a reorganisation" $
      withNode kind $ \p node -> do
        let net = nodeNetwork kind
        varied kind node
        withSystemTempDirectory "haskoin-store-takeover" $ \dir -> do
          copyBlocks p kind (dir </> "node")
          let out = dir </> "store"
              settings = (settingsIn net (dir </> "node") out (asked net node)) {indexDir = out </> "settled"}
          handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
          -- the node goes on while the store is not there: a payment
          -- from coins that are settled
          miner <- getNewAddress node
          to <- getNewAddress node
          void (sendTo node to 250000)
          void (generateTo node 2 miner)
          final <- withStore (config net node out) $ \store -> do
            first <- hashOf =<< bestBlockHash node
            waitBest store first
            Q.getSettled store.db
              `shouldReturn` Just SettledVal {generation = 0, height = handOver.height, hash = handOver.hash}
            carried net node store
            -- nothing of a settled block was written: the store did not
            -- sync the chain again
            Q.getBlocksAtHeight store.db (handOver.height - 1) `shouldReturn` []
            -- two blocks that the node then leaves for four others
            void (sendTo node to 350000)
            left <- generateTo node 2 miner
            waitBest store =<< hashOf (last left)
            forM_ (take 1 left) (\h -> rpc node "invalidateblock" [String h])
            void (sendTo node to 450000)
            right <- generateTo node 4 miner
            top <- hashOf (last right)
            waitBest store top
            carried net node store
            -- enough blocks for a fold: the oldest blocks of the tip
            -- layer go to the settled files, and the store goes on
            mined <- concat <$> mapM (\_ -> generateTo node 300 miner) [1 .. 4 :: Int]
            void (sendTo node to 550000)
            last1 <- generateTo node 1 miner
            end <- hashOf (last (mined <> last1))
            waitBest store end
            carried net node store
            folded <- Q.getSettled store.db >>= maybe (fail "no settled files") return
            (folded.generation >= 1, folded.height >= handOver.height + 144) `shouldBe` (True, True)
            -- the records of the folded blocks left the database
            Q.getBlocksAtHeight store.db (folded.height - 1) `shouldReturn` []
            return end
          -- the coins of the database, with the store closed: those of
          -- the node, by their commitment
          inDb <- coinsOfDb net (out </> "db")
          let coins = Map.fromList [c | c@(_, (_, script, _, _)) <- inDb, isCoin net script]
          height <- blockHeight node final
          theirs <- maybe (fail "no question") (\ask -> ask height final) (asked net node)
          Right (commitmentOf net coins) `shouldBe` theirs
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | The hash of the coins that the store carries is the one of its best
-- block, and what the node says of its own coins there.
carried :: Network -> Node -> Store -> IO ()
carried net node store = do
  best <- Q.getBestBlock store.db >>= maybe (fail "no best block") return
  height <- Q.getBlock store.db best >>= maybe (fail "no best block data") (return . (.height))
  (at, bytes) <- getCoinHash store.db >>= maybe (fail "the store carries no hash of its coins") return
  at `shouldBe` best
  hash <- either fail return (decode bytes) :: IO UtxoHash
  theirs <- maybe (fail "no question") (\ask -> ask height best) (asked net node)
  Right (commitmentToHex (utxoCommitment hash)) `shouldBe` theirs

blockHeight :: Node -> BlockHash -> IO BlockHeight
blockHeight node h =
  rpc node "getblockheader" [String (blockHashToHex h)] >>= \v -> case field "height" v of
    Just (Number n) -> return (round n)
    _ -> fail "no height"

hashOf :: Text -> IO BlockHash
hashOf t = maybe (fail ("Not a block hash: " <> T.unpack t)) return (hexToBlockHash t)

waitBest :: Store -> BlockHash -> IO ()
waitBest store h = go (240 * 4 :: Int)
  where
    go n = do
      ok <- (== Just h) <$> Q.getBestBlock store.db
      unless ok $ do
        when (n <= 0) $ expectationFailure "Gave up waiting for the store to have a block as its best"
        threadDelay 250000
        go (n - 1)

-- | A store on the folders that a bootstrap filled, whose one peer is the
-- node, with no Redis: it carries the hash of its coins.
config :: Network -> Node -> FilePath -> StoreConfig
config net node out =
  StoreConfig
    { maxPeers = 2,
      initPeers = [node.peer],
      peerPermissions = mempty,
      foreignPeers = False,
      validation = Just defaultValidationConfig {commitment = True},
      discover = False,
      db = out </> "db",
      blocks = out </> "blocks",
      settled = Just (out </> "settled"),
      net = net,
      redis = Nothing,
      gap = 32,
      initGap = 20,
      redisMaxXPubs = 10000,
      xpubs = defaultXPubConfig,
      blockWindow = 64,
      mempoolTimeout = 14,
      peerTimeout = 60,
      blockStall = 10,
      blockPing = 5,
      maxPeerLife = 48 * 3600,
      connect = withConnection,
      nodePeerRpc = Nothing,
      nodePeerRpcSocket = Nothing,
      nodePeerZmq = Nothing,
      stats = Nothing,
      bloom = True,
      maxOpenFiles = Just 256,
      writeBufferSize = Just (16 * 1024 * 1024),
      maxWalSize = Just (64 * 1024 * 1024),
      backgroundJobs = Nothing,
      blockCache = Just (16 * 1024 * 1024),
      logger = Logger {level = LevelError, source = "", push = \_ -> return ()}
    }
