{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Store.Settled.Read.History
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The histories of several addresses joined on their transaction
-- numbers, a piece at a time: for a page of their transactions, and for
-- their count.
--
-- == The problem
--
-- The history of an address is a list of transaction numbers, newest
-- first, in its record ("Haskoin.Store.Settled.Files.Address.Record").
-- A page of the history of several addresses is their transactions
-- together, newest first, each once, from an offset. The numbers are
-- enough to make it: a number is the rank of its transaction in the
-- chain, so the order of the numbers is the order of the chain, by
-- height and then by place in the block, which is the order of the
-- store. Only the transactions of the page then need their ids, which
-- cost a read of the node's files and a hash each.
--
-- The reader used to give each transaction of the offset its id too,
-- and to hold the lists of every address in memory: a page at offset
-- 50,000 read 50,100 transactions to give 100.
--
-- == The design
--
-- Each history is a t'Numbers': the numbers of a piece of it, and how to
-- read the next piece. 'foldDistinct' takes the newest number of all the
-- histories, again and again, and gives each number once: the histories
-- of two addresses share the transactions from one to the other. It
-- reads the next piece of a history only when its numbers are all
-- taken, and stops when its caller has what it wants. So what it holds
-- is a piece of each history, whatever their lengths.
--
-- 'distinctPage' skips an offset of distinct numbers and takes a limit
-- of them, and 'distinctCount' counts them all. Skipping still decodes
-- the numbers of the offset, about a byte each, but reads no
-- transaction. A page of one history needs no join: its record skips
-- the offset by rank, with the table of its blocks
-- ('Haskoin.Store.Settled.Files.Address.Lookup.historyNumbers').
--
-- Everything here is in any monad, so that a test joins lists in
-- 'Data.Functor.Identity.Identity' and compares the result with a sort.
module Haskoin.Store.Settled.Read.History
  ( Numbers (..),
    noMore,
    listed,
    Step (..),
    foldDistinct,
    distinctPage,
    distinctCount,
  )
where

import Data.Map.Strict qualified as Map
import Data.Word (Word32)

-- | Transaction numbers of a history, newest first, a piece at a time:
-- the next piece and what follows it, or 'Nothing' at the end. Every
-- number is below the numbers before it.
newtype Numbers m = Numbers {next :: m (Maybe ([Word32], Numbers m))}

-- | The end of a history.
noMore :: (Applicative m) => Numbers m
noMore = Numbers (pure Nothing)

-- | A history in memory, newest first, as one piece.
listed :: (Applicative m) => [Word32] -> Numbers m
listed = \case
  [] -> noMore
  numbers -> Numbers (pure (Just (numbers, noMore)))

-- | What a fold does after a number: go on with this state, or stop with
-- it.
data Step a
  = More !a
  | Enough !a

-- | Folds the distinct numbers of histories, newest first, until the
-- function says it has enough. Each history is given by its first piece,
-- which the caller has read, and the rest. A number that several
-- histories have is given once.
--
-- The histories wait in a map by their newest number not yet taken, so
-- that a step costs the logarithm of their count: an extended public key
-- asks for thousands of addresses at once.
foldDistinct :: (Monad m) => (a -> Word32 -> Step a) -> a -> [([Word32], Numbers m)] -> m a
foldDistinct step start histories = do
  firsts <- mapM advance histories
  go start (foldl' enqueue Map.empty firsts)
  where
    go state waiting = case Map.maxViewWithKey waiting of
      Nothing -> pure state
      Just ((number, cursors), others) -> case step state number of
        Enough done -> pure done
        More state' -> do
          moved <- mapM advance cursors
          go state' (foldl' enqueue others moved)
    -- The newest number of a history that is not taken, and the rest
    advance (piece, rest) = case piece of
      number : later -> pure (Just (number, (later, rest)))
      [] ->
        rest.next >>= \case
          Nothing -> pure Nothing
          Just more -> advance more
    enqueue waiting = \case
      Nothing -> waiting
      Just (number, cursor) -> Map.insertWith (<>) number [cursor] waiting

-- | Where a page stands: the numbers still to skip, those still to take,
-- and those taken, last first.
data Paging = Paging !Int !Int ![Word32]

-- | The distinct numbers of histories, newest first, after so many of
-- them, and so many at most.
distinctPage :: (Monad m) => Int -> Int -> [([Word32], Numbers m)] -> m [Word32]
distinctPage skip limit histories
  | limit <= 0 = pure []
  | otherwise = taken <$> foldDistinct step (Paging (max 0 skip) limit []) histories
  where
    taken (Paging _ _ numbers) = reverse numbers
    step (Paging left wanted numbers) number
      | left > 0 = More (Paging (left - 1) wanted numbers)
      | wanted <= 1 = Enough (Paging 0 0 (number : numbers))
      | otherwise = More (Paging 0 (wanted - 1) (number : numbers))

-- | The count of the distinct numbers of histories.
distinctCount :: (Monad m) => [([Word32], Numbers m)] -> m Int
distinctCount = foldDistinct (\count _ -> More (count + 1)) 0
