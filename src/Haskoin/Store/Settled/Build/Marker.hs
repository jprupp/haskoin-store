-- |
-- Module      : Haskoin.Store.Settled.Build.Marker
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The frame that the markers of the steps of the first build share.
--
-- A step writes its marker last, when its files are complete
-- ("Haskoin.Store.Settled.Build.Drive.writeDurably"). The marker starts with
-- a line of text that names the step and the version of the layout of
-- the marker, such as @haskoin-store scan 2@, and ends with its last
-- field: no byte follows it.
--
-- == The versions
--
-- One rule for every step: the version of a marker changes when its
-- layout changes, or when the files that it describes change in a way
-- that the marker alone would not show. A marker of another version
-- does not decode, and a marker that does not decode counts as no
-- marker: the step runs again. A step that runs again first deletes the
-- markers of the steps that read its files
-- ("Haskoin.Store.Settled.Build.Step.startOver"), so that no later step
-- trusts files that an older version left.
--
-- The alternative, code that reads the markers of older versions, would
-- keep every older layout alive for files that a build deletes when it
-- is complete. A build that runs again costs minutes.
module Haskoin.Store.Settled.Build.Marker
  ( markerBytes,
    markerFields,
  )
where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (Get, Put, getByteString, isEmpty, putByteString, runGet, runPut)

-- | The bytes of a marker: its first line, then its fields.
markerBytes :: ByteString -> Put -> ByteString
markerBytes line fields = runPut (putByteString line >> fields)

-- | The fields of a marker from its bytes, or why they are not one: a
-- first line that is not this one, as a marker of another version has,
-- fields that are cut, or bytes after them. The text names the step,
-- such as @step 2@.
markerFields :: ByteString -> String -> Get a -> ByteString -> Either String a
markerFields line step fields = runGet $ do
  start <- getByteString (BS.length line)
  unless (start == line) $ fail ("not a marker of " <> step <> " of this version")
  value <- fields
  end <- isEmpty
  unless end $ fail "bytes follow the marker"
  pure value
