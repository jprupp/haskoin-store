{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TupleSections #-}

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
-- to read it. Here the list comes in pieces, each an action that reads some
-- of the items, and the response is written piece by piece. warpy-server
-- writes the answer ("Warpy.Server.Pieces"); this module makes its pieces
-- from what the database names ('toPieces').
--
-- = What it gives and what it does not
--
-- Measured on 5,000 transactions of one address, 15 MB of JSON: the first
-- byte left after 11 ms where it took 96 ms, and sixteen such requests at
-- once took 197 MB of memory where they took 1,014 MB. The whole response
-- took as long as before: most of that time goes into encoding JSON, which
-- reading in pieces does not change, but encoding them on several cores
-- does (see below). A short answer gains nothing, and should stay with the
-- routes that read first.
--
-- = Why it is safe
--
-- The order of things makes it so. All that can refuse the request, and the
-- first piece, come before the status line, so an error there is answered
-- as an error. A read that fails later can only cut the response short,
-- which a client sees as a response that does not end. So the pieces are
-- for what the database itself names, such as the transactions listed in a
-- block or under an address: those are there, and their reads are not
-- expected to fail. One that fails all the same fails loudly, and never
-- leaves an item out of what it answers, as a raw block without one of
-- its transactions ('Haskoin.Store.Web.State.rawBlock'). What the client names, such as a list of transaction
-- hashes, may not be there, and is read whole before anything is answered.
--
-- While a piece is written the next ones are read, so that neither the
-- database nor the client waits for the other, and a slow client costs a
-- few pieces of memory. Every piece is read from the request's view of
-- the database at the fleet tip, which the request holds until its last
-- piece is written ('Haskoin.Store.Database.Views.withViewAt'): the
-- pieces are of one state of the chain, as a whole answer is. The price
-- is that a slow client holds that view, and the files of RocksDB that it
-- reads, for as long as it reads. The pool of the fleet, in Redis, is no
-- part of the view (@docs\/one-fleet.md@).
--
-- = Encoding on several cores
--
-- Most of the time of a long answer goes into encoding its JSON, and one
-- thread doing it for a whole answer leaves the other cores idle. So each
-- piece is encoded, down to its bytes, in the thread that reads it, and
-- several pieces are read and encoded at once, as many as 'toPieces' is
-- told. What has to be done in order, such as the comma between the
-- items of two pieces, which depends on whether the pieces before had any,
-- is left for the writer, and is cheap: a t'Piece' is an action in two
-- steps, the first one that may run beside the others, and the second one
-- that runs in order ('toPieces' hands the pieces over in order). A
-- response holds at most that many pieces, and one more being written.
--
-- Measured with @scripts\/bench-web.sh@ on 5,000 transactions of one
-- address, eight cores, eight pieces at once: one request at a time took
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
  ( -- * Pieces
    Piece,
    piece,
    pieceOf,
    pieced,
    listPieces,
    around,
    hexOf,

    -- * The pieces of warpy-server
    toPieces,
  )
where

import Control.Concurrent.MVar (newEmptyMVar, newMVar, putMVar, readMVar)
import System.IO.Unsafe (unsafeInterleaveIO)
import Warpy.Server.Pieces qualified as W

import Control.Exception (evaluate)
import Data.Aeson.Encoding (Encoding, fromEncoding)
import Data.ByteString.Builder (Builder, lazyByteString, toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.Bytes.Put (runPutL)
import Data.Bytes.Serial (Serial (..))
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (intersperse)
import Haskoin.Util (hexBuilder)

-- | A piece of a response, with how many items it holds, known before it is
-- read. Its outer action reads what the piece is made of and encodes it to
-- bytes, and may run at the same time as those of other pieces; it gives
-- how many bytes it made. The action that it gives runs in order, right
-- before the piece is written, and gives the bytes to write. It should be
-- cheap: it is there for what depends on the pieces before, such as a
-- comma.
data Piece = Piece !Int (IO (Int, IO Builder))

-- | A piece from an action that reads its bytes, with no items to pay for
-- in advance. They are encoded in the thread that reads them, so the
-- action that it gives only hands them over.
piece :: IO Builder -> Piece
piece = pieceOf 0

-- | A piece of so many items from an action that reads their bytes.
pieceOf :: Int -> IO Builder -> Piece
pieceOf n act = Piece n $ do
  bytes <- rendered =<< act
  return (fromIntegral (L.length bytes), return (lazyByteString bytes))

-- | The bytes of a builder, all of them made, so that the work of making
-- them is done where this is run.
rendered :: Builder -> IO L.ByteString
rendered b = do
  let bytes = toLazyByteString b
  _ <- evaluate (L.length bytes)
  return bytes

-- | Cut a list of keys into pieces of a size, each read with the action
-- given, with how many keys it has: the pieces of items that are read by
-- key.
pieced :: Int -> ([k] -> IO b) -> [k] -> [(Int, IO b)]
pieced size fetch = map (\ks -> (length ks, fetch ks)) . cut
  where
    cut [] = []
    cut ks = let (part, more) = splitAt (max 1 size) ks in part : cut more

-- | The pieces of a JSON array from pieces of its items: the same bytes as
-- the list of all the items encoded at once. A piece may have no items.
-- The items of each piece are encoded where it is read; whether a comma
-- comes before them, which depends on whether an item came in the pieces
-- before, is settled in order, as 'toPieces' hands the pieces over.
listPieces :: (b -> Encoding) -> [(Int, IO [b])] -> IO [Piece]
listPieces enc pieces = do
  begun <- newIORef False
  let encoded (n, part) = Piece n $ do
        items <- part
        bytes <- rendered (mconcat (intersperse "," (map (fromEncoding . enc) items)))
        return . (fromIntegral (L.length bytes),) $ do
          was <- readIORef begun
          let has = not (null items)
          writeIORef begun (was || has)
          return ((if was && has then "," else mempty) <> lazyByteString bytes)
  return (around "[" "]" (map encoded pieces))

-- | Pieces with bytes before the first and after the last, without a piece
-- more: the first piece stays the one that is read before the response.
around :: Builder -> Builder -> [Piece] -> [Piece]
around open close = \case
  [] -> [piece (return (open <> close))]
  [only] -> [wrap open close only]
  first : more -> wrap open mempty first : ending more
  where
    ending [] = []
    ending [final] = [wrap mempty close final]
    ending (p : more) = p : ending more
    wrap before after (Piece n p) = Piece n (fmap (fmap (fmap (\b -> before <> b <> after))) p)

-- | The serialization of a value, in hexadecimal.
hexOf :: (Serial a) => a -> Builder
hexOf = hexBuilder . runPutL . serialize

-- | Pieces of the store as the pieces of warpy-server: the first read in
-- the request's thread, the others each in a thread of its own, as many
-- ahead as asked, and handed over in order. The order matters: a piece of
-- 'listPieces' knows whether it needs a comma only once those before it
-- are handed over. The list of actions is made as it is read, so that an
-- answer of many pieces takes no more memory than one of a few.
toPieces :: Int -> [Piece] -> IO (W.Pieces o)
toPieces n ps = do
  start <- newMVar ()
  W.rawPieces n <$> chain start ps
  where
    chain _ [] = return []
    chain prev (Piece _ p : more) = do
      done <- newEmptyMVar
      rest <- unsafeInterleaveIO (chain done more)
      let act = do
            (_, hand) <- p
            readMVar prev
            bytes <- toLazyByteString <$> hand
            putMVar done ()
            return bytes
      return (act : rest)
