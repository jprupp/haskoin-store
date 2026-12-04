-- |
-- Module      : Haskoin.Store.ChainView
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the readers of a store know of the chain that it follows, as a
-- plain record of functions: the best header, a header at a height, and
-- the three searches by time of the API.
--
-- = Why a record
--
-- The web server and the queries ("Haskoin.Store.Web",
-- "Haskoin.Store.Common") need a little of the chain: how high it is, the
-- time of its best header, the header at a height, the block of a time.
-- The best header is the node's, as the follower last heard it; the rest
-- is of the store's own chain, its settled files and its database
-- ('Haskoin.Store.Follower.followerChainView'). A record of functions
-- keeps the readers apart from where each answer comes from, and lets a
-- test or a benchmark build one of its own
-- ('Haskoin.Store.Follower.storeChainView').
--
-- A type class would do the same with an instance where the record has a
-- value, and would put the choice of the source in the types of every
-- reader. A record is passed like any other value.
module Haskoin.Store.ChainView
  ( ChainView (..),
    ChainHeader (..),
  )
where

import Haskoin (BlockHash, BlockHeader, BlockHeight)
import Haskoin.Store.Data (UnixTime)

-- | A header of the chain that the store follows, with its height: all
-- that the readers use of one. The node that the store follows tells
-- both.
data ChainHeader = ChainHeader
  { header :: !BlockHeader,
    height :: !BlockHeight
  }
  deriving (Eq, Show)

-- | The chain that the store follows, as its readers see it.
--
-- This is the seam between the readers and the source of the chain: the
-- web server reads the chain only through it
-- ('Haskoin.Store.Follower.followerChainView').
data ChainView = ChainView
  { -- | the best header of the chain: what @\/health@ compares the best
    -- block of the database with, and the height of the
    -- Blockchain.info queries
    best :: !(IO ChainHeader),
    -- | the header at a height of the chain that ends at the header given,
    -- as a search of the API halves on it; 'Nothing' above that header,
    -- and 'Left' with why if the chain cannot say, which only a corrupt
    -- chain does
    ancestor :: !(BlockHeight -> ChainHeader -> IO (Either String (Maybe ChainHeader))),
    -- | the first block of the chain whose time is at or after the one
    -- given, in seconds; 'Nothing' if there is none
    firstAtOrAfter :: !(UnixTime -> IO (Maybe BlockHash)),
    -- | the last block of the chain whose time is at or before the one
    -- given; 'Nothing' if there is none
    lastAtOrBefore :: !(UnixTime -> IO (Maybe BlockHash)),
    -- | the first block of the chain whose median time past is at or after
    -- the one given; 'Left' with why if a block that the search needs is
    -- missing, which only a corrupt chain does
    firstMtpAtOrAfter :: !(UnixTime -> IO (Either String (Maybe BlockHash)))
  }
