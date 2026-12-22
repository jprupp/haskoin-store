-- | What the join of a wallet's addresses costs, over HTTP, on one big
-- made-up chain: the profile that every number of the index redesign is
-- measured against.
--
-- > haskoin-store-bench wallet-join --redis unix:SOCKET [--OPTION VALUE ...] +RTS -N8 -A64m
--
-- @scripts/bench-wallet-join.sh@ starts a Valkey on a Unix socket in a
-- scratch directory and runs this against it; it is the way to run it.
--
-- = The chain
--
-- Bitcoin Cash's regtest, as the other profiles use. Blocks of 4,096
-- transactions (a coinbase and 4,095 that each spend one output of the
-- coinbase before), 16 to a span of 65,536 transaction numbers; with the
-- default 60 spans, 960 blocks and about 3.9 million transactions. The
-- block files and their undo files are written once, by the writer of the
-- tests ("Haskoin.Store.Integration.BlockWriter") with undo data made here
-- (the writer's own bookkeeping of coins is a map of the whole chain, too
-- large for this one), and kept in @--data@ (@~\/.cache\/haskoin-work\/bench-data@), so that
-- every run, on any commit, reads the same files; a run links them into
-- its own work folder. What is in them, by transaction number:
--
-- * seven wallets of used external addresses with one payment each, every
--   fourth address later spent (so that the filter of received payments has
--   transactions to pass over), and 16 used change addresses: three keys of
--   1,024 addresses, three of 16,384, and one of 65,536; and 1,000 loose
--   addresses, one payment each, every fourth later spent. Payments are in
--   the first half of the spans, spends in the second half, at places drawn
--   from a fixed generator;
-- * one address with 60,000 payments, 1,000 in each of the 60 spans
--   (@spread@), and one with 60,000 in a single span (@one@), the span in
--   the middle, so that the numbers of its transactions are close;
-- * the rest pay addresses out of half a million.
--
-- The genesis block is at height 0 and the first block holds only its
-- coinbase, with 8,191 outputs, 4,096 of which are spare: blocks written
-- during the run, and the transactions that the pool takes, spend those.
--
-- = The run
--
-- 1. the bootstrap of an empty database from the files ("Haskoin.Store.Bootstrap"),
--    timed, and the size of the database;
-- 2. the store opened on that database, with a fleet member and a web
--    server, as "XPubBig" does, on a Valkey that the caller gives (its
--    version, and the machine, are in the result);
-- 3. 20 more blocks of full size imported, one by one, for the speed of the
--    import, and the last of them reverted, timed, and imported again;
-- 4. the cases below, each of 20 requests to warm up and 200 measured,
--    except where it says otherwise.
--
-- Every request is an HTTP request to the web server of the store, on the
-- native API or on the Blockchain.info API: a wallet is asked for with
-- @POST \/blockchain\/multiaddr@ (a form: @active@ with the keys and
-- addresses joined by @|@, @n@, @offset@, @filter@), because a thousand
-- loose addresses do not fit in a line. For each case it prints the median
-- and the worst of the time of a request, and the median, per request, of
-- what Valkey did for it: commands (the calls of @INFO commandstats@, which
-- count the commands that a script runs as well), bytes received and sent
-- (@INFO stats@, less what the two @INFO@ requests that read them
-- themselves take), and the time that Valkey says it spent in the commands
-- (@usec@ of @INFO commandstats@). The store's own background traffic to
-- Valkey is in them too; a median over many requests leaves it out unless
-- it is every request's. The bodies read from the block files, the
-- batches in which they are read and the pages of trees fetched from Valkey
-- are the median, per request, of the process-wide counters 'bodiesRead',
-- 'bodyBatches' and 'pagesRead' (the web server runs in this process); a
-- store without such a counter shows @n/a@. RocksDB seeks are @n/a@: the
-- store keeps no such counter.
--
-- = The cases
--
-- Mixed wallets are named @X=keys A=addresses-per-key L=loose-addresses@,
-- all at @n=50@. The full product of the gate (2 values of X, 2 of A, 4 of
-- L, 2 offsets, 2 filters, 2 states of the pool, 3 states of the
-- record) is too much. Every row of the gate is covered; the rest is cut:
--
-- * @hit@, offset 0, filter all, empty pool, for every X, A and L (16);
-- * offset 500 and the filter of received payments, for four wallets
--   (1,1024,0), (3,1024,100), (1,16384,0) and (3,16384,100), at (offset 0,
--   received), (500, all) and (500, received) (12), not for every L;
-- * offset 10,000, for (1,16384,0) and (3,16384,100), at (10000, all) and
--   (10000, received) (4), and the native @\/xpub\/KEY\/transactions@
--   (@limit=50@) of the key of 16,384 addresses at offsets 0, 500 and
--   10,000 (3); the key has 20,496 transactions (16,384 payments, 4,096
--   spends and 16 on change addresses), more than 10,050;
-- * the one key of 65,536 addresses, at (0, all), (500, all) and
--   (0, received);
-- * @first after a block@, for (1,1024,0), (1,16384,0) and (3,16384,100),
--   when the block touches no address of the wallet, and when it pays one
--   of its first key's addresses: 3 requests to warm up and 30 measured, as
--   each needs a block;
-- * @miss@, the record of the wallet's keys dropped from Valkey and the
--   store's derived addresses forgotten before each request, for
--   (1,1024,0), (1,16384,0), (3,16384,100) and the key of 65,536: 2 to warm
--   up and 20 measured (8 for the big key);
-- * the pool paying the first address after the used ones of the first key
--   (@pool=1@, the pool's one transaction), for (1,1024,0) and (3,16384,100)
--   at (0, all) and (500, received) (4); a miss with a full pool, a block
--   after one, and pools of other sizes are not measured;
-- * the unspent outputs (@\/blockchain\/unspent@, @limit=50@) of the four
--   wallets, of the 1,000 loose addresses, and of the keys of 16,384 and of
--   65,536 addresses on @\/xpub\/KEY\/unspent@, which also gives the
--   newest transactions (@\/xpub\/KEY\/transactions@, @limit=50@);
-- * the native list of the address with 60,000 transactions in 60 spans
--   (@spread@) and of the one with all in one span (@one@), at offsets 0
--   and 50,000, @limit=50@, of its transactions and of its unspent outputs
--   (8).
--
-- Not done: filters other than all and received, @n@ other than 50, the
-- wallets between the sizes of the gate, the cache off, a store that has
-- not started (the first request after a restart), and requests in
-- parallel: one request at a time, so that a request's cost is its own.
--
-- Options (defaults in parentheses): @--redis URL@ (required, @unix:PATH@),
-- @--data DIR@, @--work DIR@ (@~\/.cache\/haskoin-work\/bench-work@, emptied
-- first), @--out FILE@ (the table, also printed), @--commit TEXT@ (put in
-- the result), @--reps N@ (200), @--warmup N@ (20), @--only TEXT@ (only the
-- cases whose name has the text, as often as given), @--spans N@ (60, at
-- least 6), @--shrink N@ (1: divides the sizes of wallets and of the heavy
-- addresses, for a quick trial), @--again@ (write the block files again),
-- @--processors N@ (4) and @--memory MIB@ (4,096) of the bootstrap,
-- @--import-blocks N@ (20).
module WalletJoin (walletJoinBench) where

import BenchStore (benchStoreWith, mine, quiet, scriptOf, storeConfig, webConfig)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (forConcurrently, link, withAsync)
import Control.Concurrent.STM (atomically, readTVarIO)
import Control.DeepSeq (force)
import Control.Exception (evaluate, try)
import Control.Monad (foldM, forM, forM_, replicateM_, unless, void, when)
import Data.Aeson qualified as Aeson
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (encode, putBE, runPut)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List (isInfixOf, sort)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Streaming.Network (bindRandomPortTCP)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Vector qualified as V
import Data.Word (Word32, Word64)
import Database.Redis qualified as R
import GHC.Conc (getNumCapabilities, getNumProcessors)
import Haskoin
import Haskoin.Store
import Haskoin.Store.BlockFiles (Kind (..), fileName)
import Haskoin.Store.Bootstrap (Bootstrapped (..), Build (..), build)
import Haskoin.Store.Common (childKey)
import Haskoin.Store.Database.Rocks.Bodies (bodiesRead, bodyBatches)
import Haskoin.Store.Database.Rocks.Logic (revertBlock)
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Database.Rocks.Writer (runWriterReport)
import Haskoin.Store.Fleet.Member
  ( Member (..),
    MemberConfig (..),
    PutResult (..),
    memberPut,
    memberTip,
    setHealthy,
  )
import Haskoin.Store.Fleet.Pool.Types (Tenure)
import Haskoin.Store.Integration.BlockWriter
  ( ChainWriter,
    maxBlockFileSize,
    newChainWriter,
    writeChainBlock,
    writeRecords,
  )
import Haskoin.Store.Node.Locate (SharedFolder (..))
import Haskoin.Store.NodeFiles (Place (..))
import Haskoin.Store.NodeFiles.Coin (Utxo (..))
import Haskoin.Store.Startup (connectRedis)
import Haskoin.Store.XPub.Tree (layerId, pagesRead, treeKey)
import Network.HTTP.Client qualified as H
import Network.HTTP.Types (statusCode)
import System.Directory
  ( createDirectoryIfMissing,
    createFileLink,
    doesDirectoryExist,
    doesFileExist,
    getFileSize,
    getHomeDirectory,
    listDirectory,
    makeAbsolute,
    removePathForcibly,
  )
import System.FilePath (isExtensionOf, (</>))
import System.IO (BufferMode (..), hSetBuffering, stdout)
import System.Timeout (timeout)
import Text.Printf (printf)
import XPubLoad (chunksOf, mix64, nanos)

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------

data Config = Config
  { dataDir :: !FilePath,
    workDir :: !FilePath,
    redisURL :: !String,
    out :: !(Maybe FilePath),
    commit :: !String,
    reps :: !Int,
    warmup :: !Int,
    spans :: !Int,
    shrink :: !Int,
    only :: ![String],
    again :: !Bool,
    procs :: !Int,
    memoryMiB :: !Int,
    importBlocks :: !Int
  }

configOf :: [String] -> IO Config
configOf args = do
  home <- getHomeDirectory
  go
    Config
      { dataDir = home </> ".cache" </> "haskoin-work" </> "bench-data",
        workDir = home </> ".cache" </> "haskoin-work" </> "bench-work",
        redisURL = "",
        out = Nothing,
        commit = "unknown",
        reps = 200,
        warmup = 20,
        spans = 60,
        shrink = 1,
        only = [],
        again = False,
        procs = 4,
        memoryMiB = 4096,
        importBlocks = 20
      }
    args
  where
    go c = \case
      [] -> check c
      "--data" : v : rest -> go c {dataDir = v} rest
      "--work" : v : rest -> go c {workDir = v} rest
      "--redis" : v : rest -> go c {redisURL = v} rest
      "--out" : v : rest -> go c {out = Just v} rest
      "--commit" : v : rest -> go c {commit = v} rest
      "--only" : v : rest -> go c {only = c.only <> [v]} rest
      "--again" : rest -> go c {again = True} rest
      "--reps" : v : rest -> number v >>= \n -> go c {reps = n} rest
      "--warmup" : v : rest -> number v >>= \n -> go c {warmup = n} rest
      "--spans" : v : rest -> number v >>= \n -> go c {spans = n} rest
      "--shrink" : v : rest -> number v >>= \n -> go c {shrink = n} rest
      "--processors" : v : rest -> number v >>= \n -> go c {procs = n} rest
      "--memory" : v : rest -> number v >>= \n -> go c {memoryMiB = n} rest
      "--import-blocks" : v : rest -> number v >>= \n -> go c {importBlocks = n} rest
      a : _ -> fail ("wallet-join: no such option or no value: " <> a)
    number v = case reads v of
      [(n, "")] | n > 0 -> return n
      _ -> fail ("wallet-join: a positive number wanted, not " <> show v)
    check c
      | null c.redisURL = fail "wallet-join: --redis unix:SOCKET is needed"
      | c.spans < 6 = fail "wallet-join: --spans must be at least 6"
      | otherwise = return c

-- | The sizes of a run: the gate's, divided by @--shrink@.
data Sizes = Sizes
  { small :: !Int,
    large :: !Int,
    huge :: !Int,
    -- | transactions of each of the two heavy addresses
    heavy :: !Int,
    -- | loose addresses that have a payment
    looseAll :: !Int
  }

sizesOf :: Int -> Sizes
sizesOf s =
  Sizes
    { small = 1024 `div` s,
      large = 16384 `div` s,
      huge = 65536 `div` s,
      heavy = 60000 `div` s,
      looseAll = 1000 `div` s
    }

-------------------------------------------------------------------------------
-- The chain
-------------------------------------------------------------------------------

-- | Transactions in a block, with its coinbase, and in a span of numbers.
perBlock, spanSize, blocksPerSpan :: Int
perBlock = 4096
spanSize = 65536
blocksPerSpan = spanSize `div` perBlock

-- | What an output of a coinbase, of a payment and of a spend is worth.
cbValue, payValue, spendValue :: Word64
cbValue = 100000
payValue = 99000
spendValue = 98000

-- | Outputs of the first coinbase that no transaction of the chain spends.
spareCount :: Int
spareCount = 4096

-- | Used addresses of the change chain of a wallet.
changeUsed :: Int
changeUsed = 16

-- | How many pseudo addresses there are: a power of two.
scriptCount :: Int
scriptCount = 524288

-- | Output scripts of addresses that no one asks for, to give the database
-- many addresses.
pseudoScripts :: V.Vector ByteString
pseudoScripts =
  V.generate
    scriptCount
    (\k -> "\x76\xa9\x14" <> encode (ripemd160 (C.pack ("wallet-join pseudo " <> show k))) <> "\x88\xac")

pseudo :: Int -> ByteString
pseudo k = pseudoScripts V.! (k .&. (scriptCount - 1))

-- | The address that spends go to, and that the spare outputs belong to.
hotScript :: ByteString
hotScript = scriptOf (PubKeyAddress (ripemd160 ("wallet-join hot" :: ByteString)))

-- | The key of a group of wallets.
keyOf :: String -> Int -> XPubKey
keyOf group k =
  deriveXPubKey . either error id . makeXPrvKey . C.pack $
    unwords ["haskoin-store wallet-join", group, show k]

smallKeys, largeKeys :: [XPubKey]
smallKeys = [keyOf "small" k | k <- [0 .. 2]]
largeKeys = [keyOf "large" k | k <- [0 .. 2]]

hugeKey :: XPubKey
hugeKey = keyOf "huge" 0

-- | The address of an index of a chain of a key.
addressOf :: XPubKey -> Word32 -> Int -> Address n
addressOf key m j = xPubAddr (fromMaybe (error "No child key") (childKey branch (fromIntegral j)))
  where
    branch = fromMaybe (error "No child key") (childKey key m)

looseAddr :: Int -> Address n
looseAddr k = PubKeyAddress (ripemd160 (C.pack ("wallet-join loose " <> show k)))

-- | The two addresses with 60,000 transactions.
heavyAddr :: String -> Address n
heavyAddr name = PubKeyAddress (ripemd160 (C.pack ("wallet-join heavy " <> name)))

-- | What a transaction of the chain is, by its number, if it is not a filler.
data Fixture
  = -- | a payment to a script
    Pay !ByteString
  | -- | the spend of the payment of a number
    Spend !Int

-- | Which transaction does what: payments of the wallets in the spans
-- before the middle one, their spends after it, and the heavy addresses.
fixturesOf :: Config -> Sizes -> IO (IntMap Fixture)
fixturesOf cfg sz = do
  let half = cfg.spans `div` 2
      at n = n * spanSize
      external key a =
        [(addressOf key 0 j, j `mod` 4 == 0) | j <- [0 .. a - 1]]
          <> [(addressOf key 1 j, False) | j <- [0 .. changeUsed - 1]]
      wanted =
        concat [external k sz.small | k <- smallKeys]
          <> concat [external k sz.large | k <- largeKeys]
          <> external hugeKey sz.huge
          <> [(looseAddr k, k `mod` 4 == 0) | k <- [0 .. sz.looseAll - 1]]
      spentCount = length (filter snd wanted)
      perSpan = sz.heavy `div` cfg.spans
  when (length wanted * 10 > (half - 1) * spanSize * 7) $ fail "wallet-join: too few spans for the wallets"
  when (spentCount * 10 > (cfg.spans - half - 1) * spanSize * 7) $ fail "wallet-join: too few spans for the spends"
  when (sz.heavy + perSpan + spanSize `div` perBlock > spanSize - spanSize `div` 32) $
    fail "wallet-join: too many transactions for the heavy address of one span"
  paid <- concat <$> forConcurrently (chunksOf 2048 wanted) (\c -> evaluate (force [(scriptOf a, s) | (a, s) <- c]))
  let (one, u1) =
        place 1 (at half, at (half + 1)) IntSet.empty $
          replicate sz.heavy (Pay (scriptOf (heavyAddr "one")))
      spreadAt (acc, u) sp =
        let (r, u') =
              place (100 + fromIntegral sp) (at sp, at (sp + 1)) u $
                replicate perSpan (Pay (scriptOf (heavyAddr "spread")))
         in (acc <> r, u')
      (spread, u2) = foldl' spreadAt ([], u1) [0 .. cfg.spans - 1]
      (pays, u3) = place 2 (at 1, at half) u2 paid
      (spends, _) = place 3 (at (half + 1), at cfg.spans) u3 [n | (n, (_, True)) <- pays]
  return . IntMap.fromList $
    one
      <> spread
      <> [(n, Pay s) | (n, (s, _)) <- pays]
      <> [(m, Spend n) | (m, n) <- spends]

-- | Put items at numbers in a range that are free, not the first of a block
-- and not in the first block, in a fixed order that the salt makes.
place :: Word64 -> (Int, Int) -> IntSet -> [a] -> ([(Int, a)], IntSet)
place salt (lo, hi) used0 items = go used0 0 items []
  where
    go used _ [] acc = (reverse acc, used)
    go used i (x : xs) acc =
      let n = pick used i 0
       in go (IntSet.insert n used) (i + 1) xs ((n, x) : acc)
    pick used i att =
      let h = mix64 (salt * 0x9e3779b97f4a7c15 + i * 0x100000001b3 + att)
          c = lo + fromIntegral (h `mod` fromIntegral (hi - lo))
          taken = c < perBlock || c `mod` perBlock == 0 || IntSet.member c used
       in if taken then pick used i (att + 1 :: Word64) else c

-- | What the blocks are made from.
data Gen = Gen
  { fixtures :: !(IntMap Fixture),
    -- | the payments made so far: hash, script, height
    madePays :: !(IORef (IntMap (TxHash, ByteString, Int)))
  }

cbScript :: Int -> Int -> ByteString
cbScript h i = pseudo (h * 4099 + i * 7)

cbOutputs :: Int -> [TxOut]
cbOutputs h =
  [TxOut (Satoshi cbValue) (cbScript h i) | i <- [0 .. perBlock - 2]]
    <> (if h == 1 then replicate spareCount (TxOut (Satoshi cbValue) hotScript) else [])

coinbaseTx :: Int -> Tx n
coinbaseTx h =
  Tx 1 [TxIn nullOutPoint (runPut (putBE (fromIntegral h :: Word32))) finalSequence] (cbOutputs h) [] (LockTime 0)

-- | The block at a height on a parent, with the undo data of its
-- transactions but the first. A transaction spends the output of the coinbase
-- of the block before it that has the number of its place in the block less
-- one, unless the fixtures make it a payment (then the same) or a spend of an
-- earlier payment. The first block holds its coinbase only.
makeBlock :: Gen -> BlockHeader -> Int -> IO (Block n, [[Utxo]])
makeBlock g parent h
  | h == 1 = return (mine parent [coinbaseTx 1], [])
  | otherwise = do
      earlier <- readIORef g.madePays
      let pcb = txHash (coinbaseTx (h - 1))
          one p =
            let n = (h - 1) * perBlock + p
                cbCoin =
                  Utxo
                    { output = TxOut (Satoshi cbValue) (cbScript (h - 1) (p - 1)),
                      height = fromIntegral (h - 1),
                      coinbase = True
                    }
                fromCoinbase s =
                  Tx
                    1
                    [TxIn (OutPoint pcb (fromIntegral (p - 1))) "" finalSequence]
                    [TxOut (Satoshi payValue) s]
                    []
                    (LockTime 0)
             in case IntMap.lookup n g.fixtures of
                  Just (Pay s) ->
                    let t = fromCoinbase s in (t, [cbCoin], Just (n, (txHash t, s, h)))
                  Just (Spend slot) -> case IntMap.lookup slot earlier of
                    Just (ph, s, hp) ->
                      ( Tx
                          1
                          [TxIn (OutPoint ph 0) "" finalSequence]
                          [TxOut (Satoshi spendValue) hotScript]
                          []
                          (LockTime 0),
                        [Utxo {output = TxOut (Satoshi payValue) s, height = fromIntegral hp, coinbase = False}],
                        Nothing
                      )
                    Nothing -> error ("wallet-join: a spend of " <> show slot <> " before its payment")
                  Nothing -> (fromCoinbase (pseudo n), [cbCoin], Nothing)
          made = map one [1 .. perBlock - 1]
          txs = [t | (t, _, _) <- made]
          block = mine parent (coinbaseTx h : txs)
      _ <- evaluate (length (show (headerHash block.header)))
      atomicModifyIORef' g.madePays $ \m ->
        (foldl' (\acc (n, v) -> IntMap.insert n v acc) m [x | (_, _, Just x) <- made], ())
      return (block, [u | (_, u, _) <- made])

-- | What the files of the chain say about it.
data Meta = Meta
  { layout :: !String,
    height :: !Int,
    files :: !Int,
    end :: !BlockHash
  }

layoutOf :: Config -> String
layoutOf cfg = printf "spans=%d shrink=%d generator=1 net=bchreg" cfg.spans cfg.shrink

readMeta :: FilePath -> IO (Maybe Meta)
readMeta path =
  doesFileExist path >>= \case
    False -> return Nothing
    True -> do
      ls <- lines <$> readFile path
      let field k = listToMaybe [drop (length k + 1) l | l <- ls, (k <> " ") `isPrefixOfS` l]
          isPrefixOfS p l = take (length p) l == p
      return $ do
        lay <- field "layout"
        ht <- field "height" >>= readInt
        fs <- field "files" >>= readInt
        e <- field "end" >>= hexToBlockHash . T.pack
        return Meta {layout = lay, height = ht, files = fs, end = e}
  where
    readInt s = case reads s of [(n, "")] -> Just n; _ -> Nothing

writeMeta :: FilePath -> Meta -> IO ()
writeMeta path m =
  writeFile path . unlines $
    [ "layout " <> m.layout,
      "height " <> show m.height,
      "files " <> show m.files,
      "end " <> T.unpack (blockHashToHex m.end)
    ]

-- | The block files of the chain, made if they are not in the data folder.
ensureData :: forall n. (KnownNetwork n) => Config -> Sizes -> Network n -> IO Meta
ensureData cfg sz net = do
  let blocks = cfg.dataDir </> "blocks"
      metaPath = cfg.dataDir </> "meta"
  have <- readMeta metaPath
  case have of
    Just m | not cfg.again && m.layout == layoutOf cfg -> do
      printf "chain: the files in %s are those of this layout: %d blocks\n" cfg.dataDir m.height
      return m
    _ -> do
      removePathForcibly blocks
      removePathForcibly metaPath
      t0 <- nanos
      fixtures <- fixturesOf cfg sz
      pays <- newIORef IntMap.empty
      let g = Gen {fixtures, madePays = pays}
          top = cfg.spans * blocksPerSpan
      printf "chain: writing %d blocks of %d transactions to %s\n" top perBlock blocks
      w <- newChainWriter net blocks maxBlockFileSize
      _ <- writeChainBlock w 0 (genesisBlock @n)
      lastBlock <-
        foldM
          ( \parent h -> do
              (b, undo) <- makeBlock g parent.header h
              _ <- writeRecords w b (Just undo)
              when (h `mod` 80 == 0) $ printf "  %d blocks written\n" h
              return b
          )
          (genesisBlock @n)
          [1 .. top]
      names <- listDirectory blocks
      let m =
            Meta
              { layout = layoutOf cfg,
                height = top,
                files = length [() | f <- names, "blk" == take 3 f],
                end = headerHash lastBlock.header
              }
      writeMeta metaPath m
      t1 <- nanos
      printf "chain: done in %.1f s\n" (fromIntegral (t1 - t0) / 1e9 :: Double)
      return m

-------------------------------------------------------------------------------
-- What Valkey does
-------------------------------------------------------------------------------

-- | The counters of Valkey that a request moves.
data Snap = Snap
  { calls :: !Int,
    usec :: !Int,
    bytesIn :: !Int,
    bytesOut :: !Int
  }

info :: R.Connection -> ByteString -> IO ByteString
info conn section =
  R.runRedis conn (R.sendRequest ["INFO", section]) >>= \case
    Right v -> return (C.filter (/= '\r') v)
    Left (e :: R.Reply) -> fail ("wallet-join: INFO " <> C.unpack section <> ": " <> show e)

infoField :: ByteString -> ByteString -> Maybe ByteString
infoField key txt = listToMaybe [v | l <- C.lines txt, Just v <- [C.stripPrefix (key <> ":") l]]

-- | The commands and microseconds of all commands but @INFO@.
commandStats :: ByteString -> (Int, Int)
commandStats txt = foldl' add (0, 0) (mapMaybe line (C.lines txt))
  where
    line l = do
      rest <- C.stripPrefix "cmdstat_" l
      let (name, fields) = C.break (== ':') rest
      if name == "info"
        then Nothing
        else
          let kv = [(k, C.drop 1 v) | f <- C.split ',' (C.drop 1 fields), let (k, v) = C.break (== '=') f]
              num k = fst <$> (lookup k kv >>= C.readInt)
           in (,) <$> num "calls" <*> num "usec"
    add (a, b) (c, d) = (a + c, b + d)

snap :: R.Connection -> IO Snap
snap conn = do
  st <- info conn "stats"
  cs <- info conn "commandstats"
  let num k = maybe 0 fst (infoField k st >>= C.readInt)
      (calls, usec) = commandStats cs
  return Snap {calls, usec, bytesIn = num "total_net_input_bytes", bytesOut = num "total_net_output_bytes"}

delta :: Snap -> Snap -> Snap
delta a b =
  Snap
    { calls = b.calls - a.calls,
      usec = b.usec - a.usec,
      bytesIn = b.bytesIn - a.bytesIn,
      bytesOut = b.bytesOut - a.bytesOut
    }

-- | What two snapshots with nothing between them differ by: the bytes of
-- the @INFO@ requests, which each measurement has too.
measureTare :: R.Connection -> IO Snap
measureTare conn = do
  ds <- forM [1 .. 9 :: Int] $ \_ -> do
    a <- snap conn
    b <- snap conn
    return (delta a b)
  return
    Snap
      { calls = med (map (.calls) ds),
        usec = med (map (.usec) ds),
        bytesIn = med (map (.bytesIn) ds),
        bytesOut = med (map (.bytesOut) ds)
      }

med :: (Ord a) => [a] -> a
med xs = case sort xs of
  [] -> error "wallet-join: nothing was measured"
  ys -> ys !! (length ys `div` 2)

-------------------------------------------------------------------------------
-- Requests
-------------------------------------------------------------------------------

data Req
  = Get String
  | Post String [(ByteString, ByteString)]

-- | One request, timed, with its answer read; anything but a 200 stops the run.
fetch :: H.Manager -> H.Request -> IO (Double, L.ByteString)
fetch manager req = do
  t0 <- nanos
  r <- try (H.httpLbs req manager)
  t1 <- nanos
  let ms = fromIntegral (t1 - t0) / 1e6
  case r of
    Right resp
      | statusCode (H.responseStatus resp) == 200 -> return (ms, H.responseBody resp)
      | otherwise ->
          fail
            ( "wallet-join: status "
                <> show (statusCode (H.responseStatus resp))
                <> " for "
                <> take 100 (C.unpack (H.path req <> H.queryString req))
                <> ": "
                <> take 300 (C.unpack (L.toStrict (H.responseBody resp)))
            )
    Left (e :: H.HttpException) -> fail ("wallet-join: " <> take 300 (show e))

-- | What an answer holds that shows that the right thing was asked: the
-- number of its transactions, of its unspent outputs, or of its entries.
answerCount :: L.ByteString -> String
answerCount body = case Aeson.decode body of
  Just (Aeson.Array a) -> printf "%d entries" (length a)
  Just (Aeson.Object o) ->
    case [ (k, length a)
         | (k, Aeson.Array a) <- KeyMap.toList o,
           k `elem` ["txs", "unspent_outputs"]
         ] of
      (_, n) : _ -> printf "%d results" n
      [] -> "an object"
  _ -> "?"

-------------------------------------------------------------------------------
-- Wallets
-------------------------------------------------------------------------------

data Group = Small | Large | Huge
  deriving (Eq)

-- | A wallet of keys and loose addresses.
data Wallet (n :: Net) = Wallet
  { keys :: [XPubKey],
    loose :: [Address n],
    -- | used external addresses of each key
    used :: !Int,
    tag :: String
  }

walletOf :: Sizes -> Group -> Int -> Int -> Wallet n
walletOf sz g x l =
  Wallet
    { keys = take x pool,
      loose = [looseAddr k | k <- [0 .. nl - 1]],
      used = a,
      tag = printf "X=%d A=%d L=%d" x a nl
    }
  where
    (pool, a) = case g of
      Small -> (smallKeys, sz.small)
      Large -> (largeKeys, sz.large)
      Huge -> (replicate 1 hugeKey, sz.huge)
    nl = min l sz.looseAll

-- | The @active@ parameter of a wallet.
activeOf :: (KnownNetwork n) => Network n -> Wallet n -> ByteString
activeOf net w = T.encodeUtf8 . T.intercalate "|" $ map (xPubExport net) w.keys <> map addrToText w.loose

addrText :: (KnownNetwork n) => Address n -> String
addrText = T.unpack . addrToText

data Filter = FilterAll | FilterReceived

filterCode :: Filter -> ByteString
filterCode = \case FilterAll -> "0"; FilterReceived -> "2"

filterName :: Filter -> String
filterName = \case FilterAll -> "all"; FilterReceived -> "received"

-------------------------------------------------------------------------------
-- The run
-------------------------------------------------------------------------------

data Env (n :: Net) = Env
  { cfg :: Config,
    net :: Network n,
    sizes :: Sizes,
    manager :: H.Manager,
    port :: Int,
    redis :: R.Connection,
    store :: Store n,
    member :: Member n,
    tare :: Snap,
    emit :: String -> IO (),
    -- | how many blocks have touched an address of a wallet
    touches :: IORef Int,
    -- | a block on the tip: it pays an address, or nothing
    newBlock :: Maybe (Address n) -> IO (),
    -- | the pool takes a transaction that pays addresses
    poolPay :: [Address n] -> IO ()
  }

data Case = Case
  { label :: String,
    req :: Req,
    -- | before each request, untimed
    prep :: IO (),
    warm :: !Int,
    count :: !Int
  }

data Step
  = Run Case
  | Do (IO ())

-- | The requests of the run.
steps :: forall n. (KnownNetwork n) => Env n -> [Step]
steps env =
  concat
    [ grid,
      offsets,
      big,
      heavyAddresses,
      unspent,
      afterBlock,
      misses,
      pooled
    ]
  where
    sz = env.sizes
    net = env.net
    hit label req = Run Case {label, req, prep = return (), warm = env.cfg.warmup, count = env.cfg.reps}
    multiaddr w off flt =
      Post
        "/blockchain/multiaddr"
        [ ("active", activeOf net w),
          ("n", "50"),
          ("offset", C.pack (show (off :: Int))),
          ("filter", filterCode flt)
        ]
    name :: String -> Wallet n -> Int -> Filter -> Int -> String
    name state w off flt pool = printf "%s %s n=50 off=%d %s pool=%d" state w.tag off (filterName flt) pool
    groups = [(Small, sz.small), (Large, sz.large)]
    looseCounts = [0, 5, 100, 1000]
    grid =
      [ hit (name "hit" w 0 FilterAll 0) (multiaddr w 0 FilterAll)
      | x <- [1, 3],
        (g, _) <- groups,
        l <- looseCounts,
        let w = walletOf sz g x l
      ]
    four = [walletOf sz g x l | (g, x, l) <- [(Small, 1, 0), (Small, 3, 100), (Large, 1, 0), (Large, 3, 100)]]
    offsets =
      [ hit (name "hit" w off flt 0) (multiaddr w off flt)
      | w <- four,
        (off, flt) <- [(0, FilterReceived), (500, FilterAll), (500, FilterReceived)]
      ]
        <> [ hit (name "hit" w 10000 flt 0) (multiaddr w 10000 flt)
           | w <- [walletOf sz Large 1 0, walletOf sz Large 3 100],
             flt <- [FilterAll, FilterReceived]
           ]
        <> [ hit
               (printf "hit native xpub %s transactions limit=50 off=%d" k.tag off)
               (Get (printf "/xpub/%s/transactions?limit=50&offset=%d" (T.unpack (xPubExport net (head' k.keys))) off))
           | let k = walletOf sz Large 1 0,
             off <- [0, 500, 10000 :: Int]
           ]
    hugeW = walletOf sz Huge 1 0
    big =
      [ hit (name "hit" hugeW off flt 0) (multiaddr hugeW off flt)
      | (off, flt) <- [(0, FilterAll), (500, FilterAll), (0, FilterReceived)]
      ]
    heavyAddresses =
      [ hit
          (printf "hit native %s transactions limit=50 off=%d" nm off)
          (Get (printf "/address/%s/transactions?limit=50&offset=%d" (addrText a) off))
      | (nm, a) <- [("spread" :: String, heavyAddr @n "spread"), ("one", heavyAddr "one")],
        off <- [0, 50000 `min` (sz.heavy - 50) :: Int]
      ]
        <> [ hit
               (printf "hit native %s unspent limit=50 off=%d" nm off)
               (Get (printf "/address/%s/unspent?limit=50&offset=%d" (addrText a) off))
           | (nm, a) <- [("spread" :: String, heavyAddr @n "spread"), ("one", heavyAddr "one")],
             off <- [0, 50000 `min` (sz.heavy - 50) :: Int]
           ]
    unspent =
      [ hit
          (printf "hit unspent %s limit=50" w.tag)
          (Post "/blockchain/unspent" [("active", activeOf net w), ("limit", "50")])
      | w <- four <> [(walletOf sz Small 0 1000)]
      ]
        <> [ hit
               (printf "hit native xpub %s %s limit=50" k.tag what)
               (Get (printf "/xpub/%s/%s?limit=50" (T.unpack (xPubExport net (head' k.keys))) what))
           | k <- [walletOf sz Large 1 0, hugeW],
             what <- ["transactions", "unspent" :: String]
           ]
    head' = fromMaybe (error "wallet-join: no key") . listToMaybe
    afterBlock =
      [ Run
          Case
            { label = name (printf "first after a block (%s)" (what :: String)) w 0 FilterAll 0,
              req = multiaddr w 0 FilterAll,
              prep = env.newBlock =<< touched,
              warm = 3,
              count = 30
            }
      | (g, x, l) <- [(Small, 1, 0), (Large, 1, 0), (Large, 3, 100)],
        let w = walletOf sz g x l,
        (what, touching) <- [("untouched" :: String, False), ("one address touched", True)],
        let touched = if touching then Just <$> nextTouch w else return Nothing
      ]
    misses =
      [ Run
          Case
            { label = name "miss" w 0 FilterAll 0,
              req = multiaddr w 0 FilterAll,
              prep =
                forM_ w.keys (\k -> forgetXPub env.redis env.member XPubSpec {key = k, deriv = DeriveNormal})
                  >> evictDerived env.store,
              warm = 2,
              count = if g == Huge then 8 else 20
            }
      | (g, x, l) <- [(Small, 1, 0), (Large, 1, 0), (Large, 3, 100), (Huge, 1, 0)],
        let w = walletOf sz g x l
      ]
    poolWallets = [walletOf sz Small 1 0, walletOf sz Large 3 100]
    pooled =
      [ Do (env.poolPay [addressOf (head' w.keys) 0 w.used | w <- poolWallets]) | True
      ]
        <> [ hit (name "hit" w off flt 1) (multiaddr w off flt)
           | w <- poolWallets,
             (off, flt) <- [(0, FilterAll), (500, FilterReceived)]
           ]
    -- the touched address of the next block of a wallet: a used one
    nextTouch w = do
      i <- atomicModifyIORef' env.touches (\n -> (n + 1, n))
      return (addressOf (head' w.keys) 0 ((37 * i) `mod` max 1 w.used))

-------------------------------------------------------------------------------
-- Measuring
-------------------------------------------------------------------------------

data Sample = Sample
  { ms :: !Double,
    used :: !Snap,
    bodies :: !Word64,
    batches :: !Word64,
    pages :: !Word64
  }

runCase :: Env n -> Case -> IO ()
runCase env c = do
  r <- case c.req of
    Get path -> H.parseRequest ("http://127.0.0.1:" <> show env.port <> path)
    Post path form -> H.urlEncodedBody form <$> H.parseRequest ("http://127.0.0.1:" <> show env.port <> path)
  replicateM_ c.warm (c.prep >> fetch env.manager r)
  samples <- forM [1 .. c.count] $ \_ -> do
    c.prep
    a <- snap env.redis
    n <- bodiesRead
    nb <- bodyBatches
    np <- pagesRead
    (t, body) <- fetch env.manager r
    m <- bodiesRead
    mb <- bodyBatches
    mp <- pagesRead
    b <- snap env.redis
    return (Sample {ms = t, used = delta a b, bodies = m - n, batches = mb - nb, pages = mp - np}, body)
  let ts = [s.ms | (s, _) <- samples]
      ds = [s.used | (s, _) <- samples]
      bs = [s.bodies | (s, _) <- samples]
      cs = [s.batches | (s, _) <- samples]
      ps = [s.pages | (s, _) <- samples]
      clamp = max 0
      bodyLast = snd (last samples)
  env.emit $
    printf
      "| %s | %d | %.2f | %.2f | %d | %d | %d | %d | n/a | %d | %d | %d | %s, %d B |"
      c.label
      c.count
      (med ts)
      (maximum ts)
      (clamp (med (map (.calls) ds) - env.tare.calls))
      (clamp (med (map (.bytesIn) ds) - env.tare.bytesIn))
      (clamp (med (map (.bytesOut) ds) - env.tare.bytesOut))
      (clamp (med (map (.usec) ds) - env.tare.usec))
      (med bs)
      (med cs)
      (med ps)
      (answerCount bodyLast)
      (L.length bodyLast)

-- | Take the layers of a key out of Valkey, so that a run starts cold.
forgetXPub :: R.Connection -> Member n -> XPubSpec -> IO ()
forgetXPub conn m x =
  R.runRedis conn (R.del (NE.singleton (treeKey m.config.prefix (layerId m.db.initGap m.db.maxGap x)))) >>= \case
    Right (_ :: Integer) -> return ()
    Left e -> fail ("wallet-join: Redis error: " <> show e)

-- | Forget the addresses that the store derived, by pushing more than twice
-- the size of its cache of derived addresses behind them.
evictDerived :: (KnownChain n) => Store n -> IO ()
evictDerived store =
  forM_ [1 .. 1100 :: Int] $ \i ->
    void (derivedAddrs store.db (XPubSpec {key = dummy i, deriv = DeriveNormal}))
  where
    dummy i = deriveXPubKey (either error id (makeXPrvKey (C.pack ("haskoin-store wallet-join evict " <> show i))))

-- | Wait for the member to take the fleet tip at a block.
awaitTip :: Member n -> Block n -> IO ()
awaitTip m b = do
  let want = Just (encode (headerHash b.header))
      wait = do
        ok <- (== want) <$> memberTip m
        unless ok (threadDelay 20000 >> wait)
  timeout 120000000 wait >>= maybe (fail "wallet-join: the fleet did not reach the best block in 120 s") return

-- | Wait for the member to keep the pool, and give its tenure.
awaitKeeping :: Member n -> IO Tenure
awaitKeeping m = do
  let wait =
        readTVarIO m.keeping >>= \case
          Just t -> return t
          Nothing -> threadDelay 100000 >> wait
  timeout 60000000 wait >>= maybe (fail "wallet-join: the store did not take the keeping of the pool in 60 s") return

-- | Put transactions in the pool, again if the fleet tip is not known yet.
putAll :: (KnownNetwork n) => Member n -> Tenure -> [(UnixTime, Tx n)] -> IO [PutResult]
putAll m t txs = go (50 :: Int)
  where
    go n = do
      rs <- memberPut m t txs
      if all (== Again) rs && n > 0 then threadDelay 200000 >> go (n - 1) else return rs

-------------------------------------------------------------------------------
-- The files of the blocks after the chain
-------------------------------------------------------------------------------

-- | A writer of the blocks that come after the chain: each in files of its
-- own in a folder of its own, linked into the work folder after the
-- chain's, so that the chain's files stay as they are.
data Tail = Tail
  { writer :: !ChainWriter,
    folder :: !FilePath,
    blocks :: !FilePath,
    first :: !Int,
    undo :: !(IORef [[Utxo]])
  }

newTail :: Network n -> FilePath -> FilePath -> Int -> IO Tail
newTail net work blocks first = do
  let folder = work </> "tail"
  writer <- newChainWriter net folder 1
  undo <- newIORef []
  return Tail {writer, folder, blocks, first, undo}

-- | Write a block with the undo data in 'undo', and give its places.
writeTail :: (KnownChain n) => Tail -> BlockHeight -> Block n -> IO BlockFileVal
writeTail t _ b = do
  u <- readIORef t.undo
  v <- writeRecords t.writer b (Just u)
  let j = v.block.file
      shift p = Place {file = p.file + t.first, offset = p.offset, size = p.size}
  forM_ [BlockFile, UndoFile] $ \k ->
    createFileLink (t.folder </> fileName k j) (t.blocks </> fileName k (j + t.first))
  return BlockFileVal {block = shift v.block, undo = shift <$> v.undo}

-------------------------------------------------------------------------------
-- The run
-------------------------------------------------------------------------------

-- | The bytes of the files under a folder.
dirSize :: FilePath -> IO Integer
dirSize d = do
  es <- listDirectory d
  sum
    <$> forM
      es
      ( \e -> do
          let p = d </> e
          isDir <- doesDirectoryExist p
          if isDir then dirSize p else getFileSize p
      )

walletJoinBench :: [String] -> IO ()
walletJoinBench args = do
  hSetBuffering stdout LineBuffering
  cfg <- configOf args
  let net = bchRegTest
      sz = sizesOf cfg.shrink
  meta <- ensureData cfg sz net
  dataDir <- makeAbsolute cfg.dataDir
  work <- makeAbsolute cfg.workDir
  removePathForcibly work
  let wblocks = work </> "blocks"
  createDirectoryIfMissing True (wblocks </> "index")
  writeFile (wblocks </> "index" </> "MANIFEST-000002") "manifest"
  names <- listDirectory (dataDir </> "blocks")
  forM_ names $ \f -> createFileLink (dataDir </> "blocks" </> f) (wblocks </> f)
  let chainFiles = length [() | f <- names, "blk" == take 3 f, ".dat" `isExtensionOf` f]
  when (chainFiles /= meta.files) $
    fail "wallet-join: the block files in the data folder are not those of its meta file"
  redis <- connectRedis cfg.redisURL
  _ <- R.runRedis redis R.flushall
  serverInfo <- info redis "server"
  let version =
        C.unpack . fromMaybe "?" $
          maybe (infoField "redis_version" serverInfo) Just (infoField "valkey_version" serverInfo)
  cpu <- C.readFile "/proc/cpuinfo"
  mem <- C.readFile "/proc/meminfo"
  cores <- getNumProcessors
  caps <- getNumCapabilities
  let cpuName = fieldOf "model name" cpu
      memKB = fieldOf "MemTotal" mem
      headOr d = fromMaybe d . listToMaybe
      -- the value after the colon of the first line that starts with a name
      fieldOf name file =
        C.unpack . C.strip . C.drop 1 . C.dropWhile (/= ':') $
          headOr "" [l | l <- C.lines file, name `C.isPrefixOf` l]
  maybe (return ()) (\p -> writeFile p "") cfg.out
  let emit s = putStrLn s >> maybe (return ()) (\p -> appendFile p (s <> "\n")) cfg.out
  emit "# wallet-join: the baseline of the index redesign\n"
  emit $
    printf
      (unlines ["- commit: %s", "- valkey: %s (%s)", "- machine: %s, %d processors, %d capabilities, %s"])
      cfg.commit
      version
      cfg.redisURL
      cpuName
      cores
      caps
      memKB
  emit $
    printf
      "- chain: %s, %d blocks of %d transactions, %d block files, end %s\n"
      meta.layout
      meta.height
      perBlock
      meta.files
      (T.unpack (blockHashToHex meta.end))
  emit $
    printf
      "- sizes: small key %d, large key %d, huge key %d, heavy address %d, loose %d (shrink %d)\n"
      sz.small
      sz.large
      sz.huge
      sz.heavy
      sz.looseAll
      cfg.shrink
  emit $
    unwords
      [ "- one request at a time; time in ms of a request over HTTP on the same machine,",
        "answer read; Valkey figures are medians per request\n"
      ]
  -- the bootstrap
  t0 <- nanos
  done <-
    build
      Build
        { net,
          shared = SharedFolder {blocks = wblocks, index = wblocks </> "index"},
          end = meta.end,
          dbDir = work </> "db",
          buildDir = work </> "build",
          cached = False,
          spanBits = productionSpanBits,
          processors = cfg.procs,
          memory = cfg.memoryMiB * 1024 * 1024,
          checkCoins = \_ _ _ -> pure (Right ()),
          tell = putStrLn . T.unpack
        }
  t1 <- nanos
  removePathForcibly (work </> "build")
  dbBytes <- dirSize (work </> "db")
  let bootSeconds = fromIntegral (t1 - t0) / 1e9 :: Double
      txsInChain = meta.height * perBlock
  emit "\n## Chain, bootstrap, import\n\n| item | value |\n|---|---|"
  emit $
    printf
      "| bootstrap, %d blocks (about %d transactions), %d processors, %d MiB | %.1f s (%.0f blocks/s), %d coins |"
      done.height
      (txsInChain :: Int)
      cfg.procs
      cfg.memoryMiB
      bootSeconds
      (fromIntegral done.height / bootSeconds)
      done.coins
  emit $
    printf
      "| database size after the bootstrap | %.2f GiB (%d bytes) |"
      (fromIntegral dbBytes / 1073741824 :: Double)
      dbBytes
  tailW <- newTail net work wblocks chainFiles
  let scfg = storeConfig net (work </> "db") (Just cfg.redisURL) quiet 1024
  benchStoreWith wblocks scfg (writeTail tailW) $ \store add -> do
    m <- maybe (fail "wallet-join: the store has no fleet member") return store.fleet
    atomically (setHealthy m True)
    bestHash <- Q.getBestBlock store.db >>= maybe (fail "wallet-join: the database has no best block") return
    best <- Q.getBlock store.db bestHash >>= maybe (fail "wallet-join: the database lacks its best block") return
    when (best.height /= fromIntegral meta.height) $ fail "wallet-join: the bootstrap ended at another height"
    -- more blocks of full size: the speed of the import, and a revert
    pays <- newIORef IntMap.empty
    let gen = Gen {fixtures = IntMap.empty, madePays = pays}
        importOne (parent, h) = do
          (b, u) <- makeBlock gen parent h
          return (b, u)
    made <- do
      let go _ _ 0 = return []
          go parent h k = do
            (b, u) <- importOne (parent, h)
            rest <- go b.header (h + 1) (k - 1 :: Int)
            return ((b, u) : rest)
      go best.header (meta.height + 1) cfg.importBlocks
    let addOne (b, u) = writeIORef tailW.undo u >> add b
    ti0 <- nanos
    mapM_ addOne made
    ti1 <- nanos
    let lastMade = fst (last made)
        importSeconds = fromIntegral (ti1 - ti0) / 1e9 :: Double
    awaitTip m lastMade
    emit $
      printf
        "| import of %d blocks of %d transactions | %.2f s: %.2f blocks/s, %.0f transactions/s |"
        cfg.importBlocks
        perBlock
        importSeconds
        (fromIntegral cfg.importBlocks / importSeconds)
        (fromIntegral (cfg.importBlocks * perBlock) / importSeconds)
    tr0 <- nanos
    _ <- runWriterReport store.net store.db quiet (\w -> revertBlock w (headerHash lastMade.header))
    tr1 <- nanos
    emit $ printf "| revert of the last of them | %.1f ms |" (fromIntegral (tr1 - tr0) / 1e6 :: Double)
    addOne (last made)
    awaitTip m lastMade
    -- the tail: small blocks, each on the tip
    tipRef <- newIORef (lastMade.header, meta.height + cfg.importBlocks)
    spareRef <- newIORef (0 :: Int)
    let cb1 = txHash (coinbaseTx 1)
        spareCoin = Utxo {output = TxOut (Satoshi cbValue) hotScript, height = 1, coinbase = True}
        spend script = do
          k <- atomicModifyIORef' spareRef (\n -> (n + 1, n))
          when (k >= spareCount) $ fail "wallet-join: the spare outputs of the first coinbase are used up"
          let spare = OutPoint cb1 (fromIntegral (perBlock - 1 + k))
          return (Tx 1 [TxIn spare "" finalSequence] [TxOut (Satoshi (cbValue - 10000)) script] [] (LockTime 0))
        newBlock touch = do
          (parent, h0) <- readIORef tipRef
          let h = h0 + 1
              cbIn = TxIn nullOutPoint (runPut (putBE (fromIntegral h :: Word32))) finalSequence
              cb = Tx 1 [cbIn] [TxOut (Satoshi 5000000000) hotScript] [] (LockTime 0)
          txs <- case touch of
            Nothing -> return []
            Just a -> (: []) <$> spend (scriptOf a)
          let b = mine parent (cb : txs)
          writeIORef tailW.undo [[spareCoin] | _ <- txs]
          add b
          awaitTip m b
          writeIORef tipRef (b.header, h)
        poolPay addrs = do
          tenure <- awaitKeeping m
          forM_ (zip [0 :: Int ..] addrs) $ \(i, a) -> do
            tx <- spend (scriptOf a)
            rs <- putAll m tenure [(1800000000 + fromIntegral i, tx)]
            unless (all (== Pooled) rs) $ fail "wallet-join: the pool did not take a transaction"
    (port, sock) <- bindRandomPortTCP "127.0.0.1"
    manager <-
      H.newManager
        H.defaultManagerSettings {H.managerResponseTimeout = H.responseTimeoutMicro (600 * 1000000)}
    touches <- newIORef 0
    withAsync (runWebSocket (webConfig store port) sock) $ \server -> do
      link server
      tare <- measureTare redis
      let env =
            Env
              { cfg,
                net,
                sizes = sz,
                manager,
                port,
                redis,
                store,
                member = m,
                tare,
                emit,
                touches,
                newBlock,
                poolPay
              }
      emit "\n## Requests\n"
      emit $
        "| case | requests | median ms | worst ms | Valkey commands | bytes in | bytes out | Valkey us "
          <> "| RocksDB seeks | bodies read | body batches | pages read | answer |"
      emit "|---|---|---|---|---|---|---|---|---|---|---|---|---|"
      forM_ (steps env) $ \case
        Run c
          | null cfg.only || any (`isInfixOf` c.label) cfg.only -> runCase env c
          | otherwise -> return ()
        Do act -> when (null cfg.only || any (`isInfixOf` "pool=1") cfg.only) act
      emit $
        unwords
          [ "\nValkey figures: commands counted are all but INFO (a script's own commands count);",
            "bytes are Valkey's totals less the two INFO requests that read them;",
            "microseconds are Valkey's own time in commands.",
            "Bodies read: from the block files, by the store's counter; body batches: the reads of them by page.",
            "Pages read: pages of trees that the reads of wallets fetched from Valkey, by the store's counter.",
            "Seeks: the store has no counter."
          ]
