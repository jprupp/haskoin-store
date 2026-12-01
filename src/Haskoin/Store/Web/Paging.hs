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
-- The numbers are compared as numbers of any size ('Integer'), and
-- converted to 32 bits only once they are known to fit ('narrow'). An
-- offset that is past the maximum, or that cannot be held, is refused,
-- and the client is told the largest one it may ask for. A limit is cut
-- down to the maximum, as it always was.
--
-- = Proved
--
-- The refinement types in the comments that start with @{-\@@ state the
-- rules, and Liquid Haskell checks them (@scripts\/liquid.sh@,
-- @docs\/coverage.md@), for every request and every setting:
--
-- * every number converted to 32 bits fits in them, so that no limit
--   or offset ever wraps around;
-- * a limit is never above the maximum of the server, when there is one,
--   and a page of the API with a maximum is never empty by mistake: its
--   limit is at least one;
-- * an offset that is accepted is the one that the client asked for.
--
-- Liquid Haskell takes numbers of fixed width for numbers without bounds,
-- and a conversion between them for no change at all (@docs\/coverage.md@).
-- That is why the arithmetic is in 'Integer', where its numbers are what
-- the program computes, and why the two conversions to 'Integer' at the
-- edge are stated, as @assume@ lines: they are facts of "Prelude", not
-- proved here.
module Haskoin.Store.Web.Paging
  ( pageLimit,
    countLimit,
    pageOffset,
    largest,
  )
where

import Data.Word (Word32)
import Numeric.Natural (Natural)

-- | The largest number of 32 bits, 4,294,967,295: the largest limit or
-- offset that the database can be given.
{-@ largest :: {v:Integer | v == 4294967295} @-}
largest :: Integer
largest = 4294967295

-- | A number of 32 bits as a number of any size. What 'toInteger' gives
-- for a 'Word32' is between 0 and 'largest': a fact of "Prelude", which
-- Liquid Haskell does not know, as it knows no bounds of 'Word32'.
{-@ assume wide :: Word32 -> {v:Integer | 0 <= v && v <= 4294967295} @-}
wide :: Word32 -> Integer
wide = toInteger

-- | A natural number as a number of any size: never below zero, a fact
-- of "Numeric.Natural".
{-@ assume whole :: Natural -> {v:Integer | 0 <= v} @-}
whole :: Natural -> Integer
whole = toInteger

-- | A number that fits in 32 bits, as one. The type asks every caller to
-- show that it fits, which is what makes the conversion exact.
{-@ narrow :: {v:Integer | 0 <= v && v <= 4294967295} -> Word32 @-}
narrow :: Integer -> Word32
narrow = fromInteger

-- | The limit of a page of the API, given the maximum of the server, its
-- default, and what the request asks, if it asks. A maximum of 0 is no
-- maximum. A request for 0, or for more than the maximum, has the maximum;
-- a request that asks nothing has the default, cut down to the maximum.
-- The answer is a limit as 'Haskoin.Store.Common.Limits' takes it, where 0
-- is no limit: so a request for more than 32 bits hold, from a server
-- without a maximum, has no limit, which is more than any number it could
-- have been given.
{-@ pageLimit :: most:Word32 -> Word32 -> Maybe Natural -> Word32 @-}
pageLimit :: Word32 -> Word32 -> Maybe Natural -> Word32
pageLimit most fallback asked =
  narrow (limitOf (wide most) (maybe (wide fallback) whole asked))

-- | 'pageLimit' in numbers of any size.
{-@ limitOf ::
      most:{Integer | 0 <= most && most <= 4294967295} ->
      asked:{Integer | 0 <= asked} ->
      {v:Integer | 0 <= v && v <= 4294967295
                   && (most > 0 => (0 < v && v <= most))
                   && (most == 0 && asked <= 4294967295 => v == asked)} @-}
limitOf :: Integer -> Integer -> Integer
limitOf most asked
  | asked == 0 = most
  | most == 0 = if asked > largest then 0 else asked
  | otherwise = min most asked

-- | How many items a list of the API of Blockchain.info has: the number
-- that the request asks, or the default, and no more than the maximum of
-- the server if it has one. Unlike 'pageLimit', 0 is no item, and so is
-- no number: a count of 0 is not "as many as allowed" there. A count
-- that 32 bits cannot hold, on a server without a maximum, is the
-- largest that they can.
{-@ countLimit :: Word32 -> Word32 -> Maybe Natural -> Word32 @-}
countLimit :: Word32 -> Word32 -> Maybe Natural -> Word32
countLimit most fallback asked =
  narrow (countOf (wide most) (maybe (wide fallback) whole asked))

-- | 'countLimit' in numbers of any size.
{-@ countOf ::
      most:{Integer | 0 <= most && most <= 4294967295} ->
      asked:{Integer | 0 <= asked} ->
      {v:Integer | 0 <= v && v <= asked && v <= 4294967295 && (most > 0 => v <= most)} @-}
countOf :: Integer -> Integer -> Integer
countOf most asked
  | most == 0 = min largest asked
  | otherwise = min most asked

-- | The offset of a page, given the maximum of the server (0 for none)
-- and what the request asks: the offset asked, or, when it is past the
-- maximum or past what 32 bits hold, the largest offset that the server
-- takes, to say in the refusal.
{-@ pageOffset :: Word32 -> Natural -> Either Integer Word32 @-}
pageOffset :: Word32 -> Natural -> Either Integer Word32
pageOffset most asked = narrow <$> offsetOf (wide most) (whole asked)

-- | 'pageOffset' in numbers of any size.
{-@ offsetOf ::
      most:{Integer | 0 <= most && most <= 4294967295} ->
      asked:{Integer | 0 <= asked} ->
      Either {l:Integer | l < asked && 0 <= l && l <= 4294967295}
             {v:Integer | v == asked && v <= 4294967295 && (most > 0 => v <= most)} @-}
offsetOf :: Integer -> Integer -> Either Integer Integer
offsetOf most asked
  | most > 0 && asked > most = Left most
  | asked > largest = Left largest
  | otherwise = Right asked
