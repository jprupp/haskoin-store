-- |
-- Module      : Haskoin.Store.Validate
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The store as a full node: its own verdict on every block before the
-- block changes the database, and on every transaction before it enters
-- the mempool. The rules are those of haskoin-core ("Haskoin.Validation"),
-- which are those of Bitcoin Core 32.1 on Bitcoin and of Bitcoin Cash Node
-- 29.2.0 on Bitcoin Cash, with their reject strings. This module gives
-- them what they ask of a caller: the coins, where the chain stands, and
-- the state that the rules carry from block to block. @docs\/validation.md@
-- says in plain words what is validated when.
--
-- = What this module is, and what it is not
--
-- It is pure wherever it can be, and knows nothing of the block store, of
-- the peers or of Redis:
--
-- * 'coinsView' and 'unspentCoin' turn the unspent outputs of the database
--   into the coins of the rules;
-- * 'neededCoins' says which outputs a block makes the rules look up;
-- * 'checkBlock' applies the rule of hybrid validation to one block, with
--   its scripts on every core and without those that the mempool ran;
-- * 'checkTransaction' judges a transaction for the mempool;
-- * 'blockRefusal' and 'txRefusal' give the class of a refusal, which says
--   what happens to the block, the transaction and the peer.
--
-- 'Haskoin.Store.Logic.acceptBlock' calls it inside the batch of a
-- block, "Haskoin.Store.BlockStore" acts on the class of a refusal, and
-- "Haskoin.Store.Fleet.Member" calls it for a transaction that is offered
-- to the pool.
--
-- = The rule of hybrid validation
--
-- The scripts of a block are not run when the block is below the anchor
-- of its network or under more than 100 blocks of valid proof of work
-- ('Haskoin.Validation.validationLevel'). Such a block keeps every check
-- that runs no script. The height that counts is that of the tip of the
-- best chain of headers with no block that failed, as t'ChainFacts' gives
-- it, never a height that a peer claims.
--
-- = What the node of the operator sends
--
-- A block or a transaction that comes from the node of the operator
-- through its RPC and its ZeroMQ socket (@--node-rpc@) is trusted, by a
-- rule of the owner: the node validated it. A store that follows a node
-- ("Haskoin.Store.Follower") imports its blocks with no validation at
-- all. A block of a store of peers marked as the node's ('FromOwnNode'),
-- which no peer is since the node became no peer, is stored with only what
-- storing it needs, as a block below the anchor is: its transactions are
-- those of its header (the Merkle root), it builds on the best block, and
-- every input spends a coin that is there, which the import must find to
-- write it. No other rule is checked, and no script runs, however near
-- the tip. What comes from any other peer, or from the store's own block
-- files, is checked as above ('FromNetwork').
--
-- A transaction whose body that node gave is judged by the mempool of
-- the node that the store keeps ("Haskoin.Store.Fleet.Keeper") on its
-- trusted path ('Haskoin.Store.Keeper.FromNode'): no script, no standard
-- rule and no fee rule, only what keeps the pool whole.
--
-- = The seam for the policy of the mempool
--
-- 'checkTransaction' answers what the node answers without its mempool:
-- the relay rules and the scripts. The rules that need a mempool
-- (replacement, limits on chains, packages, the fee floor of a full pool,
-- and on Bitcoin Cash double-spend proofs) are not here. They plug in at
-- one place, the type t'PoolPolicy', a function that is given each transaction
-- that passed, and that may still refuse it. 'noPoolPolicy' refuses
-- nothing, and is what the store runs today.
module Haskoin.Store.Validate
  ( -- * The handle of a store
    Validation (..),
    ValidationConfig (..),
    defaultValidationConfig,
    newValidation,
    ChainFacts (..),
    fixedFacts,
    ScriptThreads (..),
    Source (..),

    -- * Coins
    unspentCoin,
    storeCoin,
    coinsView,
    neededCoins,

    -- * A block
    Checked (..),
    Work (..),
    noWork,
    checkBlock,
    trustBlock,
    BlockRefused (..),
    ValidationFailure (..),

    -- * The class of a refusal
    BlockClass (..),
    Refusal (..),
    blockRefusal,
    TxClass (..),
    TxRefusal (..),
    txRefusal,
    prematureRefusal,

    -- * A transaction for the mempool
    notOfTheNetwork,
    TxVerdict (..),
    checkTransaction,
    relayPolicy,
    PoolPolicy (..),
    noPoolPolicy,
    poolAccepted,
    poolRefused,

    -- * What a store says of its validation
    Totals (..),
    readTotals,
    blockConnected,
    blockFailed,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (Exception, evaluate)
import Data.ByteString (ByteString)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Text (Text)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (par, pseq)
import Haskoin
  ( Block (..),
    BlockHash,
    headerHash,
    BlockHeight,
    BlockNode,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxIn (..),
    TxHash,
    TxOut (..),
    nullOutPoint,
  )
import Haskoin.Store.Data (BlockRef (..), Unspent (..))
import Haskoin.Store.Database.Writer (onAllCores)
import Haskoin.Store.Validate.ScriptCache
  ( ScriptCache,
    defaultLimit,
    entries,
    forget,
    newScriptCache,
    remember,
    snapshot,
  )
import Haskoin.Validation
  ( AcceptedDetails (..),
    AcceptedTx (..),
    ChainContext (..),
    ChainState,
    CoinChanges (..),
    InvalidBlock (..),
    InvalidTx (..),
    ProcessedBlock (..),
    RelayPolicy (..),
    Utxo (..),
    UtxoView,
    ValidationLevel (..),
    chainStateAbla,
    chainStateFromAbla,
    chainStateUtxoHash,
    defaultRelayPolicy,
    finishPreparedBlock,
    forceScriptJob,
    invalidBlockReason,
    invalidTxReason,
    noKnownScripts,
    pinnedCommitment,
    prepareBlock,
    preparedJobs,
    processBlockHybrid,
    utxoCommitment,
    validateTransactionWith,
    validationLevel,
    withUtxoHash,
  )
import Haskoin.Validation.BitcoinCashNode.Abla (blockAblaState)
import Haskoin.Validation.BitcoinCashNode.Block qualified as Cash
import Haskoin.Validation.BitcoinCashNode.Policy qualified as CashPolicy
import Haskoin.Validation.BitcoinCashNode.Transaction qualified as CashTx
import Haskoin.Validation.BitcoinCore.Block qualified as Core
import Haskoin.Validation.BitcoinCore.Transaction qualified as CoreTx
import Haskoin.Validation.UtxoHash (connectCoins)

-- | How the script checks of a block are spread over the cores.
data ScriptThreads
  = -- | one spark of the runtime for each input, as
    -- 'Haskoin.Validation.processBlockParallel' does
    Sparks
  | -- | pieces of the list of checks, each on a thread bound to a core, as
    -- the import spreads its other work
    -- ('Haskoin.Store.Database.Writer.onAllCores')
    BoundThreads
  | -- | one after another, in the thread of the import
    OneThread
  deriving (Eq, Show, Read, Enum, Bounded)

-- | Where a block or a transaction came from, which says how much of it
-- the store checks (see "What the node of the operator sends" above).
data Source
  = -- | a peer of the network, or the store's own block files: every
    -- rule of hybrid validation
    FromNetwork
  | -- | the node of the operator, through its RPC and its ZeroMQ socket
    -- (@--node-rpc@): trusted, with only what storing it needs
    FromOwnNode
  deriving (Eq, Show, Enum, Bounded)

-- | What a store chooses of its validation.
data ValidationConfig = ValidationConfig
  { -- | carry the running hash of the coin set, and check it at the
    -- heights where the network pins a commitment. Off by default: it
    -- costs 10 to 18 microseconds for each coin that a block spends or
    -- makes
    commitment :: !Bool,
    -- | the most transactions of the script cache
    -- ("Haskoin.Store.Validate.ScriptCache")
    scriptCache :: !Int,
    -- | how the script checks of a block are spread over the cores
    threads :: !ScriptThreads
  }
  deriving (Eq, Show)

-- | No commitment, a script cache of
-- 'Haskoin.Store.Validate.ScriptCache.defaultLimit' transactions, and the
-- script checks on threads bound to the cores.
defaultValidationConfig :: ValidationConfig
defaultValidationConfig = ValidationConfig {commitment = False, scriptCache = defaultLimit, threads = BoundThreads}

-- | What validation reads of the chain of headers. The store gives the
-- header chain of its node, with the blocks that failed left out; a test
-- or a benchmark gives what it likes ('fixedFacts').
data ChainFacts = ChainFacts
  { -- | where the chain stands for a child of this block, with the
    -- median time past at these heights
    -- ('Haskoin.Validation.chainContextAt')
    contextAfter :: !(BlockHash -> [BlockHeight] -> IO (Either String ChainContext)),
    -- | the tip of the best chain of headers whose work is valid and that
    -- holds no block that failed: its height buries a block, and its work
    -- must reach the minimum chain work of the network before scripts are
    -- skipped ('Haskoin.Validation.validationLevel')
    tipNode :: !(IO BlockNode)
  }

-- | Headers that answer the same context for every block, and one tip:
-- for a benchmark or a test that has no chain of headers.
fixedFacts :: ChainContext -> BlockNode -> ChainFacts
fixedFacts ctx tip = ChainFacts {contextAfter = \_ _ -> return (Right ctx), tipNode = return tip}

-- | The validation of a store: its settings, its script cache, how it
-- reads the headers, the policy of its mempool, and its counts.
data Validation = Validation
  { net :: !Network,
    config :: !ValidationConfig,
    headers :: !ChainFacts,
    cache :: !ScriptCache,
    -- | the seam for the rules of the mempool: see t'PoolPolicy'
    policy :: !PoolPolicy,
    totals :: !(IORef Totals)
  }

-- | The validation of a store on a network, with nothing validated yet.
newValidation :: Network -> ValidationConfig -> ChainFacts -> IO Validation
newValidation net config headers = do
  cache <- newScriptCache net config.scriptCache
  totals <- newIORef (Totals 0 0 0 0 0 0 0 [] Nothing)
  return Validation {net, config, headers, cache, policy = noPoolPolicy, totals}

-- | What a store validated since it started.
data Totals = Totals
  { -- | blocks connected with every rule, their scripts too
    blocksFull :: !Int,
    -- | blocks connected without their scripts: below the anchor, or under
    -- more than 100 blocks of work
    blocksBuried :: !Int,
    -- | blocks of the node of the operator, connected on its word
    -- ('FromOwnNode'), with only what storing them needs: not counted in
    -- 'blocksBuried'
    blocksTrusted :: !Int,
    -- | blocks refused
    blocksRefused :: !Int,
    -- | scripts of inputs of blocks that were run
    scriptsRun :: !Int,
    -- | inputs of blocks whose scripts were not run again, as the script
    -- cache had their transaction
    scriptsCached :: !Int,
    -- | transactions refused for the mempool
    txsRefused :: !Int,
    -- | the last blocks refused, the newest first, sixteen at most, each
    -- with the reject string of the node
    refusals :: ![(BlockHash, Text)],
    -- | the work of the last block connected
    lastBlock :: !(Maybe Work)
  }
  deriving (Eq, Show)

-- | What the store validated since it started.
readTotals :: Validation -> IO Totals
readTotals v = readIORef v.totals

-- | A coin of the rules from an unspent output of the database: its
-- output, the height of its block, and whether a coinbase made it. The
-- coinbase is the first transaction of its block, on both chains. An
-- output of the mempool, which the database never holds, is no coin of
-- the chain.
unspentCoin :: Unspent -> Maybe Utxo
unspentCoin u = case u.block of
  BlockRef {height, position} ->
    Just Utxo {output = TxOut u.value u.script, height, coinbase = position == 0}
  MemRef {} -> Nothing

-- | The coin of the nodes for an unspent output of the database, if the
-- nodes keep one for it.
--
-- The nodes keep no coin for an output that nothing can ever spend: a
-- data output, a script too large to run, the coinbase of the genesis
-- block. They say of a transaction that names one that its input is
-- missing. So such an output is no coin here either, and the verdict is
-- the node's. The import writes no unspent output for them
-- (@addChainTx@ of "Haskoin.Store.Logic"), as a bootstrap writes none; a
-- database of an earlier version still has them, and this keeps them
-- out of validation.
storeCoin :: Network -> Unspent -> Maybe Utxo
storeCoin net u
  | unspendable net u.script = Nothing
  | otherwise = unspentCoin u >>= \c -> if c.height == 0 then Nothing else Just c

-- | A view of the coins from the unspent outputs that were read for a
-- block or a transaction: an output that was not read, that the database
-- does not have, or that is no coin of the nodes ('storeCoin') is no
-- coin.
coinsView :: Network -> HashMap OutPoint Unspent -> UtxoView
coinsView net coins = \op -> HashMap.lookup op coins >>= storeCoin net

-- | Whether the node keeps no coin for an output with this script field
-- (@CScript::IsUnspendable@), which on Bitcoin Cash may start with the
-- tokens of the output.
unspendable :: Network -> ByteString -> Bool
unspendable net script = case net.chain of
  Bitcoin -> CoreTx.isUnspendable script
  BitcoinCash -> CashTx.isUnspendable (CashTx.lockingScript (TxOut 0 script))

-- | The outputs that the rules look up for a block of this height and
-- hash, given its transactions with their ids: those
-- that its transactions spend and that no transaction of the block makes,
-- and, where the node checks that no transaction of the block overwrites
-- a coin (BIP 30: every block of a regtest of Bitcoin, no block of its
-- main network above the anchor), every output that the block makes.
neededCoins :: Network -> BlockHeight -> BlockHash -> [(TxHash, Tx)] -> [OutPoint]
neededCoins net height hash txs = outside <> made
  where
    own = HashSet.fromList (map fst txs)
    outside =
      [ i.outpoint
      | (_, t) <- txs,
        i <- t.inputs,
        i.outpoint /= nullOutPoint,
        not (HashSet.member i.outpoint.hash own)
      ]
    made
      | net.chain == Bitcoin && Core.bip30Enforced net height hash =
          [OutPoint h n | (h, t) <- txs, (n, _) <- zip [0 ..] t.outputs]
      | otherwise = []

-- | The work of validating one block.
data Work = Work
  { -- | which checks the block got
    level :: !ValidationLevel,
    -- | where the block came from: 'FromOwnNode' is trusted, and got
    -- 'CoinsOnly' wherever it is
    source :: !Source,
    -- | scripts of inputs that were run
    scripts :: !Int,
    -- | inputs whose scripts the script cache spared
    cached :: !Int,
    -- | seconds for every rule but the scripts
    rulesTime :: !Double,
    -- | seconds for the scripts, on all cores
    scriptsTime :: !Double
  }
  deriving (Eq, Show)

-- | The work of a block that was not validated.
noWork :: ValidationLevel -> Work
noWork level = Work {level, source = FromNetwork, scripts = 0, cached = 0, rulesTime = 0, scriptsTime = 0}

-- | A block that passed, with what it does to the coins.
data Checked = Checked
  { -- | the coins that the block spends and makes
    changes :: !CoinChanges,
    -- | the state of the rules for the next block
    state :: !ChainState,
    work :: !Work
  }

-- | A block that passed, from what the rules made of it.
checked :: Work -> ProcessedBlock -> Checked
checked work done = Checked {changes = done.changes, state = done.state, work}

-- | Validate a block by the rule of hybrid validation, given the state
-- after its parent, where the chain stands for it, the height of the tip
-- of the best valid chain of headers, and a view of the coins that it
-- needs ('neededCoins').
--
-- A block that gets every rule has its script checks spread over the
-- cores as the settings say, and those of the transactions of the script
-- cache are not run. The verdict and the reason are those of
-- 'Haskoin.Validation.processBlockHybrid', whatever the settings: the
-- checks are values that are computed once, in any order, and read in the
-- order of the block.
--
-- Nothing is written, and the script cache is not changed: a caller that
-- connects the block says so with 'Haskoin.Store.Validate.ScriptCache.forget'
-- (see 'Haskoin.Store.Logic.acceptBlock').
--
-- A block of the node of the operator ('FromOwnNode') is not validated:
-- it gets 'trustBlock', wherever it is.
checkBlock ::
  Validation ->
  Source ->
  BlockNode ->
  ChainState ->
  ChainContext ->
  UtxoView ->
  Block ->
  IO (Either InvalidBlock Checked)
checkBlock v FromOwnNode _ st ctx view block = do
  start <- getMonotonicTime
  verdict <- evaluate (trustBlock v.net st ctx view block)
  end <- getMonotonicTime
  let work = (noWork CoinsOnly) {source = FromOwnNode, rulesTime = end - start}
  return ((\(changes, state) -> Checked {changes, state, work}) <$> verdict)
checkBlock v FromNetwork tip st ctx view block = case validationLevel v.net ctx.height tip of
  AllRules -> do
    -- with nothing in the cache, as while a chain is synced, no
    -- transaction is hashed to be looked up in it
    held <- entries v.cache
    known <- if held == 0 then return noKnownScripts else snapshot v.cache
    start <- getMonotonicTime
    case prepareBlock known v.net st ctx view block of
      Left e -> return (Left e)
      Right prepared -> do
        let jobs = preparedJobs prepared
            inputs = sum [length t.inputs | t <- drop 1 block.txs]
        count <- evaluate (length jobs)
        -- an input has a check to run, or its transaction was in the
        -- cache
        let spared = max 0 (inputs - count)
        middle <- getMonotonicTime
        runJobs v.config.threads (map forceScriptJob jobs)
        verdict <- evaluate (finishPreparedBlock prepared)
        end <- getMonotonicTime
        let work =
              Work
                { level = AllRules,
                  source = FromNetwork,
                  scripts = count,
                  cached = spared,
                  rulesTime = middle - start,
                  scriptsTime = end - middle
                }
        return (checked work <$> verdict)
  level -> do
    start <- getMonotonicTime
    verdict <- evaluate (processBlockHybrid v.net tip st ctx view block)
    end <- getMonotonicTime
    return (checked ((noWork level) {rulesTime = end - start}) <$> verdict)

-- | A block that the node of the operator sent, on its word: what storing
-- it needs, and nothing else. Given the state after its parent, where the
-- chain stands for it, and a view of the coins that it spends, it gives
-- what it does to the coins and the state for the next block, as
-- 'Haskoin.Validation.processBlock' gives them for a block below the
-- anchor:
--
-- * its transactions must be those of its header (the Merkle root, which
--   haskoin-node checked already, and the mutation of the tree on Bitcoin
--   Cash), and every input must spend a coin of the view or of the block:
--   the import cannot write a block that spends a coin that it does not
--   have;
--
-- * on Bitcoin Cash the state of the block size limit goes on from the
--   size of the block, as the next block needs it;
--
-- * for a store that carries the hash of its coin set, the hash goes on,
--   and is held to a commitment that the network pins at the height of
--   the block: that is the store's check of its own coins, which a word
--   of the node does not replace.
--
-- No other rule is checked, and no script runs: not the sizes, the
-- coinbase, the lock times, the amounts or the fees. The genesis block
-- changes nothing, as in the nodes.
trustBlock ::
  Network ->
  ChainState ->
  ChainContext ->
  UtxoView ->
  Block ->
  Either InvalidBlock (CoinChanges, ChainState)
trustBlock net st ctx view block
  | hash == headerHash net.genesisHeader = Right (CoinChanges [] [], st)
  | otherwise = do
      (changes, base) <- case net.chain of
        Bitcoin -> do
          coins <- either (Left . InvalidBitcoinBlock) Right (Core.applyBlock view ctx.height block)
          return (CoinChanges coins.spent coins.created, chainStateFromAbla Nothing)
        BitcoinCash -> do
          ch <- either (Left . InvalidBitcoinCashBlock) Right (Cash.applyBlockBelowAnchor ctx.height view block)
          let next = blockAblaState net ctx.height (chainStateAbla st) (Cash.blockSize block)
          return (CoinChanges ch.spent ch.created, chainStateFromAbla next)
      case chainStateUtxoHash st of
        Nothing -> return (changes, base)
        Just h -> do
          let h' = connectCoins ctx.height hash changes h
          pinned h'
          return (changes, withUtxoHash h' base)
  where
    hash = headerHash block.header
    pinned h = case pinnedCommitment net ctx.height of
      Nothing -> Right ()
      Just (at, commitment)
        | at /= hash -> Left (PinnedBlockMismatch ctx.height at hash)
        | utxoCommitment h /= commitment -> Left (PinnedCommitmentMismatch ctx.height commitment (utxoCommitment h))
        | otherwise -> Right ()

-- | Compute values on the cores, each once.
runJobs :: ScriptThreads -> [()] -> IO ()
runJobs how jobs = case how of
  OneThread -> mapM_ evaluate jobs
  Sparks -> evaluate (foldr (\j rest -> j `par` rest) () jobs `pseq` foldr seq () jobs)
  BoundThreads -> do
    cores <- getNumCapabilities
    if cores < 2
      then mapM_ evaluate jobs
      else mapM_ evaluate =<< onAllCores 4 8 (mapM_ evaluate) jobs

-- | A block failed validation: what
-- 'Haskoin.Store.Logic.acceptBlock' throws, inside the batch of the
-- block, so that nothing of the block is written.
data BlockRefused = BlockRefused
  { hash :: !BlockHash,
    height :: !BlockHeight,
    why :: !InvalidBlock
  }
  deriving (Show)

instance Exception BlockRefused

-- | The store could not validate a block, for a reason that says nothing
-- of the block: what it needs of its own data is not there.
data ValidationFailure
  = -- | the header chain cannot say where the chain stands for the block
    NoContext !BlockHash !String
  | -- | the database has no state of the rules for the parent of the
    -- block, and cannot work it out
    NoChainState !BlockHash !String
  | -- | the import and validation do not agree on the coins that the
    -- block spends
    CoinsDiffer !BlockHash !String
  | -- | the hash of the coin set of the store is not that of its best
    -- block
    NoCoinHash !BlockHash
  deriving (Show)

instance Exception ValidationFailure

-- | What a block that fails is, as the nodes class it: the class says
-- what the store does with the block and with the peer that sent it.
data BlockClass
  = -- | The block breaks a rule of the chain (@BLOCK_CONSENSUS@ of Bitcoin
    -- Core; a failure of Bitcoin Cash Node that is not a possible
    -- corruption). It is marked invalid for good, with every block that
    -- builds on it, and the peer that sent it is disconnected.
    BreaksRules
  | -- | What came is not what the header commits to (@BLOCK_MUTATED@; a
    -- failure with @CorruptionPossible@): a bad Merkle root, a repeated
    -- tail of the tree, on Bitcoin a bad witness commitment. The block
    -- of that header may be valid, so it is not marked invalid, and is
    -- asked for again. The peer that sent these bytes is disconnected.
    Mutated
  | -- | A refusal that no node gives, about the coin set of the store or
    -- a pinned block (@isNodeBlockReason@ is 'False'). The peer did
    -- nothing wrong.
    NotTheNodes
  deriving (Eq, Show, Enum, Bounded)

-- | A refusal with its class and the reject string of the node.
data Refusal = Refusal
  { kind :: !BlockClass,
    -- | the reject string, such as @bad-cb-amount@
    reason :: !Text
  }
  deriving (Eq, Show)

-- | The class and the reject string of a refusal of a block.
blockRefusal :: InvalidBlock -> Refusal
blockRefusal e = Refusal {kind, reason = invalidBlockReason e}
  where
    kind = case e of
      InvalidBitcoinBlock b -> case Core.blockResult b of
        Core.BlockMutated -> Mutated
        _ -> BreaksRules
      InvalidBitcoinCashBlock Cash.BlockBadMerkleRoot -> Mutated
      InvalidBitcoinCashBlock Cash.BlockMutated -> Mutated
      InvalidBitcoinCashBlock (Cash.BlockTx _ t) | not (CashTx.isNodeReason t) -> NotTheNodes
      InvalidBitcoinCashBlock _ -> BreaksRules
      PinnedBlockMismatch {} -> NotTheNodes
      PinnedCommitmentMismatch {} -> NotTheNodes

-- | What a transaction that is refused is, as the nodes class it.
data TxClass
  = -- | It breaks a rule of the chain: no block can hold it.
    TxBreaksRules
  | -- | It breaks the rules of relay alone, or cannot be mined yet: the
    -- node would not take it now, and a block may hold it.
    TxNotRelayed
  | -- | A coin that it spends is not there: the node would keep it as an
    -- orphan and ask for its parents.
    TxMissingCoins
  | -- | Not a refusal of the node: the store could not say.
    TxNotJudged
  deriving (Eq, Show, Enum, Bounded)

-- | A refusal of a transaction, with its class, the reject string of the
-- node, and whether the node holds it against the peer that sent it.
data TxRefusal = TxRefusal
  { kind :: !TxClass,
    reason :: !Text,
    -- | Bitcoin Cash Node disconnects a peer whose transaction breaks a
    -- rule of the chain (a score of 100). Bitcoin Core 32.1 holds no
    -- transaction against a peer.
    punish :: !Bool
  }
  deriving (Eq, Show)

-- | The class and the reject string of a refusal of a transaction.
txRefusal :: InvalidTx -> TxRefusal
txRefusal e = case e of
  InvalidBitcoinTx t ->
    TxRefusal {kind = coreKind (CoreTx.txResult t), reason = invalidTxReason e, punish = False}
  InvalidBitcoinCashTx t ->
    TxRefusal {kind = cashKind t, reason = invalidTxReason e, punish = CashTx.dosScore t >= 100}
  where
    coreKind = \case
      CoreTx.TxConsensus -> TxBreaksRules
      CoreTx.TxMissingInputs -> TxMissingCoins
      _ -> TxNotRelayed
    cashKind t
      | not (CashTx.isNodeReason t) = TxNotJudged
      | otherwise = case CashTx.rejectCode t of
          CashTx.RejectInvalid -> TxBreaksRules
          CashTx.RejectNone -> TxMissingCoins
          _ -> TxNotRelayed

-- | Whether a refusal says only that the transaction comes too early for
-- the next block of the tip that it was judged at: its lock time, a
-- relative lock time (BIP 68) or a coin of a coinbase that is not old
-- enough. A later tip may take it. The node's tip is often a block ahead
-- of the tip that the store judged at, and a wallet sets the lock time
-- to the height of its node's tip (@-fee-sniping@), so such a payment is
-- final for the node and early for the store until it has that block.
--
-- It is read from the reject string, the words that both nodes give
-- these refusals: Bitcoin Core 32.1 @non-final@, @non-BIP68-final@ and
-- @bad-txns-premature-spend-of-coinbase@ (@TX_PREMATURE_SPEND@ of
-- @validation.cpp@ and @consensus\/tx_verify.cpp@), Bitcoin Cash Node
-- 29.2.0 @bad-txns-nonfinal@, @non-BIP68-final@ and the same for a
-- coinbase. The string is what a refusal keeps when another store of
-- the fleet judged it (the inbox of "Haskoin.Store.Fleet.Keeper"), and a
-- flag of its own would not cross Redis.
prematureRefusal :: TxRefusal -> Bool
prematureRefusal r =
  r.reason `elem` ["non-final", "bad-txns-nonfinal", "non-BIP68-final", "bad-txns-premature-spend-of-coinbase"]

-- | The relay rules of the node of a network with no option: those of
-- 'defaultRelayPolicy', but on the third test network of Bitcoin Cash,
-- where Bitcoin Cash Node takes transactions that are not standard
-- (@fRequireStandard@ of @chainparams.cpp@; so does its scalenet, which
-- haskoin-core does not have). Bitcoin Core 32.1 asks for standard
-- transactions on every network unless told otherwise.
relayPolicy :: Network -> RelayPolicy
relayPolicy net
  | net.chain == BitcoinCash && net.name == "bchtest" =
      defaultRelayPolicy {bitcoinCash = defaultRelayPolicy.bitcoinCash {CashPolicy.requireStandard = False}}
  | otherwise = defaultRelayPolicy

-- | Whether a transaction is in a form that the nodes of its network do
-- not read as it is: one with a witness, on a network without SegWit.
--
-- The store reads transactions with the one reader of haskoin-core, which
-- takes the form with a witness on any network. Bitcoin Cash Node has no
-- such form: it reads the same bytes as a transaction with no input, and
-- refuses it (@bad-txns-vin-empty@), in its mempool and in a block. The
-- id that 'Haskoin.txHash' gives such a transaction is the id of Bitcoin,
-- which leaves the witness out, and is not what a node of Bitcoin Cash
-- would call those bytes: it could be the id of another, good
-- transaction. So nothing may be kept, indexed or announced under it.
-- The path into the pool drops such a transaction as it comes
-- ("Haskoin.Store.Ingest.Run"), an offer of one is refused before
-- anything is looked up by its id ("Haskoin.Store.Fleet.Member"), the
-- web server does not read the form at all
-- ('Haskoin.Store.Web.decodeTxBody'), and a block that holds one is
-- refused by validation before anything of it is written.
notOfTheNetwork :: Network -> Tx -> Bool
notOfTheNetwork net tx = not net.segWit && not (null tx.witness)

-- | The verdict of the store on a transaction for its mempool.
data TxVerdict
  = -- | the node would take it, as far as that can be told without its
    -- mempool
    TxAccepted !AcceptedTx
  | TxRefused !TxRefusal
  deriving (Eq, Show)

-- | The one place where the rules of a mempool plug in: replacement, the
-- limits on chains of unconfirmed transactions, packages, the fee floor
-- of a full pool, and on Bitcoin Cash double-spend proofs. They are being
-- ported in haskoin-core, and are not in the store.
--
-- 'checkTransaction' calls 'admit' for each transaction that passed the
-- relay rules and its scripts, with what validation found of it (its fee,
-- its coins, its sizes). A 'Left' refuses the transaction with that
-- reject string, as a rule of relay.
--
-- Until a policy is plugged in, the pool in Redis decides alone, by the
-- rules of "Haskoin.Store.Fleet.Pool.Decide": a transaction that spends
-- what a transaction of the pool spends takes its place, whatever the
-- fees, since a node relayed it; nothing limits a chain or the size of
-- the pool but the age at which a transaction is dropped.
newtype PoolPolicy = PoolPolicy
  { admit :: Tx -> AcceptedTx -> IO (Either Text ())
  }

-- | No rule of a mempool: every transaction that passed is admitted.
noPoolPolicy :: PoolPolicy
noPoolPolicy = PoolPolicy {admit = \_ _ -> return (Right ())}

-- | Judge a transaction for the mempool: the relay rules of the node of
-- the network and the script of every input
-- ('Haskoin.Validation.validateTransactionWith'), then the policy of the
-- pool, t'PoolPolicy'. The context is that of the next block, and the
-- view holds the coins of the chain and the outputs of the pool that the
-- transaction spends, the latter at the height of the next block.
--
-- A transaction that passes enters the script cache: a block that holds
-- it will not run its scripts again.
checkTransaction :: Validation -> ChainContext -> UtxoView -> Tx -> IO TxVerdict
checkTransaction v ctx view tx =
  case validateTransactionWith (relayPolicy v.net) v.net ctx view tx of
    Left e -> refused (txRefusal e)
    Right ok ->
      v.policy.admit tx ok >>= \case
        Left reason -> refused TxRefusal {kind = TxNotRelayed, reason, punish = False}
        Right () -> do
          remember v.cache tx $ case ok.details of
            AcceptedOnBitcoin _ -> 0
            AcceptedOnBitcoinCash a -> a.sigChecks
          return (TxAccepted ok)
  where
    refused r = do
      atomicModifyIORef' v.totals (\t -> (t {txsRefused = t.txsRefused + 1}, ()))
      return (TxRefused r)

-- | A transaction that the mempool of the keeper took
-- ("Haskoin.Store.Fleet.Keeper"), with its signature checks: it enters
-- the script cache, as one that 'checkTransaction' passes does.
poolAccepted :: Validation -> Tx -> Int -> IO ()
poolAccepted v = remember v.cache

-- | Count a transaction that the mempool of the keeper refused.
poolRefused :: Validation -> IO ()
poolRefused v = atomicModifyIORef' v.totals (\t -> (t {txsRefused = t.txsRefused + 1}, ()))

-- | Count a block that was connected, and take its transactions out of
-- the script cache, as the nodes erase the entries that a block used: for
-- 'Haskoin.Store.Logic.acceptBlock', once the block is to be written.
blockConnected :: Validation -> Block -> Work -> IO ()
blockConnected v block work = do
  forget v.cache block.txs
  atomicModifyIORef' v.totals $ \t ->
    ( t
        { blocksFull = t.blocksFull + (if work.level == AllRules then 1 else 0),
          blocksBuried = t.blocksBuried + (if work.level == AllRules || trusted then 0 else 1),
          blocksTrusted = t.blocksTrusted + (if trusted then 1 else 0),
          scriptsRun = t.scriptsRun + work.scripts,
          scriptsCached = t.scriptsCached + work.cached,
          lastBlock = Just work
        },
      ()
    )
  where
    trusted = work.source == FromOwnNode

-- | Count a block that was refused, and note why.
blockFailed :: Validation -> BlockHash -> InvalidBlock -> IO ()
blockFailed v h why =
  atomicModifyIORef' v.totals $ \t ->
    ( t
        { blocksRefused = t.blocksRefused + 1,
          refusals = take 16 ((h, (blockRefusal why).reason) : t.refusals)
        },
      ()
    )
