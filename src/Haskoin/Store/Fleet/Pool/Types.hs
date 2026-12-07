-- |
-- Module      : Haskoin.Store.Fleet.Pool.Types
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What goes to the shared mempool in Redis and comes back from it, as the
-- stores of a fleet agree on it: transactions with what they do at
-- addresses and to tokens, what blocks did to the pool, and what became of
-- a move of the tip, and what the keeper says of its mirror. In a module of its own
-- so that the decisions ("Haskoin.Store.Fleet.Pool.Decide") and what
-- carries them out ("Haskoin.Store.Fleet.Redis") share it.
module Haskoin.Store.Fleet.Pool.Types
  ( Moved (..),
    PoolEntry (..),
    PoolTokenOut (..),
    PoolTx (..),
    PoolChange (..),
    KeeperStatus (..),
    keeperStatus,
    readKeeperStatus,
    Tenure (..),
    tenureStore,
    Lease (..),
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Word (Word64)
import Haskoin.Store.Fleet (StepDown)

-- | One store's time as the keeper of the pool: the name of the store and
-- a random word that it drew when it took the keeping, as the field of
-- @fleet:keeping@ holds it ('Haskoin.Store.Fleet.Pool.Decide.hold').
--
-- Every write of the keeper names it, and is carried out only if it is
-- still the keeping that Redis has, in the same step
-- ('Haskoin.Store.Fleet.Pool.Decide.fenced'). A keeper that stalled past
-- its lease, and the store that took the keeping meanwhile, then never
-- write together: the old tenure's writes are refused. The word is drawn
-- anew at each taking, so that two tenures of one store differ too, and a
-- Redis that lost the last writes, as after a failover, cannot give an
-- old tenure back to a store that has a new one.
newtype Tenure = Tenure {word :: ByteString}
  deriving (Eq, Ord, Show)

-- | The name of the store whose tenure this is: what comes before the
-- last colon. The word that follows it is a number, with no colon.
tenureStore :: Tenure -> ByteString
tenureStore t = C.dropEnd 1 (fst (C.breakEnd (== ':') t.word))

-- | What a store has of the keeping, having asked for it
-- ('Haskoin.Store.Fleet.Pool.Decide.hold').
data Lease
  = -- | another store has it
    NotHeld
  | -- | this store had it, in this tenure, and has it for the next lease
    Renewed
  | -- | nobody had it, and this store has it now, in a new tenure
    TakenAnew !Tenure
  | -- | this store had it, in this tenure, and gave it up, for this
    -- reason ('Haskoin.Store.Fleet.stepsDown')
    SteppedDown !StepDown
  | -- | nobody has it, and this store may not take it: it would have to
    -- give it up at once ('Haskoin.Store.Fleet.stepsDown')
    Declined
  deriving (Eq, Show)

-- | What became of an attempt to move the tip.
data Moved
  = -- | the tip is now this block
    MovedTo !ByteString
  | -- | the tip is the keeper's newest block already
    Stays
  | -- | the tip was not the one that the keeper saw, the block is not the
    -- keeper's newest, its lease ran out, or the move of the cache is not
    -- the keeper's: nothing changed
    Raced
  | -- | the store that asked does not keep the pool: only the keeper moves
    -- the tip ("Haskoin.Store.Fleet.Lease"), and nothing changed
    NotKeeping
  deriving (Eq, Show)

-- | What a transaction does at an address, or to tokens, which a store
-- works out from the transaction alone and gives to the pool with it
-- ('Haskoin.Store.Fleet.Member.poolTx'). Addresses, outputs and scripts
-- are whatever bytes the stores of a fleet agree on.
data PoolEntry
  = -- | it spends from the address or pays to it
    PoolTouches !ByteString
  | -- | it spends this output of the address, of this amount
    PoolSpends !ByteString !ByteString !Word64
  | -- | it pays this output to the address, with this amount and script
    PoolPays !ByteString !ByteString !Word64 !ByteString
  | -- | it makes an output that holds tokens (CashTokens)
    PoolMakes !PoolTokenOut
  | -- | it uses up an output that holds tokens
    PoolUses !PoolTokenOut
  deriving (Eq, Show)

-- | An output that holds tokens, as an entry of the pool gives it, so that
-- the scripts in Redis never read the token prefix of a script.
data PoolTokenOut = PoolTokenOut
  { -- | the address of the output, if it has one
    address :: !(Maybe ByteString),
    output :: !ByteString,
    category :: !ByteString,
    -- | fungible tokens
    amount :: !Word64,
    -- | whether it also holds a non-fungible token
    nft :: !Bool,
    -- | the value of the output and its script: what the pool keeps of an
    -- output that it makes, to list it with the category. Not given for
    -- an output that it uses up.
    coins :: !(Maybe (Word64, ByteString))
  }
  deriving (Eq, Show)

-- | A transaction as the pool keeps it.
data PoolTx = PoolTx
  { txid :: !ByteString,
    -- | when it entered the mempool of the keeper's node. The pool keeps
    -- the time of the first put, so that every store lists the
    -- transaction in the same place.
    time :: !Word64,
    -- | the outputs that it spends, in the order of its inputs
    inputs :: ![ByteString],
    -- | what a store needs to answer about it
    body :: !ByteString,
    -- | what it does at each address
    entries :: ![PoolEntry]
  }
  deriving (Eq, Show)

-- | What the blocks between two tips did, for the move of the tip
-- ('Haskoin.Store.Fleet.Pool.Decide.advance').
--
-- A way that abandons blocks is a move like any other, with more deaths:
-- the transactions of the abandoned blocks that the new ones do not
-- confirm are named in @spent@, whole, and what spends any of their
-- outputs leaves, with all that spends from it. So the pool never shows a
-- transaction that spends an output that neither the chain at the tip nor
-- the pool has. What the node takes back of those blocks, the mirror's
-- next reading puts back ("Haskoin.Store.Mirror"). Emptying the pool
-- instead, as it was done before, held every request of the fleet back
-- until the keeper had filled it again: 13 seconds for a pool of 100,000
-- transactions.
data PoolChange = PoolChange
  { -- | transactions that the new blocks confirm
    confirmed :: ![ByteString],
    -- | outputs that the new blocks spend, and transactions of abandoned
    -- blocks that they do not confirm, each standing for all its outputs:
    -- a transaction of the pool that spends one of them leaves, with all
    -- that spends it ("Haskoin.Store.Fleet.Pool.Write")
    spent :: ![ByteString],
    -- | whether the way abandons blocks: the cache of extended public keys
    -- starts again then, for what the abandoned blocks did at its
    -- addresses is not read
    abandons :: !Bool
  }
  deriving (Eq, Show)

-- | What the keeper of the pool says of its mirror of its node's mempool,
-- in Redis (@fleet:says@, written by "Haskoin.Store.Mirror.Run" under its
-- tenure, each time it changes; only the status of the running tenure is
-- read). The stores that do not keep show it in @\/health@.
data KeeperStatus = KeeperStatus
  { -- | the mirror's rule of being in sync (@synced@ of @\/health@)
    synced :: !Bool,
    primed :: !Bool,
    dirty :: !Bool,
    known :: !Integer,
    held :: !Integer,
    -- | whether the pool was emptied, or this keeper took the keeping,
    -- and the mirror has not been in sync since: it fills the pool from
    -- its node's mempool
    -- (@rebuilding@ of the check @fleet@ of @\/health@). A status written
    -- in the moment between an emptying and the mirror hearing of it says
    -- false: a fact for people, which nothing waits for
    refilling :: !Bool
  }
  deriving (Eq, Show)

-- | The status as Redis keeps it: words, the flags as @1@ or @0@.
keeperStatus :: KeeperStatus -> ByteString
keeperStatus s =
  C.unwords
    [ flag s.synced,
      flag s.primed,
      flag s.dirty,
      C.pack (show s.known),
      C.pack (show s.held),
      flag s.refilling
    ]
  where
    flag b = if b then "1" else "0"

-- | The status from what Redis keeps, if it is one.
readKeeperStatus :: ByteString -> Maybe KeeperStatus
readKeeperStatus b = case C.words b of
  [s, p, d, k, h, r]
    | Just known <- count k,
      Just held <- count h ->
        Just
          KeeperStatus
            { synced = s == "1",
              primed = p == "1",
              dirty = d == "1",
              known,
              held,
              refilling = r == "1"
            }
  _ -> Nothing
  where
    count x = case C.readInteger x of
      Just (n, rest) | C.null rest, n >= 0 -> Just n
      _ -> Nothing
