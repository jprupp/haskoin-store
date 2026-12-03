-- |
-- Module      : Haskoin.Store.Keeper
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The mempool of the fleet as the node keeps it: one value of the mempool
-- of haskoin-core, Bitcoin Core 32.1's on Bitcoin and Bitcoin Cash Node
-- 29.2.0's on Bitcoin Cash, held by the one store of the fleet that keeps
-- the pool (the __keeper__, "Haskoin.Store.Fleet.Member"), and what it
-- answers in the words of the store. @docs\/mempool.md@ says why the pool
-- lives there and how the pool in Redis follows it.
--
-- = The problem
--
-- A store relays as its node does only if it decides as its node does:
-- which of two transactions that spend one coin stays, how long a chain of
-- unconfirmed transactions may be, what a full mempool evicts, what a
-- reorganisation gives back. Those answers depend on everything in the
-- mempool, in an order that only the whole mempool knows (the clusters of
-- Bitcoin Core). The pool in Redis cannot give them: it is a set of
-- transactions with indexes for the API, changed by small decisions. So
-- the decisions are made here, on the node's own mempool, and the pool in
-- Redis is told what they were: what entered, and what left and why.
--
-- = What this module is
--
-- Pure. A t'Keeper' is a value; every function gives a new one. What the
-- chain says (the coins at the tip, the next block, the time) is given in
-- a t'Chain', which the caller reads from its database first. Nothing here
-- reads Redis, the database or the clock.
--
-- * 'admit': a transaction from a peer (@acceptToMemoryPool@), from the
--   submit route of the web server (@sendrawtransaction@), or from the
--   node of the operator through its RPC or ZMQ, which is trusted:
--   neither its scripts nor the node's policy are checked again
--   ('FromNode');
-- * 'admitPackage': a child with its parents (@submitpackage@), on
--   Bitcoin only, as Bitcoin Cash Node takes no packages;
-- * 'connect', 'reorganise': the blocks that the fleet tip moves through;
-- * 'transactions': what the pool holds, parents first, for the pool in
--   Redis to be made equal to it.
--
-- Every answer names what left the pool with it (@departed@), with the
-- node's reason: a replacement names what it replaced, and a transaction
-- that fills the pool names what was evicted for it, even when it was
-- evicted itself.
--
-- = What it is not
--
-- It does not fetch transactions or track who announced them: the path
-- into the pool, "Haskoin.Store.Ingest", does that, and gives a
-- transaction here when it has it with every parent that the pool lacks
-- ('Missing' sends it back for them). It keeps no orphans: an orphan stays
-- in the machine of the path until its parent comes.
module Haskoin.Store.Keeper
  ( -- * Settings
    KeeperConfig (..),
    defaultKeeperConfig,

    -- * The pool of the keeper
    Keeper,
    newKeeper,
    keeperNetwork,
    size,
    member,
    lookupTx,
    transactions,
    proofs,

    -- * Where the chain stands
    Chain (..),

    -- * What leaves
    Departure (..),
    Why (..),
    whyText,

    -- * Admission
    Origin (..),
    Verdict (..),
    Took (..),
    Admission (..),
    admit,
    PackageAdmission (..),
    admitPackage,

    -- * Blocks
    connect,
    reorganise,
  )
where

import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Int (Int64)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin
  ( BlockHash,
    ChainFamily (..),
    Network (..),
    OutPoint (..),
    Tx (..),
    TxHash,
    TxIn (..),
    txHash,
    txWeight,
    txWitnessHash,
  )
