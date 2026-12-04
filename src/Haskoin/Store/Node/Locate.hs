-- |
-- Module      : Haskoin.Store.Node.Locate
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Whether the store shares the block files of the node that it follows,
-- and where they are.
--
-- = The problem
--
-- A node and a store on one machine would keep the chain twice: hundreds
-- of gigabytes. So a store on the machine of its node reads the node's
-- files where they are ("Haskoin.Store.Node.Watch"). A store whose node
-- is on another machine cannot, and keeps block files of its own. The
-- owner's rule decides the rest: if the node runs on this machine and the
-- store cannot read its block files, that is an error, not a reason to
-- keep a second copy in silence. A command-line option overrides it.
--
-- = Words used here
--
-- * __Local__: the store reaches the node's RPC through a Unix socket, or
--   through a loopback host (@localhost@, @127.0.0.0\/8@, @::1@, and
--   @0.0.0.0@, which reaches this machine). Any other host is __remote__,
--   even a name of this machine: give the folder to share it then.
-- * __The guess__: the node does not say where its blocks are. Both nodes
--   say where their log is (@getrpcinfo@, field @logpath@), and the log is
--   in the data directory of the network, beside @blocks@. Two options of
--   the node defeat the guess: @-debuglogfile@ moves the log, and
--   @-blocksdir@ moves the block files (not the block index). So the guess
--   is checked like a folder that the user gave.
-- * __The check__: a folder is the node's when its first block file starts
--   with the genesis block of the network, a block file holds the node's
--   best block, and a block index (@blocks\/index@) is found beside it.
--
-- = The decision
--
-- 'plan' says, from what the store knows without reading a file, whether
-- the answer is already known or which folder to check. 'probeFolder'
-- checks it, and 'afterProbe' turns what it found into the decision. The
-- two pure halves hold every rule; the probe only reads.
--
-- In order, the first rule that applies decides:
--
-- 1. @--own-blocks@ given: own files ('Overridden'), whatever else holds.
-- 2. @--node-blocks@ given: that folder is checked.
-- 3. The node is remote: own files ('NodeRemote').
-- 4. The node is local and gave its log path: the guess is checked.
-- 5. The node is local and gave no log path: refused ('NotFound').
--
-- A check gives the decision: a usable folder is shared ('Share'); a
-- folder missing, unreadable, or not the node's is refused ('NotFound',
-- 'CannotRead', 'OtherFolder'), with what the user can do.
--
-- A folder that the user gave is checked even for a remote node: a
-- network file system can make it readable, and the check finds a wrong
-- one. A guess is never tried for a remote node: its log path names a
-- folder of another machine, which may exist here and hold another node.
--
-- The decision is made once, at the first start: the database records it,
-- and a change needs a new bootstrap.
module Haskoin.Store.Node.Locate
  ( -- * What the store knows
    Reach (..),
    isLocal,
    Ask (..),

    -- * The pure decision
    Candidate (..),
    Plan (..),
    plan,
    Probe (..),
    Mismatch (..),
    SharedFolder (..),
    Decision (..),
    OwnReason (..),
    Refusal (..),
    afterProbe,
    describeDecision,

    -- * Reading the folder
    probeFolder,
    locateFiles,
  )
where

import Control.Exception (IOException, try)
import Data.Char (isDigit)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, blockHashToHex, headerHash)
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Node.Watch (readIndexStamp)
import Haskoin.Store.NodeFiles (BlockRecord (..), Walk (..), blockRecords)
import Haskoin.Store.Settled.Node.BlocksFolder
  ( BlocksFolder (..),
    Kind (..),
    fileNumbers,
    openBlocksFolder,
    withNodeFile,
  )
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (isDoesNotExistError, isPermissionError)
import Text.Read (readMaybe)

-------------------------------------------------------------------------------
-- What the store knows
-------------------------------------------------------------------------------

-- | How the store reaches the node's RPC.
data Reach
  = -- | a Unix socket, which is always on this machine
    ReachSocket !FilePath
  | -- | a host, as the user wrote it: a name, an IPv4 address, or an IPv6
    -- address with or without brackets
    ReachHost !String
  deriving (Eq, Show)

