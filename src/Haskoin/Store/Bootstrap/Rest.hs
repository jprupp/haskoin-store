-- |
-- Module      : Haskoin.Store.Bootstrap.Rest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of a node taken through its REST interface, into block and
-- undo files of the store, for a node whose files this machine cannot
-- read (@docs\/bootstrap.md@). The bootstrap then runs on those files as
-- on the files of a node: one build, whatever the source.
--
-- = What the node gives, and what is missing
--
-- * @\/rest\/headers\/2000\/HASH.bin@: the headers of its best chain, 2,000
--   at a time.
-- * @\/rest\/block\/HASH.bin@: a block, as it is on the network.
-- * @\/rest\/spenttxouts\/HASH.bin@: for each transaction of a block, the
--   outputs that it spends, each as its amount and its script. __Not__ the
--   height of the block that made each, nor whether a coinbase made it,
--   which an undo record holds and a validator needs.
--
-- = How the two missing facts are found, with no order
--
-- A transaction is where its id says. So while the blocks are fetched,
-- on several connections and in no order, each transaction leaves a small
-- record (the first 12 bytes of its id, its height, whether it is a
-- coinbase), and each input another (the first 12 bytes of the id that it
-- names, and where the input is). Both kinds go to buckets by the first
-- bits of the id. A bucket is then joined in memory: each input finds the
-- transaction that made what it spends, the highest one of that id that is
-- not above it (two coinbases of Bitcoin share an id with earlier ones).
-- The answers go to buckets by block file, and each undo file is written
-- from them, through the writers of haskoin-core, in the order of the
-- heights of its block file, as a node writes it.
--
-- A source with no spent outputs at all, the peer-to-peer network, needs
-- the same join to carry the amount and the script of each output too.
-- That is not written.
--
-- = What is trusted
--
-- Nothing more than from files. The header of each block is hashed and
-- must be the one asked for. The amounts and the scripts that the node
-- gave are checked later against the outputs themselves
-- ("Haskoin.Store.Settled.Kernel.Digest"), and the heights that this
-- module found by the join of the settled files, which finds each output
-- again at that height.
--
-- = Starting again
--
-- The chain is the node's when the fetch first starts, written down. A
-- fetch that stops starts again from nothing, on that chain: the files
-- are written by several threads, and a half of them proves little.
module Haskoin.Store.Bootstrap.Rest
  ( RestNode (..),
    restNode,
    RestError (..),
    restChain,
    fetchToFiles,
    restMarker,

    -- * Pure parts
    decodeSpent,
    resolveBucket,
    Made (..),
    Wanted (..),
    Resolved (..),
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar, withMVar)
import Control.Exception (Exception, throwIO)
import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (fromShort)
import Data.Bytes.Get (runGetS)
import Data.Bytes.Serial (deserialize)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize qualified as S
import Data.Text qualified as T
import Data.Word (Word32, Word8)
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockHeight,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    blockHashToHex,
    headerHash,
    txHash,
  )
import Haskoin.Crypto.Hash (Hash256 (..))
import Haskoin.Store.Settled.Build.Drive (removeIfThere, syncFolder, writeDurably)
import Haskoin.Store.Settled.Node.BlocksFolder (Kind (..), fileName, pooled)
import Haskoin.Validation.Common (Utxo (..))
import Haskoin.Validation.NodeFiles (diskMagic, undoRecordBytes)
import Network.HTTP.Client
  ( Manager,
    httpLbs,
    parseRequest,
    responseBody,
    responseStatus,
  )
import Network.HTTP.Types.Status (statusCode)
import System.Directory (createDirectoryIfMissing, doesFileExist, listDirectory, removePathForcibly)
import System.FilePath ((</>))

-- | A node, as its REST interface is reached.
data RestNode = RestNode
  { manager :: !Manager,
    -- | the start of every address, such as @http:\/\/127.0.0.1:8332@
    base :: !String
  }

