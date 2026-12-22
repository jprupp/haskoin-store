-- |
-- Module      : Haskoin.Store.Database.Rocks.Properties
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The numbers that RocksDB gives about itself (its properties), read in
-- one place for the two parts of the store that report them: the check of
-- the database in @\/health@ ("Haskoin.Store.Database.Rocks.Stalls") and
-- @\/dbstats@ ('Haskoin.Store.Database.Rocks.Reader.readDbStats').
--
-- RocksDB answers a property as text, or not at all: a property that this
-- version does not know, a level past the last one, a column family of
-- another kind of table. A property that it does not give, or gives as
-- anything but a whole number, is 'Nothing' here, which the reports say as
-- not known. It is never 0: 0 is a number that RocksDB gave, and a made-up
-- one would say that a database that cannot be read is idle and empty.
--
-- The reads go through a t'Properties', not straight to the database, so
-- that a test can give a reader that answers nothing, as a RocksDB that
-- does not know the properties would.
module Haskoin.Store.Database.Rocks.Properties
  ( Properties (..),
    properties,
    summed,
  )
where

import Data.ByteString.Char8 qualified as BS8
import Data.Word (Word64)
import Database.RocksDB (ColumnFamily, DB, Property, columnFamilies, getProperty, getPropertyCF)
import Text.Read (readMaybe)

-- | How to read the properties of a database.
data Properties = Properties
  { -- | a property of a column family, or of the @default@ one for
    -- 'Nothing', as a whole number; 'Nothing' when RocksDB does not give
    -- it as one
    number :: Maybe ColumnFamily -> Property -> IO (Maybe Word64),
    -- | every column family, @default@ first ('Nothing')
    families :: [Maybe ColumnFamily]
  }

-- | The properties of a database of RocksDB.
properties :: DB -> Properties
properties db =
  Properties
    { number = \cf p -> do
        v <- maybe (getProperty db p) (\c -> getPropertyCF db c p) cf
        return (v >>= readMaybe . BS8.unpack),
      families = Nothing : map Just (columnFamilies db)
    }

-- | A property of every column family, added up; 'Nothing' when one of
-- them does not give it, since a sum without a part is not the total, or
-- when the sum does not fit in 64 bits.
summed :: Properties -> Property -> IO (Maybe Word64)
summed ps p = do
  parts <- mapM (\cf -> ps.number cf p) ps.families
  return $ do
    total <- sum . map toInteger <$> sequence parts
    if total <= toInteger (maxBound :: Word64) then Just (fromInteger total) else Nothing
