-- |
-- Module      : Haskoin.Store.Bootstrap.FileError
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The error of a temporary file of a bootstrap.
module Haskoin.Store.Bootstrap.FileError (FileError (..)) where

import Control.Exception (Exception)

-- | A file of the build that does not hold what it should, or that could
-- not be read or written: its path, and why.
data FileError = FileError !FilePath !String
  deriving (Eq, Show)

instance Exception FileError
