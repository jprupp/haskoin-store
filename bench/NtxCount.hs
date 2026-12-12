-- | What the exact transaction counts cost on a real database.
--
-- > haskoin-store-bench ntx-count --db DIR --net btc ADDRESS... [--xpub XPUB ...]
-- >   [--blocks DIR] [--gap N] [--block-cache-mb N] +RTS -N8 -A64m
--
-- @--block-cache-mb@ is the store's setting of the same name (1024 by
-- default; 0 leaves RocksDB's own cache).
--
-- Measures the code behind the two switches @--accurate-ntx@ and
-- @--accurate-filtered-ntx@ of the store: 'distinctTxCount' and
-- 'xPubDistinctTxCount' ("Haskoin.Store.Common") and 'filteredTxCount'
-- ("Haskoin.Store.Web.Binfo"), the functions that the web handlers call, on
-- an existing database, with an empty pool.
--
-- = The database
--
-- @--db DIR@ is the folder of a store's database (the @db@ folder inside the
-- store's folder of its network), best a snapshot or a copy of one, never
-- that of a store that runs. It is opened
-- as the store opens it ('withLayeredReader'), which RocksDB can only do
-- for reading and writing: this mode writes no record, but RocksDB may
-- replay its log and add the column families of the layout, so work on a
-- copy. The version is read first ('storedVersion'): a folder with no
-- database, or a database of a version other than the store's, is refused
-- with the words of the store's own refusal, and nothing is migrated or
-- written.
--
-- = The block files
--
-- The database holds the places of the transactions, not their bodies,
-- which the store reads from the node's block files. @--blocks DIR@ is that
-- folder (the one with the @blk*.dat@ files, which the store is given as
-- its node's), opened for reading only. Without it the rows have no
-- @sent@ and @page50@, which need bodies, and show @-@ for them; the counts
-- of references need none.
--
-- = The wallets
--
-- Every @ADDRESS@ is a plain address; every @--xpub XPUB@ is an extended
-- public key, read as a normal (not segwit) key; @--net@ names the network
-- (@btc@, @bch@, @btc-test@, ...). The balances of an xpub are scanned as
-- the store scans them, with the gap of @--gap@ (32, the store's
-- default). An xpub is never printed in full, only its first 8 characters.
--
-- = The rows
--
-- A row for each address, each xpub alone, and then, when there is more than
-- one, all of them as one wallet. Times are in milliseconds.
--
-- * @addrs@: the addresses counted (for an xpub, those with a history);
-- * @sum@: the sum of the counts of the addresses, which the store answers
--   with when both switches are off (the number in the balances);
-- * @distinct@, @ms1@, @ms2@: the distinct count, and the time of the first
--   read and of the second, which finds the files in the cache of the
--   system and of RocksDB;
-- * @sent@, @ms@: the number of transactions that pass the filter "sent"
--   ('BinfoFilterSent'), as @accurate-filtered-ntx@ counts it: it reads the
--   body of every transaction;
-- * @page50@: the time to read the first page of 50 transactions of the
--   wallet, the work that a request does whatever the switches are.
--
-- The filtered count of a wallet is made as the web handler makes it, with
-- the references read in pages of 1,000. The running balance of the
-- transactions, which the filter does not use, starts from 0.
module NtxCount (ntxCountBench) where

import Conduit (runConduit, sinkList, takeC, (.|))
import Control.Exception (bracket, evaluate, throwIO)
import Control.Monad (forM, unless, when)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.List (nub)
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Haskoin
import Haskoin.Store
import Haskoin.Store.BlockFiles (closeBlockReader, openNodeReader)
import Haskoin.Store.Common (distinctTxCount, xPubDistinctTxCount, xPubTxCount)
import Haskoin.Store.Database.Query.Pooled (emptyPool, pooledRead)
import Haskoin.Store.Database.Version (currentVersion, storedVersion, versionRefusal)
import Haskoin.Store.Web.Binfo (filteredTxCount, getBinfoTxs)
import System.IO (BufferMode (..), hFlush, hSetBuffering, stdout)
import Text.Printf (printf)

-- | What the command line asks for.
data Config = Config
  { db :: !(Maybe FilePath),
    net :: !(Maybe Network),
    addresses :: ![Address],
    xpubs :: ![(String, XPubKey)],
    blocks :: !(Maybe FilePath),
    gap :: !Word32,
    cacheMB :: !Int
  }

-- | Read the command line. The addresses need the network, so they are kept
-- as text until the whole line is read.
configOf :: [String] -> IO Config
configOf args = do
  (dir, files, netName, cacheMB, gap, addrs, keys) <- go Nothing Nothing Nothing 1024 32 [] [] args
  network <- case netName of
    Nothing -> fail "ntx-count: --net NAME is needed"
    Just n -> maybe (fail ("ntx-count: no such network: " <> n)) return (netByName n)
  as <- forM addrs $ \a ->
    maybe (fail ("ntx-count: not an address of " <> network.name <> ": " <> a)) return (textToAddr network (T.pack a))
  ks <- forM keys $ \k ->
    case xPubImport network (T.pack k) of
      Nothing -> fail ("ntx-count: not an extended public key of " <> network.name <> ": " <> take 8 k)
      Just key -> return (take 8 k, key)
  return
    Config
      { db = dir,
        net = Just network,
        addresses = nub as,
        xpubs = ks,
        blocks = files,
        gap = gap,
        cacheMB = cacheMB
      }
  where
    go dir f n c g as ks = \case
      [] -> return (dir, f, n, c, g, reverse as, reverse ks)
      "--db" : v : rest -> go (Just v) f n c g as ks rest
      "--blocks" : v : rest -> go dir (Just v) n c g as ks rest
      "--net" : v : rest -> go dir f (Just v) c g as ks rest
      "--xpub" : v : rest -> go dir f n c g as (v : ks) rest
      "--gap" : v : rest -> number "--gap" v >>= \x -> go dir f n c (fromIntegral (x :: Int)) as ks rest
      "--block-cache-mb" : v : rest -> number "--block-cache-mb" v >>= \x -> go dir f n x g as ks rest
      a@('-' : '-' : _) : _ -> fail ("ntx-count: no such option or no value: " <> a)
      a : rest -> go dir f n c g (a : as) ks rest
    number name v = case reads v of
      [(x, "")] | x >= 0 -> return x
      _ -> fail ("ntx-count: " <> name <> " wants a number, not " <> show v)

-- | A wallet to measure: its label and what the handlers are given for it.
data Part = Part
  { label :: String,
    -- | the addresses with a history, as @baddrs@ of 'getBinfoTxs'
    members :: [Address],
    -- | the sum of the counts of the addresses
    summed :: Word64,
    -- | the distinct count, as a handler asks for it
    count :: IO Word64,
    xbals :: HashMap XPubSpec [XPubBal],
    specs :: [XPubSpec],
    loose :: [Address]
  }

-- | The time of an action, in milliseconds, with its result.
timed :: IO a -> IO (a, Double)
timed act = do
  t0 <- getMonotonicTimeNSec
  r <- act
  t1 <- getMonotonicTimeNSec
  return (r, fromIntegral (t1 - t0) / 1e6)

ntxCountBench :: [String] -> IO ()
ntxCountBench args = do
  hSetBuffering stdout LineBuffering
  cfg <- configOf args
  dir <- maybe (fail "ntx-count: --db DIR is needed") return cfg.db
  network <- maybe (fail "ntx-count: --net NAME is needed") return cfg.net
  when (null cfg.addresses && null cfg.xpubs) $ fail "ntx-count: give an address or an --xpub"
  stored <- storedVersion dir
  case stored of
    Nothing -> fail ("ntx-count: there is no database of the store in " <> dir <> " (and none is made)")
    Just v
      | v == currentVersion -> return ()
      | otherwise -> fail ("ntx-count: " <> versionRefusal False v)
  printf "database %s, version %d, network %s, xpub gap %d\n" dir currentVersion network.name cfg.gap
  let blockCache = if cfg.cacheMB > 0 then Just (cfg.cacheMB * 1024 * 1024) else Nothing
  withLayeredReader network cfg.gap dir blockCache Nothing $ \opened ->
    withBodies network cfg.blocks opened $ \reader -> do
      let q = pooledRead reader emptyPool
          specOf key = XPubSpec {key = key, deriv = DeriveNormal}
      addressParts <- forM cfg.addresses $ \a -> do
        b <- getDefaultBalance q a
        return
          Part
            { label = "address " <> T.unpack (fromMaybe "?" (addrToText network a)),
              members = [a],
              summed = b.txs,
              count = distinctTxCount q [a],
              xbals = HashMap.empty,
              specs = [],
              loose = [a]
            }
      xpubParts <- forM cfg.xpubs $ \(short, key) -> do
        let spec = specOf key
        (bals, ms) <- timed (q.xPubBals spec >>= \bs -> evaluate (length bs) >> return bs)
        let used = filter (not . nullBalance . (.balance)) bals
        printf "scanned xpub %s: %d addresses, %d with a history, %.1f ms\n" short (length bals) (length used) ms
        return
          Part
            { label = "xpub " <> short,
              members = map (.balance.address) used,
              summed = xPubTxCount bals,
              count = xPubDistinctTxCount q bals,
              xbals = HashMap.singleton spec bals,
              specs = [spec],
              loose = []
            }
      let parts = addressParts <> xpubParts
          whole
            | length parts < 2 = []
            | otherwise =
                [ Part
                    { label = "wallet of all " <> show (length parts),
                      members = nub (concatMap (.members) parts),
                      summed = sum (map (.summed) parts),
                      count = distinctTxCount q (nub (concatMap (.members) parts)),
                      xbals = HashMap.unions (map (.xbals) parts),
                      specs = concatMap (.specs) parts,
                      loose = concatMap (.loose) parts
                    }
                ]
      putStrLn . unwords $
        zipWith
          pad
          [28, 7, 12, 12, 9, 9, 12, 9, 9]
          ["wallet", "addrs", "sum", "distinct", "ms1", "ms2", "sent", "ms", "page50" :: String]
      mapM_ (row q (isJust cfg.blocks)) (parts <> whole)
      hFlush stdout

-- | Measure one wallet and print its row.
row :: StoreRead -> Bool -> Part -> IO ()
row q bodies p = do
  (d1, ms1) <- timed (p.count >>= evaluate)
  (d2, ms2) <- timed (p.count >>= evaluate)
  unless (d1 == d2) $ fail ("ntx-count: two reads of " <> p.label <> " differ: " <> show d1 <> " and " <> show d2)
  let page = getBinfoTxs q 50 p.xbals abook sxspecs saddrs baddrs BinfoFilterAll False True 0
      sxspecs = HashSet.fromList p.specs
      saddrs = HashSet.fromList p.loose
      baddrs = HashSet.fromList p.members
      abook = bookOf p
  (sent, ms3, ms4) <-
    if not bodies
      then return (Nothing, Nothing, Nothing)
      else do
        (n, a) <-
          timed $
            filteredTxCount q p.xbals abook sxspecs saddrs baddrs BinfoFilterSent False True 0 >>= evaluate
        (_, b) <-
          timed $
            runConduit (page .| takeC 50 .| sinkList) >>= evaluate . length
        return (Just n, Just a, Just b)
  putStrLn $
    printf
      "%-28s %7d %12d %12d %9.1f %9.1f %12s %9s %9s"
      p.label
      (length p.members)
      p.summed
      d1
      ms1
      ms2
      (maybe "-" show sent)
      (maybe "-" (printf "%.1f") ms3 :: String)
      (maybe "-" (printf "%.1f") ms4 :: String)

-- | Open the node's block files for reading, when given: the bodies of
-- transactions are read from them. The mode of the database is not
-- settled, which would write to it.
withBodies :: Network -> Maybe FilePath -> DatabaseReader -> (DatabaseReader -> IO a) -> IO a
withBodies _ Nothing reader act = act reader
withBodies network (Just folder) reader act =
  bracket
    (openNodeReader network folder >>= either throwIO return)
    closeBlockReader
    (\files -> act reader {blockFiles = Just files})

-- | The address book of a wallet, as the handler makes it: a plain address
-- has no path, an address of an xpub has its key and its place.
bookOf :: Part -> HashMap Address (Maybe BinfoXPubPath)
bookOf p =
  HashMap.fromList [(a, Nothing) | a <- p.loose]
    <> HashMap.fromList
      [ (b.balance.address, Just (BinfoXPubPath spec.key (soft b.path)))
      | (spec, bs) <- HashMap.toList p.xbals,
        b <- bs
      ]
  where
    soft path = fromMaybe (error "ntx-count: a path that is not soft") (toSoft (listToPath path))

-- | A heading, as wide as its column: the first is left-aligned.
pad :: Int -> String -> String
pad w t
  | w == 28 = t <> replicate (w - length t) ' '
  | otherwise = replicate (w - length t) ' ' <> t
