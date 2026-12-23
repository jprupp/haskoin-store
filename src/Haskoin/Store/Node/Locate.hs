-- |
-- Module      : Haskoin.Store.Node.Locate
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Where the block files of the node that the store follows are, and
-- whether the store can read them.
--
-- = The problem
--
-- The store keeps no block files of its own: it reads the node's where
-- they are ("Haskoin.Store.Node.Watch", "Haskoin.Store.BlockFiles"), so
-- the chain is on the machine once. The node must therefore run on the
-- store's machine, or its @blocks@ folder be mounted there and given with
-- @--node-blocks@ (docs\/fleet.md: NFS 4.2, read only), and its files must
-- be readable by the store's user. When they are not found, or cannot be
-- read, the store does not start, and says which folder it tried and what
-- the operator can do. A node on another machine whose folder is not
-- mounted is that same refusal: the store does not ask whether the node
-- is local, only whether its files are found and can be read.
--
-- = Words used here
--
-- * __The guess__: the node does not say where its blocks are. Both nodes
--   say where their log is (@getrpcinfo@, field @logpath@), and the log is
--   in the data directory of the network, beside @blocks@. Two options of
--   the node defeat the guess: @-debuglogfile@ moves the log, and
--   @-blocksdir@ moves the block files (not the block index). So the guess
--   is checked like a folder that the user gave.
-- * __The check__: a folder is the node's when its first block file starts
--   with the genesis block of the network
--   ('Haskoin.Store.NodeFiles.checkFirstRecord', which the watch uses
--   too), a block file holds the node's
--   best block, and a block index (@blocks\/index@) is found beside it.
--   The best block is what keeps a folder of this machine from being taken
--   for the folder of a node on another one, whose log path names a folder
--   that may exist here.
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
-- 1. @--node-blocks@ given: that folder is checked.
-- 2. The node gave its log path: the guess is checked.
-- 3. Otherwise: refused ('NotFound').
--
-- A check gives the decision: a usable folder is read ('Share'); a folder
-- missing, unreadable, or not the node's is refused ('NotFound',
-- 'CannotRead', 'OtherFolder'), with what the user can do.
--
-- Unreadable means that a read failed: the probe lists the folder, opens
-- and reads block files and reads the block index, and never judges from
-- the mode bits, the owner or the group of a file. Those say nothing of
-- an entry of an access control list, the way an operator lets another
-- user read the files of Bitcoin Core in spite of its umask 0077: such a
-- file shows @rw-r-----@ to a store's user that is neither its owner nor
-- in its group, and reads. A folder that the reader of the files refuses
-- to open is unreadable too: on Bitcoin, one without @xor.dat@, or with a
-- key of the wrong size ('Haskoin.Store.BlockFiles.openNodeReader').
--
-- The decision is made once, at the first start: the database records it,
-- and a change needs a new bootstrap.
module Haskoin.Store.Node.Locate
  ( -- * What the store knows
    Ask (..),

    -- * The pure decision
    Candidate (..),
    Plan (..),
    plan,
    Probe (..),
    Mismatch (..),
    SharedFolder (..),
    Decision (..),
    Refusal (..),
    afterProbe,
    describeDecision,

    -- * Reading the folder
    probeFolder,
    locateFiles,
  )
where

import Control.Exception (IOException, displayException, try)
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, blockHashToHex, headerHash)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Store.BlockFiles
  ( BlockReader (..),
    Kind (..),
    fileNumbers,
    openNodeReader,
    withListedFile,
  )
import Haskoin.Store.Node.Watch (readIndexStamp)
import Haskoin.Store.NodeFiles
  ( BlockRecord (..),
    GenesisMismatch,
    blockRecords,
    checkFirstRecord,
    describeGenesisMismatch,
    recordsUpTo,
  )
import System.Directory (doesDirectoryExist, listDirectory)
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (isDoesNotExistError, isPermissionError)

-------------------------------------------------------------------------------
-- What the store knows
-------------------------------------------------------------------------------

