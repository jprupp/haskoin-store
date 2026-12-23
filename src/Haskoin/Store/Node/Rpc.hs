-- |
-- Module      : Haskoin.Store.Node.Rpc
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the store adds to the client of the node's JSON-RPC of haskoin-core
-- ("Haskoin.Bitcoind.Rpc"): where the node is, from @--node-rpc@; what a
-- call that failed says to an operator; the few methods that the client
-- of haskoin-core lacks; and the exact list of the methods that the store
-- calls, which an operator gives to the node's @-rpcwhitelist@.
--
-- = Why the list is here
--
-- A node can let a user of its RPC call some methods and no other
-- (@-rpcwhitelist=USER:METHOD,METHOD…@), and answers any other call of
-- that user with HTTP 403 and nothing else. An operator who gives the
-- store a user of its own wants the list of what to allow: no more, so
-- that the store cannot stop the node or spend from its wallet, and no
-- less, so that the store works. Every call of the store is a typed
-- 'Method' of haskoin-core or of this module, so the list is a fact of the
-- code: 'followMethods' names the methods by their
-- values, and a test reads the code for the methods that it can call and
-- compares them with this list and with the README
-- (@Haskoin.Store.Node.RpcSpec@), so that neither can drift.
--
-- = Errors
--
-- The client of haskoin-core gives a value for every failure, and
-- 'describeCallFailure' turns it into one sentence that names the methods
-- of the request. A node that refuses a method (403) is told apart from a
-- node that refuses the password (401), from a node that is starting
-- (@RPC_IN_WARMUP@), and from a node that does not answer, since each asks
-- something else of the operator.
--
-- = Methods that haskoin-core lacks
--
-- * 'getDsProofList': @getdsprooflist 3@ of Bitcoin Cash Node, its
--   double-spend proofs with their transactions.
-- * 'getTxOutSetInfoAt': @gettxoutsetinfo none HASH@, the count and the
--   amount of the coins after a block of the past.
-- * 'getTxOutSetInfoUnindexed': @gettxoutsetinfo none null false@, the
--   same call without the node's index of coin statistics.
-- * 'getCoinStatsIndex': @getindexinfo coinstatsindex@, whether the node
--   keeps that index and how far it is built.
--
-- Each is defined with the exported 'method' of haskoin-core, with a typed
-- answer, and is a candidate to move there.
module Haskoin.Store.Node.Rpc
  ( -- * Where the node is
    parseRpcUrl,
    rpcServerTimeout,

    -- * Failures
    RpcFailure (..),
    describeCallFailure,
    describeCallFailureAt,
    describeDiscovery,

    -- * Asking until the node answers
    untilAnswered,
    firstOnly,
    askingAgain,

    -- * Methods that haskoin-core lacks
    getDsProofList,
    getTxOutSetInfoAt,
    getTxOutSetInfoUnindexed,
    IndexState (..),
    getCoinStatsIndex,

    -- * The methods that the store calls
    followMethods,
    getChainStates,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (Exception)
import Control.Monad (unless)
import Data.Bytewise.Json (Value (..))
import Data.Bytewise.Json qualified as A
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Char (chr, digitToInt, isHexDigit)
import Data.Foldable (toList)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (nub, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin
  ( BlockHash,
    BlockHeight,
    Net (..),
    blockHashToHex,
    btc,
    headerHash,
    txHash,
  )
import Haskoin.Bitcoind.Endpoint (Endpoint (..), describeEndpoint)
import Haskoin.Bitcoind.Rpc
  ( CoinSetHash (..),
    CoinSetInfo,
    Credentials (..),
    NodeKind (..),
    RpcConfig (..),
    RpcError (..),
    describeRpcError,
    getBestBlockHash,
    getBlockHash,
    getBlockHeader,
    getBlockHeaderInfo,
    getBlockchainInfo,
    getMempoolEntry,
    getNetworkInfo,
    getRawMempool,
    getRawMempoolSequence,
    getRawTransaction,
    getRpcInfo,
    getZmqNotifications,
    method,
    password,
    readCoinSetInfo,
    sendRawTransaction,
  )
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Bitcoind.Zmq.Discover (ZmqDiscovery (..), describeZmqDiscovery)
import Haskoin.Store.Fleet.Proofs (ProofEntry, proofEntry)
import Text.Read (readMaybe)

-- | The node's RPC, from the URL of @--node-rpc@
-- (@http:\/\/USER:PASSWORD\@HOST:PORT\/@). The user and the
-- password may be written with percent escapes, as in any URL. The node's
-- RPC is reached on a TCP port only.
--
-- Nothing is guessed: a URL without a user and a password, without a
-- port, of another scheme than @http@, or with a path (the store calls
-- no wallet) is refused with why. The text of a refusal never holds the
-- password.
parseRpcUrl :: String -> Either Text RpcConfig
parseRpcUrl url = do
  rest <- maybe (Left (bad "it does not start with http://")) Right (T.stripPrefix "http://" (T.pack url))
  let (authority, path) = T.break (== '/') rest
  if path `elem` ["", "/"] then Right () else Left (bad "the store calls no path of the node, such as a wallet")
  (userInfo, hostPort) <- case T.breakOnEnd "@" authority of
    (withAt, hp) | Just ui <- T.stripSuffix "@" withAt -> Right (ui, hp)
    _ -> Left (bad "it has no user and password of the RPC")
  (user, pass) <- case T.break (== ':') userInfo of
    (u, colonPass) | Just p <- T.stripPrefix ":" colonPass, not (T.null u) -> Right (u, p)
    _ -> Left (bad "it has no user and password of the RPC")
  user' <- unescape user
  pass' <- unescape pass
  endpoint <- tcp hostPort
  return RpcConfig {endpoint, credentials = UserPassword user' (password pass')}
  where
    bad why =
      T.unwords
        [ "The URL of the node's RPC (--node-rpc) is not of the form http://USER:PASSWORD@HOST:PORT/:",
          why <> "."
        ]
    tcp hostPort = case T.breakOnEnd ":" hostPort of
      (hostColon, port)
        | Just n <- readMaybe (T.unpack port),
          n > 0,
          n < (65536 :: Int),
          Just host <- T.stripSuffix ":" hostColon,
          not (T.null host) ->
            Right (TcpEndpoint (T.unpack (unbracket host)) n)
      _ -> Left (bad "it has no host and port")
    unbracket h = maybe h id (T.stripPrefix "[" h >>= T.stripSuffix "]")
    unescape t =
      maybe (Left (bad "a percent escape of its user or password is not two hexadecimal digits")) Right $
        T.pack <$> go (T.unpack t)
    go = \case
      [] -> Just []
      '%' : a : b : more | isHexDigit a, isHexDigit b -> (chr (16 * digitToInt a + digitToInt b) :) <$> go more
      '%' : _ -> Nothing
      c : more -> (c :) <$> go more

-- | How long a call of the RPC is given, in microseconds: 30 seconds, the
-- default of the node's @-rpcservertimeout@ (@DEFAULT_HTTP_SERVER_TIMEOUT@
-- in @src\/httpserver.h@ of Bitcoin Core and of Bitcoin Cash Node), after
-- which the node itself has given up on the request. The client of
-- haskoin-core waits as long as the node takes; the store does not.
rpcServerTimeout :: Int
rpcServerTimeout = 30000000

