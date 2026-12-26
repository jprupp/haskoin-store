-- |
-- Module      : Haskoin.Store.Web.Pieces
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A response that is written while it is read.
--
-- A handler usually reads everything it answers with and then encodes it.
-- For a long list of large items, such as thousands of whole transactions,
-- that makes the client wait for the last item before it gets the first,
-- and makes the server hold the whole list for as long as the client takes
-- to read it. Here the list comes in pages, each an action that reads some
-- of the items, and the response is written page by page. Such an answer
-- is a t'Warpy.Stream.Stream' of warpy, which the endpoint of haskoin-core
-- declares and warpy-server sends by itself; this module cuts what the
-- database names into the pages of one ('pieced').
--
-- = What it gives and what it does not
--
-- The first byte leaves long before the last item is read, and a response
-- holds a few pages of memory, not the whole list. The whole response takes
-- as long as without pages: most of that time goes into encoding JSON, which
-- reading in pages does not change, but encoding them on several cores
-- does (see below). A list that fits in one page is answered with its items
-- in hand.
--
-- = Why it is safe
--
-- The order of things makes it so. All that can refuse the request, and the
-- first page, come before the status line, so an error there is answered
-- as an error. A read that fails later can only cut the response short,
-- which a client sees as a response that does not end.
--
-- What the database itself names, such as the transactions listed in a
-- block or under an address, is there, and its reads are not expected to
-- fail. One that fails all the same fails loudly, and never leaves an item
-- out of what it answers, as a raw block without one of its transactions
-- ('Haskoin.Store.Web.State.rawBlock').
--
-- What the client names, such as a list of transaction hashes, may not be
-- there. An item that is not found is left out of the list, and is no
-- error, so such a list needs no look at its end before it begins
-- ('named').
--
-- While a page is written the next ones are read, so that neither the
-- database nor the client waits for the other, and a slow client costs a
-- few pages of memory. Every page is read from the request's view of
-- the database at the fleet tip, which the request holds until its last
-- page is written ('Haskoin.Store.Database.Views.withViewAt'): the
-- pages are of one state of the chain, as a whole answer is. The price
-- is that a slow client holds that view, and the files of the database that it
-- reads, for as long as it reads. The pool of the fleet, in Redis, is no
-- part of the view (@docs\/one-fleet.md@).
--
-- = Encoding on several cores
--
-- Most of the time of a long answer goes into encoding its JSON, and one
-- thread doing it for a whole answer leaves the other cores idle. So warpy
-- encodes each page, down to its bytes, in the thread that reads it, and
-- warpy-server reads as many pages at once as the route says
-- ('Warpy.Stream.readingAhead'); the commas between pages are written in
-- order. A response holds at most that many pages, and one more being
-- written.
--
-- It costs some CPU time more, so it is for a server with cores to spare,
-- which is the usual case: it shortens the wait, and does not make more
-- answers out of the same cores.
module Haskoin.Store.Web.Pieces
  ( Sizes (..),
    evenly,
    pieced,
    weighed,
    named,
    namedEncoded,
    pagesStream,
    rendered,
  )
where

import Control.Exception (evaluate)
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Haskoin.Store.Common (Pages, PagesOf (..))
import Warpy.Stream (Encoded, Stream, stream, streamEncoded, streamOf, streamOfEncoded, streamUntil)

-- | The bytes of a builder, all of them made, so that the work of making
-- them is done where this is run: in the thread that reads a page.
rendered :: Builder -> IO L.ByteString
rendered b = do
  let bytes = toLazyByteString b
  _ <- evaluate (L.length bytes)
  return bytes

-- | How many keys the pieces of a list have.
data Sizes = Sizes
  { -- | the first piece, which the client waits for before anything is
    -- sent: few keys, for items that take long to read
    first :: !Int,
    -- | each piece after it, read while the one before it is sent
    next :: !Int
  }
  deriving (Eq, Show)

-- | Pieces of one size, for items that are read in no time.
evenly :: Int -> Sizes
evenly n = Sizes {first = n, next = n}

-- | Cut a list of keys into pieces of the sizes given, each read with the
-- action given, with how many keys it has: the pages of items that are read
-- by key.
pieced :: Sizes -> ([k] -> IO b) -> [k] -> [(Int, IO b)]
pieced sizes fetch = map (\ks -> (length ks, fetch ks)) . cut sizes.first
  where
    cut _ [] = []
    cut size ks = let (part, more) = splitAt (max 1 size) ks in part : cut sizes.next more

-- | Cut a list of items of very different sizes into pages, given the size
-- that is enough for a page and the size of each item. The first page is one
-- item, which the client waits for before anything is sent. A page after it
-- ends with the item that brings it to that size, or at 32 items. A page
-- costs a hand-over between threads, which is more than a small item costs.
weighed :: forall a. Int -> (a -> Int) -> [a] -> [[a]]
weighed enough size items = case splitAt 1 items of
  ([], _) -> []
  (first, rest) -> first : pages rest
  where
    pages [] = []
    pages xs = let (page, more) = splitAt (count 0 (take 32 xs)) xs in page : pages more
    -- how many items come to the size, all of them if they do not
    count :: Int -> [a] -> Int
    count _ [] = 0
    count n (x : xs)
      | n + size x >= enough = 1
      | otherwise = 1 + count (n + size x) xs

-- | The answer with what a client names by a list of keys, read so many at
-- a time as it is sent. The action leaves out what is not there. A list of
-- one piece at most, the first, is answered in hand, as one body: a server cannot tell
-- that a stream is short, and would make room to compress one of any length.
named :: Sizes -> ([k] -> IO [a]) -> [k] -> IO (Stream a)
named = namedBy streamOf stream

-- | 'named' for items whose JSON is at hand.
namedEncoded :: Sizes -> ([k] -> IO [Encoded a]) -> [k] -> IO (Stream a)
namedEncoded = namedBy streamOfEncoded streamEncoded

namedBy ::
  ([b] -> Stream a) ->
  ([IO [b]] -> Stream a) ->
  Sizes ->
  ([k] -> IO [b]) ->
  [k] ->
  IO (Stream a)
namedBy inHand inPages sizes fetch ks = case pieced sizes fetch ks of
  [] -> return (inHand [])
  [(_, piece)] -> inHand <$> piece
  pieces -> return (inPages (map snd pieces))

-- | The stream of a list read in pages, in hand if the first holds it all.
pagesStream :: Pages a -> Stream a
pagesStream = \case
  Pages xs [] -> streamOf xs
  Pages xs more -> streamUntil (return (Just xs) : more)