-- | Whether the node is on this machine: a Unix socket, or a loopback
-- host. A name or address of this machine that is not a loopback one
-- counts as remote: the store does not ask the system for its addresses,
-- which a container or a second interface would make wrong anyway.
isLocal :: Reach -> Bool
isLocal = \case
  ReachSocket _ -> True
  ReachHost host -> case strip host of
    name | name `elem` ["localhost", "localhost.", "ip6-localhost", "ip6-loopback"] -> True
    "::1" -> True
    "0:0:0:0:0:0:0:1" -> True
    "0.0.0.0" -> True
    address -> case ipv4 address of
      Just (127 : _) -> True
      _ -> False
  where
    strip h = case (h, reverse h) of
      ('[' : _, ']' : inner) -> drop 1 (reverse inner)
      _ -> h
    ipv4 address = case splitOn '.' address of
      parts@[_, _, _, _]
        | all (\p -> not (null p) && length p <= 3 && all isDigit p) parts,
          Just octets <- mapM readMaybe parts,
          all (<= (255 :: Int)) octets ->
            Just octets
      _ -> Nothing
    splitOn c s = case break (== c) s of
      (part, []) -> [part]
      (part, _ : rest) -> part : splitOn c rest

-- | What the store knows of its node before it reads a file.
data Ask = Ask
  { network :: !Network,
    reach :: !Reach,
    -- | the field @logpath@ of the node's @getrpcinfo@, if it gave one
    logPath :: !(Maybe FilePath),
    -- | the node's blocks folder that the user gave (@--node-blocks@)
    blocksFolder :: !(Maybe FilePath),
    -- | the user asked for files of the store's own (@--own-blocks@)
    ownFiles :: !Bool
  }
  deriving (Show)

-------------------------------------------------------------------------------
-- The pure decision
-------------------------------------------------------------------------------

-- | A folder to check.
data Candidate = Candidate
  { -- | the blocks folder
    blocks :: !FilePath,
    -- | where its block index may be, the likeliest first
    indexes :: ![FilePath],
    -- | whether the user gave it, rather than the store guessed it
    given :: !Bool
  }
  deriving (Eq, Show)

-- | What 'plan' says.
data Plan
  = -- | the decision, with no file to read
    Decided !Decision
  | -- | check this folder ('probeFolder'), then 'afterProbe'
    Check !Candidate
  deriving (Eq, Show)

-- | The first half of the decision: see the head of the module.
plan :: Ask -> Plan
plan ask
  | ask.ownFiles = Decided (OwnFiles Overridden)
  | Just dir <- ask.blocksFolder =
      Check Candidate {blocks = dir, indexes = (dir </> "index") : fromLog, given = True}
  | not (isLocal ask.reach) = Decided (OwnFiles NodeRemote)
  | Just log' <- ask.logPath =
      let dir = takeDirectory log' </> "blocks"
       in Check Candidate {blocks = dir, indexes = [dir </> "index"], given = False}
  | otherwise = Decided (Refuse (NotFound Nothing))
  where
    -- with @-blocksdir@, the index stays in the data directory, beside
    -- the log unless @-debuglogfile@ moved it too
    fromLog = [takeDirectory l </> "blocks" </> "index" | l <- maybe [] pure ask.logPath]

-- | What a check of a folder found.
data Probe
  = -- | the folder is the node's
    Usable !SharedFolder
  | -- | the folder is not there
    Missing !FilePath
  | -- | the system refused a read, with its error
    Unreadable !FilePath !String
  | -- | the folder is there and not the node's
    NotTheNode !FilePath !Mismatch
  deriving (Eq, Show)

-- | Why a folder is not the node's.
data Mismatch
  = -- | its first block file is not there or does not start with the
    -- genesis block of the network
    NoGenesis
  | -- | no block file holds the node's best block
    NoBestBlock !BlockHash
  | -- | none of these folders is a block index
    NoIndex ![FilePath]
  deriving (Eq, Show)

-- | The node's folders that the store reads.
data SharedFolder = SharedFolder
  { blocks :: !FilePath,
    index :: !FilePath
  }
  deriving (Eq, Show)

-- | Where the store's blocks come from.
data Decision
  = -- | the node's files, read where they are
    Share !SharedFolder
  | -- | block files of the store's own
    OwnFiles !OwnReason
  | -- | an error for the user, who has a choice to make
    Refuse !Refusal
  deriving (Eq, Show)

-- | Why the store keeps files of its own.
data OwnReason
  = -- | the node is on another machine
    NodeRemote
  | -- | the user asked for it (@--own-blocks@)
    Overridden
  deriving (Eq, Show)

-- | Why the store does not start.
data Refusal
  = -- | the node is local, and its blocks folder was not found: the folder
    -- tried, if any
    NotFound !(Maybe FilePath)
  | -- | the system refused a read of the folder, with its error
    CannotRead !FilePath !String
  | -- | the folder is not the node's
    OtherFolder !FilePath !Mismatch
  deriving (Eq, Show)