-- | A call of the node's RPC that gave nothing that the store can use: no
-- answer, an answer that cannot be read, or a refusal of the whole
-- request, in one sentence for an operator that names the methods asked
-- ('describeCallFailure'). It says nothing of what the node has: a node
-- that does not answer has not an empty mempool, and a transaction that it
-- was not asked about in time is not gone.
newtype RpcFailure = RpcFailure Text
  deriving (Show)

instance Exception RpcFailure

-- | Ask until the node answers: run the action, and while it says why it
-- has no answer (a @Left@), tell why, wait @wait@ microseconds and run it
-- again, as @bitcoin-cli -rpcwait@ does. Any other failure is the
-- action's to throw, and ends the wait. It has no bound of its own.
untilAnswered :: Int -> (Text -> IO ()) -> IO (Either Text a) -> IO a
untilAnswered wait tell act = go
  where
    go =
      act >>= \case
        Right a -> return a
        Left why -> tell why >> threadDelay wait >> go

-- | A teller that passes on the first reason only, for 'untilAnswered'
-- where the log says it once.
firstOnly :: (Text -> IO ()) -> IO (Text -> IO ())
firstOnly tell = do
  said <- newIORef False
  return $ \why -> do
    already <- readIORef said
    unless already $ writeIORef said True >> tell why

