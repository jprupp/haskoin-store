-- |
-- Module      : Haskoin.Store.Settled.Generations
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The generations of settled files that a store has open, by number.
--
-- == The problem
--
-- A request reads the generation that its view of the database names
-- (@docs\/tip-layer.md@, rule 1). Opening a generation reads its table of
-- blocks and its tables of first keys, hundreds of megabytes on a main
-- network: a request cannot do it. And two requests that hold views of two
-- generations, during a fold, each need their own.
--
-- == The design
--
-- t'Generations' opens a generation the first time a request asks for it,
-- by its manifest ('Haskoin.Store.Settled.Fold.manifestOf'), and keeps it
-- open for the requests after. Generation 0 is the one of the bootstrap;
-- each fold makes the next. A later generation takes the tables of the
-- base files from the newest one open, since a fold does not change them,
-- and lays its table of blocks on that one's, reading only the records of
-- the folds since ('Haskoin.Store.Settled.Files.Blocks.blocksOnTop'): a
-- generation open beside another then costs a few megabytes, and not a
-- table of the whole chain.
--
-- Whatever reads through a view first opens its generation: a request
-- that is not light, a filter of @\/events@ that names an xpub, a build of
-- the cache of xpubs, and the join of the block store.
--
-- == Who may read, and when the files go
--
-- Every reader of the settled files is a request inside a view of the
-- database ('Haskoin.Store.Database.Views.withViewAt'), and reads the
-- generation that its view names. The block store deletes the files of a
-- generation only when no view names it
-- ('Haskoin.Store.Database.Views.retiredGenerations'), and a view taken
-- after a fold names the new one. So no request can open a generation
-- whose files are gone, or read one that is closed: the block store
-- closes a generation here ('forgetGeneration') when it retires it, which
-- is when its last reader is done. A generation closed and named again
-- (never, by the above) would be opened again from its files.
--
-- The files are read through descriptors that stay open, so a generation
-- that is open still reads its files after they are deleted; closing it
-- is what gives back their room on the drive, and the memory of its
-- tables.
module Haskoin.Store.Settled.Generations
  ( Generations,
    newGenerations,
    generationAt,
    forgetGeneration,
    closeGenerations,
    NoGeneration (..),
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar)
import Control.Exception (Exception, throwIO)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Word (Word64)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Settled.Fold (manifestOf)
import Haskoin.Store.Settled.Read (Generation, describeOpenFailure, openGenerationAt)

-- | The generations that a store has open: see the head of the module.
data Generations = Generations
  { network :: !Network,
    -- | the folder of the settled files, with the manifest of generation 0
    folder :: !FilePath,
    -- | the folder of the block files of the store
    blocks :: !FilePath,
    -- | each generation open, with the action that closes it
    opened :: !(MVar (Map Word64 (Generation, IO ())))
  }

-- | Why a request cannot have the generation that its view names.
data NoGeneration
  = -- | the files of the generation do not open, with the reason
    Unopened !Word64 !String
  deriving (Eq, Show)

instance Exception NoGeneration

-- | No generation open yet, for the settled files of a folder on the block
-- files of another.
newGenerations :: Network -> FilePath -> FilePath -> IO Generations
newGenerations network folder blocks = Generations network folder blocks <$> newMVar Map.empty

-- | The generation of a number, opened if it is not yet. Throws
-- t'NoGeneration' when it cannot be had.
generationAt :: Generations -> Word64 -> IO Generation
generationAt gens number =
  Map.lookup number <$> readMVar gens.opened >>= \case
    Just (generation, _) -> pure generation
    Nothing -> modifyMVar gens.opened $ \open -> case Map.lookup number open of
      Just (generation, _) -> pure (open, generation)
      Nothing ->
        let newest = fst . snd <$> Map.lookupMax open
         in openGenerationAt gens.network gens.folder (manifestOf gens.folder number) gens.blocks newest >>= \case
              Left failure -> throwIO (Unopened number (describeOpenFailure failure))
              Right (generation, close) -> pure (Map.insert number (generation, close) open, generation)

-- | Closes a generation that no view names any more, if it is open: see
-- the head of the module. The block store calls it when it retires the
-- generation, before it deletes its files.
forgetGeneration :: Generations -> Word64 -> IO ()
forgetGeneration gens number =
  modifyMVar gens.opened $ \open -> case Map.lookup number open of
    Nothing -> pure (open, ())
    Just (_, close) -> (Map.delete number open, ()) <$ close

-- | Closes every generation. No request may read one afterwards.
closeGenerations :: Generations -> IO ()
closeGenerations gens = modifyMVar gens.opened $ \open -> (Map.empty, ()) <$ mapM_ snd open
