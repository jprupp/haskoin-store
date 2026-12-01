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
-- and keeps it open for the requests after. Generation 0 is the one of the
-- bootstrap, whose manifest is in the folder of the settled files. A fold
-- would make later ones; the fold is not written, so a later generation is
-- refused ('NoGeneration'), and the request that asked fails rather than
-- answering from the wrong files.
module Haskoin.Store.Settled.Generations
  ( Generations,
    newGenerations,
    generationAt,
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
import Haskoin.Store.Settled.Read (Generation, describeOpenFailure, openGeneration)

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
  = -- | the store opens no generation but the first one yet
    LaterGeneration !Word64
  | -- | the files of the generation do not open, with the reason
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
    Nothing
      | number /= 0 -> throwIO (LaterGeneration number)
      | otherwise -> modifyMVar gens.opened $ \open -> case Map.lookup number open of
          Just (generation, _) -> pure (open, generation)
          Nothing ->
            openGeneration gens.network gens.folder gens.blocks >>= \case
              Left failure -> throwIO (Unopened number (describeOpenFailure failure))
              Right (generation, close) -> pure (Map.insert number (generation, close) open, generation)

-- | Closes every generation. No request may read one afterwards.
closeGenerations :: Generations -> IO ()
closeGenerations gens = modifyMVar gens.opened $ \open -> (Map.empty, ()) <$ mapM_ snd open