-- | The end of a line of the log that says why the store waits.
askingAgain :: Int -> Text
askingAgain wait = "Asking again every " <> T.pack (show (wait `div` 1000)) <> " ms"

-- | What a failure of a request of these methods says to an operator.
describeCallFailure :: [Text] -> RpcError -> Text
describeCallFailure names = \case
  RpcHttpStatus 403 _ ->
    T.unwords
      [ "The node refused the store's call of",
        asked <> " (HTTP 403):",
        "its -rpcwhitelist does not let the store's user of the RPC call",
        if length distinct == 1 then "that method." else "one of those methods.",
        "Allow every method of the README's list for the chain (\"The node's RPC methods\")."
      ]
  RpcUnauthorized ->
    T.unwords
      [ "The node refused the user and password of its RPC (HTTP 401) for",
        asked <> ":",
        "check the URL of --node-rpc against the node's rpcauth, or its rpcuser and rpcpassword."
      ]
  RpcWarmingUp code why ->
    T.unwords
      [ "The node is starting and takes no call yet (" <> T.pack (show code) <> ", " <> why <> "):",
        "the store asked " <> asked <> "."
      ]
  e -> "The store's call of " <> asked <> " failed: " <> describeRpcError e
  where
    distinct = nub names
    asked = T.intercalate ", " distinct

-- | 'describeCallFailure' for a call of the node at this RPC: a refused
-- user or password names the node's endpoint (never the password, which
-- 'describeEndpoint' does not show), since the operator has to find which
-- node and which URL of @--node-rpc@ it is. Any other failure is told as
-- 'describeCallFailure' tells it.
describeCallFailureAt :: RpcConfig -> [Text] -> RpcError -> Text
describeCallFailureAt rpc names = \case
  RpcUnauthorized ->
    T.unwords
      [ "The node at",
        T.pack (describeEndpoint rpc.endpoint) <> ": user or password refused (HTTP 401).",
        describeCallFailure names RpcUnauthorized
      ]
  e -> describeCallFailure names e

-- | What a failure to ask the node where it publishes over ZeroMQ says to
-- an operator: a failure of its call names the two methods asked
-- ('describeCallFailure'), as @describeZmqDiscovery@ of haskoin-core does
-- not. A node that refuses one of them answers HTTP 403 with no body, and
-- \"HTTP 403:\" alone tells nothing of what to allow.
describeDiscovery :: ZmqDiscovery -> Text
describeDiscovery = \case
  ZmqRpcFailed e -> describeCallFailure [getNetworkInfo.name, getZmqNotifications.name] e
  other -> describeZmqDiscovery other

-- | @getchainstates@ of Bitcoin Core 26 and later: its chain states, as
-- the node gives them, which say whether it runs from an assumeutxo
-- snapshot that it has not checked yet
-- ('Haskoin.Store.Resolve.unvalidatedSnapshot'). Bitcoin Cash Node has no
-- such method, nor snapshots.
getChainStates :: Method Value
getChainStates = method "getchainstates" [] Right

-- | @getdsprooflist 3@ of Bitcoin Cash Node: its double-spend proofs, each
-- as the node shows it, with the transaction that it is attached to,
-- leaving out those whose transaction the node does not have. A proof that
-- is not of the node's form is an answer that cannot be read, which names
-- what is wrong with it ('Haskoin.Store.Fleet.Proofs.proofEntry'). Bitcoin
-- Core has no such method.
getDsProofList :: Method [ProofEntry]
getDsProofList = method "getdsprooflist" [Number 3] $ \case
  Array entries -> traverse (either (Left . T.pack) Right . proofEntry) (toList entries)
  _ -> Left "not a list"

