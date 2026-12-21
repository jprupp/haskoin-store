{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | @haskoin-node-files@: the readers of the node files of the store run
-- over the @blocks@ folder of a real node.
--
-- > haskoin-node-files map NETWORK FOLDER [--tip HASH]
--
-- @map@ walks the files, builds the map of the chain and prints what it
-- found. @--tip@ takes the node's @getbestblockhash@: the chain is then
-- the one to that block, and the report says whether the chain that the
-- files alone give ('Haskoin.Store.NodeFiles.ChainMap.bestChain') ends
-- there too. See "NodeFilesTool".
module Main (main) where

import Control.Monad (forM_)
import Data.Text qualified as T
import Haskoin.Block.Common (hexToBlockHash)
import Haskoin.Network.Constants (withNetwork)
import NodeFilesTool
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  hSetBuffering stderr LineBuffering
  args <- getArgs
  case args of
    "map" : name : folder : rest -> do
      opts <- options rest
      named <- either fail pure (networkOf name)
      tip <- traverse tipHash (lookup "--tip" opts)
      -- the network is a type from here on
      m <- withNetwork named $ \net -> do
        f <- openFolder net folder
        buildMap f tip
      mapM_ putStrLn (mapReport m tip)
      putStrLn . ("peak memory: " <>) =<< peakMemory
    _ -> do
      forM_ usage (hPutStrLn stderr)
      exitFailure
  where
    tipHash t = maybe (fail "--tip is not a block hash") pure (hexToBlockHash (T.pack t))

-- | The options after the arguments: pairs of a name and a value.
options :: [String] -> IO [(String, String)]
options args = case args of
  [] -> pure []
  name : value : rest
    | name == "--tip" -> ((name, value) :) <$> options rest
  other : _ -> fail ("unknown option " <> other)

usage :: [String]
usage =
  [ "haskoin-node-files map NETWORK FOLDER [--tip HASH]"
  ]
