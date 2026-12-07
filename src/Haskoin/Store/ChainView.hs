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
-- Nothing but a reader makes a chain view. A chain view of the store's
-- own, from its node's best header and its current database, would run
-- ahead of the fleet tip at every block: a search would find a block that
-- the request's view does not have (a 404 for @\/block\/time@ of now, an
-- empty list of the blocks of a day), or a block of the other branch
-- during a reorganisation.
--
-- A type class would do the same with an instance where the record has a
-- value, and would put the choice of the source in the types of every
-- reader. A record is passed like any other value.
module Haskoin.Store.ChainView
  ( ChainView (..),
    ChainHeader (..),
    headerChainView,
  )
where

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
    -- the one given; 'Left' with why if a block that the search needs is
    -- missing, which only a corrupt chain does
    firstMtpAtOrAfter :: !(UnixTime -> IO (Either String (Maybe BlockHash)))
  }

-- | A chain view from its best block, where the searches end, and the
-- header of the chain at a height. The searches halve on heights and
-- read nothing but headers: each step of a search by median time past
-- reads the eleven headers up to each of three heights.
--
-- The searches halve on the heights of the chain, as those of
-- haskoin-core 3 halved on its header chain (@binSearch@ of
-- @Haskoin.Block.Headers@, gone since haskoin-core 4): the times of blocks
-- are not in order, so a search finds a block of the right time, not
-- always the first one.
headerChainView :: IO ChainHeader -> (BlockHeight -> IO (Maybe ChainHeader)) -> ChainView
headerChainView top heightHeader =
  ChainView
    { best = top,
      ancestor = \height tip ->
        if height > tip.height
          then return (Right Nothing)
          else
            heightHeader height >>= \case
              Just found -> return (Right (Just found))
              Nothing -> return (Left ("the store does not have a block at height " <> show height <> " yet")),
      firstAtOrAfter = \q -> fmap hashOf <$> search False (byTime q),
      lastAtOrBefore = \q -> fmap hashOf <$> search True (byTime q),
      firstMtpAtOrAfter = \q -> fmap (fmap hashOf) <$> searchEither False (byMtp q)
    }
  where
    hashOf found = headerHash found.header
    byTime :: UnixTime -> ChainHeader -> IO (Either () Ordering)
    byTime q found = return (Right (fromIntegral found.header.timestamp `compare` q))
    byMtp :: UnixTime -> ChainHeader -> IO (Either String Ordering)
    byMtp q found = do
      parents <- mapM heightHeader [found.height - min found.height 10 .. found.height]
      case sequence parents of
        Just (p : ps) -> return (Right (fromIntegral (medianOf (fmap (.header.timestamp) (p :| ps))) `compare` q))
        _ -> return (Left ("the store lacks a block of the eleven up to height " <> show found.height))
    -- the median time past as the nodes take it (@GetMedianTimePast@ of
    -- Bitcoin Core): the middle one of the sorted times, the later of the
    -- two middle ones for an even count; half the count is below it
    medianOf :: NonEmpty Word32 -> Word32
    medianOf ts = NE.sort ts NE.!! (length ts `div` 2)
    search up f = either (\() -> Nothing) id <$> searchEither up f
    searchEither :: Bool -> (ChainHeader -> IO (Either e Ordering)) -> IO (Either e (Maybe ChainHeader))
    searchEither up f = do
      a <- heightHeader 0
      b <- top
      case a of
        Nothing -> return (Right Nothing)
        Just a' -> go a' b
      where
        go a b = do
          m <- heightHeader (a.height + (b.height - a.height) `div` 2)
          case m of
            Nothing -> return (Right Nothing)
            Just m' ->
              f a >>= either (return . Left) (\a' ->
                f b >>= either (return . Left) (\b' ->
                  f m' >>= either (return . Left) (\mo -> r (a, a') (b, b') (m', mo))))
        r (a, a') (b, b') (m, m')
          | if up then a' == GT else b' == LT = return (Right Nothing)
          | not up && a' /= LT = return (Right (Just a))
          | up && b' /= GT = return (Right (Just b))
          | b.height - a.height <= 1 = return (Right (Just (if up then a else b)))
          | a' /= GT && m' /= LT = go a m
          | m' /= GT && b' /= LT = go m b
          | otherwise = return (Right Nothing)
