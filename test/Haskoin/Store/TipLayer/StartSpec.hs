-- | A store that starts from a bootstrap, against the real nodes, in
-- Podman: the files of a node are bootstrapped to an end height, and a
-- store then takes over there and follows the node, by its RPC and its
-- ZeroMQ socket, through payments that spend settled outputs and through a
-- reorganisation. Its coins, with the store closed at the end, must be
-- those that the node says it has. After a fold, a reorganisation inside
-- the tip layer is followed; one that leaves the settled blocks is
-- refused, with what an operator must do, and the store goes on answering
-- from its own chain.
module Haskoin.Store.TipLayer.StartSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Monad (filterM, forM, forM_, unless, void, when, (<=<))
import Data.Aeson (Value (..))
import Data.ByteString qualified as B
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin
  ( BlockHash,
    BlockHeight,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    blockHashToHex,
    encodeHex,
    hexToBlockHash,
    txHashToHex,
  )
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.Mirror qualified as Mirror
import Haskoin.Store.Log (LogLevel (..), Logger (..))
import Haskoin.Store
import Haskoin.Store.Bootstrap (HandOver (height, hash), Settings (indexDir), bootstrap, describeFailure)
import Haskoin.Store.Bootstrap.Coins (isCoin)
import Haskoin.Store.Bootstrap.Node (nodeFlush)
import Haskoin.Store.Bootstrap.Model (coinsOfDb, countOf)
import Haskoin.Store.Bootstrap.NodeSpec (asked, liveSettings, varied, withNode)
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Integration.Node
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.NodeRpc (nodeSession)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.Log.FastLogger (fromLogStr)
import Test.Hspec

