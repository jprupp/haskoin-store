-- |
-- Module      : Haskoin.Store.Validate.Status
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What a store says of its validation, as the object @validation@ of
-- @GET \/health@: so that whoever relies on a store can tell a full node
-- from an index of whatever a peer sent, and knows how far back the store
-- itself checked the chain that it serves.
--
-- It is not one of the checks of the health of a store: a store that
-- validated nothing answers 200 like any other, and says so here.
module Haskoin.Store.Validate.Status
  ( validationStatus,
  )
where

import Data.Aeson (Value, object, (.=))
import Data.Text (Text)
import Haskoin (BlockNode (..), Network, blockHashToHex, headerHash)
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..))
import Haskoin.Store.Validate
import Haskoin.Store.Validate.Chain (ValidChain, invalidBlocks, validBest)
import Haskoin.Store.Validate.ScriptCache (entries)
import Haskoin.Store.Validate.State (Validated (..), getValidated)
import Haskoin.Validation (ValidationLevel (..), anchorHash, anchorHeight, hybridDepth)

-- | What a store validates and has validated:
--
-- * @enabled@: whether the store validates at all;
-- * @anchor@: the first block under the rules of today, below which a
--   block is taken on its work and its coins alone;
-- * @hybrid-depth@: how many blocks of work on top of a block spare its
--   scripts;
-- * @validated-from@: the height from which this database validated the
--   chain that it holds, up to its best block, at each level: @coins@
--   (every input spent a coin that was there), @rules@ (every rule that
--   runs no script) and @scripts@ (every rule). @null@ where the best
--   block did not reach the level;
-- * @tip@: the best block of the database, the last that passed;
-- * @following@: the tip of the best chain of headers with no block that
--   failed, which the store syncs to;
-- * @invalid-blocks@: how many blocks are marked as failed;
-- * @commitment@: whether the store carries the hash of its coin set;
-- * @script-cache@: transactions of the script cache;
-- * @since-start@: what the store validated since it started, with the
--   last blocks that it refused and the reject string of the node for
--   each.
validationStatus :: Network -> DatabaseReader -> Maybe (Validation, ValidChain) -> IO Value
validationStatus net db = \case
  Nothing ->
    return . object $
      [ "enabled" .= False,
        "anchor" .= anchor,
        "hybrid-depth" .= hybridDepth
      ]
  Just (v, vc) -> do
    done <- getValidated db
    best <- Q.getBestBlock db >>= maybe (return Nothing) (Q.getBlock db)
    following <- validBest vc
    failed <- invalidBlocks vc
    cached <- entries v.cache
    totals <- readTotals v
    return . object $
      [ "enabled" .= True,
        "anchor" .= anchor,
        "hybrid-depth" .= hybridDepth,
        "validated-from"
          .= object ["coins" .= done.coins, "rules" .= done.rules, "scripts" .= done.scripts],
        "tip" .= fmap (\b -> object ["height" .= b.height, "hash" .= blockHashToHex (headerHash b.header)]) best,
        "following"
          .= object ["height" .= following.height, "hash" .= blockHashToHex (headerHash following.header)],
        "invalid-blocks" .= failed,
        "commitment" .= v.config.commitment,
        "script-cache" .= cached,
        "since-start"
          .= object
            [ "blocks-full" .= totals.blocksFull,
              "blocks-buried" .= totals.blocksBuried,
              "blocks-trusted" .= totals.blocksTrusted,
              "blocks-refused" .= totals.blocksRefused,
              "scripts-run" .= totals.scriptsRun,
              "scripts-cached" .= totals.scriptsCached,
              "txs-refused" .= totals.txsRefused,
              "refused"
                .= [object ["hash" .= blockHashToHex h, "reason" .= why] | (h, why) <- totals.refusals],
              "last-block" .= fmap (levelName . (.level)) totals.lastBlock
            ]
      ]
  where
    anchor = object ["height" .= anchorHeight net, "hash" .= blockHashToHex (anchorHash net)]

-- | The name of a level of validation in the answer.
levelName :: ValidationLevel -> Text
levelName = \case
  CoinsOnly -> "coins"
  AllButScripts -> "rules"
  AllRules -> "scripts"