-- | A node at an address, through an HTTP client.
restNode :: Manager -> String -> RestNode
restNode = RestNode

-- | Why a fetch stopped.
data RestError
  = -- | the node answered a request with this status
    RestStatus !String !Int
  | -- | what the node sent for this request is not what was asked
    RestAnswer !String !String
  | -- | An input spends an output of a transaction that the chain does not
    -- hold at or below its height: the height of the spending block, the
    -- positions of the transaction and of the input.
    RestUnresolved !BlockHeight !Word32 !Word32
  | -- | the network has no disk magic that haskoin-core knows
    RestNoMagic
  deriving (Eq, Show)

instance Exception RestError

-- | The bytes that the node answers a request with. Throws a
-- 'RestError' for a status that is not 200, and the exception of the
-- client when the node cannot be reached.
restGet :: RestNode -> String -> IO ByteString
restGet node path = do
  request <- parseRequest (node.base <> path)
  response <- httpLbs request node.manager
  let status = statusCode (responseStatus response)
  unless (status == 200) (throwIO (RestStatus path status))
  pure (BL.toStrict (responseBody response))

-- | The headers of the best chain of the node, from the first block of
-- the network, 2,000 at a request: each request starts with the last
-- header of the one before.
restChain :: Network -> RestNode -> IO [BlockHeader]
restChain net node = go [net.genesisHeader]
  where
    -- the headers so far, the last first; a request that gives one
    -- header, the one asked from, ends the chain
    go [] = pure []
    go found@(lastOne : _) = do
      let path = "/rest/headers/2000/" <> T.unpack (blockHashToHex (headerHash lastOne)) <> ".bin"
      bytes <- restGet node path
      more <- either (throwIO . RestAnswer path) pure (headers bytes)
      case more of
        first : rest
          | headerHash first == headerHash lastOne ->
              if null rest then pure (reverse found) else go (reverse rest <> found)
        _ -> throwIO (RestAnswer path "the headers do not start with the block asked for")
    headers bytes
      | B.length bytes `mod` 80 /= 0 = Left "the headers are not 80 bytes each"
      | otherwise = mapM (runGetS deserialize) [B.take 80 (B.drop at bytes) | at <- [0, 80 .. B.length bytes - 80]]

-- | The outputs that the transactions of a block spend, as
-- @\/rest\/spenttxouts@ gives them: a list for each transaction of the
-- block, the first of them empty, as a coinbase spends nothing.
decodeSpent :: ByteString -> Either String [[TxOut]]
decodeSpent = S.runGet (list (list deserialize) <* end)
  where
    list item = do
      n <- compact
      replicateM n item
    compact :: S.Get Int
    compact =
      S.getWord8 >>= \case
        0xfd -> fromIntegral <$> S.getWord16le
        0xfe -> fromIntegral <$> S.getWord32le
        0xff -> fromIntegral <$> S.getWord64le
        n -> pure (fromIntegral n)
    end = S.isEmpty >>= \done -> unless done (fail "bytes follow the spent outputs")

-- | A transaction of the chain: the first 12 bytes of its id, its height,
-- whether it is a coinbase. 17 bytes in a bucket file.
data Made = Made !ByteString !BlockHeight !Bool
  deriving (Eq, Show)

-- | An input: the first 12 bytes of the id that it names, the height of
-- its block, the block file of that block, the position of its transaction
-- in the block and its own in the transaction. 28 bytes in a bucket file.
data Wanted = Wanted !ByteString !BlockHeight !Word32 !Word32 !Word32
  deriving (Eq, Show)

-- | What an input spends: the block file, the height, the transaction and
-- the input, then the height of the block that made the output and
-- whether a coinbase made it. 21 bytes in a bucket file.
data Resolved = Resolved !Word32 !BlockHeight !Word32 !Word32 !BlockHeight !Bool
  deriving (Eq, Show)

prefixSize :: Int
prefixSize = 12