import Haskoin.Store.Validate (TxClass (..), TxRefusal (..), relayPolicy)
import Haskoin.Validation (RelayPolicy (..))
import Haskoin.Validation.BitcoinCashNode.Mempool.Accept qualified as CashAccept
import Haskoin.Validation.BitcoinCashNode.Mempool.DoubleSpendProof (DoubleSpendProof, DspId)
import Haskoin.Validation.BitcoinCashNode.Mempool.Pool qualified as Cash
import Haskoin.Validation.BitcoinCashNode.Policy qualified as CashPolicy
import Haskoin.Validation.BitcoinCashNode.Transaction qualified as CashTx
import Haskoin.Validation.BitcoinCore.Mempool.Accept qualified as CoreAccept
import Haskoin.Validation.BitcoinCore.Mempool.Feerate (Feerate (..))
import Haskoin.Validation.BitcoinCore.Mempool.Packages qualified as CorePackages
import Haskoin.Validation.BitcoinCore.Mempool.Pool qualified as Core
import Haskoin.Validation.BitcoinCore.Mempool.Reorg qualified as CoreReorg
import Haskoin.Validation.BitcoinCore.Policy qualified as CorePolicy
import Haskoin.Validation.BitcoinCore.Transaction qualified as CoreTx
import Haskoin.Validation.Common (ChainContext (..), UtxoView)

-- | What a keeper chooses of its pool. 'Nothing' is the default of the
-- node of the network.
data KeeperConfig = KeeperConfig
  { -- | @-maxmempool@, in bytes of the memory that the node counts:
    -- 300 MB on Bitcoin, 320 MB on Bitcoin Cash
    maxBytes :: !(Maybe Int64),
    -- | @-mempoolexpiry@, in seconds: two weeks on both
    expiry :: !(Maybe Int64)
  }
  deriving (Eq, Show)

-- | The pool of the node, with no option.
defaultKeeperConfig :: KeeperConfig
defaultKeeperConfig = KeeperConfig {maxBytes = Nothing, expiry = Nothing}

-- | The mempool of the node of a network, with what the keeper needs to
-- say what left it.
data Keeper = Keeper
  { net :: !Network,
    config :: !KeeperConfig,
    pool :: !Chained,
    -- | the ids of the pool, with the time each entered: what tells an
    -- eviction from an expiry, and finds what left when the node does not
    -- say
    known :: !(HashMap TxHash Int64),
    -- | how many ids 'known' holds: @HashMap.size@ walks the whole map,
    -- which made each judgement cost a walk of the pool, a millisecond
    -- for 70,000 transactions
    count :: !Int
  }

-- | The pool of the node of each chain, with its set of the transactions
-- of disconnected blocks.
data Chained
  = OnBitcoin !CorePolicy.Policy !Core.Pool !CoreReorg.DisconnectedTransactions
  | OnBitcoinCash !CashPolicy.Policy !Cash.Pool !CashAccept.DisconnectedTxs

-- | An empty pool for a network, at a time in seconds.
newKeeper :: Network -> KeeperConfig -> Int64 -> Keeper
newKeeper net config now = Keeper {net, config, pool, known = HashMap.empty, count = 0}
  where
    relay = relayPolicy net
    pool = case net.chain of
      Bitcoin ->
        let base = CoreAccept.poolOptionsFor relay.bitcoin
            opts =
              base
                { Core.maxSizeBytes = maybe base.maxSizeBytes id config.maxBytes,
                  Core.expiry = maybe base.expiry id config.expiry
                }
         in OnBitcoin
              relay.bitcoin
              (either (const (emptyCore relay.bitcoin)) id (Core.newPool opts))
              (CoreReorg.emptyDisconnected CoreReorg.maxDisconnectedTxPoolBytes)
      BitcoinCash ->
        OnBitcoinCash
          relay.bitcoinCash
          (Cash.emptyPool now tweak)
          (CashAccept.emptyDisconnected (CashAccept.defaultMaxDisconnectedUsage (cashMax config)))
    -- the settings of the node are within the limits that 'Core.newPool'
    -- checks; this is only what a pool with them would be
    emptyCore policy = case Core.newPool (CoreAccept.poolOptionsFor policy) of
      Right p -> p
      Left _ -> emptyCore policy

-- | The tweak of the filter of a cleared pool of Bitcoin Cash Node, which
-- the node draws at random. Nothing of what the store says depends on it.
tweak :: Word32
tweak = 0

-- | @-maxmempool@ of a pool of Bitcoin Cash Node.
cashMax :: KeeperConfig -> Int
cashMax config = maybe CashAccept.defaultMaxMempool fromIntegral config.maxBytes