spec :: Spec
spec = forM_ [BitcoinCore, BitcoinCashNode] $ \kind ->
  describe ("a store that starts from a bootstrap of " <> name kind) $
    it "follows the node from the end height, through spends, reorganisations and a fold, and refuses one below it" $
      withNode kind $ \_ node -> do
        let net = nodeNetwork kind
        void (varied kind node)
        withSystemTempDirectory "haskoin-store-takeover" $ \dir -> do
          let out = dir </> "store"
          settings <- (\s -> s {indexDir = out </> "settled"}) <$> liveSettings net node out
          handOver <- either (fail . describeFailure) pure =<< bootstrap settings (\_ -> pure ())
          -- the node goes on while the store is not there: a payment
          -- from coins that are settled
          miner <- getNewAddress node
          to <- getNewAddress node
          void (sendTo node to 250000)
          void (generateTo node 2 miner)
          lines' <- newIORef []
          let logged = Logger {level = LevelError, source = "", push = \l -> modifyIORef' lines' (fromLogStr l :)}
          final <- withStore (configWith logged net node out) $ \store -> do
            first <- hashOf =<< bestBlockHash node
            waitBest store first
            Q.getSettled store.db
              `shouldReturn` Just SettledVal {generation = 0, height = handOver.height, hash = handOver.hash}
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
            -- enough blocks for several folds, of 'every' blocks each,
            -- which keep 'depth' blocks in the tip layer
            mined <- generateFlushed node store 300 miner
            end <- hashOf (last mined)
            waitBest store end
            -- the folds run beside the follower, which writes each
            -- batch once its files are made
            settledAt <- waitSettled node store
            (settledAt.generation >= 2, settledAt.height >= handOver.height + 2 * every) `shouldBe` (True, True)
            -- the records of the folded blocks left the database
            Q.getBlocksAtHeight store.db (settledAt.height - 1) `shouldReturn` []
            -- the recent files were joined into a new base on the way, and
            -- the base of the bootstrap is gone with its generation
            names <- listDirectory (out </> "settled")
            (any ("txids-base-g" `isPrefixOf`) names, "txids" `elem` names) `shouldBe` (True, False)
            -- the blocks up to the next fold: then the tip layer holds
            -- 'depth' blocks exactly
            tipHeight <- blockHeight node end
            atFold <- generateFlushed node store (fromIntegral (settledAt.height + depth + every - tipHeight)) miner
            waitBest store =<< hashOf (last atFold)
            folded <- waitSettled node store
            topHeight <- blockHeight node =<< hashOf (last atFold)
            (folded.height, topHeight - folded.height) `shouldBe` (settledAt.height + every, depth)
            -- a reorganisation of depth + 1 blocks leaves the block of the
            -- fold height: refused, and the store keeps its state
            below <- rpc node "getblockhash" [Number (fromIntegral folded.height)]
            ours <- forM [folded.height .. topHeight] $ \h -> rpc node "getblockhash" [Number (fromIntegral h)]
            void (rpc node "invalidateblock" [below])
            -- a payment, so that the first block is not the one invalidated
            void (sendTo node to 750000)
            void (generateTo node (fromIntegral depth + 2) miner)
            waitLine lines' "new bootstrap"
            threadDelay 2000000
            -- @invalidateblock@ takes the blocks off one at a time, and
            -- releases the node's lock between two: the store may follow
            -- the node down a few blocks of its tip layer before the
            -- settled block leaves the node's best chain, as it follows
            -- any shallower reorganisation. It never goes below the
            -- settled block, nor onto the new chain
            stayed <- Q.getBestBlock store.db
            (stayed >>= \h -> lookup (blockHashToHex h) [(t, ()) | String t <- ours]) `shouldBe` Just ()
            Q.getSettled store.db `shouldReturn` Just folded
            -- the node comes back to the chain of the store, which follows
            -- it again
            void (rpc node "reconsiderblock" [below])
            other <- rpc node "getblockhash" [Number (fromIntegral folded.height)]
            void (rpc node "invalidateblock" [other])
            back <- generateTo node 2 miner
            waitBest store =<< hashOf (last back)
            -- a reorganisation of depth blocks: followed
            backHeight <- blockHeight node =<< hashOf (last back)
            leaving <- rpc node "getblockhash" [Number (fromIntegral (backHeight - depth + 1))]
            void (rpc node "invalidateblock" [leaving])
            void (sendTo node to 650000)
            right2 <- generateTo node (fromIntegral depth + 1) miner
            top2 <- hashOf (last right2)
            waitBest store top2
            Q.getSettled store.db `shouldReturn` Just folded
            return top2
          -- the coins of the database, with the store closed: those of
          -- the node, as many with the same amount, and each of them the
          -- node's, with its value and its script
          inDb <- coinsOfDb net (out </> "db")
          let coins = Map.fromList [c | c@(_, (_, script, _, _)) <- inDb, isCoin net script]
          height <- blockHeight node final
          theirs <- maybe (fail "no question") (\ask -> ask height final) (asked net node)
          Right (countOf coins) `shouldBe` theirs
          missing <- filterM (fmap not . nodeHolds net node) (Map.toList coins)
          map fst missing `shouldBe` []
  where
    name BitcoinCore = "Bitcoin Core"
    name BitcoinCashNode = "Bitcoin Cash Node"

-- | Whether a coin of the database is a coin of the node, with the same
-- value and script: @gettxout@, outside the mempool. On Bitcoin Cash the
-- node gives the script without its token prefix.
nodeHolds :: Network -> Node -> (OutPoint, (Integer, B.ByteString, BlockHeight, Int)) -> IO Bool
nodeHolds net node (op, (value, script, _, _)) = do
  answer <- rpc node "gettxout" [String (txHashToHex op.hash), Number (fromIntegral op.index), Bool False]
  let paid = case field "value" answer of
        Just (Number n) -> Just (round (n * 100000000) :: Integer)
        _ -> Nothing
      hex = case field "scriptPubKey" answer >>= field "hex" of
        Just (String h) -> Just h
        _ -> Nothing
      locking = case net.chain of
        Bitcoin -> script
        BitcoinCash -> either (const script) snd (splitTokenData script)
  return (paid == Just value && hex == Just (encodeHex locking))

