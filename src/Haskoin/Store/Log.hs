-- |
-- Module      : Haskoin.Store.Log
-- Copyright   : No rights reserved
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- Logging to standard error. A t'Logger' is a plain value carried in the
-- configuration records of the store, so code that logs only needs 'IO'.
--
-- = Why a plain value
--
-- A logging monad transformer would force every function that logs into
-- that monad, and polymorphic loops in such a monad leak memory when GHC
-- does not specialise them. A record of three fields avoids both, and a
-- test or a program that logs elsewhere gives its own @push@ function
-- (the tests keep the lines in memory, the benchmarks drop them).
--
-- The lines look like those of monad-logger, @[Info#BlockStore] message@,
-- so that the logs of a store read as they always have.
--
-- = The peer-to-peer node
--
-- The peer-to-peer node of haskoin-node has a logger of the same shape,
-- which its configuration records take. 'nodeLogger' gives it the store's,
-- for as long as the store runs that node.
module Haskoin.Store.Log
  ( Logger (..),
    LogLevel (..),
    withLogger,
    withSource,
    logAt,
    logDebug,
    logInfo,
    logWarn,
    logError,
    nodeLogger,
  )
where

import Control.Exception (bracket)
import Control.Monad (when)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Node qualified as Node
import System.Log.FastLogger
  ( LogStr,
    LogType' (LogStderr),
    defaultBufSize,
    newFastLogger1,
    toLogStr,
  )

-- | Severity of a log message, from least to most severe.
data LogLevel
  = -- | everything, for debugging: each request, each message of a node
    LevelDebug
  | -- | what an operator wants in a quiet log: the best block, the start and
    -- the end of long steps
    LevelInfo
  | -- | something unusual that the store dealt with
    LevelWarn
  | -- | something wrong with this store, that someone should look at
    LevelError
  deriving (Eq, Ord, Show)

-- | Where and how to log. Every component of the store takes one in its
-- configuration. Build one with 'withLogger', or directly with any @push@
-- function to send log lines elsewhere.
data Logger = Logger
  { -- | messages below this level are dropped
    level :: !LogLevel,
    -- | tag printed with every message
    source :: !Text,
    -- | write one formatted line
    push :: !(LogStr -> IO ())
  }

-- | Log to standard error in the order messages are logged. Buffered lines
-- are written out when the action returns or throws.
withLogger :: LogLevel -> (Logger -> IO a) -> IO a
withLogger level go =
  bracket (newFastLogger1 (LogStderr defaultBufSize)) snd $ \(push, _) ->
    go Logger {level, source = "", push}

-- | Same output with a different tag. The store tags the messages of each
-- component this way, such as @BlockStore@ and @Web@.
withSource :: Text -> Logger -> Logger
withSource source logger = logger {source}

-- | Log a message at a level, if the level is at least that of the
-- t'Logger'.
logAt :: LogLevel -> Logger -> Text -> IO ()
logAt l logger msg =
  when (l >= logger.level) . logger.push $
    "[" <> toLogStr (drop 5 (show l)) <> tag <> "] " <> toLogStr msg <> "\n"
  where
    tag
      | T.null logger.source = ""
      | otherwise = "#" <> toLogStr logger.source

-- | Log at 'LevelDebug', 'LevelInfo', 'LevelWarn' or 'LevelError'.
logDebug, logInfo, logWarn, logError :: Logger -> Text -> IO ()
logDebug = logAt LevelDebug
logInfo = logAt LevelInfo
logWarn = logAt LevelWarn
logError = logAt LevelError

-- | The same logger for the configuration records of haskoin-node: the same
-- level, tag and lines.
nodeLogger :: Logger -> Node.Logger
nodeLogger logger =
  Node.Logger {level = nodeLevel logger.level, source = logger.source, push = logger.push}
  where
    nodeLevel l = case l of
      LevelDebug -> Node.LevelDebug
      LevelInfo -> Node.LevelInfo
      LevelWarn -> Node.LevelWarn
      LevelError -> Node.LevelError