-- | @-mempoolexpiry@ of a pool of Bitcoin Cash Node.
cashExpiry :: KeeperConfig -> Int64
cashExpiry config = maybe Cash.defaultMempoolExpiry id config.expiry

-- | The network of a pool.
keeperNetwork :: Keeper -> Network
keeperNetwork k = k.net

-- | How many transactions the pool holds.
size :: Keeper -> Int
size k = k.count

-- | Whether the pool holds a transaction.
member :: TxHash -> Keeper -> Bool
member h k = HashMap.member h k.known

-- | A transaction of the pool.
lookupTx :: TxHash -> Keeper -> Maybe Tx
lookupTx h k = case k.pool of
  OnBitcoin _ p _ -> (.tx) <$> Core.lookupTxid h p
  OnBitcoinCash _ p _ -> Cash.lookupTx h p

-- | The transactions of the pool, each with the time it entered, every
-- parent before its children: on Bitcoin in the order of mining, on
-- Bitcoin Cash in the order of arrival.
transactions :: Keeper -> [(Tx, Int64)]
transactions k = case k.pool of
  OnBitcoin _ p _ -> [(e.tx, e.time) | e <- Core.entryAll p]
  OnBitcoinCash _ p _ -> [(e.tx, e.time) | e <- Cash.entriesInOrder p]

-- | The double-spend proofs of the pool, each with the transaction of the
-- pool that it is attached to: none on Bitcoin.
proofs :: Keeper -> [(DoubleSpendProof, TxHash)]
proofs k = case k.pool of
  OnBitcoin {} -> []
  OnBitcoinCash _ p _ -> [(d, h) | (d, Just h) <- Cash.listDoubleSpendProofs False p]

-- | What the rules read of the chain, for a pool on top of its tip.
data Chain = Chain
  { -- | the next block: one above the tip, with the median time past of
    -- the tip
    next :: !ChainContext,
    -- | the coins of the chain at the tip. It must have those that the
    -- transactions spend, and the outputs of each transaction, which say
    -- that a block has it already.
    coins :: !UtxoView,
    -- | the hashes of the blocks of the chain by height, as many as the
    -- caller read. A height that is missing makes the lock points of
    -- relative lock times be worked out again, which is right and costs
    -- a little.
    hashes :: !(IntMap BlockHash),
    -- | the time, in seconds
    now :: !Int64
  }

-- | A transaction that left the pool, and why.
data Departure = Departure
  { txid :: !TxHash,
    why :: !Why
  }
  deriving (Eq, Show)

-- | Why a transaction left the pool (@MemPoolRemovalReason@ of both
-- nodes).
data Why
  = -- | a block holds it
    InBlock
  | -- | it spends what a transaction of a block spends, or spends from
    -- one that does
    Conflict
  | -- | a transaction that pays more took its place
    Replaced
  | -- | it was in the pool longer than the expiry
    Expiry
  | -- | the pool was full, and it paid least
    SizeLimit
  | -- | a reorganisation gave it back and it no longer fits, or the set
    -- of disconnected transactions was full
    Reorg
  | -- | for no reason that the node names
    Unknown
  deriving (Eq, Show, Enum, Bounded)

-- | The reason as the nodes write it (@RemovalReasonToString@).
whyText :: Why -> Text
whyText = \case
  InBlock -> "block"
  Conflict -> "conflict"
  Replaced -> "replaced"
  Expiry -> "expiry"
  SizeLimit -> "sizelimit"
  Reorg -> "reorg"
  Unknown -> "unknown"

-- | Where a transaction comes from, which changes what the node does.
data Origin
  = -- | a peer sent it: @AcceptToMemoryPool@
    FromPeer
  | -- | a client of the web server submits it, as a caller of
    -- @sendrawtransaction@ with its defaults: the node refuses a fee over
    -- 0.1 BTC for 1,000 virtual bytes on Bitcoin, over 0.1 BCH on Bitcoin
    -- Cash, and says when a block has the transaction already
    FromClient
  | -- | the node of the operator gave it, through its RPC (asked after a
    -- notice of its ZMQ, or in a reading of its mempool): the node took it
    -- into its mempool, so it is trusted, by a decision of the owner. The
    -- pool takes it as from a peer, with the @trusted@ path of the
    -- mempools of haskoin-core: no script, no standard rule, no fee rule
    -- and, on Bitcoin, no fee rule of a replacement. What keeps the pool
    -- whole is still checked: its coins, its conflicts, its lock times,
    -- the limits of clusters, and the size of the pool.
    FromNode
  deriving (Eq, Show, Enum, Bounded)

