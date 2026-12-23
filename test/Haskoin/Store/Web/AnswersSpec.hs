-- | The answers of the web server, stored.
--
-- A made-up chain (fixed keys, fixed block times), a pool whose transactions
-- carry fixed first-seen times, and a list of requests are served through
-- the store's own web application, for every endpoint that reads the
-- history of addresses and keys: the Blockchain.info ones (@multiaddr@,
-- @rawaddr@, @unspent@, @export-history@) and the native ones of
-- @\/address@ and @\/xpub@; and for the endpoints that take a list of
-- transactions. Each answer, its status and its body byte for byte, is kept
-- under @test\/data\/answers@, and the heads of the answers to lists too.
--
-- Run with @HASKOIN_STORE_WRITE_ANSWERS=1@ the module writes the files
-- again: the answers of the code at hand become the stored ones. Run
-- without it, the module compares every answer with the stored one and
-- fails on any difference, naming the request. So a change of how the
-- store reads (an index, a cache, a page size) that must leave its
-- answers as they are is held to it.
--
-- What the answers do not show is counted: the memory that the compression
-- of a short one takes, and that the lists of transactions take.
--
-- Nothing here comes from the clock or from chance: the keys come from
-- fixed seeds, the blocks have fixed times, and the transactions of the
-- pool are put with fixed first-seen times.
module Haskoin.Store.Web.AnswersSpec (spec) where

