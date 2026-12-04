-- |
-- Module      : Haskoin.Store.Bootstrap.Peers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of the peer-to-peer network, into block and undo files of
-- the store, for a store that has no node of its own to take them from
-- (@docs\/bootstrap.md@, "From the peer-to-peer network"). The bootstrap
-- then runs on those files as on the files of a node: one build, whatever
-- the source.
--
-- = What the network gives, and what is missing
--
-- Peers give headers and blocks, nothing else. A block names the outputs
-- that it spends and says nothing of them: not their amounts, not their
-- scripts, not the height of the block that made them, nor whether a
-- coinbase made them. An undo record holds all four, and the settled
-- files and a validator need them. So this module makes the undo records
-- itself, from the blocks alone.
--
-- = The steps
--
-- 1. __Headers.__ A node of haskoin-node syncs the headers from the peers,
--    checking their work. When it has them, the __target__ is pinned: the
--    best header less a margin, and the chain up to it, written down. It
--    never moves afterwards. The margin is the depth below which the
--    bootstrap runs no script ("hybrid validation"); the tip layer takes
--    the blocks above with every rule.
-- 2. __Blocks.__ The parallel downloader of haskoin-node, in bulk mode,
--    hands each block of the pinned chain over as it arrives, from every
--    peer at once, in any order. One thread appends them to the block
--    files of the store. Every second or 32 MiB, the files are flushed to
--    the drive, then a __journal__ of the blocks written is, then the
--    blocks count as stored: no block waits for a sync of its own. The
--    bytes written are those the peer sent, not the block encoded again.
--    The downloader starts with the node, before the target is known; it
--    takes the peers already online when it starts, and looks again at
--    each tick for the blocks a peer announced before the chain stored
--    their headers, so no peer has to connect again once the target is
--    pinned. A block that it hands over before the target is pinned waits
--    for it, which its memory budget bounds.
-- 3. __Records.__ Each block file is read again, a task for each file on
--    every core. Each output that can be spent leaves a record of what it
--    is (the start of its id, its index, its height and place, whether a
--    coinbase made it, its amount and its script), and each input a record
--    of what it names and where it is. Both go to buckets by the first
--    bits of the id.
-- 4. __Join.__ A bucket is joined in memory: each input finds the output
--    that it spends ('joinBucket'). It refuses an input whose output does
--    not exist (a __missing output__), one whose output is made only later
--    (a __spend before its creation__), a second input of the same output
--    (a __double spend__), and the spend of a coinbase less than 100
--    blocks deep (__coinbase maturity__). The answers go to buckets by the
--    block file of the input.
-- 5. __Undo files.__ For each block file, the undo record of each of its
--    blocks, in the order of their heights, written by the writers of
--    haskoin-core ('undoRecordBytes'), as a node writes it. The same pass
--    checks the amounts: what a transaction spends covers what it pays,
--    and the coinbase claims no more than the subsidy and the __fees__ of
--    its block ('undoOf').
--
-- The folder is then that of a node, and the settled files, the coins,
-- the check and the load of "Haskoin.Store.Bootstrap" run unchanged on
-- it, with the target as their end block.
--
-- = What is trusted
--
-- The proof of work of the headers, checked by the node while it syncs
-- and again by the headers step of the bootstrap. Each block is checked
-- against its header by the peer process of haskoin-node (the merkle
-- root), and again by the scan. The undo records made here are checked by
-- the join of the settled files and the digests of the spent outputs, as
-- those of a node are. The scripts of the blocks up to the target are not
-- run: that is the hybrid rule.
--
-- With no node to ask and no commitment that haskoin-core pins at the
-- target, nobody confirms the coins: the hand-over says @Unconfirmed@.
--
-- = Starting again
--
-- The headers are in a database of the temporary folder, and the target
-- and its chain in a file there. At a start, the journal says which
-- blocks are on the drive; the block files are cut back to the end of
-- the last block that it names, and the downloader is told that it has
-- those blocks ('Haskoin.Node.Application.blockStatus'): they are never
-- asked for again. Steps 3 to 5 read only the files, and run again from
-- nothing after a stop.
module Haskoin.Store.Bootstrap.Peers
  ( PeerSource (..),
    peerSource,
    PeersError (..),
    fetchFromPeers,
    Phase (..),
    phaseName,
    peersMarker,
    readTarget,

    -- * Pure parts
    Made (..),
    Wanted (..),
    Resolved (..),
    Shape (..),
    blockRecords,
    decodeMade,
    decodeWanted,
    decodeResolved,
    decodeShapes,
    encodeResolved,
    joinBucket,
    undoOf,
    coinbaseMaturity,
    bucketOf,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar
  ( MVar,
    modifyMVar,
    newEmptyMVar,
    newMVar,
    putMVar,
    readMVar,
    takeMVar,
    withMVar,
  )
import Control.Concurrent.STM
  ( TBQueue,
    TVar,
    atomically,
    modifyTVar',
    newTBQueueIO,
    newTVarIO,
    check,
    readTBQueue,
    readTVar,
    registerDelay,
    tryReadTBQueue,
    writeTBQueue,
  )
import Control.Exception (Exception, evaluate, finally, mask, throwIO)
import Control.Monad (forM, forM_, unless, when)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Short (fromShort)
import Data.Bytes.Get (runGetS)
import Data.Bytes.Serial (deserialize)
import Data.Default (def)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize qualified as S
import Data.Set qualified as Set
import Data.Vector qualified as V
import Data.Word (Word32, Word64, Word8)
import Database.RocksDB (Config (..), withDB)
import GHC.Clock (getMonotonicTime)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    BlockNode (..),
    ChainFamily (..),
    Network (..),
    NetworkAddress (..),
    OutPoint (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    computeSubsidy,
    genesisBlock,
    headerHash,
    inetHostAddress,
    txHash,
  )
import Haskoin.Network.Protocol qualified as P
import Haskoin.Node
  ( Application (..),
    ApplicationFor (..),
    Node (..),
    NodeConfig (..),
    WithConnection,
    chainGetAncestorEither,
    chainGetBest,
    chainGetParents,
    chainHasHeaders,
    noApplication,
    nullApplication,
    withNode,
  )
import Haskoin.Store.Log (LogLevel (..), Logger (..), nodeLogger)
import Haskoin.Node.Download
  ( BulkParams (..),
    DownloadConfig (..),
    DownloadStats,
    Mode (..),
    Params (..),
    defaultBulk,
    downloadStats,
    params,
    withDownloader,
  )
import Haskoin.Store.Settled.Build.Drive (removeIfThere, syncFile, syncFolder, writeDurably)
import Haskoin.Store.Settled.Node.BlocksFolder (Kind (..), fileName, pooled)
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Store.NodeFiles (diskMagic, undoRecordBytes)
import NQE (withPublisher)
import Network.Socket (SockAddr)
import System.Directory
  ( createDirectoryIfMissing,
    doesFileExist,
    getFileSize,
    listDirectory,
    removePathForcibly,
  )
import System.FilePath ((</>))
import System.IO (BufferMode (..), Handle, IOMode (..), hClose, hFlush, hSetBuffering, openBinaryFile)
import System.Posix.Files (setFileSize)
import Text.Read (readMaybe)

-- | The peers of a bootstrap from the network, and how to reach them.
data PeerSource = PeerSource
  { -- | peers to connect to, as haskoin-node names them: @host:port@, or
    -- @unix:PATH@ for a Unix socket
    peers :: ![String],
    -- | look for more peers on the network (its seeds and what peers say)
    discover :: !Bool,
    -- | the most peers at once
    maxPeers :: !Int,
    connect :: !(SockAddr -> WithConnection),
    -- | BIP 324 on Bitcoin
    v2Transport :: !Bool,
    -- | the memory budget of the downloader: blocks in flight and blocks
    -- not yet written, in bytes
    budget :: !Int,
    -- | seconds without a new block written before the bootstrap gives up
    patience :: !Int,
    logger :: !Logger,
    -- | told what the downloader did, every second while it runs
    watch :: !(DownloadStats -> IO ())
  }

-- | Peers through the connections of haskoin-node, eight at most, with
-- the default budget of its downloader, ten minutes of patience and no
-- log: those given, and those found on the network if the flag is set.
peerSource :: (SockAddr -> WithConnection) -> [String] -> Bool -> PeerSource
peerSource connect peers discover =
  PeerSource
    { peers,
      discover,
      maxPeers = 8,
      connect,
      v2Transport = False,
      budget = defaultBulk.budget,
      patience = 600,
      logger = Logger {level = LevelError, source = "", push = \_ -> pure ()},
      watch = \_ -> pure ()
    }

-- | Why a bootstrap from the network stopped.
data PeersError
  = -- | the network has no disk magic that haskoin-core knows
    PeersNoMagic
  | -- | no block was written for so many seconds: the blocks stored, of how many
    PeersStalled !Int !Int !Int
  | -- | a file of this module is not what it must be: which, and why
    PeersBadFile !FilePath !String
  | -- | An input spends an output that no transaction of the chain makes:
    -- the height of its block, the position of its transaction there,
    -- and its own position.
    MissingOutput !BlockHeight !Word32 !Word32
  | -- | An input spends an output that is made only at or after it: the
    -- input, then the height of the first output of that name.
    SpentBeforeCreated !BlockHeight !Word32 !Word32 !BlockHeight
  | -- | Two inputs spend the same output: the first, then the second.
    DoubleSpend !(BlockHeight, Word32, Word32) !(BlockHeight, Word32, Word32)
  | -- | An input spends a coinbase of fewer than 100 blocks below it: the
    -- input, then the height of the coinbase
    -- (@bad-txns-premature-spend-of-coinbase@).
    ImmatureCoinbase !BlockHeight !Word32 !Word32 !BlockHeight
  | -- | A transaction pays more than it spends (@bad-txns-in-belowout@):
    -- its height and position.
    NegativeFee !BlockHeight !Word32
  | -- | Amounts out of the range of money, in the outputs or the inputs
    -- of a transaction (@bad-txns-txouttotal-toolarge@,
    -- @bad-txns-inputvalues-outofrange@): its height and position.
    AmountOutOfRange !BlockHeight !Word32
  | -- | The coinbase of a block claims more than the subsidy and the fees
    -- (@bad-cb-amount@): the height, what it claims, what it may.
    CoinbaseTooLarge !BlockHeight !Word64 !Word64
  deriving (Eq, Show)

instance Exception PeersError

-- | @COINBASE_MATURITY@ of @consensus\/consensus.h@, the same on both
-- networks: a coinbase output is spent 100 blocks above its own at least.
coinbaseMaturity :: BlockHeight
coinbaseMaturity = 100

-- | @MAX_MONEY@ of @consensus\/amount.h@.
maxMoney :: Word64
maxMoney = 21000000 * 100000000

-- | The marker of a complete fetch, in the folder of the temporary files.
peersMarker :: FilePath -> FilePath
peersMarker build = build </> "peers-taken"

-- | The file of the target: its height then the hashes of its chain from
-- the first block of the network, 32 bytes each.
targetPath :: FilePath -> FilePath
targetPath build = build </> "peers-target"

-- | The pinned chain, the first block of the network first, if it was
-- pinned.
readTarget :: FilePath -> IO (Maybe (V.Vector BlockHash))
readTarget build = do
  let path = targetPath build
  there <- doesFileExist path
  if not there
    then pure Nothing
    else do
      bytes <- B.readFile path
      either (throwIO . PeersBadFile path) (pure . Just . V.fromList) (mapM S.decode (records 32 bytes))

-- | The steps of a fetch after the download, which tell their progress
-- apart: steps 3 to 5 of the head of the module.
data Phase
  = -- | step 3: each block file read again, for its records
    Records
  | -- | step 4: each bucket of the join
    Join
  | -- | step 5: each undo file written
    Undo
  deriving (Eq, Show)

-- | What a phase says of itself, with what it counts: @records, files@.
phaseName :: Phase -> (String, String)
phaseName = \case
  Records -> ("records", "files")
  Join -> ("join", "buckets")
  Undo -> ("undo files", "files")

-- | Fetches the chain of the peers into block and undo files of a folder:
-- see the head of the module. Gives the block of the target, which is to
-- be the end block of the bootstrap. With the marker of a complete fetch,
-- it reads the target and does nothing else. The first action is told how
-- many blocks are written, of how many. The second is told, after the
-- download, how many files (or buckets, in the join) of a 'Phase' are
-- done, of how many: one call for each file, from the thread of the task
-- that finished it, so from every core, in any order of the counts. Throws a 'PeersError', or the
-- 'IOError' of a file.
fetchFromPeers ::
  Network ->
  PeerSource ->
  -- | how many blocks below the best header the target is
  Int ->
  -- | tasks at once
  Int ->
  -- | the memory to use, in bytes
  Int ->
  -- | the folder of the block files of the store
  FilePath ->
  -- | the folder of the temporary files
  FilePath ->
  (Int -> Int -> IO ()) ->
  (Phase -> Int -> Int -> IO ()) ->
  IO BlockHash
fetchFromPeers net source margin cores memory target build report phased = do
  magic <- maybe (throwIO PeersNoMagic) pure (diskMagic net)
  mapM_ (createDirectoryIfMissing True) [target, build, work]
  done <- doesFileExist (peersMarker build)
  chain <-
    if done
      then readTarget build >>= maybe (throwIO (PeersBadFile (targetPath build) "no target")) pure
      else do
        chain <- download net source margin magic target build report
        entries <- readJournal (work </> "journal")
        undoFiles net magic cores memory target work entries phased
        syncFolder target
        removePathForcibly (work </> "join")
        writeDurably (peersMarker build) "haskoin-store peers 1\n"
        pure chain
  maybe (throwIO (PeersBadFile (targetPath build) "an empty target")) pure (lastOf chain)
  where
    work = build </> "peers"
    lastOf v = if V.null v then Nothing else Just (V.last v)

-- | A block in the block files: its height, its file, where its bytes
-- start after the frame, their size, its hash. 48 bytes in the journal.
data Entry = Entry
  { height :: !Word32,
    file :: !Word32,
    offset :: !Word32,
    size :: !Word32,
    hash :: !BlockHash
  }

entrySize :: Int
entrySize = 48

putEntry :: Entry -> ByteString
putEntry e = B.pack (concatMap beBytes [e.height, e.file, e.offset, e.size]) <> S.encode e.hash

-- | The entries of the journal: a record cut by a stop is left out.
readJournal :: FilePath -> IO [Entry]
readJournal path = do
  there <- doesFileExist path
  bytes <- if there then B.readFile path else pure B.empty
  forM (records entrySize bytes) $ \r ->
    case S.decode (B.drop 16 r) of
      Right hash -> pure (Entry (be32 r 0) (be32 r 4) (be32 r 8) (be32 r 12) hash)
      Left e -> throwIO (PeersBadFile path e)

-- | The largest a block file grows, as Bitcoin Core's.
maxFileSize :: Int
maxFileSize = 128 * 1024 * 1024

-- | Steps 1 and 2: the headers, the target, and the blocks into the
-- files. Gives the pinned chain.
download ::
  Network -> PeerSource -> Int -> Word32 -> FilePath -> FilePath -> (Int -> Int -> IO ()) -> IO (V.Vector BlockHash)
download net source margin magic target build report = do
  withDB (work </> "headers") def {createIfMissing = True} $ \db ->
    withPublisher $ \pub -> do
      let cfg =
            NodeConfig
              { maxPeers = source.maxPeers,
                db,
                cf = Nothing,
                peers = source.peers,
                discover = source.discover,
                address = NetworkAddress 0 (inetHostAddress 0 0),
                net,
                pub,
                timeout = 120,
                maxPeerLife = 48 * 3600,
                connect = source.connect,
                logger = nodeLogger source.logger,
                permissions = mempty,
                listen = [],
                maxInbound = 0,
                v2Transport = source.v2Transport,
                application = noApplication net
              }
      withNode cfg $ \node -> do
        entries <- recover
        let have = Set.fromList (map (.hash) entries)
            heights = IntSet.fromList [fromIntegral e.height | e <- entries]
            stored = IntSet.size (IntSet.delete 0 heights)
            app = ApplicationFor $ \_ ->
              (nullApplication net)
                { blockStatus = \h -> pure (if Set.member h have then P.HaveData else P.HeaderOnly)
                }
        count <- newTVarIO stored
        -- The downloader starts with the node, before the headers: its
        -- blocks wait for the target, within its budget.
        target' <- newEmptyMVar
        queue <- newTBQueueIO 64
        -- the bytes as the peer sent them are the block's serialization:
        -- written as they are, never encoded again
        let keep height block bytes = do
              chain <- readMVar target'
              let h = headerHash block.header
                  wanted = V.length chain - 1
              when (height >= 1 && fromIntegral height <= wanted && chain V.! fromIntegral height == h) $
                atomically (writeTBQueue queue (height, h, bytes))
            config =
              DownloadConfig
                { node,
                  events = pub,
                  net,
                  application = app,
                  store = keep,
                  workers = 0,
                  downloadParams = (params net) {bulk = withBudget source.budget},
                  startMode = Bulk,
                  logger = nodeLogger source.logger
                }
        writing <- newWriter magic target work entries
        withAsync (writer writing queue count) $ \w -> do
          link w
          withDownloader config $ \dl -> do
            chain <- pinned node
            putMVar target' chain
            let wanted = V.length chain - 1
            report stored wanted
            unless (stored >= wanted) (waitFor dl count wanted stored)
            pure chain
  where
    -- the target, from its file or from the headers of the node
    pinned node =
      readTarget build >>= \case
        Just chain -> pure chain
        Nothing -> do
          best <- synced node (0 :: Int) Nothing
          let height = fromIntegral (max 0 (fromIntegral best.height - margin)) :: BlockHeight
          at <-
            chainGetAncestorEither node.chain height best >>= \case
              Right (Just a) -> pure a
              Right Nothing -> throwIO (PeersBadFile "headers" "no ancestor")
              Left e -> throwIO (PeersBadFile "headers" e)
          parents <- chainGetParents node.chain 1 at
          let genesis = headerHash net.genesisHeader
              chain = V.fromList (genesis : map (headerHash . (.header)) (parents <> [at | at.height > 0]))
          unless (V.length chain == fromIntegral height + 1) $
            throwIO (PeersBadFile "headers" "the chain of the target has a gap")
          writeDurably (targetPath build) (B.concat (map S.encode (V.toList chain)))
          pure chain
    -- the best header, once the node has the headers of its peers and
    -- they did not change for two seconds
    synced node quiet seen = do
      has <- chainHasHeaders node.chain
      best <- chainGetBest node.chain
      let same = (headerHash . (.header) <$> seen) == Just (headerHash best.header)
      if has && same && quiet >= 8
        then pure best
        else threadDelay 250000 >> synced node (if has && same then quiet + 1 else 0) (Just best)
    -- the blocks that the journal names, with the files cut back to them
    recover = do
      entries <- readJournal (work </> "journal")
      names <- listDirectory target
      let ends = IntMap.fromListWith max [(fromIntegral e.file, fromIntegral (e.offset + e.size)) | e <- entries]
      forM_ [n | n <- names, take 3 n `elem` ["blk", "rev"]] $ \name ->
        case (take 3 name, readMaybe (take 5 (drop 3 name))) of
          ("blk", Just number) | Just end <- IntMap.lookup number ends -> setFileSize (target </> name) end
          _ -> removeIfThere (target </> name)
      when (net.chain == Bitcoin) (B.writeFile (target </> "xor.dat") (B.replicate 8 0))
      let path = work </> "journal"
      there <- doesFileExist path
      when there (setFileSize path (fromIntegral (length entries * entrySize)))
      if null entries
        then do
          -- the first block of the network, which no peer is asked for
          let genesis = S.encode (genesisBlock net)
              frame = B.pack (beBytes magic <> reverse (beBytes (fromIntegral (B.length genesis))))
              entry = Entry 0 0 8 (fromIntegral (B.length genesis)) (headerHash net.genesisHeader)
          B.writeFile (target </> fileName BlockFile 0) (frame <> genesis)
          syncFile (target </> fileName BlockFile 0)
          writeDurably path (putEntry entry)
          pure [entry]
        else pure entries
    work = build </> "peers"
    waitFor dl count wanted from = go from =<< getMonotonicTime
      where
        -- at each sync of the writer, or each second without one
        go before since = do
          timer <- registerDelay 1000000
          now <- atomically $ do
            n <- readTVar count
            late <- readTVar timer
            check (n /= before || late)
            pure n
          downloadStats dl >>= source.watch
          report now wanted
          clock <- getMonotonicTime
          if now >= wanted
            then pure ()
            else
              if now > before
                then go now clock
                else
                  if clock - since > fromIntegral source.patience
                    then throwIO (PeersStalled source.patience now wanted)
                    else go before since

-- | The state of the one thread that writes blocks.
data Writer = Writer
  { magic :: !Word32,
    target :: !FilePath,
    journal :: !Handle,
    journalPath :: !FilePath,
    current :: !(Maybe (Int, Handle, Int)),
    nextFile :: !Int,
    -- | entries written and not yet synced
    pending :: ![Entry],
    pendingBytes :: !Int,
    lastSync :: !Double,
    heights :: !IntSet.IntSet
  }

newWriter :: Word32 -> FilePath -> FilePath -> [Entry] -> IO Writer
newWriter magic target work entries = do
  journal <- openBinaryFile (work </> "journal") AppendMode
  hSetBuffering journal (BlockBuffering Nothing)
  now <- getMonotonicTime
  let lastFile = maximum (0 : [fromIntegral e.file | e <- entries])
  -- the last file takes more blocks, if it is not full
  current <- do
    let path = target </> fileName BlockFile lastFile
    size <- fromIntegral <$> getFileSize path
    if size < maxFileSize
      then do
        h <- openBinaryFile path AppendMode
        hSetBuffering h (BlockBuffering Nothing)
        pure (Just (lastFile, h, size))
      else pure Nothing
  pure
    Writer
      { magic,
        target,
        journal,
        journalPath = work </> "journal",
        current,
        nextFile = lastFile + 1,
        pending = [],
        pendingBytes = 0,
        lastSync = now,
        heights = IntSet.fromList [fromIntegral e.height | e <- entries]
      }

-- | Writes the blocks of the queue, syncs every second or 32 MiB, and
-- when the queue is empty. A block of a height already written is
-- dropped. The files are closed however it ends, as a stop does: what
-- was not synced is cut away by the next start.
writer :: Writer -> TBQueue (BlockHeight, BlockHash, ByteString) -> TVar Int -> IO ()
writer w0 queue count = do
  latest <- newIORef w0
  go latest w0 `finally` (readIORef latest >>= closeAll)
  where
    closeAll w = do
      hClose w.journal
      forM_ w.current (\(_, h, _) -> hClose h)
    go latest w = do
      writeIORef latest w
      atomically (tryReadTBQueue queue) >>= \case
        Nothing -> do
          w' <- if null w.pending then pure w else sync w
          writeIORef latest w'
          atomically (readTBQueue queue) >>= block w' >>= go latest
        Just item -> do
          w' <- block w item
          now <- getMonotonicTime
          if w'.pendingBytes >= 32 * 1024 * 1024 || now - w'.lastSync >= 1
            then sync w' >>= go latest
            else go latest w'
    block w (height, hash, bytes)
      | IntSet.member (fromIntegral height) w.heights = pure w
      | otherwise = do
          let size = B.length bytes
          (number, h, at) <- case w.current of
            Just c@(_, _, used) | used + size + 8 <= maxFileSize -> pure c
            _ -> do
              forM_ w.current $ \(n, h, _) -> do
                hClose h
                syncFile (w.target </> fileName BlockFile n)
              h <- openBinaryFile (w.target </> fileName BlockFile w.nextFile) AppendMode
              hSetBuffering h (BlockBuffering Nothing)
              pure (w.nextFile, h, 0)
          let frame = B.pack (beBytes w.magic <> reverse (beBytes (fromIntegral size)))
          B.hPut h frame
          B.hPut h bytes
          let entry = Entry height (fromIntegral number) (fromIntegral (at + 8)) (fromIntegral size) hash
          pure
            w
              { current = Just (number, h, at + 8 + size),
                nextFile = max w.nextFile (number + 1),
                pending = entry : w.pending,
                pendingBytes = w.pendingBytes + size + 8,
                heights = IntSet.insert (fromIntegral height) w.heights
              }
    sync w = do
      forM_ w.current $ \(n, h, _) -> do
        hFlush h
        syncFile (w.target </> fileName BlockFile n)
      B.hPut w.journal (B.concat (map putEntry (reverse w.pending)))
      hFlush w.journal
      syncFile w.journalPath
      atomically (modifyTVar' count (+ length w.pending))
      now <- getMonotonicTime
      pure w {pending = [], pendingBytes = 0, lastSync = now}

-- | The buckets of the join: by the first twelve bits of an id.
bucketCount :: Int
bucketCount = 4096

-- | The bucket of a key of the join.
bucketOf :: ByteString -> Int
bucketOf key = (byteAt key 0 `shiftL` 4) .|. (byteAt key 1 `shiftR` 4)

-- | An output that can be spent: the key of the join (the first 12
-- bytes of the id of its transaction and its index), the height of its
-- block, the position of its transaction there, whether it is of a
-- coinbase, its amount and its script. 37 bytes and the script in a
-- bucket file.
data Made = Made
  { key :: !ByteString,
    height :: !Word32,
    position :: !Word32,
    coinbase :: !Bool,
    value :: !Word64,
    script :: !ByteString
  }
  deriving (Eq, Show)

-- | An input: the key of the output that it names, the height of its
-- block, the block file of that block, the position of its transaction
-- in the block and its own in the transaction. 32 bytes in a bucket file.
data Wanted = Wanted
  { key :: !ByteString,
    height :: !Word32,
    file :: !Word32,
    position :: !Word32,
    input :: !Word32
  }
  deriving (Eq, Show)

-- | An input with what it spends: the block file, the height, the
-- transaction and the input, then the height of the block that made the
-- output, whether a coinbase made it, its amount and its script. 33
-- bytes and the script in a bucket file.
data Resolved = Resolved
  { file :: !Word32,
    height :: !Word32,
    position :: !Word32,
    input :: !Word32,
    made :: !Word32,
    coinbase :: !Bool,
    value :: !Word64,
    script :: !ByteString
  }
  deriving (Eq, Show)

-- | What the undo record of a block needs of the block, and what the
-- check of its amounts does: its height, the block before, and for each
-- transaction the count of its inputs and the total of its outputs (one
-- more than @maxMoney@ for any total above it).
data Shape = Shape
  { height :: !Word32,
    previous :: !BlockHash,
    txs :: ![(Word32, Word64)]
  }
  deriving (Eq, Show)

-- | A script that no input can spend, which the nodes keep out of their
-- coins (@CScript::IsUnspendable@): it starts with @OP_RETURN@, or is
-- longer than 10,000 bytes. An input that names such an output finds it
-- missing, as in the node.
unspendable :: ByteString -> Bool
unspendable script = B.take 1 script == B.singleton 0x6a || B.length script > 10000

-- | The records of a block of a block file at a height: those of its
-- outputs and of its inputs, each with its bucket, and its shape.
blockRecords :: Word32 -> Word32 -> Block -> ([(Int, ByteString)], [(Int, ByteString)], Shape)
blockRecords file height block = (made, wanted, shape)
  where
    txs = zip [0 :: Word32 ..] block.txs
    made =
      [ (bucketOf key, encodeMade (Made key height position (position == 0) out.value out.script))
      | (position, tx) <- txs,
        let prefix = prefixOf (txHash tx),
        (index, out) <- zip [0 :: Word32 ..] tx.outputs,
        not (unspendable out.script),
        let key = prefix <> B.pack (beBytes index)
      ]
    wanted =
      [ (bucketOf key, encodeWanted (Wanted key height file position n))
      | (position, tx) <- drop 1 txs,
        (n, i) <- zip [0 ..] tx.inputs,
        let key = prefixOf i.outpoint.hash <> B.pack (beBytes i.outpoint.index)
      ]
    shape = Shape height block.header.prev [(fromIntegral (length tx.inputs), total tx) | (_, tx) <- txs]
    total tx = fromInteger (min (toInteger maxMoney + 1) (sum [toInteger o.value | o <- tx.outputs]))

-- The records are written at their exact size with 'B.pack', with no
-- builder: the first buffer of a builder is a large object for the
-- runtime, allocated under a lock that every core shares.

encodeMade :: Made -> ByteString
encodeMade m =
  B.concat
    [ m.key,
      B.pack (beBytes m.height <> beBytes m.position <> [flag m.coinbase] <> be64Bytes m.value),
      B.pack (beBytes (fromIntegral (B.length m.script))),
      m.script
    ]

encodeWanted :: Wanted -> ByteString
encodeWanted w = w.key <> B.pack (concatMap beBytes [w.height, w.file, w.position, w.input])

-- | The bytes of a resolved input in its bucket file.
encodeResolved :: Resolved -> ByteString
encodeResolved r =
  B.concat
    [ B.pack (concatMap beBytes [r.file, r.height, r.position, r.input, r.made]),
      B.pack (flag r.coinbase : be64Bytes r.value <> beBytes (fromIntegral (B.length r.script))),
      r.script
    ]

encodeShape :: Shape -> ByteString
encodeShape s =
  B.concat
    [ B.pack (beBytes s.height),
      S.encode s.previous,
      B.pack (beBytes (fromIntegral (length s.txs))),
      B.pack (concat [beBytes n <> be64Bytes v | (n, v) <- s.txs])
    ]

-- | Records of a bucket file, each with a script of the length that its
-- fixed part ends with.
scripted :: Int -> ByteString -> Either String [(ByteString, ByteString)]
scripted fixed = go []
  where
    go acc bytes
      | B.null bytes = Right (reverse acc)
      | B.length bytes < fixed = Left "a record is cut"
      | otherwise =
          let size = fromIntegral (be32 bytes (fixed - 4))
              (record, rest) = B.splitAt (fixed + size) bytes
           in if B.length record < fixed + size
                then Left "the script of a record is cut"
                else go ((B.take fixed record, B.drop fixed record) : acc) rest

-- | The outputs of a bucket file.
decodeMade :: ByteString -> Either String [Made]
decodeMade bytes = map made <$> scripted 37 bytes
  where
    made (r, script) = Made (B.take 16 r) (be32 r 16) (be32 r 20) (byteAt r 24 == (1 :: Word8)) (be64 r 25) script

-- | The inputs of a bucket file.
decodeWanted :: ByteString -> Either String [Wanted]
decodeWanted bytes
  | B.length bytes `mod` 32 /= 0 = Left "a record of an input is cut"
  | otherwise = Right [Wanted (B.take 16 r) (be32 r 16) (be32 r 20) (be32 r 24) (be32 r 28) | r <- records 32 bytes]

-- | The resolved inputs of a bucket file.
decodeResolved :: ByteString -> Either String [Resolved]
decodeResolved bytes = map resolved <$> scripted 33 bytes
  where
    resolved (r, script) =
      Resolved (be32 r 0) (be32 r 4) (be32 r 8) (be32 r 12) (be32 r 16) (byteAt r 20 == (1 :: Word8)) (be64 r 21) $
        script

-- | The shapes of a file of shapes.
decodeShapes :: ByteString -> Either String [Shape]
decodeShapes = go []
  where
    go acc bytes
      | B.null bytes = Right (reverse acc)
      | B.length bytes < 40 = Left "a shape is cut"
      | otherwise = do
          previous <- S.decode (B.take 32 (B.drop 4 bytes))
          let count = fromIntegral (be32 bytes 36)
              (body, rest) = B.splitAt (count * 12) (B.drop 40 bytes)
          unless (B.length body == count * 12) (Left "the transactions of a shape are cut")
          let txs = [(be32 r 0, be64 r 4) | r <- records 12 body]
          go (Shape (be32 bytes 0) previous txs : acc) rest

-- | Each input of a bucket with the output that it spends: the latest
-- output of its name made before it, in an earlier block or earlier in
-- its own block (anywhere else in its own block on Bitcoin Cash, whose
-- blocks are in the order of the ids, when the flag is set). Two
-- coinbases of Bitcoin have the ids of earlier ones (BIP 30): the later
-- one is the output. Refuses, with the first input in the order of the
-- chain that fails: a 'MissingOutput', a 'SpentBeforeCreated', a
-- 'DoubleSpend', an 'ImmatureCoinbase'.
joinBucket :: Bool -> [Made] -> [Wanted] -> Either PeersError [Resolved]
joinBucket anyOrder made wanted = go Map.empty [] (sortOn order wanted)
  where
    byKey :: Map ByteString [Made]
    byKey = Map.fromListWith (<>) [(m.key, [m]) | m <- made]
    order (w :: Wanted) = (w.height, w.position, w.input)
    before (w :: Wanted) (m :: Made) =
      m.height < w.height
        || (m.height == w.height && m.position /= w.position && (anyOrder || m.position < w.position))
    latest m (n :: Made) = if (n.height, n.position) > (m.height, m.position) then n else m
    go _ acc [] = Right acc
    go spent acc (w : ws) = case Map.findWithDefault [] w.key byKey of
      [] -> Left (MissingOutput w.height w.position w.input)
      ms@(m0 : _) -> case filter (before w) ms of
        [] -> Left (SpentBeforeCreated w.height w.position w.input (foldl' min m0.height (map (.height) ms)))
        e : es -> do
          let m = foldl' latest e es
              mark = (w.key, m.height, m.position)
          forM_ (Map.lookup mark spent) $ \first -> Left (DoubleSpend first (order w))
          when (m.coinbase && w.height - m.height < coinbaseMaturity) $
            Left (ImmatureCoinbase w.height w.position w.input m.height)
          let r = Resolved w.file w.height w.position w.input m.height m.coinbase m.value m.script
          go (Map.insert mark (order w) spent) (r : acc) ws

-- | The spent outputs of a block for its undo record, from its shape and
-- the resolved inputs of its block file by height, transaction and
-- input; and the check of its amounts, in the order of
-- @Consensus::CheckTxInputs@ and @ConnectBlock@ of both nodes: the
-- inputs and the outputs of each transaction within the range of money,
-- the outputs no more than the inputs, and the coinbase no more than the
-- subsidy and the fees of the block.
undoOf :: Network -> Map (Word32, Word32, Word32) Resolved -> Shape -> Either PeersError [[Utxo]]
undoOf net found shape = do
  spent <- forM (drop 1 (zip [0 ..] shape.txs)) $ \(position, (inputs, out)) -> do
    coins <- forM (take (fromIntegral inputs) [0 ..]) $ \n ->
      maybe (Left (MissingOutput shape.height position n)) Right (Map.lookup (shape.height, position, n) found)
    let total = sum [toInteger r.value | r <- coins]
    when (out > maxMoney || total > toInteger maxMoney) (Left (AmountOutOfRange shape.height position))
    when (total < toInteger out) (Left (NegativeFee shape.height position))
    pure ([Utxo (TxOut r.value r.script) r.made r.coinbase | r <- coins], total - toInteger out)
  case shape.txs of
    (_, claim) : _ -> do
      when (claim > maxMoney) (Left (AmountOutOfRange shape.height 0))
      let allowed = toInteger (computeSubsidy net shape.height) + sum (map snd spent)
      when (toInteger claim > allowed) $
        Left (CoinbaseTooLarge shape.height claim (fromInteger (min allowed (toInteger (maxBound :: Word64)))))
    [] -> Left (PeersBadFile "shapes" ("block " <> show shape.height <> " has no transaction"))
  pure (map fst spent)

-- | Buckets in memory, written to their files by whoever fills them past
-- a limit: a write of a bucket for each limit of records, not for each
-- block.
data Spill = Spill
  { folder :: !FilePath,
    -- | what the records of one set of buckets may cost ('recordCost')
    limit :: !Int,
    -- | the set that fills, and what its records cost
    held :: !(MVar (IntMap [ByteString], Int)),
    -- | taken while a set is written
    flushing :: !(MVar ())
  }

newSpill :: FilePath -> Int -> IO Spill
newSpill folder limit = do
  createDirectoryIfMissing True folder
  Spill folder limit <$> newMVar (IntMap.empty, 0) <*> newMVar ()

-- | Adds records to the buckets, and writes them all out when they pass
-- the limit. The buckets are evaluated before they are kept: left as a
-- thunk, they kept every list of records given to them, with its pairs
-- and the unevaluated numbers of its buckets.
--
-- At most two sets of buckets exist at once: the one being written, and
-- the one that fills meanwhile. A thread that fills the second waits for
-- the first to be written before it lets the others go on, so the
-- records in memory never pass twice the limit.
spill :: Spill -> [(Int, ByteString)] -> IO ()
spill s items = mask $ \restore -> do
  full <- modifyMVar s.held $ \(held, size) -> do
    let !held' = foldl' (\m (!k, !b) -> IntMap.insertWith (\_ old -> b : old) k [b] m) held items
        !size' = size + sum [recordCost b | (_, b) <- items]
    if size' < s.limit
      then pure ((held', size'), Nothing)
      else do
        -- the last write must be done before the next set fills
        takeMVar s.flushing
        pure ((IntMap.empty, 0), Just held')
  forM_ full $ \held -> restore (writeOut s held) `finally` putMVar s.flushing ()

-- | Appends each bucket to its file, in the order of the records.
writeOut :: Spill -> IntMap [ByteString] -> IO ()
writeOut s held =
  forM_ (IntMap.toList held) $ \(k, bytes) -> B.appendFile (s.folder </> show k) (B.concat (reverse bytes))

-- | Writes out what is left, once every task is done.
drain :: Spill -> IO ()
drain s = do
  held <- modifyMVar s.held (\(held, _) -> pure ((IntMap.empty, 0), held))
  withMVar s.flushing (\() -> writeOut s held)

-- | Steps 3 to 5: the records, the join and the undo files, from nothing.
undoFiles ::
  Network -> Word32 -> Int -> Int -> FilePath -> FilePath -> [Entry] -> (Phase -> Int -> Int -> IO ()) -> IO ()
undoFiles net magic cores memory target work entries phased = do
  scanned <- newIORef 0
  joins <- newIORef 0
  undos <- newIORef 0
  removePathForcibly join
  let byFile = IntMap.fromListWith (<>) [(fromIntegral e.file, [e]) | e <- entries]
      -- The buckets of a step take a quarter of the memory: two sets of
      -- buckets at once in step 3 (outputs and inputs), each filling
      -- while the last is written ('spill'), so four limits; the rest
      -- is for the tasks.
      limit = max (16 * mib) (memory `div` 16)
      tasks each = max 1 (min cores ((memory - 4 * limit) `div` each))
  -- 3. the records
  made <- newSpill (join </> "made") limit
  wanted <- newSpill (join </> "wanted") limit
  createDirectoryIfMissing True (join </> "shape")
  let countRecords = counting phased scanned Records (IntMap.size byFile)
  _ <- pooled (tasks (384 * mib)) (IntMap.toList byFile) . countRecords $ \(file, es) -> do
    let path = target </> fileName BlockFile file
    bytes <- B.readFile path
    shapes <- forM (sortOn (.height) [e | e <- es, e.height > 0]) $ \e -> do
      let raw = B.take (fromIntegral e.size) (B.drop (fromIntegral e.offset) bytes)
      block <- either (throwIO . PeersBadFile path) pure (runGetS deserialize raw)
      let (ms, ws, shape) = blockRecords (fromIntegral file) e.height block
      spill made ms
      spill wanted ws
      -- Evaluated now: a shape left as a thunk keeps its whole block
      -- decoded, ten times its bytes, until the file is done. One
      -- task held 1.8 GB for a file of 128 MiB this way.
      evaluate (encodeShape shape)
    B.writeFile (join </> "shape" </> show file) (B.concat shapes)
  drain made
  drain wanted
  -- 4. the join
  resolved <- newSpill (join </> "resolved") limit
  _ <- pooled (tasks (1024 * mib)) [0 .. bucketCount - 1] . counting phased joins Join bucketCount $ \bucket -> do
    ms <- readIfThere (join </> "made" </> show bucket) >>= decoded (join </> "made") decodeMade
    ws <- readIfThere (join </> "wanted" </> show bucket) >>= decoded (join </> "wanted") decodeWanted
    rs <- either throwIO pure (joinBucket (net.chain == BitcoinCash) ms ws)
    spill resolved [(fromIntegral r.file, encodeResolved r) | r <- rs]
  drain resolved
  -- 5. the undo files
  _ <- pooled (tasks (512 * mib)) (IntMap.keys byFile) . counting phased undos Undo (IntMap.size byFile) $ \file -> do
    rs <- readIfThere (join </> "resolved" </> show file) >>= decoded (join </> "resolved") decodeResolved
    shapes <- readIfThere (join </> "shape" </> show file) >>= decoded (join </> "shape") decodeShapes
    let found = Map.fromList [((r.height, r.position, r.input), r) | r <- rs]
    undo <- forM (sortOn (.height) shapes) $ \s ->
      either throwIO (pure . undoRecordBytes magic s.previous) (undoOf net found s)
    let path = target </> fileName UndoFile file
    B.writeFile path (B.concat undo)
    syncFile path
  pure ()
  where
    join = work </> "join"
    mib = 1024 * 1024
    decoded path f bytes = either (throwIO . PeersBadFile path) pure (f bytes)

-- | Runs the action of a task on an item, then tells the phase that one
-- more item is done, of this many. The count is taken atomically, so the
-- tasks of every core count without a lock of their own.
counting :: (Phase -> Int -> Int -> IO ()) -> IORef Int -> Phase -> Int -> (a -> IO b) -> a -> IO b
counting phased counter phase total action item = do
  result <- action item
  n <- atomicModifyIORef' counter (\k -> (k + 1, k + 1))
  phased phase n total
  pure result

-- | What a record costs in memory while it waits in a bucket: its bytes,
-- and the 88 bytes of the objects of the runtime around them (the header
-- of its array, the 'ByteString' and its pointer, and the cell of the
-- list). A record of an input has 32 bytes: counted by its bytes alone,
-- the buckets held almost four times their limit.
recordCost :: ByteString -> Int
recordCost b = B.length b + 88

readIfThere :: FilePath -> IO ByteString
readIfThere path = doesFileExist path >>= \there -> if there then B.readFile path else pure B.empty

-- | The first bytes of an id, the start of a key of the join.
prefixOf :: TxHash -> ByteString
prefixOf h = B.take 12 (fromShort h.get.get)

-- | The records of so many bytes each in some bytes.
records :: Int -> ByteString -> [ByteString]
records size bytes = [B.take size (B.drop at bytes) | at <- [0, size .. B.length bytes - size]]

byteAt :: (Num a) => ByteString -> Int -> a
byteAt bytes at = maybe 0 fromIntegral (B.indexMaybe bytes at)

be32 :: ByteString -> Int -> Word32
be32 bytes at = foldl' (\n i -> n `shiftL` 8 .|. byteAt bytes (at + i)) 0 [0 .. 3]

be64 :: ByteString -> Int -> Word64
be64 bytes at = foldl' (\n i -> n `shiftL` 8 .|. byteAt bytes (at + i)) 0 [0 .. 7]

-- | The four bytes of a number, the most significant first.
beBytes :: Word32 -> [Word8]
beBytes n = [fromIntegral (n `shiftR` s) | s <- [24, 16, 8, 0]]

be64Bytes :: Word64 -> [Word8]
be64Bytes n = [fromIntegral (n `shiftR` s) | s <- [56, 48 .. 0]]

flag :: Bool -> Word8
flag b = if b then 1 else 0

-- | The bulk parameters of the downloader with another budget.
withBudget :: Int -> BulkParams
withBudget b = BulkParams {window = d.window, initial = d.initial, least = d.least, most = d.most, budget = b,
  queue = d.queue, quietFirst = d.quietFirst, quietLeast = d.quietLeast, quietMost = d.quietMost}
  where
    d = defaultBulk