-- The records of the join are written at their exact size with 'B.pack',
-- with no builder: the first buffer of a builder is a large object for
-- the runtime, allocated under a lock that every core shares, and there
-- would be one for each input.

putMade :: Made -> ByteString
putMade (Made prefix height coinbase) = prefix <> B.pack (beBytes height <> [flag coinbase])

putWanted :: Wanted -> ByteString
putWanted (Wanted prefix height file tx input) = prefix <> B.pack (concatMap beBytes [height, file, tx, input])

putResolved :: Resolved -> ByteString
putResolved (Resolved file height tx input made coinbase) =
  B.pack (concatMap beBytes [file, height, tx, input, made] <> [flag coinbase])

-- | The four bytes of a number, the most significant first.
beBytes :: Word32 -> [Word8]
beBytes n = [fromIntegral (n `shiftR` s) | s <- [24, 16, 8, 0]]

flag :: Bool -> Word8
flag coinbase = if coinbase then 1 else 0

-- | The first bytes of an id, the key of the join.
prefixOf :: TxHash -> ByteString
prefixOf h = B.take prefixSize (fromShort h.get.get)

-- | The records of so many bytes each in the bytes of a file.
records :: Int -> ByteString -> [ByteString]
records size bytes = [B.take size (B.drop at bytes) | at <- [0, size .. B.length bytes - size]]

be32 :: ByteString -> Int -> Word32
be32 bytes at = foldl (\n i -> n `shiftL` 8 .|. fromIntegral (B.index bytes (at + i))) 0 [0 .. 3]

getMade :: ByteString -> Made
getMade r = Made (B.take prefixSize r) (be32 r 12) (B.index r 16 == 1)

getWanted :: ByteString -> Wanted
getWanted r = Wanted (B.take prefixSize r) (be32 r 12) (be32 r 16) (be32 r 20) (be32 r 24)

getResolved :: ByteString -> Resolved
getResolved r = Resolved (be32 r 0) (be32 r 4) (be32 r 8) (be32 r 12) (be32 r 16) (B.index r 20 == 1)

-- | Each input of a bucket with the transaction that made what it spends:
-- the highest one of that id that is not above the block of the input. On
-- Bitcoin Cash a transaction can spend an output of a later transaction
-- of its own block, so "not above" is all that can be asked. The first
-- input that finds none is the 'Left'.
resolveBucket :: [Made] -> [Wanted] -> Either RestError [Resolved]
resolveBucket made = mapM resolve
  where
    byId :: Map ByteString [(BlockHeight, Bool)]
    byId = Map.fromListWith (<>) [(prefix, [(height, coinbase)]) | Made prefix height coinbase <- made]
    resolve (Wanted prefix height file tx input) =
      case [m | m@(h, _) <- Map.findWithDefault [] prefix byId, h <= height] of
        [] -> Left (RestUnresolved height tx input)
        found -> let (h, coinbase) = maximum found in Right (Resolved file height tx input h coinbase)

-- | The marker of a complete fetch, in the folder of the temporary files.
restMarker :: FilePath -> FilePath
restMarker build = build </> "rest-taken"

-- | The buckets of the join: by the first ten bits of an id.
bucketCount :: Int
bucketCount = 1024

bucketOf :: ByteString -> Int
bucketOf prefix = (fromIntegral (B.index prefix 0) `shiftL` 8 .|. fromIntegral (B.index prefix 1)) `shiftR` 6

-- | A block of a block file that a fetch wrote.
data Placed = Placed
  { height :: !BlockHeight,
    previous :: !BlockHash,
    -- | where the answer of the node about what the block spends is in
    -- the side file of its block file
    spentAt :: !Int,
    spentSize :: !Int
  }

-- | The files that the threads of a fetch append to: a lock for each
-- path, made when the path is first used.
newtype Appends = Appends (MVar (Map FilePath (MVar ())))