-- | @gettxoutsetinfo none HASH@: the count of the unspent outputs and
-- their amount after a block of the past, with that block, and no hash of
-- the coins. Both nodes answer it when they keep @-coinstatsindex=1@, and
-- refuse it otherwise. Asked by the hash of the block, not by its height,
-- the index answers for a block that the node has left too: it keeps what
-- it counted for the blocks of a branch that it left (@LookUpOne@ of the
-- index in Bitcoin Core).
getTxOutSetInfoAt :: BlockHash -> Method CoinSetInfo
getTxOutSetInfoAt h =
  method "gettxoutsetinfo" [String "none", String (blockHashToHex h)] (readCoinSetInfo NoCoinSetHash)

-- | @gettxoutsetinfo none null false@: the coins at the tip, counted by the
-- node itself and not by its index of coin statistics (@use_index@
-- false), with no hash. Both nodes take the argument; Bitcoin Cash Node
-- refuses the call with its index while that index is behind its tip.
getTxOutSetInfoUnindexed :: Method CoinSetInfo
getTxOutSetInfoUnindexed =
  method "gettxoutsetinfo" [String "none", Null, Bool False] (readCoinSetInfo NoCoinSetHash)

-- | The node's index of coin statistics, which a bootstrap needs to check
-- its coins against the node ("Haskoin.Store.Prepare").
data IndexState
  = -- | the node keeps none
    NoIndex
  | -- | it is being built, and has this height
    IndexAt !BlockHeight
  | -- | it has the node's chain
    IndexReady
  deriving (Eq, Show)

-- | @getindexinfo coinstatsindex@: what the node says of its index of coin
-- statistics. Both nodes answer an empty object when they keep no such
-- index (@getindexinfo@ in @src\/rpc\/node.cpp@ of Bitcoin Core).
getCoinStatsIndex :: Method IndexState
getCoinStatsIndex = method "getindexinfo" [String "coinstatsindex"] $ \case
  Object o -> case KeyMap.lookup "coinstatsindex" o of
    Just (Object i)
      | Just (Bool True) <- KeyMap.lookup "synced" i -> Right IndexReady
      | Just n <- KeyMap.lookup "best_block_height" i, Just h <- A.parseMaybe A.parseJSON n -> Right (IndexAt h)
      | otherwise -> Left "an index with no height"
    Just _ -> Left "not an object for coinstatsindex"
    Nothing -> Right NoIndex
  _ -> Left "not an object"

-- | The methods that a store that follows a node of this kind calls, for
-- the node's @-rpcwhitelist@, in order: what the link asks of the node's
-- chain ("Haskoin.Store.Node.Link"), where its block files are
-- ("Haskoin.Store.Manager.Files"), what the mirror of its mempool asks
-- ("Haskoin.Store.Mirror.Node"), the publication of a transaction
-- (@POST \/transactions@), and what the bootstrap of an empty database
-- asks: the node's index of coin statistics, a flush of its files and its
-- coins at the end of the bootstrap ("Haskoin.Store.Bootstrap.Node").
followMethods :: NodeKind -> [Text]
followMethods kind =
  sort . nub $
    [ getBlockchainInfo.name,
      getBestBlockHash.name,
      (getBlockHeaderInfo aBlock).name,
      (getBlockHeader aBlock).name,
      (getBlockHash 0).name,
      getNetworkInfo.name,
      getRpcInfo.name,
      getZmqNotifications.name,
      (getMempoolEntry aTxHash).name,
      (getRawTransaction @'Btc aTxHash).name,
      (sendRawTransaction btc.genesisTx).name,
      getCoinStatsIndex.name,
      (getTxOutSetInfoAt aBlock).name
    ]
      <> case kind of
        BitcoinCore ->
          [ getRawMempoolSequence.name,
            getChainStates.name
          ]
        BitcoinCashNode ->
          [ getRawMempool.name,
            getDsProofList.name
          ]
  where
    -- the arguments of a method do not change its name: any will do
    aBlock = headerHash btc.genesisHeader
    aTxHash = txHash btc.genesisTx
