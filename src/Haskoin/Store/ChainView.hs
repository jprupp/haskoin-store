-- |
-- Module      : Haskoin.Store.ChainView
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The chain as one reader of the database sees it, as a plain record of
-- functions: its best block, a header at a height, and the three searches
-- by time of the API.
--
-- = Why a record, and why of one reader
--
-- The web server and the queries ("Haskoin.Store.Web",
-- "Haskoin.Store.Common") need a little of the chain: how high it is, the
-- header at a height, the block of a time. A request reads everything from
-- the view of the database at the fleet tip, and the chain is no
-- exception: its chain view is made of the reads of that one reader
-- ('Haskoin.Store.Common.chainOf'), with the reader's best block as its
-- top. A search by time then finds a block that the request can read, and
-- the same block on every store of the fleet.
--
-- Nothing but a reader makes a chain view: one made from the store's own
-- best header would run ahead of the fleet tip.
module Haskoin.Store.ChainView
  ( ChainView (..),
    ChainHeader (..),
    headerChainView,
  )
where

import Control.Exception (throwIO)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Word (Word32)
import Haskoin (BlockHash, BlockHeader (..), BlockHeight, headerHash)
import Haskoin.Store.Data (UnixTime)

-- | A header of the chain that the store follows, with its height: all
-- that the readers use of one. The node that the store follows tells
-- both.
data ChainHeader = ChainHeader
  { header :: !BlockHeader,
    height :: !BlockHeight
  }
  deriving (Eq, Show)

-- | The chain of one reader of the database, as a request sees it
-- ('Haskoin.Store.Common.chainOf').
data ChainView = ChainView
  { -- | the best block of the reader, where the searches end: for a
    -- request, the fleet tip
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
    -- the one given; 'Nothing' if there is none
    firstMtpAtOrAfter :: !(UnixTime -> IO (Maybe BlockHash))
  }

-- | A chain view from its best block, where the searches end, the header of
-- the chain at a height, and the time in that header.
--
-- The searches halve on heights and read nothing but times: a step of a
-- search by median time past takes eleven of them. The store has the times
-- of its whole chain in memory, so a search reads one header, that of the
-- block that it finds. A height without a time or a header, up to the best
-- block, is a corrupt chain, and an exception.
--
-- The times of blocks are not in order, so a search finds a block of the
-- right time, not always the first one.
headerChainView :: IO ChainHeader -> (BlockHeight -> IO (Maybe ChainHeader)) -> (BlockHeight -> IO Word32) -> ChainView
headerChainView top heightHeader timeAt =
  ChainView
    { best = top,
      ancestor = \height tip ->
        if height > tip.height
          then return (Right Nothing)
          else maybe (Left (missing height)) (Right . Just) <$> heightHeader height,
      firstAtOrAfter = \q -> search False (byTime q),
      lastAtOrBefore = \q -> search True (byTime q),
      firstMtpAtOrAfter = \q -> search False (byMtp q)
    }
  where
    missing height = "the store does not have a block at height " <> show height <> " yet"
    byTime, byMtp :: UnixTime -> BlockHeight -> IO Ordering
    byTime q height = (`compare` q) . fromIntegral <$> timeAt height
    byMtp q height =
      (`compare` q) . fromIntegral . medianOf
        <$> mapM timeAt (height :| [height - n | n <- [1 .. min height 10]])
    -- the median time past as the nodes take it (@GetMedianTimePast@ of
    -- Bitcoin Core): the middle one of the sorted times, the later of the
    -- two middle ones for an even count; half the count is below it
    medianOf :: NonEmpty Word32 -> Word32
    medianOf ts = NE.sort ts NE.!! (length ts `div` 2)
    -- the last block that is not after what is searched for, going up, or
    -- the first that is not before it; each height is compared once
    search :: Bool -> (BlockHeight -> IO Ordering) -> IO (Maybe BlockHash)
    search up f = do
      end <- (.height) <$> top
      low <- f 0
      high <- f end
      found <- go (0, low) (end, high)
      mapM hashAt found
      where
        go (a, low) (b, high)
          | up && low == GT || not up && high == LT = return Nothing
          | not up && low /= LT = return (Just a)
          | up && high /= GT = return (Just b)
          | b - a <= 1 = return (Just (if up then a else b))
          | otherwise = do
              let m = a + (b - a) `div` 2
              middle <- f m
              if middle == LT then go (m, middle) (b, high) else go (a, low) (m, middle)
    hashAt height =
      heightHeader height
        >>= maybe (throwIO (userError (missing height))) (return . headerHash . (.header))
