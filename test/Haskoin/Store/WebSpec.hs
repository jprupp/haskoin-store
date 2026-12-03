{-# LANGUAGE RecordWildCards #-}
module Haskoin.Store.WebSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Exception (ErrorCall (..), throwIO, try)
import Data.ByteString (ByteString)
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Maybe (fromJust)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Haskoin (Tx (..), bch, btc, decodeHex, txHash, txHashToHex)
import Haskoin.Node (LogLevel (..), Logger (..))
import Haskoin.Store.Data
  ( BlockHealth (..),
    CountHealth (..),
    HealthCheck (..),
    MaxHealth (..),
    TimeHealth (..),
  )
import Haskoin.Store.Web
  ( NodeLink (..),
    ailments,
    decodeTxBody,
    logIt,
    peerHealth,
    withNodeLinks,
    withConsensus,
    withPoolState,
  )
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Haskoin.Store.Consensus (Consensus (..), Refusal (..))
import Haskoin.Store.Data (Healthy (..))
import Network.HTTP.Types (status200, status404, status500, status503)
import Network.Wai (Request (..), defaultRequest, responseLBS)
import Network.Wai.Internal (ResponseReceived (..))
import System.Log.FastLogger (fromLogStr)
import Test.Hspec

-- | A transaction written by hand, in the format without witness. It has
-- version 1, one input that spends output 0 of transaction aa..aa with an
-- empty script, one output of 1000 satoshi to the script OP_TRUE, and lock
-- time 0.
plainTxHex :: ByteString
plainTxHex =
  "01000000\
  \01aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\
  \0000000000ffffffff\
  \01e8030000000000000151\
  \00000000"

-- | The same transaction in the SegWit format. The marker and flag bytes
-- 00 01 follow the version, and the input has one witness item, the byte 01.
segwitTxHex :: ByteString
segwitTxHex =
  "010000000001\
  \01aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\
  \0000000000ffffffff\
  \01e8030000000000000151\
  \010101\
  \00000000"

-- | What the log has after a request that is answered with a status, after
-- a number of milliseconds, by a server that warns of requests of a second.
logged :: Bool -> [T.Text] -> Int -> Int -> IO [T.Text]
logged = loggedSending (return ())

-- | 'logged', with what sending the response does: wait, or fail as when
-- the client leaves.
loggedSending :: IO () -> Bool -> [T.Text] -> Int -> Int -> IO [T.Text]
loggedSending send access path status wait = do
  said <- newIORef []
  let keep line = modifyIORef' said (decodeUtf8 (fromLogStr line) :)
      logger = Logger {level = LevelDebug, source = "", push = keep}
      answer = case status of
        200 -> status200
        404 -> status404
        503 -> status503
        _ -> status500
      app _ respond = threadDelay (wait * 1000) >> respond (responseLBS answer [] "")
      sending _ = send >> return ResponseReceived
  _ <- try @ErrorCall (logIt logger access 1 app defaultRequest {pathInfo = path} sending)
  reverse <$> readIORef said

-- | The level of each line of a log, as the line names it at its start.
levels :: [T.Text] -> [T.Text]
levels = map (T.takeWhile (`notElem` ['#', ']']) . T.drop 1)

-- | A health check that passes.
well :: HealthCheck
well =
  HealthCheck
    { blocks = BlockHealth {headers = 100, blocks = 100, max = 3},
      lastBlock = TimeHealth {age = 60, max = 14400},
      lastTx = TimeHealth {age = 5, max = 1800},
      pendingTxs = MaxHealth {count = 0, max = 10000},
      peers = CountHealth {count = 8, min = 1},
      network = "btc",
      version = "0",
      time = 0,
      redis = Nothing,
      database = Nothing,
      mempool = Nothing,
      warnings = []
    }

spec :: Spec
spec = do
  describe "log of requests" $ do
    it "has an error only for an error of the server" $ do
      levels <$> logged False ["block", "best"] 200 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["address", "x"] 404 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["health"] 503 0 `shouldReturn` ["Debug"]
      levels <$> logged False ["block", "best"] 500 0 `shouldReturn` ["Error"]
    it "warns of a request that took long, and not of the stream of events" $ do
      slow <- logged False ["xpub", "x"] 200 1100
      levels slow `shouldBe` ["Debug", "Warn"]
      last slow `shouldSatisfy` T.isInfixOf "Slow request, 1.1 seconds: "
      levels <$> logged False ["events"] 200 1100 `shouldReturn` ["Debug"]
    it "counts the time of sending the response" $ do
      slow <- loggedSending (threadDelay 1100000) False ["block", "x", "raw"] 200 0
      levels slow `shouldBe` ["Debug", "Warn"]
      last slow `shouldSatisfy` T.isInfixOf "Slow request, 1.1 seconds: "
    it "logs a response cut short, and passes the failure on" $ do
      let leave = threadDelay 1100000 >> throwIO (ErrorCall "client left")
      cut <- loggedSending leave False ["block", "x", "raw"] 200 0
      levels cut `shouldBe` ["Debug", "Warn"]
      last cut `shouldSatisfy` T.isInfixOf "200 OK, cut short"
      let quiet = Logger {level = LevelError, source = "", push = \_ -> return ()}
          app _ respond = respond (responseLBS status200 [] "")
          sending _ = throwIO (ErrorCall "client left")
      logIt quiet False 1 app defaultRequest sending `shouldThrow` (== ErrorCall "client left")
    it "has every request as information when the access log is on" $ do
      lines' <- logged True ["block", "best"] 200 0
      levels lines' `shouldBe` ["Info"]
      -- the address of the client, the request, the status and the time
      last lines' `shouldSatisfy` T.isInfixOf "0.0.0.0:0 GET"
      last lines' `shouldSatisfy` T.isInfixOf ": 200 OK, "
      last lines' `shouldSatisfy` T.isSuffixOf " ms\n"
      levels <$> logged True ["block", "best"] 500 0 `shouldReturn` ["Error"]
  describe "ailments" $ do
    it "names what fails of a health check" $ do
      ailments well `shouldBe` ""
      let HealthCheck {..} = well
          late = BlockHealth {headers = 105, blocks = 100, max = 3}
          behind = HealthCheck {blocks = late, ..}
          alone = HealthCheck {blocks = late, peers = CountHealth {count = 0, min = 1}, ..}
      ailments behind `shouldBe` "5 blocks behind the headers"
      ailments alone `shouldBe` "5 blocks behind the headers, 0 peers"
  describe "the peers of the health check, with the node of --node-rpc" $ do
    let rpc = NodeLink "json-rpc"
        zmq = NodeLink "zmq"
        verdict least links count = isOK (peerHealth least links count)
    it "counts the peers of the network alone, as given" $ do
      (peerHealth 1 [rpc True, zmq True] 3).count `shouldBe` 3
      (peerHealth 1 [] 3).count `shouldBe` 3
    it "passes while the RPC is connected, whatever the peers" $ do
      verdict 1 [rpc True, zmq True] 0 `shouldBe` True
      verdict 8 [rpc True] 0 `shouldBe` True
      -- a socket that closed is no reason to fail
      verdict 2 [rpc True, zmq False] 1 `shouldBe` True
      (peerHealth 8 [rpc True] 0).min `shouldBe` 0
    it "follows --min-peers while the RPC is not connected, the socket up or not" $ do
      verdict 1 [rpc False, zmq True] 0 `shouldBe` False
      verdict 1 [rpc False, zmq True] 1 `shouldBe` True
      verdict 2 [rpc False] 1 `shouldBe` False
      -- a socket is no peer, and is no RPC either
      verdict 1 [zmq True] 0 `shouldBe` False
      (peerHealth 2 [rpc False] 1).min `shouldBe` 2
    it "follows --min-peers for a store without the RPC, as before" $ do
      verdict 1 [] 0 `shouldBe` False
      verdict 1 [] 1 `shouldBe` True
      verdict 0 [] 0 `shouldBe` True
    let section = object ["count" .= (0 :: Int), "min" .= (0 :: Int), "ok" .= True, "text" .= ("x" :: String)]
        entry k = case section of
          Object o -> \links -> case withNodeLinks 2 links 0 (Object o) of
            Object o' -> KeyMap.lookup k o'
            _ -> Nothing
          _ -> const Nothing
    it "names each connection to the node apart, marked, with whether it is connected" $ do
      entry "nodes" [rpc True, zmq False]
        `shouldBe` Just
          ( toJSON
              [ object ["kind" .= ("json-rpc" :: String), "connected" .= True],
                object ["kind" .= ("zmq" :: String), "connected" .= False]
              ]
          )
      entry "nodes" [] `shouldBe` Just (toJSON ([] :: [Value]))
    it "adds fields and renames none, with the fewest of --min-peers" $ do
      entry "min-peers" [rpc True] `shouldBe` Just (Number 2)
      mapM (\k -> entry k [rpc True]) ["count", "min", "ok"] `shouldBe` Just [Number 0, Number 0, Bool True]
      -- the text says why none is needed, only while the RPC is connected
      entry "text" [rpc False] `shouldBe` Just (String "x")
      case entry "text" [rpc True] of
        Just (String t) -> t `shouldSatisfy` T.isInfixOf "none needed while the RPC of the node is connected"
        other -> expectationFailure ("No text: " <> show other)
  describe "the mempool of /health" $ do
    let pool = object ["sources" .= (0 :: Int), "sync" .= ("synced" :: String)]
        field k v = case v of
          Object o -> KeyMap.lookup k o
          _ -> Nothing
    it "says how the mempool stands in three booleans, in place of the word sync" $ do
      let lone = withPoolState True False True pool
      mapM (`field` lone) ["synced", "sourced", "primed"] `shouldBe` Just (map Bool [True, False, True])
      field "sync" lone `shouldBe` Nothing
      field "sources" lone `shouldBe` Just (Number 0)
      mapM (`field` withPoolState False True False pool) ["synced", "sourced", "primed"]
        `shouldBe` Just (map Bool [False, True, False])
  describe "the consensus of /health" $ do
    let body = object ["ok" .= True, "text" .= ("The store is healthy." :: String)]
        field k v = case v of
          Object o -> KeyMap.lookup k o
          _ -> Nothing
        refusal =
          Refusal
            { hash = "0000000000000000000000000000000000000000000000000000000000000000",
              height = 111,
              reason = "bad-cb-amount",
              time = posixSecondsToUTCTime 0
            }
        unsound = Consensus {refused = Just refusal, cleared = False}
    it "is sound with no refusal, and changes nothing else" $ do
      let c = withConsensus Consensus {refused = Nothing, cleared = False} body
      (field "consensus" c >>= field "sound") `shouldBe` Just (Bool True)
      (field "consensus" c >>= field "last-refusal") `shouldBe` Just Null
      field "ok" c `shouldBe` Just (Bool True)
    it "fails the health while a refusal is not resolved, and keeps it once it is" $ do
      let c = withConsensus unsound body
      field "ok" c `shouldBe` Just (Bool False)
      (field "consensus" c >>= field "sound") `shouldBe` Just (Bool False)
      (field "consensus" c >>= field "last-refusal" >>= field "reason") `shouldBe` Just (String "bad-cb-amount")
      case field "text" c of
        Just (String t) -> t `shouldSatisfy` T.isPrefixOf "The store is not healthy"
        other -> expectationFailure ("No text: " <> show other)
      let d = withConsensus unsound {cleared = True} body
      field "ok" d `shouldBe` Just (Bool True)
      (field "consensus" d >>= field "last-refusal" >>= field "height") `shouldBe` Just (Number 111)
  describe "decodeTxBody" $ do
    -- The id is the double SHA-256 of the bytes of plainTxHex, reversed. It
    -- was computed outside this library. The witness is not part of the id,
    -- so both formats of the transaction have this id.
    let txid = "deca6f028918fa8d8c0efc66f2015cd5a2b5d42c8352a7e07468983f988900c9"
        idOf = fmap (txHashToHex . txHash)
    it "reads a transaction given as hex" $
      idOf (decodeTxBody btc plainTxHex) `shouldBe` Right txid
    it "refuses a transaction given as raw bytes" $ do
      let bytes = fromJust (decodeHex (decodeUtf8 plainTxHex))
      decodeTxBody btc bytes `shouldSatisfy` isLeft
    it "ignores white space around the hex" $
      idOf (decodeTxBody btc (" " <> plainTxHex <> "\r\n")) `shouldBe` Right txid
    it "refuses bytes after the transaction" $
      decodeTxBody btc (plainTxHex <> "00") `shouldSatisfy` isLeft
    it "reads the SegWit format on Bitcoin, with its witness" $ do
      let tx = decodeTxBody btc segwitTxHex
      idOf tx `shouldBe` Right txid
      fmap (.witness) tx `shouldBe` Right [["\x01"]]
    it "reads the format without witness on Bitcoin Cash" $
      idOf (decodeTxBody bch plainTxHex) `shouldBe` Right txid
    it "refuses the SegWit format on Bitcoin Cash, which has no SegWit" $
      decodeTxBody bch segwitTxHex `shouldSatisfy` isLeft