blockHeight :: Node -> BlockHash -> IO BlockHeight
blockHeight node h =
  rpc node "getblockheader" [String (blockHashToHex h)] >>= \v -> case field "height" v of
    Just (Number n) -> return (round n)
    _ -> fail "no height"

-- | The fold depth and the interval of the folds of the store of the
-- test: small, so that a few hundred blocks make several folds.
depth, every :: BlockHeight
depth = 100
every = 10

-- | The bytes of recent files that a join of the store of the test waits
-- for: few, so that the folds of the test make joins too.
joinAt :: Int
joinAt = 4 * 1024

-- | Blocks mined to an address in batches of 'every' at most, the node
-- made to flush before the last block of each batch, once the store has
-- the others. The store folds only blocks whose places in the node's files
-- it saw before a flush of the node, and sees the flush at the next block
-- (@docs\/shared-files.md@): so each batch lets a fold through, and the
-- last block of the call is the one that makes the fold due. A flush
-- before the store saw a block proves nothing to it of that block.
generateFlushed :: Node -> Store -> Int -> Text -> IO [Text]
generateFlushed node store n to = do
  session <- nodeSession (Just node.rpcSocket)
  let batch k = do
        first <- if k > 1 then generateTo node (k - 1) to else pure []
        mapM_ (waitBest store <=< hashOf) (take 1 (reverse first))
        nodeFlush session node.url >>= either fail pure
        (first <>) <$> generateTo node 1 to
      sizes m
        | m <= 0 = []
        | otherwise = min (fromIntegral every) m : sizes (m - fromIntegral every)
  concat <$> mapM batch (sizes n)

-- | Waits until the store has the node's best block and no fold is due,
-- nor running, and gives what its database names then.
waitSettled :: Node -> Store -> IO SettledVal
waitSettled node store = go (240 :: Int)
  where
    go n = do
      top <- blockHeight node =<< hashOf =<< bestBlockHash node
      Q.getSettled store.db >>= \case
        Just s | s.height + depth + every > top -> return s
        _ -> do
          when (n <= 0) $ expectationFailure "Gave up waiting for the store to fold"
          threadDelay 250000
          go (n - 1)

-- | Waits until a line of the log holds a text.
waitLine :: IORef [B.ByteString] -> B.ByteString -> IO ()
waitLine ref text = go (240 :: Int)
  where
    go n = do
      found <- any (text `B.isInfixOf`) <$> readIORef ref
      unless found $ do
        when (n <= 0) $ expectationFailure ("Gave up waiting for the store to log: " <> show text)
        threadDelay 250000
        go (n - 1)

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

-- | A store on the folders that a bootstrap filled, that follows the node
-- by its RPC and its ZeroMQ socket and reads its block files where the
-- bootstrap read them, with no Redis.
configWith :: Logger -> Network -> Node -> FilePath -> StoreConfig
configWith logger net node out =
  StoreConfig
    { db = out </> "db",
      settled = Just SettledConfig {folder = out </> "settled", depth, every, joinAt},
      net = net,
      redis = Nothing,
      gap = 32,
      initGap = 20,
      redisMaxXPubs = 10000,
      xpubs = defaultXPubConfig,
      mirrorRoom = Mirror.defaultRoom,
      followRpc = Just node.url,
      followRpcSocket = Just node.rpcSocket,
      followZmq = Just node.zmq,
      followBlocks = Just node.blocks,
      clocks = defaultClocks,
      stats = Nothing,
      bloom = True,
      maxOpenFiles = Just 256,
      writeBufferSize = Just (16 * 1024 * 1024),
      maxWalSize = Just (64 * 1024 * 1024),
      backgroundJobs = Nothing,
      blockCache = Just (16 * 1024 * 1024),
      logger
    }
