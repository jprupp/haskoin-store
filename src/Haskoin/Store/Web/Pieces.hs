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
-- Measured on 5,000 transactions of one address, 15 MB of JSON: the first
-- byte left after 11 ms where it took 96 ms, and sixteen such requests at
-- once took 197 MB of memory where they took 1,014 MB. The whole response
-- took as long as before: most of that time goes into encoding JSON, which
-- reading in pages does not change, but encoding them on several cores
-- does (see below). A short answer gains nothing, and is answered with its
-- items in hand.
--
-- = Why it is safe
--
-- The order of things makes it so. All that can refuse the request, and the
-- first page, come before the status line, so an error there is answered
-- as an error. A read that fails later can only cut the response short,
-- which a client sees as a response that does not end. So the pages are
-- for what the database itself names, such as the transactions listed in a
-- block or under an address: those are there, and their reads are not
-- expected to fail. One that fails all the same fails loudly, and never
-- leaves an item out of what it answers, as a raw block without one of
-- its transactions ('Haskoin.Store.Web.State.rawBlock'). What the client
-- names, such as a list of transaction hashes, may not be there, and is
-- read whole before anything is answered.
--
-- While a page is written the next ones are read, so that neither the
-- database nor the client waits for the other, and a slow client costs a
-- few pages of memory. Every page is read from the request's view of
-- the database at the fleet tip, which the request holds until its last
-- page is written ('Haskoin.Store.Database.Views.withViewAt'): the
-- pages are of one state of the chain, as a whole answer is. The price
-- is that a slow client holds that view, and the files of RocksDB that it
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
-- Measured with @scripts\/bench-web.sh@ on 5,000 transactions of one
-- address, eight cores, eight pages at once: one request at a time took
-- 77 ms where it took 176 ms, for 16% more CPU time. With eight requests at
-- once, enough to keep every core busy without it, as many were answered,
-- 5% fewer. So it is for a server with cores to spare, which is the usual
-- case: it shortens the wait, and does not make more answers out of the
-- same cores.
--
-- = The alternative
--
-- Lazy input and output, a lazy 'Data.ByteString.Lazy.ByteString' whose
-- chunks read the database when the server asks for them, would do the same
-- with less code. It was rejected: an error would come out of pure code,
-- and nothing would say when a read happens or ends.
module Haskoin.Store.Web.Pieces
  ( pieced,
    pageSpans,
    rendered,
  )
where

import Control.Exception (evaluate)
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Lazy qualified as L

-- | The bytes of a builder, all of them made, so that the work of making
-- them is done where this is run: in the thread that reads a page.
rendered :: Builder -> IO L.ByteString
rendered b = do
  let bytes = toLazyByteString b
  _ <- evaluate (L.length bytes)
  return bytes

-- | Cut a list of keys into pieces of a size, each read with the action
-- given, with how many keys it has: the pages of items that are read by
-- key.
pieced :: Int -> ([k] -> IO b) -> [k] -> [(Int, IO b)]
pieced size fetch = map (\ks -> (length ks, fetch ks)) . cut
  where
    cut [] = []
    cut ks = let (part, more) = splitAt (max 1 size) ks in part : cut more

-- | The pages of a list of so many items, of a size each but the last:
-- the position of the first item of each page, and how many it has.
pageSpans :: Int -> Int -> [(Int, Int)]
pageSpans size n = [(start, min step (n - start)) | start <- [0, step .. n - 1]]
  where
    step = max 1 size
