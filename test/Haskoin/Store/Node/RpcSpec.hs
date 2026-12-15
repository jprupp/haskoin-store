{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The list of the node's RPC methods that the README gives an operator
-- ("The node's RPC methods"), against the methods that the code can call.
--
-- Three things must agree: the README's whitelists, the lists of the code
-- ('followMethods'), and the methods that the code
-- really uses. The last is read from the source: every method is a value
-- of "Haskoin.Bitcoind.Rpc" or of "Haskoin.Store.Node.Rpc", so the names
-- of those values in the code of a program are the methods it can call.
-- A new call of a method that is in no list fails here, and so does a
-- method that the lists keep after the code stopped calling it.
module Haskoin.Store.Node.RpcSpec (spec) where

import Data.Char (isAlphaNum, isSpace, isUpper)
import Data.Either (isLeft)
import Data.List (isSuffixOf, nub, sort, (\\))
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Haskoin (Network (..), btc, headerHash, txHash)
import Haskoin.Bitcoind.Rpc
  ( CoinSetHash (..),
    NodeKind (..),
    RpcError (..),
    getBestBlockHash,
    getBlockCount,
    getBlockHash,
    getBlockHeader,
    getBlockHeaderInfo,
    getBlockRaw,
    getBlockchainInfo,
    getMempoolEntry,
    getNetworkInfo,
    getRawMempool,
    getRawMempoolSequence,
    getRawTransaction,
    getRpcInfo,
    getTxOutSetInfo,
    getZmqNotifications,
    sendRawTransaction,
    testMempoolAccept,
    uptime,
  )
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Bitcoind.Zmq.Discover (ZmqDiscovery (..))
import Haskoin.Store.Node.Rpc
  ( describeCallFailure,
    describeCallFailureAt,
    describeDiscovery,
    followMethods,
    getChainStates,
    getCoinStatsIndex,
    getDsProofList,
    getTxOutSetInfoAt,
    getTxOutSetInfoUnindexed,
    parseRpcUrl,
  )
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath ((</>))
import Test.Hspec

-- | Every value of a method that the store may use, by the name it has in
-- the code, with the name of the method of the RPC. Those of haskoin-core
-- are all the methods of "Haskoin.Bitcoind.Rpc" but @rawMethod@,
-- which the code must not use, and @stop@, whose name is a field of
-- the store too; the others are the store's.
methodValues :: [(Text, Text)]
methodValues =
  [ ("getBlockchainInfo", getBlockchainInfo.name),
    ("getBestBlockHash", getBestBlockHash.name),
    ("getBlockCount", getBlockCount.name),
    ("getBlockHash", (getBlockHash 0).name),
    ("getBlockHeader", (getBlockHeader aBlock).name),
    ("getBlockHeaderInfo", (getBlockHeaderInfo aBlock).name),
    ("getBlockRaw", (getBlockRaw aBlock).name),
    ("getTxOutSetInfo", (getTxOutSetInfo NoCoinSetHash).name),
    ("getRawMempool", getRawMempool.name),
    ("getRawMempoolSequence", getRawMempoolSequence.name),
    ("getMempoolEntry", (getMempoolEntry aTx).name),
    ("getRawTransaction", (getRawTransaction btc aTx).name),
    ("sendRawTransaction", (sendRawTransaction btc.genesisTx).name),
    ("testMempoolAccept", (testMempoolAccept btc.genesisTx).name),
    ("getNetworkInfo", getNetworkInfo.name),
    ("getRpcInfo", getRpcInfo.name),
    ("getZmqNotifications", getZmqNotifications.name),
    ("uptime", uptime.name),
    ("getDsProofList", getDsProofList.name),
    ("getChainStates", getChainStates.name),
    ("getTxOutSetInfoAt", (getTxOutSetInfoAt aBlock).name),
    ("getTxOutSetInfoUnindexed", getTxOutSetInfoUnindexed.name),
    ("getCoinStatsIndex", getCoinStatsIndex.name)
  ]
  where
    aBlock = headerHash btc.genesisHeader
    aTx = txHash btc.genesisTx

-- | The files of the code of a program, but the store's own module of
-- methods, which names them all, and the containers of the tests, which
-- call nodes of their own.
sourcesIn :: FilePath -> IO [FilePath]
sourcesIn dir = do
  names <- listDirectory dir
  concat
    <$> mapM
      ( \n -> do
          let path = dir </> n
          isDir <- doesDirectoryExist path
          if isDir
            then if n == "Container" then return [] else sourcesIn path
            else return [path | ".hs" `isSuffixOf` n, n /= "Container.hs"]
      )
      names

-- | The code of a file without its comments: what follows @--@ on a line,
-- and the blocks between braces and dashes.
code :: Text -> Text
code = T.unlines . map (fst . T.breakOn "--") . T.lines . blocks
  where
    blocks t = case T.breakOn "{-" t of
      (ahead, rest)
        | T.null rest -> ahead
        | "{-#" `T.isPrefixOf` rest -> ahead <> "{-#" <> blocks (T.drop 3 rest)
        | otherwise -> ahead <> blocks (T.drop 2 (snd (T.breakOn "-}" rest)))

-- | The imports of the clients of haskoin-core in a file: each
-- declaration that imports a module of "Haskoin.Bitcoind.Rpc", with the
-- lines that continue it.
rpcImports :: Text -> Text
rpcImports = T.unlines . go . T.lines
  where
    go [] = []
    go (l : ls)
      | "import Haskoin.Bitcoind.Rpc" `T.isPrefixOf` l =
          let (more, rest) = span (\x -> T.null x || isSpace (T.head x)) ls
           in (l : more) <> go rest
      | otherwise = go ls

-- | The words of some code that may name a value. A name qualified with a
-- module (@Api.getBlockCount@, an endpoint of the store's API) is not one
-- of the RPC, whose functions the store imports unqualified.
identifiers :: Text -> [Text]
identifiers = concatMap unqualified . filter (not . T.null) . T.split (not . named)
  where
    named c = isAlphaNum c || c `elem` ("_'." :: String)
    unqualified w = case T.splitOn "." w of
      q : _ : _ | Just (c, _) <- T.uncons q, isUpper c -> []
      ws -> filter (not . T.null) ws

-- | The methods of the RPC that some files can call.
methodsOf :: [FilePath] -> IO [Text]
methodsOf files = do
  words' <- concatMap (identifiers . code) <$> mapM T.readFile files
  return (sort (nub (mapMaybe (`lookup` methodValues) words')))

-- | The README's whitelists, by the chain named in the comment above them,
-- and by user: @haskoin-store@. Each is a command that joins the methods,
-- one on each line up to @EOF@, into the option of the node.
whitelists :: Text -> [((Text, Text), [Text])]
whitelists = go "" . map T.strip . T.lines
  where
    go _ [] = []
    go chain (l : ls)
      | "# Bitcoin" `T.isPrefixOf` l = go (T.drop 2 l) ls
      | (_, rest) <- T.breakOn "rpcwhitelist=" l,
        not (T.null rest) =
          let user = T.takeWhile (/= ':') (T.drop (T.length "rpcwhitelist=") rest)
              (methods, remaining) = break (== "EOF") ls
           in ((chain, user), methods) : go chain remaining
      | otherwise = go chain ls

spec :: Spec
spec = describe "the node's RPC methods" $ do
  it "the README lists, for each chain and each program, the methods of the code's lists" $ do
    readme <- T.readFile "README.md"
    let lists = whitelists readme
        expect =
          [ (("Bitcoin Core", "haskoin-store"), followMethods BitcoinCore),
            (("Bitcoin Cash Node", "haskoin-store"), followMethods BitcoinCashNode)
          ]
    map (fmap sort) lists `shouldBe` expect
    -- each line as a node reads it: no space, no method twice
    mapM_ (\(_, ms) -> (filter (T.any isSpace) ms, ms \\ nub ms) `shouldBe` ([], [])) lists
  it "a refusal of the node (HTTP 403, no body) names the methods asked, as the store logs it" $ do
    let refused = RpcHttpStatus 403 ""
    describeCallFailure ["getindexinfo"] refused `shouldSatisfy` T.isInfixOf "getindexinfo (HTTP 403)"
    describeDiscovery (ZmqRpcFailed refused)
      `shouldSatisfy` T.isInfixOf "getnetworkinfo, getzmqnotifications (HTTP 403)"
  it "a refused user or password names the node's URL and says so, never the password" $ do
    let rpc = either (error . T.unpack) id (parseRpcUrl "http://store:hunter2-made-up@10.1.2.3:8332/")
        why = describeCallFailureAt rpc ["getblockchaininfo"] RpcUnauthorized
    why `shouldSatisfy` T.isInfixOf "10.1.2.3:8332"
    why `shouldSatisfy` T.isInfixOf "user or password refused"
    why `shouldSatisfy` (not . T.isInfixOf "hunter2-made-up")
    -- other failures are told as before
    describeCallFailureAt rpc ["getindexinfo"] (RpcHttpStatus 403 "")
      `shouldBe` describeCallFailure ["getindexinfo"] (RpcHttpStatus 403 "")
  it "a URL of a Unix socket for the node's RPC is refused: TCP port only" $ do
    parseRpcUrl "http://store:hunter2-made-up@/run/node/rpc.sock" `shouldSatisfy` isLeft
    parseRpcUrl "unix:/run/node/rpc.sock" `shouldSatisfy` isLeft
  it "the store's list is what its code can call, on one chain or the other" $ do
    files <- concat <$> mapM sourcesIn ["src", "app"]
    let store = files \\ ["src/Haskoin/Store/Node/Rpc.hs"]
    methodsOf store
      `shouldReturn` sort (nub (followMethods BitcoinCore <> followMethods BitcoinCashNode))
  it "names every method of the code: no raw method, and no method made outside its module" $ do
    files <- concat <$> mapM sourcesIn ["src", "app"]
    let others = files \\ ["src/Haskoin/Store/Node/Rpc.hs"]
    sources <- mapM T.readFile others
    -- no raw method anywhere, and the maker of methods, and the stopping
    -- of the node, imported in the store's module only
    filter (== "rawMethod") (concatMap (identifiers . code) sources) `shouldBe` []
    filter (`elem` ["method", "stop"]) (concatMap (identifiers . rpcImports) sources) `shouldBe` []