-- | What the node said of a transaction.
data Verdict
  = -- | it entered the pool, replacing these, with its fee and virtual
    -- size
    Entered !Took
  | -- | the pool had it already (on Bitcoin, perhaps with another
    -- witness)
    Present
  | -- | a block of the chain has it: only for 'FromClient'
    Confirmed
  | -- | refused, with the class of the refusal for the peer and the
    -- message of @sendrawtransaction@ for a client
    Refused !TxRefusal !Text
  | -- | it spends from these transactions, which neither the chain nor
    -- the pool has: an orphan
    Missing ![TxHash] !Text
  deriving (Eq, Show)

-- | A transaction that entered the pool: what it replaced, its fee and its
-- virtual size.
data Took = Took
  { replaced :: ![TxHash],
    fee :: !Int64,
    vsize :: !Int64,
    -- | the signature checks of its scripts, which Bitcoin Cash counts
    -- against the limit of a block: 0 on Bitcoin
    sigChecks :: !Int
  }
  deriving (Eq, Show)

-- | A verdict with what left the pool with it, and on Bitcoin Cash the
-- double-spend proofs that it made or claimed: each with the transaction
-- of the pool that it is attached to.
data Admission = Admission
  { verdict :: !Verdict,
    departed :: ![Departure],
    madeProofs :: ![(DspId, TxHash)]
  }
  deriving (Eq, Show)

-- | Judge a transaction for the pool, and put it in if the node would.
admit :: Chain -> Origin -> Tx -> Keeper -> (Admission, Keeper)
admit chain origin tx k = case k.pool of
  OnBitcoin policy p d -> admitCore policy chain origin tx p d k
  OnBitcoinCash policy p d -> admitCash policy chain origin tx p d k

-- | The highest fee rate of @sendrawtransaction@ and @submitpackage@ of
-- Bitcoin Core by default (@DEFAULT_MAX_RAW_TX_FEE_RATE@): 0.1 BTC for
-- 1,000 virtual bytes.
maxRawFeerate :: Int64
maxRawFeerate = 10000000

-- | 'admit' on Bitcoin.
admitCore ::
  CorePolicy.Policy ->
  Chain ->
  Origin ->
  Tx ->
  Core.Pool ->
  CoreReorg.DisconnectedTransactions ->
  Keeper ->
  (Admission, Keeper)
