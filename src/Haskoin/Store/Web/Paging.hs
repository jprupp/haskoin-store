-- |
-- Module      : Haskoin.Store.Web.Paging
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- How many items a page of the API has, and how far into a list it
-- starts, from what a request asks and the limits of the server
-- ('Haskoin.Store.Web.WebLimits'). The web server
-- ("Haskoin.Store.Web") calls these, and nothing else decides a page.
--
-- = The problem
--
-- A client may ask for any number: the parameters @limit@, @offset@ and
-- @n@ are read as natural numbers, of any size. The database takes a
-- page as two numbers of 32 bits ('Haskoin.Store.Common.Limits'). A
-- number of 32 bits holds up to 4,294,967,295; a larger one, converted,
-- loses its high bits. So @offset=4294967296@ became an offset of 0, and
-- @limit=4294967297@ a limit of 1: the client got another page than it
-- asked for, and an offset past the maximum of the server passed its
-- check. The server once did exactly that.
--
-- = What is done here
--
-- No number is ever narrowed with 'fromIntegral' or 'fromInteger', which
-- keep the low bits. A request is read as a 'Natural', and made a number
-- of 32 bits by 'fits' alone, which gives 'Nothing' for a number that 32
-- bits cannot hold ('toIntegralSized'). So a conversion that wraps around
-- cannot be written here: the type of 'fits' makes every caller say what
-- a number too large becomes. An offset that is past the maximum, or that
-- cannot be held, is refused, and the client is told the largest one it
-- may ask for. A limit is cut down to the maximum, as it always was.
--
-- = What holds, and how it is known
--
-- * No limit or offset wraps around: by construction, as above.
-- * A limit is never above the maximum of the server, when there is one,
--   and a page with a maximum is never empty by mistake: its limit is at
--   least one. A count of Blockchain.info is never above what was asked,
--   nor above the maximum. An offset that is accepted is the one that the
--   client asked for, and a refusal names a bound below it. Each is a
--   QuickCheck property of "Haskoin.Store.Web.PagingSpec", over settings
--   and requests drawn near every limit and past 2^32.
module Haskoin.Store.Web.Paging
  ( pageLimit,
    countLimit,
    pageOffset,
    fits,
  )
where

import Data.Bits (toIntegralSized)
import Data.Word (Word32)
import Numeric.Natural (Natural)

-- | A natural number as a number of 32 bits, if it fits. The one way that
-- this module narrows a number.
fits :: Natural -> Maybe Word32
fits = toIntegralSized

-- | The limit of a page of the API, given the maximum of the server, its
-- default, and what the request asks, if it asks. A maximum of 0 is no
-- maximum. A request for 0, or for more than the maximum, has the maximum;
-- a request that asks nothing has the default, cut down to the maximum.
-- The answer is a limit as 'Haskoin.Store.Common.Limits' takes it, where 0
-- is no limit: so a request for more than 32 bits hold, from a server
-- without a maximum, has no limit, which is more than any number it could
-- have been given.
pageLimit :: Word32 -> Word32 -> Maybe Natural -> Word32
pageLimit most fallback asked = case maybe (Just fallback) fits asked of
  Just 0 -> most
  Just n
    | most == 0 -> n
    | otherwise -> min most n
  -- more than 32 bits hold: the maximum, or no limit if there is none
  Nothing -> most

-- | How many items a list of the API of Blockchain.info has: the number
-- that the request asks, or the default, and no more than the maximum of
-- the server if it has one. Unlike 'pageLimit', 0 is no item, and so is
-- no number: a count of 0 is not "as many as allowed" there. A count
-- that 32 bits cannot hold, on a server without a maximum, is the
-- largest that they can.
countLimit :: Word32 -> Word32 -> Maybe Natural -> Word32
countLimit most fallback asked = case maybe (Just fallback) fits asked of
  Just n
    | most == 0 -> n
    | otherwise -> min most n
  Nothing
    | most == 0 -> maxBound
    | otherwise -> most

-- | The offset of a page, given the maximum of the server (0 for none)
-- and what the request asks: the offset asked, or, when it is past the
-- maximum or past what 32 bits hold, the largest offset that the server
-- takes, to say in the refusal.
pageOffset :: Word32 -> Natural -> Either Word32 Word32
pageOffset most asked = case fits asked of
  Just n
    | most > 0 && n > most -> Left most
    | otherwise -> Right n
  Nothing
    | most > 0 -> Left most
    | otherwise -> Left maxBound
