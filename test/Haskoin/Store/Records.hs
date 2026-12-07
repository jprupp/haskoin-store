{-# LANGUAGE RecordWildCards #-}

-- |
-- Module      : Haskoin.Store.Records
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Records of the tests with one field changed. The names of their fields are
-- also those of other types, so a record update would need a type annotation,
-- which GHC deprecates (@-Wambiguous-fields@); a record wildcard names the
-- constructor and so is never ambiguous. The wildcard binds every field as a
-- variable, so these functions live in a module with no other names for them
-- to shadow.
module Haskoin.Store.Records
  ( anonymous,
    loggingTo,
  )
where

import Haskoin (Network (..))
import Haskoin.Store.Log (Logger)
import Haskoin.Store (StoreConfig (..))

-- | A network with no name, as a client of the store is given one.
anonymous :: Network -> Network
anonymous n = let Network {..} = n in Network {name = "", ..}

-- | A store configuration that logs through another logger.
loggingTo :: Logger -> StoreConfig -> StoreConfig
loggingTo l c = let StoreConfig {..} = c in StoreConfig {logger = l, ..}
