-- |
-- Module      : Haskoin.Store.Database.Mended
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The mended places: where the node's files hold the blocks that the node
-- wrote somewhere else after the folder recorded their places
-- (@docs\/shared-files.md@). The record of a block never changes, so these
-- places are kept beside it, in one tag of the folder.
--
-- The tag holds at most so many blocks ('maxMended'), as each fold writes
-- it whole. Once a block found no room, 'isOver' says so for the life of
-- the process, and the first file not left for good must not rise: a
-- block that moved was in no file left for good, so the next start walks
-- the files that held it and finds it again.
module Haskoin.Store.Database.Mended
  ( Mended,
    maxMended,
    noneMended,
    mendedPlace,
    mendedCount,
    mendedPlaces,
    mend,
    forget,
    isOver,
    mendedText,
    readMended,
  )
where

import Data.ByteString (ByteString)
import Data.Bytewise (decode, encode)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text.Encoding qualified as T
import Haskoin (BlockHash)
import Haskoin.Store.Database.Types (BlockFileVal)
import Haskoin.Util (decodeHex, encodeHex)

-- | The mended places of blocks, and the tag that says them.
data Mended = Mended
  { limit :: !Int,
    places :: !(Map BlockHash BlockFileVal),
    over :: !Bool,
    -- made when first read, and once: a check of the chain may mend
    -- thousands of blocks before the next step
    text :: ByteString
  }

-- | The most blocks that the tag holds: 8,192, about 1 MB of text. A
-- check of a main network looks at about 2,000 blocks.
maxMended :: Int
maxMended = 8192

-- | No mended places, with room for so many.
noneMended :: Int -> Mended
noneMended limit = mendedOf limit False Map.empty

mendedOf :: Int -> Bool -> Map BlockHash BlockFileVal -> Mended
mendedOf limit over places =
  Mended {limit, places, over, text = T.encodeUtf8 (encodeHex (encode (Map.toList places)))}

-- | The mended place of a block.
mendedPlace :: BlockHash -> Mended -> Maybe BlockFileVal
mendedPlace h m = Map.lookup h m.places

-- | How many blocks have a mended place.
mendedCount :: Mended -> Int
mendedCount m = Map.size m.places

-- | The mended places, by block.
mendedPlaces :: Mended -> Map BlockHash BlockFileVal
mendedPlaces m = m.places

-- | Set the mended place of a block. A new block for which there is no
-- room is left out, and 'isOver' holds from then on.
mend :: BlockHash -> BlockFileVal -> Mended -> Mended
mend h v m
  | mendedPlace h m == Just v = m
  | Map.member h m.places || Map.size m.places < m.limit = mendedOf m.limit m.over (Map.insert h v m.places)
  | otherwise = Mended {limit = m.limit, places = m.places, over = True, text = m.text}

-- | Forget the mended place of a block.
forget :: BlockHash -> Mended -> Mended
forget h m
  | Map.member h m.places = mendedOf m.limit m.over (Map.delete h m.places)
  | otherwise = m

-- | Whether a block was left out for lack of room.
isOver :: Mended -> Bool
isOver m = m.over

-- | The value of the tag: hex, as a tag is one printable word.
mendedText :: Mended -> ByteString
mendedText m = m.text

-- | The mended places of a tag, with room for so many from now on.
readMended :: Int -> ByteString -> Either String Mended
readMended limit given = do
  hex <- either (Left . show) Right (T.decodeUtf8' given)
  bytes <- maybe (Left "not hex") Right (decodeHex hex)
  mendedOf limit False . Map.fromList <$> decode bytes