-- | What the store knows of its node before it reads a file.
data Ask (n :: Net) = Ask
  { network :: !(Network n),
    -- | the field @logpath@ of the node's @getrpcinfo@, if it gave one
    logPath :: !(Maybe FilePath),
    -- | the node's blocks folder that the user gave (@--node-blocks@)
    blocksFolder :: !(Maybe FilePath)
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
plan :: Ask n -> Plan
plan ask
  | Just dir <- ask.blocksFolder =
      Check Candidate {blocks = dir, indexes = (dir </> "index") : fromLog, given = True}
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
  = -- | its first block file is not there
    NoFirstFile
  | -- | its first block file does not start with the genesis block of the
    -- network: how ('checkFirstRecord', the check of the watch too)
    NoGenesis !GenesisMismatch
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
  | -- | an error for the user, who has a choice to make
    Refuse !Refusal
  deriving (Eq, Show)

-- | Why the store does not start.
data Refusal
  = -- | the node's blocks folder was not found: the folder tried, if any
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
  Refuse refusal ->
    unwords
      [ case refusal of
          NotFound Nothing ->
            "The store cannot tell where the node's blocks folder is: the node did not give its log path."
          NotFound (Just path) ->
            "The node's blocks folder is not at " <> path <> "."
          CannotRead path why ->
            "The node's blocks folder " <> path <> " cannot be read by the store: " <> why <> "."
          OtherFolder path mismatch ->
            "The folder " <> path <> " is not the node's: " <> describeMismatch mismatch <> ".",
        "The store reads the block files of its node where they are, and keeps none of its own:",
        "the node must run on this machine, or its blocks folder be mounted here (docs/fleet.md),",
        "and the folder must be readable by the store's user.",
        "Give the folder with --node-blocks DIR if it is elsewhere, and run the store as the node's user,",
        "or give the store's user read access: Bitcoin Core makes its files readable by its own user only",
        "(a fixed umask of 0077), so a store of Bitcoin runs as that user, or is given entries in the access",
        "control lists of the files, with a default entry on the folder that new files inherit; Bitcoin Cash",
        "Node started with -sysperms keeps the umask of its user, and a group that both users share can read",
        "its files."
      ]
  where
    describeMismatch = \case
      NoFirstFile -> "it has no first block file, blk00000.dat"
      NoGenesis how ->
        "its first block file does not start with the genesis block of the network: " <> describeGenesisMismatch how
      NoBestBlock best -> "no block file holds the node's best block " <> T.unpack (blockHashToHex best)
      NoIndex tried -> "no block index was found at " <> unwords tried

-------------------------------------------------------------------------------
-- Reading the folder
-------------------------------------------------------------------------------

-- | Checks a folder: see the head of the module. The best block of the
-- node is looked for from the last block file down, where it nearly
-- always is.
probeFolder :: Network n -> BlockHash -> Candidate -> IO Probe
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
          openNodeReader network candidate.blocks >>= \case
            Left e -> pure (Unreadable candidate.blocks (displayException e))
            Right folder -> do
              numbers <- fileNumbers folder BlockFile
              first <- firstOf folder numbers
              case first of
                Left mismatch -> pure (NotTheNode candidate.blocks mismatch)
                Right () -> do
                  found <- holdsBlock folder (sortOn Down numbers)
                  if not found
                    then pure (NotTheNode candidate.blocks (NoBestBlock best))
                    else indexOf candidate.indexes
    firstOf folder numbers
      | 0 `notElem` numbers = pure (Left NoFirstFile)
      | otherwise =
          maybe (Left NoFirstFile) (either (Left . NoGenesis) Right)
            <$> withListedFile folder BlockFile 0 (checkFirstRecord folder.magic folder.key genesis)
    genesis = headerHash network.genesisHeader
    -- a record that the node is writing at the end of its last file ends
    -- the walk, and the blocks before it count; a file that the node
    -- removed since the listing holds none
    holdsBlock _ [] = pure False
    holdsBlock folder (number : rest) = do
      records <- withListedFile folder BlockFile number (recordsUpTo (blockRecords folder.magic folder.key number 0))
      if any (any (\r -> headerHash r.header == best)) records then pure True else holdsBlock folder rest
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
locateFiles :: Ask n -> BlockHash -> IO Decision
locateFiles ask best = case plan ask of
  Decided decision -> pure decision
  Check candidate -> afterProbe <$> probeFolder ask.network best candidate