admitCore policy chain origin tx p0 d k
  -- @BroadcastTransaction@: a transaction in a block, or in the pool, is
  -- not judged again
  | origin == FromClient && any (isJust . chain.coins) outs = (plain Confirmed, k)
  -- @AlreadyHaveTx@ of @ProcessMessage@ for a peer: a transaction that the
  -- pool has is not judged again either, and is no refusal, which the
  -- path into the pool would take for a forgery. One with the same id and
  -- another witness is 'Present' as the rules would say it
  -- (@txn-same-nonwitness-data-in-mempool@), and as on Bitcoin Cash.
  | isJust (Core.lookupTxid h p0) = (plain Present, k)
  | origin == FromClient =
      case CoreAccept.acceptToMemoryPool policy ctx False True p0 tx of
        (CoreAccept.Accepted {baseFee}, p1)
          | baseFee > maxFee -> finish maxFeeRefusal p1
          | otherwise -> real p1
        (r, p1) -> finish (fromResult r) p1
  | otherwise = real p0
  where
    h = txHash tx
    outs = [OutPoint h n | n <- [0 .. fromIntegral (length tx.outputs) - 1]]
    ctx = coreContext (origin == FromNode) chain
    -- @max_raw_tx_fee_rate.GetFee(virtual_size)@, of the size without the
    -- signature operations
    maxFee = maxRawFeerate * fromIntegral ((txWeight tx + 3) `div` 4) `div` 1000
    maxFeeRefusal =
      Refused
        TxRefusal {kind = TxNotRelayed, reason = "max-fee-exceeded", punish = False}
        "Fee exceeds maximum configured by user (e.g. -maxtxfee, maxfeerate)"
    real p = let (r, p') = CoreAccept.acceptToMemoryPool policy ctx False False p tx in finish (fromResult r) p'
    fromResult = coreVerdict chain (\q -> isJust (Core.lookupTxid q p0)) tx
    finish v p1 =
      let entered = case v of Entered _ -> [(h, chain.now)]; _ -> []
          rep = case v of Entered Took {replaced} -> replaced; _ -> []
          gone = coreGone k p1 entered rep
          k' = (track k entered gone) {pool = OnBitcoin policy p1 d}
       in (Admission {verdict = v, departed = gone, madeProofs = []}, k')

-- | The verdict of Bitcoin Core on one transaction.
coreVerdict :: Chain -> (TxHash -> Bool) -> Tx -> CoreAccept.MempoolAcceptResult -> Verdict
coreVerdict chain inPool tx = \case
  CoreAccept.Accepted {replaced, vsize, baseFee} ->
    Entered Took {replaced = map txHash replaced, fee = baseFee, vsize, sigChecks = 0}
  CoreAccept.InMempool {} -> Present
  CoreAccept.DifferentWitness {} -> Present
  CoreAccept.Rejected {failure} -> coreRefusal chain inPool tx failure

-- | The verdict of Bitcoin Core on a refusal: the class for the peer, the
-- message of @sendrawtransaction@ (@ValidationState::ToString@), and for a
-- missing input the parents that neither the chain nor the pool has.
coreRefusal :: Chain -> (TxHash -> Bool) -> Tx -> CoreTx.TxError -> Verdict
coreRefusal chain inPool tx e = case CoreTx.txResult e of
  CoreTx.TxMissingInputs -> Missing (missingParents chain inPool tx) message
  CoreTx.TxConsensus -> Refused (r TxBreaksRules) message
  _ -> Refused (r TxNotRelayed) message
  where
    message = CoreTx.txStateString tx e
    r kind = TxRefusal {kind, reason = CoreTx.rejectReason e, punish = False}

-- | The transactions that a transaction spends from and that neither the
-- chain nor the pool has.
missingParents :: Chain -> (TxHash -> Bool) -> Tx -> [TxHash]
missingParents chain inPool tx =
  nub [i.outpoint.hash | i <- tx.inputs, isNothing (chain.coins i.outpoint), not (inPool i.outpoint.hash)]

-- | The context of the rules of Bitcoin Core, for a transaction of the
-- node of the operator ('FromNode', trusted) or not.
coreContext :: Bool -> Chain -> CoreAccept.AcceptContext
coreContext trusted chain =
  CoreAccept.AcceptContext
    { chain = chain.next,
      coins = chain.coins,
      blockHashAt = \height -> IntMap.lookup (fromIntegral height) chain.hashes,
      now = chain.now,
      trusted
    }

-- | What left a pool of Bitcoin Core in a change, given what entered and
-- what the change says it replaced: those first, then what else is gone,
-- found among the ids of the pool only when the count says that something
-- else left. An entry older than the expiry left for it; any other was
-- evicted.
coreGone :: Keeper -> Core.Pool -> [(TxHash, Int64)] -> [TxHash] -> [Departure]
coreGone k p1 entered replaced
  | Core.poolSize p1 == k.count + length entered - length replaced = rep
  | otherwise = rep <> others
  where
    rep = [Departure t Replaced | t <- replaced]
    replacedSet = HashSet.fromList replaced
    others =
      [ Departure t (if time < cutoff then Expiry else SizeLimit)
      | (t, time) <- HashMap.toList k.known <> [e | e@(t, _) <- entered, not (HashMap.member t k.known)],
        not (HashSet.member t replacedSet),
        not (Core.existsTxid t p1)
      ]
    cutoff = case entered of
      (_, now) : _ -> now - (Core.poolOptions p1).expiry
      [] -> minBound

-- | The ids of a pool after a change: what entered is added, what left is
-- taken out.
track :: Keeper -> [(TxHash, Int64)] -> [Departure] -> Keeper
track k entered gone = k {known, count}
  where
    (known, count) = foldl' out (foldl' new (k.known, k.count) entered) gone
    new (m, n) (t, at)
      | HashMap.member t m = (HashMap.insert t at m, n)
      | otherwise = (HashMap.insert t at m, n + 1)
    out (m, n) d
      | HashMap.member d.txid m = (HashMap.delete d.txid m, n - 1)
      | otherwise = (m, n)

-- | A verdict with nothing that left.
plain :: Verdict -> Admission
plain v = Admission {verdict = v, departed = [], madeProofs = []}

-- | 'admit' on Bitcoin Cash.
admitCash ::
  CashPolicy.Policy ->
  Chain ->
  Origin ->
  Tx ->
  Cash.Pool ->
  CashAccept.DisconnectedTxs ->
  Keeper ->
  (Admission, Keeper)
admitCash policy chain origin tx p0 d k
  -- @BroadcastTransaction@ of the node: in the chain, or in the pool
  | origin == FromClient && any (isJust . chain.coins) outs = (plain Confirmed, k)
  | origin == FromClient && Cash.member h p0 = (plain Present, k)
  | otherwise =
      let res = CashAccept.acceptToMemoryPool (cashEnv policy chain k) opts tx p0
          gone = [Departure e.txid (cashWhy r) | (e, r) <- res.removed]
          made = [(i, CashTx.txId t) | CashAccept.ProofAttached i t <- res.events]
          v = case res.outcome of
            Right a ->
              Entered
                Took {replaced = [], fee = a.baseFee, vsize = fromIntegral a.virtualSize, sigChecks = a.sigChecks}
            Left rej -> cashRefusal chain origin (`Cash.member` p0) tx rej
          entered = case v of Entered _ -> [(h, chain.now)]; _ -> []
          k' = (track k entered gone) {pool = OnBitcoinCash policy res.pool d}
       in (Admission {verdict = v, departed = gone, madeProofs = made}, k')
  where
    h = CashTx.txId tx
    outs = [OutPoint h n | n <- [0 .. fromIntegral (length tx.outputs) - 1]]
    opts =
      (CashAccept.defaultAcceptOptions chain.now)
        { CashAccept.absurdFee = if origin == FromClient then maxTxFee else 0,
          CashAccept.trusted = origin == FromNode
        }

-- | @DEFAULT_TRANSACTION_MAXFEE@ of Bitcoin Cash Node, which
-- @sendrawtransaction@ passes unless told to allow high fees: 0.1 BCH.
maxTxFee :: Word64
maxTxFee = 10000000

-- | What the rules of Bitcoin Cash Node read of the node.
cashEnv :: CashPolicy.Policy -> Chain -> Keeper -> CashAccept.AcceptEnv
cashEnv policy chain k =
  CashAccept.AcceptEnv
    { policy,
      network = k.net,
      context = chain.next,
      coins = chain.coins,
      maxMempool = cashMax k.config,
      expiry = cashExpiry k.config,
      now = chain.now,
      doubleSpendProofs = True
    }

-- | The verdict of Bitcoin Cash Node on a refusal. A transaction that the
-- pool has already is no refusal. The message is that of
-- @sendrawtransaction@ (@FormatStateMessage@: the reason and the code;
-- the port has no debug messages), and "Missing inputs" for an orphan.
cashRefusal :: Chain -> Origin -> (TxHash -> Bool) -> Tx -> CashAccept.Rejection -> Verdict
cashRefusal chain origin inPool tx rej = case rej.reason of
  CashTx.TxAlreadyInMempool | origin /= FromClient -> Present
  CashTx.TxMissingInputs _ -> Missing (missingParents chain inPool tx) "Missing inputs"
  e
    | not (CashTx.isNodeReason e) -> Refused (r TxNotJudged) message
    | otherwise -> case rej.code of
        CashTx.RejectInvalid -> Refused (r TxBreaksRules) message
        _ -> Refused (r TxNotRelayed) message
  where
    reason = CashTx.rejectReason rej.reason
    message =
      reason
        <> maybe "" (", " <>) (cashDebug rej.reason)
        <> " (code "
        <> T.pack (show (CashAccept.rejectionCodeNumber rej.code))
        <> ")"
    r kind = TxRefusal {kind, reason, punish = rej.dos >= 100}

-- | The debug message of a refusal of Bitcoin Cash Node, which
-- @FormatStateMessage@ writes after the reason: those of
-- @AcceptToMemoryPoolWorker@ and @Consensus::CheckTxInputs@ whose values
-- the refusal holds. Others are not written: @bad-txns-in-belowout@ and
-- the like then lack the values that the node gives.
cashDebug :: CashTx.TxError -> Maybe Text
cashDebug = \case
  CashTx.TxAbsurdlyHighFee fee most -> Just (shown fee <> " > " <> shown most)
  CashTx.TxMempoolMinFeeNotMet fee least -> Just (shown fee <> " < " <> shown least)
  CashTx.TxPrematureCoinbaseSpend _ depth -> Just ("tried to spend coinbase at depth " <> shown depth)
  CashTx.TxInputsMissingOrSpent _ -> Just "CheckTxInputs: inputs missing/spent"
  CashTx.TxInputUnspendable _ -> Just "CheckTxInputs: input scriptPubKey is unspendable"
  _ -> Nothing
  where
    shown :: (Show a) => a -> Text
    shown = T.pack . show

-- | The reason of Bitcoin Cash Node as the store says it.
cashWhy :: Cash.RemovalReason -> Why
cashWhy = \case
  Cash.RemovedUnknown -> Unknown
  Cash.RemovedExpiry -> Expiry
  Cash.RemovedSizeLimit -> SizeLimit
  Cash.RemovedReorg -> Reorg
  Cash.RemovedBlock -> InBlock
  Cash.RemovedConflict -> Conflict
  Cash.RemovedReplaced -> Replaced

-- | The reason of Bitcoin Core as the store says it.
coreWhy :: Core.RemovalReason -> Why
coreWhy = \case
  Core.Expiry -> Expiry
  Core.SizeLimit -> SizeLimit
  Core.Reorg -> Reorg
  Core.InBlock -> InBlock
  Core.Conflict -> Conflict
  Core.Replaced -> Replaced

-- | What became of a package, as @submitpackage@ says it: the error of the
-- package as a whole, if any, with its message, and the verdict on each
-- transaction that was judged, by id.
data PackageAdmission = PackageAdmission
  { packageError :: !(Maybe Text),
    results :: ![(TxHash, Verdict)],
    departed :: ![Departure]
  }
  deriving (Eq, Show)

-- | Judge a package, a child and its parents, parents first, as
-- @submitpackage@ of Bitcoin Core does with its defaults: the highest fee
-- rate of 0.1 BTC for 1,000 virtual bytes. Bitcoin Cash Node takes no
-- packages: there, the error is @package-not-supported@ and nothing is
-- judged.
admitPackage :: Chain -> [Tx] -> Keeper -> (PackageAdmission, Keeper)
admitPackage chain txs k = case k.pool of
  OnBitcoinCash {} -> (PackageAdmission {packageError = Just "package-not-supported", results = [], departed = []}, k)
  OnBitcoin policy p0 d ->
    let maxRate = Just Feerate {fee = maxRawFeerate, size = 1000}
        (res, p1) = CoreAccept.processNewPackage policy (coreContext False chain) False maxRate p0 txs
        ids = HashMap.fromList [(txWitnessHash t, t) | t <- txs]
        results =
          [ (txHash t, coreVerdict chain (`Core.existsTxid` p0) t r)
          | (w, r) <- Map.toList res.results,
            Just t <- [HashMap.lookup w ids]
          ]
        entered = [(t, chain.now) | (t, Entered _) <- results]
        rep = concat [r | (_, Entered Took {replaced = r}) <- results]
        gone = coreGone k p1 entered rep
        k' = (track k entered gone) {pool = OnBitcoin policy p1 d}
        perr = CorePackages.packageStateString <$> res.packageError
     in (PackageAdmission {packageError = perr, results, departed = gone}, k')

-- | The blocks that the tip moved up through, oldest first, each as its
-- transactions: those leave the pool, with what conflicts with them
-- (@removeForBlock@ of both nodes).
connect :: Int64 -> [[Tx]] -> Keeper -> ([Departure], Keeper)
connect now blocks k = case k.pool of
  OnBitcoin policy p0 d0 ->
    let step (d, p, acc) txs = let (d', p', r) = CoreReorg.connectBlock now txs (d, p) in (d', p', acc <> r)
        (d1, p1, removed) = foldl' step (d0, p0, []) blocks
        gone = [Departure r.entry.txid (coreWhy r.reason) | r <- removed]
     in (gone, (track k [] gone) {pool = OnBitcoin policy p1 d1})
  OnBitcoinCash policy p0 d0 ->
    let step (d, p, acc) txs =
          let (r, p') = Cash.removeForBlock now txs p
           in (CashAccept.removeForBlockQueue txs d, p', acc <> r)
        (d1, p1, removed) = foldl' step (d0, p0, []) blocks
        gone = [Departure e.txid (cashWhy r) | (e, r) <- removed]
     in (gone, (track k [] gone) {pool = OnBitcoinCash policy p1 d1})

-- | A reorganisation: the blocks taken off, the old tip first, then the
-- blocks of the new chain, oldest first, each as its transactions, and
-- the chain at the new tip. The pool takes back what the blocks taken off
-- held, judged again against the new tip without the limits of fee, and
-- keeps of its own transactions those that are still final and mature
-- there (@MaybeUpdateMempoolForReorg@ of Bitcoin Core,
-- @updateMempoolForReorg@ of Bitcoin Cash Node, which first takes every
-- transaction of its pool out and back in).
--
-- Gives what left the pool and what entered it, the second in no order:
-- the caller makes the pool in Redis equal to 'transactions'.
reorganise :: Chain -> [[Tx]] -> [[Tx]] -> Keeper -> ([Departure], [TxHash], Keeper)
reorganise chain off on k = case k.pool of
  OnBitcoin policy p0 d0 ->
    let (d1, p1) = foldl' (\dp txs -> CoreReorg.disconnectBlock txs dp) (d0, p0) off
        (d2, p2, _) = foldl' (\(d, p, _) txs -> CoreReorg.connectBlock chain.now txs (d, p)) (d1, p1, []) on
        (d3, p3) = CoreReorg.maybeUpdateMempoolForReorg policy (coreContext False chain) True d2 p2
     in settle (OnBitcoin policy p3 d3) [(e.txid, e.time) | e <- Core.entryAll p3]
  OnBitcoinCash policy p0 d0 ->
    let (d1, _, p1) = CashAccept.importMempool chain.now tweak p0 d0
        (d2, _, p2) = foldl' (\(d, _, p) txs -> CashAccept.addForBlock chain.now txs p d) (d1, [], p1) off
        (d3, p3) =
          foldl'
            (\(d, p) txs -> (CashAccept.removeForBlockQueue txs d, snd (Cash.removeForBlock chain.now txs p)))
            (d2, p2)
            on
        (_, _, p4) = CashAccept.updateMempoolForReorg (cashEnv policy chain k) True d3 p3
        d4 = CashAccept.emptyDisconnected (CashAccept.defaultMaxDisconnectedUsage (cashMax k.config))
     in settle (OnBitcoinCash policy p4 d4) [(e.txid, e.time) | e <- Cash.entriesInOrder p4]
  where
    -- what left is what the pool had and has no more: the transactions
    -- of the new blocks, those that conflict with them, and those that
    -- no longer fit, which the store cannot tell apart from the pool
    -- after
    onIds = HashSet.fromList (map txHash (concat on))
    settle pool after =
      let now = HashMap.fromList after
          gone =
            [ Departure t (if HashSet.member t onIds then InBlock else Reorg)
            | t <- HashMap.keys k.known,
              not (HashMap.member t now)
            ]
          entered = [t | (t, _) <- after, not (HashMap.member t k.known)]
       in (gone, entered, k {pool, known = now, count = HashMap.size now})
