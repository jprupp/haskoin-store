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
-- = Levels in the journal
--
-- Standard error says nothing of a line's severity. The journal of systemd
-- takes the standard error of a service, and that of a container that
-- Podman runs, line by line, and gives each a priority: that of the unit
-- (@info@) when the line has no mark, and for the container, @err@ for
-- everything on standard error. So @journalctl -p warning@ showed every
-- line of the store, and a real error stood among them. The convention
-- of @sd-daemon@ marks a line with its priority, @\<6\>@ for information,
-- which both strip and use (the unit's @SyslogLevelPrefix@, on by
-- default; Podman's @conmon@, with the journal as its log driver). The
-- store writes it when it runs where the journal reads its output
-- ('journalOutput') and nowhere else: a terminal or a file gets the plain
-- line ('priorityMark').
module Haskoin.Store.Log
  ( Logger (..),
    LogLevel (..),
    withLogger,
    withSource,
    journalOutput,
    priorityMark,
    logAt,
    logDebug,
    logInfo,
    logWarn,
    logError,
  )
where

import Control.Exception (bracket)
import Control.Monad (when)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import System.Environment (lookupEnv)
import System.IO (hIsTerminalDevice, stderr)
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
    -- | whether each line begins with its priority for the journal
    -- ('priorityMark')
    priorities :: !Bool,
    -- | write one formatted line
    push :: !(LogStr -> IO ())
  }

-- | Log to standard error in the order messages are logged, with the
-- priority of each line when the journal reads it ('journalOutput').
-- Buffered lines are written out when the action returns or throws.
withLogger :: LogLevel -> (Logger -> IO a) -> IO a
withLogger level go = do
  priorities <- journalOutput
  bracket (newFastLogger1 (LogStderr defaultBufSize)) snd $ \(push, _) ->
    go Logger {level, source = "", priorities, push}

-- | Whether the journal reads what the store writes to standard error: it
-- is not a terminal, and the store runs as a service of systemd, which
-- tells it so with @JOURNAL_STREAM@, or in a container of Podman, which
-- says so with @container@, and whose output the journal keeps by default.
-- A store whose output goes to a file, or through a pipe to a program that
-- does not read the marks, runs with neither and writes plain lines.
journalOutput :: IO Bool
journalOutput = do
  terminal <- hIsTerminalDevice stderr
  service <- isJust <$> lookupEnv "JOURNAL_STREAM"
  container <- isJust <$> lookupEnv "container"
  return (not terminal && (service || container))

-- | The mark of a level for the journal, as @sd-daemon@ writes them (the
-- levels of syslog): 7 for debug, 6 for information, 4 for a warning, 3
-- for an error.
priorityMark :: LogLevel -> LogStr
priorityMark = \case
  LevelDebug -> "<7>"
  LevelInfo -> "<6>"
  LevelWarn -> "<4>"
  LevelError -> "<3>"

-- | Same output with a different tag. The store tags the messages of each
-- component this way, such as @BlockStore@ and @Web@.
withSource :: Text -> Logger -> Logger
withSource source logger = logger {source}

-- | Log a message at a level, if the level is at least that of the
-- t'Logger'.
logAt :: LogLevel -> Logger -> Text -> IO ()
logAt l logger msg =
  when (l >= logger.level) . logger.push $
    mark <> "[" <> toLogStr (drop 5 (show l)) <> tag <> "] " <> toLogStr msg <> "\n"
  where
    mark = if logger.priorities then priorityMark l else ""
    tag
      | T.null logger.source = ""
      | otherwise = "#" <> toLogStr logger.source

-- | Log at 'LevelDebug', 'LevelInfo', 'LevelWarn' or 'LevelError'.
logDebug, logInfo, logWarn, logError :: Logger -> Text -> IO ()
logDebug = logAt LevelDebug
logInfo = logAt LevelInfo
logWarn = logAt LevelWarn
logError = logAt LevelError