import Codec.Compression.GZip qualified as GZip
import Control.Concurrent (myThreadId, threadCapability)
import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.STM (newTVarIO, readTVar)
import Control.Exception (evaluate)
import Control.Monad (forM, forM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (byteString, toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise (Serial (put), putBE, runPut)
import Data.Bytewise.Json qualified as A
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.List (sort, (\\))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Word (Word32, Word64)
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
    BlockHeader (..),
    LockTime (..),
    Net (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    addrToText,
    addressToScriptBS,
    blockHashToHex,
    btcRegTest,
    buildMerkleRoot,
    encodeHex,
    headerHash,
    nullOutPoint,
    txHash,
    txHashToHex,
    xPubExport,
  )
import Haskoin.Store (HealthReads (..), Store (..), WebConfig, runWebSocket, serveWeb)
import Haskoin.Store.Api.Transactions (getTxs)
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.ChainView (ChainHeader)
import Haskoin.Store.Common (fewestShared, sortTxs)
import Haskoin.Store.Cores (newFan)
import Haskoin.Store.Data
  ( BlockData (..),
    DeriveType (..),
    NodeHealth (..),
    Unspent (..),
    XPubSpec (..),
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs)
import Haskoin.Store.Fleet.CacheSpec (Bed (..), coins, settle, withBed, withBedOf, xpub)
import Haskoin.Store.Fleet.Member
import Haskoin.Store.Fleet.Redis (fleetKeys)
import Haskoin.Store.Fleet.RedisSpec (keeperTenure, withRedis)
import Haskoin.Store.Histories (importWritten)
import Haskoin.Store.Integration.Work (mineHeader)
import Haskoin.Store.IntegrationSpec (Server (..), listening, webConfig, withTestLog)
import Haskoin.Store.NodeHealth (MirrorHealth (..))
import Haskoin.Store.TestBlocks (script)
import Haskoin.Store.Web (WebConfig (..), heldAddresses)
import Haskoin.Store.Web.State (WebLimits (..), encodedList, sizedBytes)
import NQE (withPublisher)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (renderSimpleQuery, simpleQueryToQuery)
import Network.HTTP.Types.Status qualified as HTTP
import Network.Wai (Application, Request (..), defaultRequest, responseStatus, responseToStream)
import Network.Wai.Internal (ResponseReceived (..))
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
    removePathForcibly,
  )
import System.Environment (lookupEnv)
import System.Mem (getAllocationCounter, setAllocationCounter)
import Test.Hspec
import Text.Read (readMaybe)
import Warpy.Endpoint (Endpoint (..))
import Warpy.Response (Outgoing (..), Payload (..), Pieces (..), Response (..))

-- | Where the stored answers are, from the folder of the package.
answersDir :: FilePath
answersDir = "test/data/answers"

-- | The variable that makes the module write the answers, not compare.
writeVariable :: String
writeVariable = "HASKOIN_STORE_WRITE_ANSWERS"

spec :: Spec
spec =
  describe "the answers of the web server to address and key requests" . sequential . aroundAll withRedis $ do
    it "are, byte for byte, the stored answers" (`withBed` answersTest)
    it "are the same for a huge list, begun again in a turn" (`withBed` hugeTest)
    it "take little more memory compressed than plain, for one transaction" (`withBed` compressionTest)
    it "are made on the thread of the connection, unless they can take long" (`withBed` threadsTest)
    it "are whole for transactions larger than the room made for them" (`withBed` largeTest)
    it "write the JSON kept of each transaction of a list, and never read it" $ \_ -> keptTest
    it "write the JSON of a transaction in one buffer when its size was guessed" $ \_ -> sizedTest
    it "write the hex of a list of raw transactions once" $ \r -> do
      -- all of an answer is made in the thread that asks for it, which counts
      one <- newFan 1
      withBedOf btcRegTest (\db -> db {fan = one}) r rawTest

--------------------------------------------------------------------------------
-- The world
--------------------------------------------------------------------------------

-- | An output that a later transaction may spend.
data Coin = Coin {point :: !OutPoint, amount :: !Word64}

-- | The chain and the pool being built, and what the requests name.
data World = World
  { bed :: !(Bed 'BtcRegTest),
    -- | outputs to the script of the coinbases, which pay for everything
    bank :: !(IORef [Coin]),
    -- | outputs to the wallets' addresses, by the label of the address, the
    -- latest first
    stock :: !(IORef (Map Text [Coin])),
    -- | the transactions that the requests name
    tags :: !(IORef (Map Text TxHash)),
    -- | the blocks that the requests name: hash and time, by height
    blocks :: !(IORef (Map Word32 (BlockHash, Word32)))
  }

-- | An address of the wallets, by its place.
data Dest
  = -- | a key's external address
    E Text Word32
  | -- | a key's change address
    C Text Word32
  | -- | an address that belongs to no key that the requests name
    L Word32

-- | The name of an address in a request: @KA.e3@ is the fourth external
-- address of the key KA, @KA.c0@ its first change address, and @L5@ the sixth
-- address of the one that no request names.
label :: Dest -> Text
label (E k i) = k <> ".e" <> tshow i
label (C k i) = k <> ".c" <> tshow i
label (L i) = "L" <> tshow i

tshow :: (Show a) => a -> Text
tshow = T.pack . show

-- | The keys of the requests, from fixed seeds. KG derives SegWit
-- addresses, the others legacy ones; the last is the key whose addresses are
-- the loose ones.
keyTable :: Map Text XPubSpec
keyTable =
  Map.fromList
    [ ("KA", xpub 1),
      ("KB", xpub 2),
      ("KC", xpub 3),
      ("KD", xpub 4),
      ("KD2", xpub 5),
      ("KE", xpub 6),
      ("KF", xpub 7),
      ("KG", let k = xpub 8 in XPubSpec {key = k.key, deriv = DeriveP2WPKH}),
      ("LOOSE", xpub 90)
    ]

keyOf :: Text -> IO XPubSpec
keyOf name = maybe (fail ("No key " <> T.unpack name)) return (Map.lookup name keyTable)

addressOf :: Bed 'BtcRegTest -> Dest -> IO (Address 'BtcRegTest)
addressOf bed dest = do
  let (name, change, i) = case dest of
        E k n -> (k, False, n)
        C k n -> (k, True, n)
        L n -> ("LOOSE", False, n)
  x <- keyOf name
  Derived ext chg <- derivedAddrs bed.db x
  maybe (fail ("No address " <> T.unpack (label dest))) return (lookup i (if change then chg else ext))

scriptOf :: Bed 'BtcRegTest -> Dest -> IO ByteString
scriptOf bed dest = do
  a <- addressOf bed dest
  maybe (fail ("No script of " <> T.unpack (label dest))) return (addressToScriptBS a)

-- | Take the coin that pays for a transaction: the next of the bank, or the
-- latest output to the address with this label.
takeCoin :: World -> Text -> IO Coin
takeCoin w "bank" =
  atomicModifyIORef' w.bank (\case [] -> ([], Nothing); c : cs' -> (cs', Just c))
    >>= maybe (fail "The bank is empty") return
takeCoin w name =
  atomicModifyIORef' w.stock pop
    >>= maybe (fail ("No coin at " <> T.unpack name)) return
  where
    pop m = case Map.lookup name m of
      Just (c : rest) -> (Map.insert name rest m, Just c)
      _ -> (m, Nothing)

-- | A transaction that spends coins (the bank's, or those at the addresses
-- with these labels) and pays amounts to addresses, with what is left after
-- a fee of 1000 as the change to the bank, if any. Its outputs become coins
-- for the transactions after it.
mkTx :: World -> [Text] -> [(Dest, Word64)] -> IO (Tx 'BtcRegTest)
mkTx w ins outs = do
  spent <- mapM (takeCoin w) ins
  scripts <- mapM (scriptOf w.bed . fst) outs
  let total = sum (map (.amount) spent)
      paid = sum (map snd outs)
  when (total < paid + 1000) $ fail ("Not enough to pay " <> show (map label (map fst outs)))
  -- the change of a transaction that the bank pays for goes back to the bank;
  -- what the others leave is a fee
  let change = if "bank" `elem` ins then total - paid - 1000 else 0
      txOuts =
        [TxOut (Satoshi v) s | (s, (_, v)) <- zip scripts outs] <> [TxOut (Satoshi change) script | change > 0]
      tx = Tx 1 [TxIn c.point "" (Sequence maxBound) | c <- spent] txOuts [] (LockTime 0)
      h = txHash tx
  forM_ (zip3 [0 :: Word32 ..] outs scripts) $ \(i, (d, v), _) ->
    modifyIORef' w.stock (Map.insertWith (<>) (label d) [Coin (OutPoint h i) v])
  when (change > 0) $
    modifyIORef' w.bank (<> [Coin (OutPoint h (fromIntegral (length outs))) change])
  return tx

-- | Remember a transaction under a name that the requests use.
tag :: World -> Text -> Tx 'BtcRegTest -> IO (Tx 'BtcRegTest)
tag w name tx = modifyIORef' w.tags (Map.insert name (txHash tx)) >> return tx

-- | A block of these transactions, at this time, on the best block of the
-- database. Both members know it, and the fleet tip moves to it.
mineAt :: World -> Word32 -> [Tx 'BtcRegTest] -> IO ()
mineAt w stampOf txs = do
  let bed = w.bed
  n <- atomicModifyIORef' bed.salt (\s -> (s + 1, s))
  h <- Q.getBestBlock bed.db >>= maybe (fail "No best block") return
  parent <- Q.getBlock bed.db h >>= maybe (fail "No data for the best block") return
  let height = parent.height + 1
      -- the height and the salt, each as four bytes, the highest first
      coinbaseScript = runPut (putBE height) <> runPut (putBE n)
      coinbase =
        Tx 1 [TxIn nullOutPoint coinbaseScript (Sequence maxBound)] [TxOut (Satoshi 5000000000) script] [] (LockTime 0)
      included = coinbase : map snd (sortTxs txs)
      merkle = either error id (buildMerkleRoot (map txHash included))
      header = mineHeader (BlockHeader 0x20000000 h merkle stampOf parent.header.bits)
  importWritten bed.net bed.db (Block header included) (BlockNode header height 0)
    >>= either (fail . show) return
  mapM_ (`noteBest` headerHash header) [bed.a, bed.b]
  modifyIORef' w.blocks (Map.insert height (headerHash header, stampOf))
  settle bed

-- | Put a transaction in the pool as first seen at this time, through
-- member a, as the mirror does.
offerAt :: Bed 'BtcRegTest -> Word64 -> Tx 'BtcRegTest -> IO ()
offerAt bed time tx = go (5 :: Int)
  where
    go n = do
      t <- keeperTenure bed.conn (fleetKeys bed.prefix 32)
      memberPut bed.a t [(time, tx)] >>= \case
        [Again] | n > 0 -> settle bed >> go (n - 1)
        [Again] -> expectationFailure "The member could not put a transaction"
        _ -> return ()

-- | A time of the chain: 3 February 2011, 00:00 UTC, plus days and seconds.
stamp :: Word32 -> Word32 -> Word32
stamp days secs = 1296691200 + days * 86400 + secs

-- | A world of the coinbases alone, whose outputs are the bank.
newWorld :: Bed 'BtcRegTest -> IO World
newWorld bed = do
  start <- coins bed
  bank <- newIORef [Coin u.outpoint u.value.get | u <- start]
  stock <- newIORef Map.empty
  tags <- newIORef Map.empty
  blocks <- newIORef Map.empty
  return World {bed, bank, stock, tags, blocks}

-- | The made-up chain and pool.
--
-- * KA: a key with external addresses 0, 1, 2, 5, 6, 9 and change addresses
--   0, 1 used, a sent and a moved transaction, and in the pool an unused
--   address (3) and a change address (4) of the key, a transaction that
--   spends the first.
-- * KB: a key with 72 used addresses on each chain (36 transactions that pay
--   four each), then more, so that a request pages past the first 64
--   addresses of a chain.
-- * KC: a key that nothing pays.
-- * KD: the key whose address 32, the last of its gap, the pool pays.
-- * KD2: the key whose address 33, the first past the gap, the pool pays.
-- * KE: the key that has a confirmed output at 50, past the gap.
-- * KF: the key that has one at 33, and the pool pays an address in its gap.
-- * KG: a key of SegWit addresses.
-- * L1 to L9, L30: addresses of no key; L30 is the one that the wallets
--   pay to.
--
-- One transaction in a block and one in the pool touch many of them.
buildWorld :: Bed 'BtcRegTest -> IO World
buildWorld bed = do
  w <- newWorld bed
  let pay ins outs = mkTx w ins outs
      payTag name ins outs = pay ins outs >>= tag w name
  -- 4 February 2011
  ka1 <- payTag "ka1" ["bank"] [(E "KA" 0, 1000000), (E "KA" 1, 2000000), (L 1, 500000)]
  ka2 <- pay ["bank"] [(E "KA" 2, 300000), (E "KA" 5, 400000), (C "KA" 0, 700000)]
  l9 <- pay ["bank"] [(L 9, 800000), (L 30, 1000)]
  mineAt w (stamp 1 3600) [ka1, ka2, l9]
  ka3 <- payTag "ka3" ["bank"] [(E "KA" 9, 100000), (C "KA" 1, 200000), (E "KA" 1, 3000), (L 30, 5000)]
  -- a sent transaction (to an address of no wallet, with change to the key)
  sent1 <- payTag "sent1" ["KA.e0"] [(L 30, 400000), (C "KA" 0, 500000)]
  -- a transaction among the addresses of the key alone
  moved1 <- payTag "moved1" ["KA.e2"] [(E "KA" 6, 299000)]
  mineAt w (stamp 1 72000) [ka3, sent1, moved1]
  -- KB: 36 transactions in six blocks, each paying addresses 2i and 2i+1 of
  -- both chains
  let kbTimes = [(2, 3600), (3, 7200), (3, 50000), (5, 3600), (6, 3600), (8, 3600)]
  forM_ (zip [0 :: Word32 ..] kbTimes) $ \(b, (day, secs)) -> do
    txs <- forM [6 * b .. 6 * b + 5] $ \i -> do
      let name = if i == 0 then "kb0" else if i == 17 then "kbmid" else "kb" <> tshow i
          outs = [(d, 50000) | d <- [E "KB" (2 * i), E "KB" (2 * i + 1), C "KB" (2 * i), C "KB" (2 * i + 1)]]
      payTag name ["bank"] outs
    mineAt w (stamp day secs) txs
  -- 12 February 2011: more of KB and the keys of the gaps
  kbs1 <- pay ["bank"] [(E "KB" 3, 20000), (E "KB" 40, 30000), (C "KB" 40, 40000)]
  kbs2 <- pay ["KB.e5"] [(L 30, 10000)]
  kd <- pay ["bank"] [(E "KD" 0, 1000000)]
  kd2 <- pay ["bank"] [(E "KD2" 0, 1000000)]
  ke1 <- pay ["bank"] [(E "KE" 0, 1000000)]
  ke2 <- pay ["bank"] [(E "KE" 50, 600000)]
  kf1 <- pay ["bank"] [(E "KF" 0, 1000000)]
  kf2 <- pay ["bank"] [(E "KF" 33, 600000)]
  kg <- pay ["bank"] [(E "KG" 0, 100000), (C "KG" 0, 50000), (E "KG" 1, 25000)]
  mineAt w (stamp 9 3600) [kbs1, kbs2, kd, kd2, ke1, ke2, kf1, kf2, kg]
  -- one transaction that touches many addresses of the wallets
  big1 <-
    payTag
      "big1"
      ["KA.e5", "KA.c0", "KB.e0", "L1"]
      [ (E "KA" 4, 100000),
        (C "KA" 2, 100000),
        (E "KA" 7, 50000),
        (E "KB" 3, 100000),
        (C "KB" 5, 100000),
        (L 5, 100000),
        (L 30, 100000)
      ]
  mineAt w (stamp 10 3600) [big1]
  -- an address of no wallet spends
  l9s <- pay ["L9"] [(L 30, 500000)]
  mineAt w (stamp 11 3600) [l9s]
  -- the pool: first seen at fixed times, two at the same time
  let t0 = 1900000000
  p1 <- payTag "p1" ["bank"] [(E "KA" 3, 10000), (C "KA" 4, 10000), (L 2, 10000)]
  p2 <- pay ["bank"] [(E "KD" 32, 200000)]
  p3 <- pay ["bank"] [(E "KD2" 33, 100000)]
  p4 <- pay ["bank"] [(E "KF" 1, 100000)]
  p5 <- payTag "p5" ["KA.e3"] [(E "KA" 8, 5000), (L 30, 3000)]
  p6 <-
    payTag
      "p6"
      ["KB.e1", "KB.c1", "KA.e9", "KA.c1"]
      [ (C "KA" 5, 10000),
        (E "KA" 11, 10000),
        (C "KB" 6, 10000),
        (E "KB" 7, 10000),
        (L 2, 10000),
        (L 5, 10000),
        (E "KD" 5, 10000),
        (L 30, 10000)
      ]
  p7 <- payTag "p7" ["KB.c0"] [(L 30, 5000), (C "KB" 7, 5000)]
  forM_ [(t0, p1), (t0, p2), (t0 + 5, p3), (t0 + 7, p4), (t0 + 10, p5), (t0 + 20, p6), (t0 + 20, p7)] $ \(t, tx) ->
    offerAt bed t tx
  settle bed
  return w

--------------------------------------------------------------------------------
-- The requests
--------------------------------------------------------------------------------

-- | Fill the names between braces: keys, addresses, transaction ids, blocks
-- and times. @{time.5+1}@ is a second after the time of block 5.
expand :: World -> Text -> IO Text
expand w t = case T.breakOn "{" t of
  (front, rest)
    | T.null rest -> return front
    | otherwise -> do
        let (name, tailText) = T.breakOn "}" (T.drop 1 rest)
        v <- resolve w name
        ((front <> v) <>) <$> expand w (T.drop 1 tailText)

resolve :: World -> Text -> IO Text
resolve w name
  | name == "noTx" = return (T.replicate 64 "ab")
  | name == "unknownTx" = return (T.replicate 32 "ab")
  | Just k <- T.stripPrefix "tx." name =
      readIORef w.tags >>= maybe (fail ("No transaction " <> T.unpack k)) (return . txHashToHex) . Map.lookup k
  | Just k <- T.stripPrefix "block." name = at k (\(h, _) -> blockHashToHex h)
  | Just k <- T.stripPrefix "time." name = do
      let (n, plus) = T.break (`elem` ("+-" :: String)) k
          shift = if T.null plus then Just 0 else readMaybe (T.unpack (T.dropWhile (== '+') plus)) :: Maybe Int64
      d <- maybe (fail ("No shift in " <> T.unpack name)) return shift
      at n (\(_, s) -> tshow (fromIntegral s + d))
  | Just x <- Map.lookup name keyTable = return (xPubExport w.bed.net x.key)
  | otherwise = do
      dest <- maybe (fail ("No name " <> T.unpack name)) return (parseDest name)
      a <- addressOf w.bed dest
      return (addrToText a)
  where
    at k f = do
      n <- maybe (fail ("No number in " <> T.unpack name)) return (readMaybe (T.unpack k))
      readIORef w.blocks >>= maybe (fail ("No block " <> T.unpack k)) (return . f) . Map.lookup n

parseDest :: Text -> Maybe Dest
parseDest name = case T.breakOn "." name of
  (k, rest)
    | Just n <- T.stripPrefix ".e" rest >>= num -> Just (E k n)
    | Just n <- T.stripPrefix ".c" rest >>= num -> Just (C k n)
  _ -> T.stripPrefix "L" name >>= num >>= Just . L
  where
    num = readMaybe . T.unpack

-- | A path with parameters, which are added to those it has.
withParams :: Text -> Text -> Text
withParams base ps
  | T.null ps = base
  | "?" `T.isInfixOf` base = base <> "&" <> ps
  | otherwise = base <> "?" <> ps

-- | The pages of a list of transactions of the native API, from every kind
-- of start: a transaction id of the chain, one of the pool and one that no
-- transaction has, a block hash, a height, and a time; the limit at 0 and at
-- its largest, and offsets.
pagesOf :: Text -> Text -> Text -> Word32 -> [Text]
pagesOf base conf pool blk =
  [ withParams base q
  | q <-
      [ "",
        "limit=1",
        "limit=0",
        "limit=200000",
        "limit=200001",
        "offset=1",
        "offset=2&limit=1",
        "offset=50000",
        "offset=50001",
        "height=" <> conf,
        "height=" <> conf <> "&limit=1",
        "height=" <> conf <> "&offset=1&limit=1",
        "height=" <> pool,
        "height={noTx}",
        "height={block." <> b <> "}",
        "height={block." <> b <> "}&limit=2",
        "height=" <> b,
        "height=" <> b <> "&limit=1&offset=1",
        "height={time." <> b <> "}",
        "height={time." <> b <> "+1}",
        "height={time." <> b <> "-1}",
        "height=0",
        "height=1230768000",
        "height=1230768001",
        "height=99"
      ]
  ]
  where
    b = tshow blk

-- | The pages of a list of full transactions.
fullPagesOf :: Text -> Text -> [Text]
fullPagesOf base conf =
  [ withParams base q
  | q <-
      [ "",
        "limit=1",
        "limit=0",
        "limit=5000",
        "limit=5001",
        "offset=1&limit=1",
        "offset=50001",
        "height=" <> conf <> "&limit=2",
        "height={noTx}"
      ]
  ]

-- | The pages of a list of unspent outputs.
unspentPagesOf :: Text -> [Text]
unspentPagesOf base =
  [ withParams base q
  | q <-
      [ "",
        "limit=1",
        "limit=0",
        "limit=200000",
        "limit=200001",
        "offset=1&limit=1",
        "offset=50001",
        "height=99",
        "height={noTx}"
      ]
  ]

-- | Every request, as a template: the names between braces are filled in
-- before the request is made ('expand').
requests :: [Text]
requests =
  concat
    [ multiAddr,
      rawAddr,
      unspent,
      exportHistory,
      addressTransactions,
      addressesTransactions,
      addressFull,
      addressBalance,
      addressBalances,
      addressUnspent,
      addressesUnspent,
      xpubSummary,
      xpubBalances,
      xpubTransactions,
      xpubFull,
      xpubUnspent,
      manyBalances,
      manyTransactions
    ]

multiAddr :: [Text]
multiAddr =
  map
    ("/blockchain/multiaddr?" <>)
    $ [ -- keys
        "active={KA}",
        "active={KA}&n=0",
        "active={KA}&n=1",
        "active={KA}&n=2&offset=1",
        "active={KA}&n=3&offset=3",
        "active={KA}&n=5000",
        "active={KA}&n=5001",
        "active={KA}&offset=4",
        "active={KA}&offset=100",
        "active={KA}&n=3&offset=50000",
        "active={KA}&n=3&offset=50001",
        "active={KC}",
        "active={KB}&n=3",
        "active={KB}&n=3&offset=1",
        "active={KB}&n=3&offset=20",
        "active={KB}&n=3&offset=40",
        "active={KB}&n=3&offset=43",
        "active={KB}&n=3&offset=44",
        "active={KB}&n=3&offset=100",
        "active={KB}&n=0",
        "active={KD}",
        "active={KD2}",
        "active={KE}",
        "active={KF}",
        "active={KA}|{KB}&n=4",
        "active={KA}|{KB}|{KC}|{KD}&n=4&offset=2",
        -- loose addresses
        "active={L1}",
        "active={L2}",
        "active={L3}",
        "active={L1}|{L2}|{L3}",
        "active={L9}|{L30}",
        "active={KA.e1}",
        "active={KA.e3}",
        "active={KD.e32}",
        "active={KD2.e33}",
        "active={KE.e50}",
        "active={KF.e33}",
        "active={KB.e3}&n=3",
        -- an address both loose and in a key
        "active={KA}|{KA.e1}",
        "active={KA}|{KA.e3}&n=4",
        "active={KB}|{KB.e3}&n=3",
        "active={KA}|{KA.e1}&n=3&offset=2",
        "active={KE}|{KE.e50}",
        "active={KD}|{KD.e32}",
        "active={KD2}|{KD2.e33}",
        "active={KF}|{KF.e33}",
        -- active against onlyShow
        "active={KA}&onlyShow={KA.e1}",
        "active={KA}&onlyShow={KA}&n=3",
        "active={KA}|{L1}&onlyShow={L1}",
        "active={KA}|{L1}&onlyShow={KA}",
        "active={KA}|{KB}&onlyShow={KA}&n=4",
        "active={KA}|{KB}&onlyShow={KB}&n=3&offset=40",
        "active={KA}|{KB}|{L1}&onlyShow={KB}|{L1}&n=4",
        "active={KA}|{KB}&onlyShow={KA}&filter=1&n=3",
        "active={KA}|{KB}&onlyShow={KA}&filter=2&n=3",
        "active={KA}|{KB}&onlyShow={KB}&filter=3&n=3",
        "active={KB}&onlyShow={KB.e3}&n=3",
        "active={KA}&onlyShow={KB}",
        "active={KA}&onlyShow={KC}",
        "active={KA}&onlyShow={L3}",
        "active={KA}|{L2}&onlyShow={L2}",
        -- the other kinds of active
        "activeBech32={KG}",
        "activeBech32={KG.e0}",
        "active={KA}&activeBech32={KG}",
        "activeP2SH={KA}",
        "active={KG}",
        "active={KA}|{KB}&activeBech32={KG}&onlyShow={KG}",
        -- the flags
        "active={KA}&n=3&noCompact=true",
        "active={KA}&n=3&noCompact=1",
        "active={KA}&n=3&no_compact=true",
        "active={KA}&n=3&cashaddr=true",
        "active={KA}&n=3&txidindex=true",
        "active={KA}&n=3&currency=USD",
        "active={KA}&n=3&format=json",
        -- refused
        "",
        "active=notanaddress",
        "active={KA}&n=-1",
        "active={KA}&n=abc",
        "active={KA}&offset=-1",
        "active={KA}&filter=9"
      ]
      -- every filter, with and without an offset
      <> concat
        [ [ "active={KA}&n=4&filter=" <> f,
            "active={KA}&n=2&offset=1&filter=" <> f,
            "active={KB}&n=3&filter=" <> f,
            "active={KA}|{L1}|{L30}&n=3&filter=" <> f
          ]
        | f <- ["0", "1", "2", "3", "4", "5", "6", "7"]
        ]

rawAddr :: [Text]
rawAddr =
  map
    ("/blockchain/rawaddr/" <>)
    [ "{KA}",
      "{KA}?derive=legacy",
      "{KA}?derive=segwit",
      "{KA}?limit=3",
      "{KA}?limit=0",
      "{KA}?limit=3&offset=2",
      "{KA}?limit=5000",
      "{KA}?limit=5001",
      "{KA}?limit=2&offset=50000",
      "{KA}?limit=2&offset=50001",
      "{KA}?limit=3&txidindex=true",
      "{KB}?limit=3",
      "{KB}?limit=3&offset=1",
      "{KB}?limit=3&offset=40",
      "{KB}?limit=3&offset=43",
      "{KB}?limit=3&offset=44",
      "{KB}?limit=3&offset=100",
      "{KB}?limit=0",
      "{KC}",
      "{KD}",
      "{KD2}",
      "{KE}",
      "{KF}",
      "{KG}?derive=segwit&limit=3",
      "{KG}",
      "{KG.e0}",
      "{L1}",
      "{L2}",
      "{L3}",
      "{L1}?limit=1&offset=1",
      "{L30}?limit=3",
      "{L30}?limit=3&offset=2",
      "{KA.e1}",
      "{KA.e1}?limit=2&offset=1",
      "{KA.e3}",
      "{KD.e32}",
      "{KD2.e33}",
      "{KE.e50}",
      "{KF.e33}",
      "{KB.e3}?limit=3",
      "notanaddress"
    ]

unspent :: [Text]
unspent =
  map
    ("/blockchain/unspent?" <>)
    [ "active={KA}",
      "active={KA}&limit=0",
      "active={KA}&limit=1",
      "active={KA}&limit=3",
      "active={KA}&limit=250",
      "active={KA}&limit=1000",
      "active={KA}&limit=1001",
      "active={KA}&confirmations=1",
      "active={KA}&confirmations=2",
      "active={KA}&confirmations=3",
      "active={KA}&confirmations=5",
      "active={KA}&confirmations=8",
      "active={KA}&confirmations=20",
      "active={KA}&confirmations=3&limit=2",
      "active={KA}&txidindex=true&limit=3",
      "active={KB}&limit=3",
      "active={KB}&limit=70",
      "active={KB}&limit=3&confirmations=2",
      "active={KC}",
      "active={KD}",
      "active={KD2}",
      "active={KE}",
      "active={KF}",
      "active={KG}&limit=3",
      "activeBech32={KG}",
      "active={L1}|{L2}",
      "active={L2}",
      "active={L2}&confirmations=1",
      "active={L3}",
      "active={L30}&limit=2",
      "active={KA}|{KA.e1}",
      "active={KA}|{KA.e3}",
      "active={KA}|{KB}&limit=5",
      "active={KE}|{KE.e50}",
      "active={KE.e50}",
      "active={KF.e33}",
      "active={KD.e32}",
      "active={KD2.e33}",
      "active={KA}&limit=-1",
      ""
    ]

exportHistory :: [Text]
exportHistory =
  map
    ("/blockchain/export-history?" <>)
    [ "active={KA}&start=04-02-2011&end=15-02-2011",
      "active={KA}&start=04-02-2011&end=04-02-2011",
      "active={KA}&start=05-02-2011&end=06-02-2011",
      "active={KA}&start=15-02-2011&end=01-02-2011",
      "active={KA}&start=04-02-2011",
      "active={KA}&start=04-02-2011&end=15-02-2011&currency=USD",
      "active={KB}&start=05-02-2011&end=12-02-2011",
      "active={KC}&start=04-02-2011&end=15-02-2011",
      "active={L1}|{L2}&start=04-02-2011&end=15-02-2011",
      "active={KA}|{L1}&start=04-02-2011&end=15-02-2011",
      "active={KA}|{KA.e1}&start=04-02-2011&end=05-02-2011",
      "active={KD}&start=04-02-2011&end=15-02-2011",
      "active={KG}&start=04-02-2011&end=15-02-2011",
      "active={KA}&start=xx&end=15-02-2011"
    ]

addressTransactions :: [Text]
addressTransactions =
  pagesOf "/address/{KA.e1}/transactions" "{tx.ka3}" "{tx.p1}" 5
    <> pagesOf "/address/{L2}/transactions" "{tx.p1}" "{tx.p1}" 5
    <> [ "/address/{L3}/transactions",
         "/address/{L1}/transactions",
         "/address/{L30}/transactions?limit=3",
         "/address/{KD.e32}/transactions",
         "/address/{KD2.e33}/transactions",
         "/address/{KE.e50}/transactions",
         "/address/{KA.e1}/transactions?limit=notanumber",
         "/address/notanaddress/transactions"
       ]

addressesTransactions :: [Text]
addressesTransactions =
  pagesOf "/address/transactions?addresses={KA.e1},{L1},{L2}" "{tx.ka3}" "{tx.p1}" 5
    <> [ "/address/transactions?addresses={L3}",
         "/address/transactions?addresses={KA.e1},{KA.e1}",
         "/address/transactions?addresses={KA.e0},{KA.e1},{KA.e2},{KA.e5},{KA.e9},{KB.e3},{L1},{L30}&limit=4",
         "/address/transactions?addresses={KD.e32},{KD2.e33},{KE.e50},{KF.e33}",
         "/address/transactions?addresses=notanaddress",
         "/address/transactions"
       ]

addressFull :: [Text]
addressFull =
  fullPagesOf "/address/{KA.e1}/transactions/full" "{tx.ka3}"
    <> fullPagesOf "/address/transactions/full?addresses={KA.e1},{L1},{L2}" "{tx.ka3}"
    <> [ "/address/{L2}/transactions/full",
         "/address/{L3}/transactions/full",
         "/address/{KD.e32}/transactions/full",
         "/address/transactions/full?addresses={KE.e50},{KF.e33},{KD2.e33}",
         "/address/transactions/full"
       ]

addressBalance :: [Text]
addressBalance =
  [ "/address/{KA.e1}/balance",
    "/address/{L1}/balance",
    "/address/{L2}/balance",
    "/address/{L3}/balance",
    "/address/{L30}/balance",
    "/address/{KD.e32}/balance",
    "/address/{KD2.e33}/balance",
    "/address/{KE.e50}/balance",
    "/address/{KG.e0}/balance",
    "/address/notanaddress/balance"
  ]

addressBalances :: [Text]
addressBalances =
  [ "/address/balances?addresses={KA.e1}",
    "/address/balances?addresses={KA.e1},{L1},{L2},{L3},{L30}",
    "/address/balances?addresses={L3},{L2},{L1}",
    "/address/balances?addresses={KA.e1},{KA.e1}",
    "/address/balances?addresses={KD.e32},{KD2.e33},{KE.e50},{KF.e33},{KG.e0}",
    "/address/balances?addresses={KA.e1},notanaddress",
    "/address/balances?addresses=",
    "/address/balances"
  ]

addressUnspent :: [Text]
addressUnspent =
  unspentPagesOf "/address/{KA.e1}/unspent"
    <> unspentPagesOf "/address/{L2}/unspent"
    <> [ "/address/{L3}/unspent",
         "/address/{L1}/unspent",
         "/address/{L30}/unspent?limit=2",
         "/address/{KD.e32}/unspent",
         "/address/{KE.e50}/unspent",
         "/address/{KA.e1}/unspent?height={tx.ka3}",
         "/address/{KA.e1}/unspent?height={block.5}",
         "/address/{KA.e1}/unspent?height={time.5}",
         "/address/notanaddress/unspent"
       ]

addressesUnspent :: [Text]
addressesUnspent =
  unspentPagesOf "/address/unspent?addresses={KA.e1},{L1},{L2}"
    <> [ "/address/unspent?addresses={L3}",
         "/address/unspent?addresses={KA.e1},{KA.e1}",
         "/address/unspent?addresses={KA.e0},{KA.e1},{KA.e2},{KA.e5},{KA.e9},{KB.e3},{L1},{L30}&limit=4",
         "/address/unspent?addresses={KD.e32},{KD2.e33},{KE.e50},{KF.e33}",
         "/address/unspent?addresses={KA.e1},{L1},{L2}&height={time.5}",
         "/address/unspent",
         "/address/unspent?addresses=notanaddress"
       ]

xpubSummary :: [Text]
xpubSummary =
  [ "/xpub/{KA}",
    "/xpub/{KA}?derive=legacy",
    "/xpub/{KA}?derive=segwit",
    "/xpub/{KB}",
    "/xpub/{KC}",
    "/xpub/{KD}",
    "/xpub/{KD2}",
    "/xpub/{KE}",
    "/xpub/{KF}",
    "/xpub/{KG}",
    "/xpub/{KG}?derive=segwit",
    "/xpub/notakey"
  ]

xpubBalances :: [Text]
xpubBalances =
  [ "/xpub/{KA}/balances",
    "/xpub/{KA}/balances?derive=segwit",
    "/xpub/{KB}/balances",
    "/xpub/{KC}/balances",
    "/xpub/{KD}/balances",
    "/xpub/{KD2}/balances",
    "/xpub/{KE}/balances",
    "/xpub/{KF}/balances",
    "/xpub/{KG}/balances?derive=segwit",
    "/xpub/{KG}/balances"
  ]

xpubTransactions :: [Text]
xpubTransactions =
  pagesOf "/xpub/{KA}/transactions" "{tx.ka3}" "{tx.p5}" 5
    <> pagesOf "/xpub/{KB}/transactions" "{tx.kbmid}" "{tx.p6}" 8
    <> [ "/xpub/{KB}/transactions?offset=40",
         "/xpub/{KB}/transactions?offset=43&limit=2",
         "/xpub/{KB}/transactions?offset=44",
         "/xpub/{KB}/transactions?offset=60&limit=5",
         "/xpub/{KB}/transactions?height={tx.kb0}",
         "/xpub/{KB}/transactions?height={tx.big1}&limit=3",
         "/xpub/{KB}/transactions?height={tx.p7}&limit=3",
         "/xpub/{KC}/transactions",
         "/xpub/{KD}/transactions",
         "/xpub/{KD2}/transactions",
         "/xpub/{KE}/transactions",
         "/xpub/{KF}/transactions",
         "/xpub/{KG}/transactions",
         "/xpub/{KG}/transactions?derive=segwit",
         "/xpub/{KA}/transactions?derive=segwit",
         "/xpub/notakey/transactions"
       ]

xpubFull :: [Text]
xpubFull =
  fullPagesOf "/xpub/{KA}/transactions/full" "{tx.ka3}"
    <> [ "/xpub/{KB}/transactions/full?limit=2",
         "/xpub/{KB}/transactions/full?limit=3&offset=40",
         "/xpub/{KB}/transactions/full?limit=3&offset=43",
         "/xpub/{KB}/transactions/full?limit=2&height={tx.kbmid}",
         "/xpub/{KB}/transactions/full?limit=2&height={tx.p6}",
         "/xpub/{KB}/transactions/full?limit=2&height={noTx}",
         "/xpub/{KB}/transactions/full?limit=2&offset=50001",
         "/xpub/{KC}/transactions/full",
         "/xpub/{KD}/transactions/full",
         "/xpub/{KD2}/transactions/full",
         "/xpub/{KE}/transactions/full",
         "/xpub/{KF}/transactions/full",
         "/xpub/{KG}/transactions/full?derive=segwit"
       ]

xpubUnspent :: [Text]
xpubUnspent =
  unspentPagesOf "/xpub/{KA}/unspent"
    <> [ "/xpub/{KA}/unspent?derive=segwit",
         "/xpub/{KB}/unspent?limit=3",
         "/xpub/{KB}/unspent?limit=3&offset=60",
         "/xpub/{KB}/unspent?limit=3&offset=140",
         "/xpub/{KB}/unspent?limit=70",
         "/xpub/{KB}/unspent?height={tx.kbmid}&limit=3",
         "/xpub/{KC}/unspent",
         "/xpub/{KD}/unspent",
         "/xpub/{KD2}/unspent",
         "/xpub/{KE}/unspent",
         "/xpub/{KF}/unspent",
         "/xpub/{KG}/unspent?derive=segwit",
         "/xpub/{KG}/unspent"
       ]

-- | More addresses than are read on one core ('Haskoin.Store.Cores.shared'),
-- with one that was never used and one that comes twice.
manyBalances :: [Text]
manyBalances = ["/address/balances?addresses=" <> T.intercalate "," names]
  where
    names =
      ["{KB.e" <> tshow i <> "}" | i <- [71, 70 .. 36 :: Int]]
        <> ["{L3}", "{KB.c0}", "{L2}"]
        <> ["{KB.e" <> tshow i <> "}" | i <- [0 .. 40 :: Int]]

-- | Transactions by their ids: more than are read on one core, of the chain
-- and of the pool, one spent in a block, one spent in the pool, one that
-- does not exist and one that comes twice; and lists of a few and of none.
manyTransactions :: [Text]
manyTransactions =
  [ base <> "?txids=" <> T.intercalate "," names
  | base <- ["/transactions", "/transactions/raw"],
    names <- [many, ["{tx.ka1}"], ["{tx.p5}"], ["{tx.p6}", "{unknownTx}", "{tx.kb0}"], ["{unknownTx}"]]
  ]
    <> ["/transactions?txids=notanid", "/transactions", "/transactions/raw"]
  where
    many =
      [kb i | i <- [35, 34 .. 18]]
        <> ["{tx.p6}", "{unknownTx}", "{tx.ka1}"]
        <> [kb i | i <- [16, 15 .. 0]]
        <> ["{tx." <> t <> "}" | t <- ["p5", "kb0", "p7", "p1", "big1", "sent1", "moved1", "ka3", "kbmid", "p5"]]
    kb i = "{tx.kb" <> tshow (i :: Int) <> "}"

--------------------------------------------------------------------------------
-- The answers
--------------------------------------------------------------------------------

-- | The requests whose heads are stored: lists, long and short, asked for
-- with each coding that a client may read, and by @HEAD@.
headRequests :: [(ByteString, ByteString, Text)]
headRequests =
  [ (method, coding, path)
  | path <- manyBalances <> manyTransactions <> ["/address/balances?addresses={L3}", noneOfMany],
    (method, coding) <- [("GET", ""), ("GET", "gzip"), ("GET", "zstd"), ("HEAD", ""), ("HEAD", "gzip")]
  ]
  where
    -- many ids and an answer too short to be compressed
    noneOfMany = "/transactions?txids=" <> T.intercalate "," [T.replicate 32 ("a" <> tshow i) | i <- [0 .. 7 :: Int]]

-- | The head of an answer in a line, after the request: its status and its
-- headers in their order, without the date.
headLine :: World -> Server -> (ByteString, ByteString, Text) -> IO Text
headLine w server (method, coding, template) = do
  path <- expand w template
  req <- requestOf server path
  let asked = req {HTTP.method = method, HTTP.requestHeaders = [("Accept-Encoding", coding)]}
  r <- HTTP.httpNoBody asked server.manager
  return . T.intercalate "\t" $
    [T.decodeUtf8Lenient method, T.decodeUtf8Lenient coding, template, tshow (HTTP.statusCode (HTTP.responseStatus r))]
      <> [tshow k <> ": " <> shown k (T.decodeUtf8Lenient v) | (k, v) <- HTTP.responseHeaders r, k /= "Date"]
  where
    -- the version of Warp is that of the build, not of the answer
    shown k v = if k == "Server" then T.takeWhile (/= '/') v else v

-- | What a request got.
data Answer = Answer
  { template :: !Text,
    path :: !Text,
    status :: !Int,
    -- | the coding that the server gave the body, if any
    encoding :: !Text,
    body :: !BL.ByteString
  }

-- | Ask the server and keep the answer as it came: the status and the body
-- byte for byte. A body that the server compressed (the export of history
-- is, whatever the request offers) is kept after decompression, so that
-- the stored answer does not depend on the compressor; the coding goes
-- beside it in the index.
ask :: Server -> Text -> IO (Int, Text, BL.ByteString)
ask server path = do
  req <- requestOf server path
  r <- HTTP.httpLbs req server.manager
  let status = HTTP.statusCode (HTTP.responseStatus r)
  return $ case lookup "Content-Encoding" (HTTP.responseHeaders r) of
    Nothing -> (status, "", HTTP.responseBody r)
    Just "gzip" -> (status, "gzip", GZip.decompress (HTTP.responseBody r))
    Just other -> (status, T.decodeUtf8Lenient other, HTTP.responseBody r)

-- | A request with no headers of its own, whose answer is kept as it comes.
requestOf :: Server -> Text -> IO HTTP.Request
requestOf server path = do
  req <- HTTP.parseRequest (server.url <> T.unpack (T.replace "|" "%7C" path))
  return req {HTTP.requestHeaders = [], HTTP.decompress = const False, HTTP.checkResponse = \_ _ -> return ()}

-- | The line of the index that a request has.
indexLine :: Int -> Answer -> Text
indexLine i a = T.intercalate "\t" [number i, tshow a.status, a.encoding, a.template, a.path]

number :: Int -> Text
number i = T.justifyRight 4 '0' (tshow i)

bodyFile :: Int -> FilePath
bodyFile i = answersDir <> "/" <> T.unpack (number i) <> ".json"

indexFile :: FilePath
indexFile = answersDir <> "/index.txt"

headsFile :: FilePath
headsFile = answersDir <> "/heads.txt"

answersTest :: Bed 'BtcRegTest -> IO ()
answersTest bed = do
  w <- buildWorld bed
  write <- isJust <$> lookupEnv writeVariable
  (answers, heads) <- withBedWeb bed $ \server -> do
    answers <- forM requests $ \template -> do
      path <- expand w template
      (status, encoding, body) <- ask server path
      return Answer {template, path, status, encoding, body}
    (answers,) <$> mapM (headLine w server) headRequests
  let numbered = zip [1 :: Int ..] answers
  if write
    then do
      present <- doesDirectoryExist answersDir
      when present (removePathForcibly answersDir)
      createDirectoryIfMissing True answersDir
      B.writeFile indexFile (T.encodeUtf8 (T.unlines [indexLine i a | (i, a) <- numbered]))
      B.writeFile headsFile (T.encodeUtf8 (T.unlines heads))
      forM_ numbered $ \(i, a) -> BL.writeFile (bodyFile i) a.body
    else do
      T.lines . T.decodeUtf8Lenient <$> B.readFile headsFile `shouldReturn` heads
      stored <- readStored
      failures <- concat <$> mapM (compareOne stored) numbered
      files <-
        sort . map (takeWhile (/= '.')) . filter (`notElem` ["index.txt", "heads.txt"]) <$> listDirectory answersDir
      let wanted = sort (map (T.unpack . number . fst) numbered)
          extra =
            ["a stored answer that no request makes: " <> T.pack f | f <- files \\ wanted]
              <> ["a stored line of the index that no request makes: " <> k | k <- Map.keys stored, notWanted wanted k]
      unless (null (failures <> extra)) $
        expectationFailure . T.unpack . T.unlines $
          [ "The answers differ from the stored ones ("
              <> tshow (length failures + length extra)
              <> " of "
              <> tshow (length numbered)
              <> " requests). Write them again with "
              <> T.pack writeVariable
              <> "=1 if the change is meant."
          ]
            <> take 30 (failures <> extra)
  where
    notWanted wanted k = T.unpack k `notElem` wanted
    readStored = do
      index <- T.lines . T.decodeUtf8Lenient <$> B.readFile indexFile
      return (Map.fromList [(T.takeWhile (/= '\t') l, l) | l <- index])
    compareOne stored (i, a) = do
      let name = number i <> " " <> a.template
      case Map.lookup (number i) stored of
        Nothing -> return [name <> ": no stored answer"]
        Just l
          | l /= indexLine i a ->
              return [name <> ": the request, its status or its coding differs from the stored line: " <> l]
          | otherwise -> do
              found <- doesFileExist (bodyFile i)
              if not found
                then return [name <> ": the stored body is missing"]
                else do
                  old <- BL.readFile (bodyFile i)
                  return [name <> ": the body differs, " <> describeDiff old a.body | old /= a.body]

-- | The bytes that the web server allocates to answer with one transaction,
-- plain and with each coding. A body in hand is compressed in room of about
-- its own length, and a stream in room for a stream of any length, 132 kB
-- with zstd ("Warpy.Compression"): 64 KiB is between the two.
compressionTest :: Bed 'BtcRegTest -> IO ()
compressionTest bed = do
  w <- newWorld bed
  tx <- mkTx w ["bank"] [(L i, 10000) | i <- [0 .. 3]]
  mineAt w (stamp 1 3600) [tx]
  withBedConfig bed $ \config -> serveWeb config $ \_ app -> do
    let allocated coding = allocatedBy app coding ["transactions"] [tx]
    -- the first answers fill what the store keeps
    forM_ ["", "gzip", "zstd"] allocated
    plain <- allocated ""
    forM_ ["gzip", "zstd"] $ \coding -> do
      compressed <- allocated coding
      (coding, compressed - plain) `shouldSatisfy` ((< 65536) . snd)

-- | The bytes that the web server allocates for the answer with a coding to
-- a path about some transactions, the mean of a few answers. It is the count
-- of the thread that answers, this one or a new one, whose counter begins at
-- zero too.
allocatedBy :: Application -> ByteString -> [Text] -> [Tx 'BtcRegTest] -> IO Int
allocatedBy app coding path txs = do
  total <- newIORef (0 :: Int)
  forM_ [1 .. answers] $ \_ -> do
    setAllocationCounter 0
    app request $ \response -> do
      sent <- drained response
      left <- getAllocationCounter
      modifyIORef' total (subtract (fromIntegral left))
      return sent
  (`div` answers) <$> readIORef total
  where
    answers = 20
    txids = T.encodeUtf8 (T.intercalate "," (map (txHashToHex . txHash) txs))
    request =
      defaultRequest
        { rawPathInfo = T.encodeUtf8 (T.concat (map ("/" <>) path)),
          pathInfo = path,
          rawQueryString = if null txs then "" else "?txids=" <> txids,
          queryString = [("txids", Just txids) | not (null txs)],
          requestHeaders = [("Accept-Encoding", coding)]
        }
    drained response = do
      let (status, headers, withBody) = responseToStream response
      status `shouldBe` HTTP.status200
      fromMaybe "" (lookup "Content-Encoding" headers) `shouldBe` coding
      withBody $ \body -> body (void . evaluate . BL.length . toLazyByteString) (return ())
      return ResponseReceived

-- | Which thread answers a request: the one that asks, as the thread of a
-- connection does, or another. One that computes for long would keep the
-- other connections of its core waiting. Transactions can be large, so a
-- list of them that is worth sharing between cores is long.
threadsTest :: Bed 'BtcRegTest -> IO ()
threadsTest bed = do
  w <- newWorld bed
  tx <- mkTx w ["bank"] [(L i, 10000) | i <- [0 .. 3]]
  mineAt w (stamp 1 3600) [tx]
  address <- addrToText <$> addressOf bed (L 0)
  withBedConfig bed $ \config -> serveWeb config {limits = config.limits {maxRequests = 32}} $ \_ app -> do
    let txid = txHashToHex (txHash tx)
        naming key n item = [(key, T.encodeUtf8 (T.intercalate "," (replicate n item)))]
        here (path, query) = do
          sentBy <- newIORef Nothing
          _ <- app (asking path query) $ \response -> do
            responseStatus response `shouldBe` HTTP.status200
            myThreadId >>= writeIORef sentBy . Just
            return ResponseReceived
          (==) <$> readIORef sentBy <*> (Just <$> myThreadId)
        asking path query =
          defaultRequest
            { rawPathInfo = T.encodeUtf8 (T.intercalate "/" ("" : path)),
              pathInfo = path,
              rawQueryString = renderSimpleQuery True query,
              queryString = simpleQueryToQuery query
            }
        lists txs addresses =
          [ (["transactions"], naming "txids" txs txid),
            (["transactions", "raw"], naming "txids" txs txid),
            (["address", "transactions"], naming "addresses" addresses address),
            (["address", "balances"], naming "addresses" addresses address),
            (["address", "unspent"], naming "addresses" addresses address)
          ]
        ofAddress = [(["address", address, "transactions"], []), (["address", address, "unspent"], [])]
        single = [(["dbstats"], []), (["transaction", txid], []), (["address", address, "balance"], [])]
    forM_ (single <> ofAddress <> lists 1 1 <> lists (fewestShared - 1) heldAddresses) $ \r ->
      (r,) <$> here r `shouldReturn` (r, True)
    forM_ ((["mempool"], []) : lists fewestShared (heldAddresses + 1)) $ \(path, query) ->
      (path,) <$> here (path, query) `shouldReturn` (path, False)

-- | A list whose items are only their JSON goes out as that JSON, short
-- enough to be one body or not: nothing asks an item for its value.
keptTest :: IO ()
keptTest =
  forM_ [1, 2, 1000] $ \n -> do
    let items = replicate n "{\"txid\":\"00\"}"
        list = encodedList (\_ -> error "an item was read") items
        written = \case
          Bytes bytes -> return bytes
          InPieces p -> do
            pieces <- catMaybes <$> sequence p.actions
            let between = toLazyByteString p.between
            return (toLazyByteString p.before <> BL.intercalate between pieces <> toLazyByteString p.after)
          Prepared body -> body >>= written
    out <- written ((getTxs @'BtcRegTest).response.send list).body
    (out == "[" <> BL.fromStrict (B.intercalate "," items) <> "]") `shouldBe` True

-- | The bytes allocated for the answer with a hundred raw transactions of a
-- block, whose hex is written once, where the answer is sent. It takes 3.4
-- MB in the test suite as it is compiled, and would take 4 MB with the hex
-- of each made on its own first. A new compiler may move both.
rawTest :: Bed 'BtcRegTest -> IO ()
rawTest bed = do
  w <- newWorld bed
  txs <- forM [1 .. 100] $ \i -> mkTx w ["bank"] [(L (j `mod` 4), 1000 * fromIntegral j) | j <- [i .. i + i `mod` 5]]
  mineAt w (stamp 1 3600) txs
  withBedConfig bed $ \config -> serveWeb config $ \_ app -> do
    let allocated = allocatedBy app "" ["transactions", "raw"] txs
    -- the first answers fill what the store keeps
    _ <- allocated
    allocated >>= (`shouldSatisfy` (< 3700000))

-- | Ten thousand bytes made with that size given take one buffer of it, and
-- no copy of it to bring them into one piece.
sizedTest :: IO ()
sizedTest = do
  half <- evaluate (B.replicate 5000 0x61)
  start <- getAllocationCounter
  whole <- evaluate (sizedBytes 10000 (byteString half <> byteString half))
  end <- getAllocationCounter
  B.length whole `shouldBe` 10000
  start - end `shouldSatisfy` (< 15000)

-- | A list with a transaction whose JSON is far longer than its size tells,
-- since it spends an output with a long script, and one whose bytes are
-- longer than a buffer of the server: the list of the answers for each.
largeTest :: Bed 'BtcRegTest -> IO ()
largeTest bed = do
  w <- newWorld bed
  coin <- takeCoin w "bank"
  others <- forM [0 .. 7] $ \i -> mkTx w ["bank"] [(L i, 10000)]
  let spending point outs = Tx 1 [TxIn point "" (Sequence maxBound)] outs [] (LockTime 0)
      pays =
        spending coin.point [TxOut (Satoshi 3000) (B.replicate 10000 0x51), TxOut (Satoshi 0) (B.replicate 40000 0x51)]
      spends = spending (OutPoint (txHash pays) 0) [TxOut (Satoshi 2000) script]
      txs = pays : spends : others
      ids = map (txHashToHex . txHash) txs
      listOf items = "[" <> BL.intercalate "," items <> "]"
  mineAt w (stamp 1 3600) txs
  withBedWeb bed $ \server -> do
    let bodyOf path = do
          (status, _, body) <- ask server path
          status `shouldBe` 200
          return body
        listed path = bodyOf (path <> "?txids=" <> T.intercalate "," ids)
        same new old = unless (new == old) (expectationFailure (T.unpack (describeDiff old new)))
    each <- mapM (bodyOf . ("/transaction/" <>)) ids
    full <- listed "/transactions"
    same full (listOf each)
    raw <- listed "/transactions/raw"
    same raw (listOf ["\"" <> BL.fromStrict (T.encodeUtf8 (encodeHex (runPut (put tx)))) <> "\"" | tx <- txs])

-- | Where two bodies differ, and what they have there.
describeDiff :: BL.ByteString -> BL.ByteString -> Text
describeDiff old new =
  "stored "
    <> tshow (BL.length old)
    <> " bytes, now "
    <> tshow (BL.length new)
    <> ", first difference at byte "
    <> tshow at
    <> ": stored "
    <> nearby old
    <> ", now "
    <> nearby new
  where
    at = length (takeWhile id (BL.zipWith (==) old new))
    nearby b = tshow (T.decodeUtf8Lenient (BL.toStrict (BL.take 60 (BL.drop (fromIntegral (max 0 (at - 20))) b))))

-- | An address with one transaction and one output more than a list answered
-- in a slot may have, and one with as many as it may: here 2,049, the
-- fewest that are more than a page. On each of the routes that may answer a
-- huge list, a server that admits requests answers the first from a second
-- view, in a turn, and the second from its first. The first view is read on
-- the thread of the connection, which is held on a core, and one read in a
-- turn is not. All the answers are those of a server with no admission
-- control, which has no turns: it answers everything from its first view,
-- as in a turn.
hugeTest :: Bed 'BtcRegTest -> IO ()
hugeTest bed = do
  w <- newWorld bed
  coin <- takeCoin w "bank"
  one <- scriptOf bed (L 1)
  two <- scriptOf bed (L 2)
  let most = 2049
      spend point outs = Tx 1 [TxIn point "" (Sequence maxBound)] outs [] (LockTime 0)
      parts = spend coin.point (replicate (most + 1) (TxOut (Satoshi 3000) script))
      payment i =
        spend
          (OutPoint (txHash parts) (fromIntegral i))
          (TxOut (Satoshi 1000) one : [TxOut (Satoshi 1000) two | i < most])
  mineAt w (stamp 1 3600) (parts : map payment [0 .. most])
  names <- mapM (fmap addrToText . addressOf bed) [L 1, L 2]
  let paths =
        [ p
        | a <- names,
          list <- ["transactions", "unspent"],
          p <- ["/address/" <> a <> "/" <> list <> "?limit=0", "/address/" <> list <> "?limit=0&addresses=" <> a]
        ]
      asked slots = do
        -- for each view, whether the thread that reads it is held on a core
        views <- newIORef []
        let change c =
              c
                { limits = c.limits {maxRequests = slots, hugeItemCount = most},
                  wrapReads = \reads' -> do
                    (_, held) <- threadCapability =<< myThreadId
                    reads' <$ modifyIORef' views (held :)
                }
        withBedWebWith change bed $ \server ->
          forM paths $ \p -> do
            writeIORef views []
            answer <- ask server p
            (answer,) . reverse <$> readIORef views
  plain <- asked 0
  limited <- asked 32
  let entries (_, _, body) = length <$> (A.decode body :: Maybe [A.Value])
  map (entries . fst) plain `shouldBe` map Just (replicate 4 (most + 1) <> replicate 4 most)
  zip paths (map snd plain) `shouldBe` map (,[False]) paths
  zip paths (map snd limited) `shouldBe` zip paths (replicate 4 [True, False] <> replicate 4 [True])
  map fst limited `shouldBe` map fst plain

-- | A web server of a store made of the bed: its database and member a,
-- with a node that is always well. Its members take no turn of their own:
-- the fleet tip moves only when the test moves it.
withBedWeb :: Bed 'BtcRegTest -> (Server -> IO a) -> IO a
withBedWeb = withBedWebWith id

-- | 'withBedWeb', with a change to the configuration of the server.
withBedWebWith ::
  (WebConfig 'BtcRegTest -> WebConfig 'BtcRegTest) ->
  Bed 'BtcRegTest ->
  (Server -> IO a) ->
  IO a
withBedWebWith change bed go =
  withBedConfig bed $ \config ->
    listening $ \(sock, server) ->
      withAsync (runWebSocket (change config) sock) $ \a -> link a >> go server

-- | The configuration of the web server of 'withBedWeb'.
withBedConfig :: Bed 'BtcRegTest -> (WebConfig 'BtcRegTest -> IO a) -> IO a
withBedConfig bed go = withTestLog $ \logger _ -> do
  heard <- newTVarIO (Nothing :: Maybe (ChainHeader, Int64))
  withPublisher $ \pub -> do
    let store =
          Store
            { db = bed.db,
              fleet = Just bed.a,
              events = pub,
              pub = pub,
              net = bed.net,
              nodeHealth = wellNode heard,
              mirror = Nothing
            }
    go (webConfig logger store)
  where
    wellNode heard =
      HealthReads
        { node =
            return
              NodeHealth
                { rpc = True,
                  zmq = True,
                  synced = True,
                  stop = Nothing,
                  checking = Nothing,
                  reorganising = False
                },
          mempool =
            return
              MirrorHealth
                { dirty = False,
                  known = 0,
                  held = 0,
                  synced = True,
                  primed = True,
                  refilling = False
                },
          pending = return 0,
          asked = return (),
          nodeBest = readTVar heard,
          reorganising = return False,
          walkedFrom = return Nothing
        }