appendTo :: Appends -> FilePath -> ByteString -> IO ()
appendTo (Appends locks) path bytes = unless (B.null bytes) $ do
  lock <- modifyMVar locks $ \known -> case Map.lookup path known of
    Just lock -> pure (known, lock)
    Nothing -> newMVar () >>= \lock -> pure (Map.insert path lock known, lock)
  withMVar lock (\() -> B.appendFile path bytes)

-- | Fetches the best chain of a node into block and undo files of a
-- folder, on so many connections: see the head of the module. With the
-- marker of a complete fetch, it does nothing. The action is told how
-- many blocks are fetched, of how many. Throws a 'RestError', the
-- exception of the HTTP client, or the 'IOError' of a file.
fetchToFiles ::
  Network ->
  RestNode ->
  -- | connections at once: a node serves 16 by default
  Int ->
  -- | the folder of the block files of the store
  FilePath ->
  -- | the folder of the temporary files
  FilePath ->
  (Int -> Int -> IO ()) ->
  IO ()
fetchToFiles net node atOnce target build report = do
  done <- doesFileExist (restMarker build)
  unless done $ do
    magic <- maybe (throwIO RestNoMagic) pure (diskMagic net)
    mapM_ (createDirectoryIfMissing True) [target, build]
    -- the chain of the first start, kept
    chain <- pinnedChain
    -- from nothing: what a fetch that stopped left is removed
    names <- listDirectory target
    forM_ [n | n <- names, take 3 n `elem` ["blk", "rev"] || n == "xor.dat"] (removeIfThere . (target </>))
    mapM_ (removePathForcibly . (work </>)) ["made", "wanted", "resolved", "spent"]
    mapM_ (createDirectoryIfMissing True . (work </>)) ["made", "wanted", "resolved", "spent"]
    -- a key of zeros: the records are written as they are
    when (net.chain == Bitcoin) (B.writeFile (target </> "xor.dat") (B.replicate 8 0))
    appends <- Appends <$> newMVar Map.empty
    nextFile <- newIORef (0 :: Int)
    waiting <- newIORef (zip [0 ..] chain)
    fetched <- newIORef (0 :: Int)
    placed <- newMVar (IntMap.empty :: IntMap [Placed])
    let total = length chain
    -- 1. the blocks, and the two kinds of records of the join
    _ <- pooled atOnce [1 .. max 1 atOnce] $ \_ ->
      fetcher magic appends nextFile waiting placed $
        atomicModifyIORef' fetched (\n -> (n + 1, n + 1)) >>= (`report` total)
    -- 2. the join: each input finds the height of what it spends
    _ <- pooled atOnce [0 .. bucketCount - 1] $ \bucket -> do
      made <- map getMade . records 17 <$> readIfThere (work </> "made" </> show bucket)
      wanted <- map getWanted . records 28 <$> readIfThere (work </> "wanted" </> show bucket)
      resolved <- either throwIO pure (resolveBucket made wanted)
      let fileOf (Resolved file _ _ _ _ _) = fromIntegral file
          -- built last first and turned once: an append to the end of
          -- each list is quadratic
          byFile =
            IntMap.map reverse (IntMap.fromListWith (<>) [(fileOf r, [putResolved r]) | r <- resolved])
      forM_ (IntMap.toList byFile) $ \(file, bytes) ->
        appendTo appends (work </> "resolved" </> show file) (B.concat bytes)
    -- 3. the undo file of each block file, in the order of the heights
    files <- IntMap.toList <$> withMVar placed pure
    _ <- pooled atOnce files $ \(file, blocks) -> do
      answers <- map getResolved . records 21 <$> readIfThere (work </> "resolved" </> show file)
      spent <- readIfThere (work </> "spent" </> show file)
      let found = Map.fromList [((h, tx, input), (made, coinbase)) | Resolved _ h tx input made coinbase <- answers]
      undo <- forM (sortOn (.height) [b | b <- blocks, b.height > 0]) $ \b -> do
        let path = "/rest/spenttxouts of block " <> show b.height
        lists <- either (throwIO . RestAnswer path) pure (decodeSpent (B.take b.spentSize (B.drop b.spentAt spent)))
        coins <- forM (zip [1 ..] (drop 1 lists)) $ \(tx, outs) ->
          forM (zip [0 ..] outs) $ \(input, out) ->
            case Map.lookup (b.height, tx, input) found of
              Just (made, coinbase) -> pure (Utxo out made coinbase)
              Nothing -> throwIO (RestUnresolved b.height tx input)
        pure (undoRecordBytes magic b.previous coins)
      B.writeFile (target </> fileName UndoFile file) (B.concat undo)
    syncFolder target
    removePathForcibly work
    writeDurably (restMarker build) "haskoin-store rest 1\n"
  where
    work = build </> "rest"
    readIfThere path = doesFileExist path >>= \there -> if there then B.readFile path else pure B.empty
    pinnedChain = do
      let path = build </> "rest-chain"
      there <- doesFileExist path
      if there
        then either (throwIO . RestAnswer path) pure . mapM S.decode . records 32 =<< B.readFile path
        else do
          hashes <- map headerHash <$> restChain net node
          writeDurably path (B.concat (map S.encode hashes))
          pure hashes
    -- One connection: the next block of the list, until none is left,
    -- into block files of its own
    fetcher magic appends nextFile waiting placed tick = loop Nothing
      where
        newFile = atomicModifyIORef' nextFile (\n -> (n + 1, n))
        -- the block file being written, with its size and the size of the
        -- side file of its spent outputs: none before the first block
        loop :: Maybe (Int, Int, Int) -> IO ()
        loop current =
          atomicModifyIORef' waiting (\case [] -> ([], Nothing); next : rest -> (rest, Just next)) >>= \case
            Nothing -> pure ()
            Just (height, hash) -> do
              let hex = T.unpack (blockHashToHex hash)
                  path = "/rest/block/" <> hex <> ".bin"
              raw <- restGet node path
              block <- either (throwIO . RestAnswer path) pure (runGetS deserialize raw)
              unless (headerHash block.header == hash) (throwIO (RestAnswer path "the block is not the one asked for"))
              spent <- if height == 0 then pure B.empty else restGet node ("/rest/spenttxouts/" <> hex <> ".bin")
              -- a file takes blocks until the next would bring it to 128 MiB
              (file, size, spentAt) <- case current of
                Just now@(_, size, _) | size + B.length raw + 8 <= 128 * 1024 * 1024 -> pure now
                _ -> (,0,0) <$> newFile
              let frame = B.pack (beBytes magic <> reverse (beBytes (fromIntegral (B.length raw))))
              B.appendFile (target </> fileName BlockFile file) (frame <> raw)
              B.appendFile (work </> "spent" </> show file) spent
              modifyMVar_ placed $
                pure . IntMap.insertWith (<>) file [Placed height block.header.prev spentAt (B.length spent)]
              emit appends (fromIntegral file) height block
              tick
              loop (Just (file, size + B.length raw + 8, spentAt + B.length spent))
    emit :: Appends -> Word32 -> BlockHeight -> Block -> IO ()
    emit appends file height block = do
      let made =
            [ (bucketOf prefix, [putMade (Made prefix height (position == (0 :: Word32)))])
            | (position, tx) <- zip [0 ..] block.txs,
              let prefix = prefixOf (txHash tx)
            ]
          wanted =
            [ (bucketOf prefix, [putWanted (Wanted prefix height file position n)])
            | (position, tx) <- drop 1 (zip [0 ..] block.txs),
              (n, input) <- zip [0 ..] tx.inputs,
              let prefix = prefixOf input.outpoint.hash
            ]
          flush folder pairs =
            forM_ (IntMap.toList (IntMap.map reverse (IntMap.fromListWith (<>) pairs))) $
              \(bucket, bytes) ->
                appendTo appends (work </> folder </> show bucket) (B.concat bytes)
      flush "made" made
      flush "wanted" wanted
