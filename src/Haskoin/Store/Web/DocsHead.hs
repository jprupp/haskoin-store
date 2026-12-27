{-# LANGUAGE TemplateHaskell #-}

-- |
-- Module      : Haskoin.Store.Web.DocsHead
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The look of the page of the API's reference, at the root of the server.
-- It is an internal module, for "Haskoin.Store.Web".
module Haskoin.Store.Web.DocsHead (docsHead) where

import Data.FileEmbed (embedFile, makeRelativeToProject)
import Data.Text (Text)
import Data.Text.Encoding (decodeASCII)

-- | What the store adds to the head of the page: its icon, a stylesheet
-- over that of Swagger UI, for light and for dark, a script that lets
-- Samsung Internet show the dark one, and the font of the headings.
-- All of it is in the page itself, so the page is never seen without it, and
-- asks no other server for it.
docsHead :: Text
docsHead =
  decodeASCII $
    $(makeRelativeToProject "src/Haskoin/Store/Web/docs-head.html" >>= embedFile)
      <> $(makeRelativeToProject "src/Haskoin/Store/Web/docs-font.html" >>= embedFile)