-- | The second half of the decision.
afterProbe :: Probe -> Decision
afterProbe = \case
  Usable shared -> Share shared
  Missing path -> Refuse (NotFound (Just path))
  Unreadable path why -> Refuse (CannotRead path why)
  NotTheNode path why -> Refuse (OtherFolder path why)

-- | What the decision means, for the log, and for a refusal what the
-- user can do.
describeDecision :: Decision -> String
describeDecision = \case
  Share shared ->
    "The store reads the node's block files in " <> shared.blocks <> " and its block index in " <> shared.index <> "."
  OwnFiles NodeRemote -> "The node is on another machine: the store keeps block files of its own."
  OwnFiles Overridden -> "The store keeps block files of its own, as --own-blocks asks."
  Refuse refusal ->
    unwords
      [ case refusal of
          NotFound Nothing ->
            "The node runs on this machine, and the store cannot tell where its blocks folder is."
          NotFound (Just path) ->
            "The node runs on this machine, and its blocks folder is not at " <> path <> "."
          CannotRead path why ->
            "The node's blocks folder " <> path <> " cannot be read by the store: " <> why <> "."
          OtherFolder path mismatch ->
            "The folder " <> path <> " is not the node's: " <> describeMismatch mismatch <> ".",
        "The store shares the block files of a node on its machine, so as not to keep the chain twice.",
        "Give the folder with --node-blocks DIR; let the store's user read it (run the store as the",
        "node's user, or give that user's group read access to the node's data directory);",
        "or pass --own-blocks to keep a second copy of the blocks."
      ]
  where
    describeMismatch = \case
      NoGenesis -> "its first block file does not start with the genesis block of the network"
      NoBestBlock best -> "no block file holds the node's best block " <> T.unpack (blockHashToHex best)
      NoIndex tried -> "no block index was found at " <> unwords tried

-------------------------------------------------------------------------------
-- Reading the folder
-------------------------------------------------------------------------------

-- | Checks a folder: see the head of the module. The best block of the
-- node is looked for from the last block file down, where it nearly
-- always is.
probeFolder :: Network -> BlockHash -> Candidate -> IO Probe
probeFolder network best candidate =
  try check >>= \case
    Right probe -> pure probe
    Left e
      | isDoesNotExistError e -> pure (Missing candidate.blocks)
      | isPermissionError e -> pure (Unreadable candidate.blocks (show e))
      | otherwise -> pure (Unreadable candidate.blocks (show (e :: IOException)))
  where
    check = do
      exists <- doesDirectoryExist candidate.blocks
      if not exists
        then pure (Missing candidate.blocks)
        else do
          -- a folder that cannot be listed throws a permission error here
          _ <- listDirectory candidate.blocks
          folder <- openBlocksFolder network candidate.blocks
          numbers <- fileNumbers folder BlockFile
          genesis <- firstHash folder numbers
          if genesis /= Just (headerHash network.genesisHeader)
            then pure (NotTheNode candidate.blocks NoGenesis)
            else do
              found <- holdsBlock folder (sortOn Down numbers)
              if not found
                then pure (NotTheNode candidate.blocks (NoBestBlock best))
                else indexOf candidate.indexes
    firstHash folder numbers
      | 0 `notElem` numbers = pure Nothing
      | otherwise =
          withNodeFile folder BlockFile 0 (blockRecords folder.magic folder.key 0 0) >>= \case
            Right walk | r : _ <- walk.records -> pure (Just (headerHash r.header))
            _ -> pure Nothing
    holdsBlock _ [] = pure False
    holdsBlock folder (number : rest) =
      withNodeFile folder BlockFile number (blockRecords folder.magic folder.key number 0) >>= \case
        Right walk | any (\r -> headerHash r.header == best) walk.records -> pure True
        _ -> holdsBlock folder rest
    indexOf tried = go tried
      where
        go [] = pure (NotTheNode candidate.blocks (NoIndex tried))
        go (dir : rest) =
          readIndexStamp dir >>= \case
            Right _ -> pure (Usable SharedFolder {blocks = candidate.blocks, index = dir})
            Left _ -> do
              -- an index that exists and cannot be read is a refusal of
              -- the system, not a missing index
              listed <- try (listDirectory dir)
              case listed of
                Left e | isPermissionError e -> pure (Unreadable dir (show e))
                _ -> go rest

-- | The decision for a node: 'plan', and the check of the folder if it
-- needs one. The node's best block comes from its RPC.
locateFiles :: Ask -> BlockHash -> IO Decision
locateFiles ask best = case plan ask of
  Decided decision -> pure decision
  Check candidate -> afterProbe <$> probeFolder ask.network best candidate
