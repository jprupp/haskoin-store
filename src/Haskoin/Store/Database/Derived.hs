-- |
-- Module      : Haskoin.Store.Database.Derived
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The memo of the addresses of extended public keys that a reader of the
-- database keeps: deriving an address costs an elliptic curve operation and
-- two hashes, which made up most of the time of an xpub query.
module Haskoin.Store.Database.Derived
  ( Derived (..),
    DerivedCache,
    newDerivedCache,
    derivedIn,
    xpubGapInit,
  )
where

import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.Maybe (fromMaybe)
import Data.Word (Word32)
import Haskoin (Address, KnownChain, Net, Network)
import Haskoin.Store.Common (childKey, deriveAddresses, deriveFunction)
import Haskoin.Store.Data (XPubSpec (..))

-- | Addresses of an xpub, external then change, in order of index. Each
-- list is infinite and lazy: it is derived as far as queries have needed,
-- and shared by later queries of the same xpub.
data Derived (n :: Net) = Derived ![(Word32, Address n)] ![(Word32, Address n)]

-- | Recently used xpubs and their addresses. When the newer generation is
-- full it becomes the older one, so the cache holds at most twice
-- @derivedCacheSize@ (512) xpubs, and an xpub stays while it is in use.
data DerivedCache (n :: Net) = DerivedCache
  { newer :: !(HashMap XPubSpec (Derived n)),
    older :: !(HashMap XPubSpec (Derived n))
  }

-- | Number of xpubs in each generation of the cache of derived addresses.
derivedCacheSize :: Int
derivedCacheSize = 512

-- | A new empty memo.
newDerivedCache :: IO (IORef (DerivedCache n))
newDerivedCache = newIORef (DerivedCache HashMap.empty HashMap.empty)

-- | Addresses of an xpub, from the memo or a new lazy derivation.
derivedIn :: (KnownChain n) => Network n -> IORef (DerivedCache n) -> XPubSpec -> IO (Derived n)
derivedIn net ref xpub = do
  let -- none for a key that cannot derive its addresses, which the
      -- requests refuse first ('Haskoin.Store.Common.xPubDerivable')
      fresh =
        let addrs m =
              maybe [] (\c -> deriveAddresses (deriveFunction net xpub.deriv) c 0) $
                childKey xpub.key m
         in Derived (addrs 0) (addrs 1)
  atomicModifyIORef' ref $ \c ->
    case HashMap.lookup xpub c.newer of
      Just d -> (c, d)
      Nothing ->
        let d = fromMaybe fresh (HashMap.lookup xpub c.older)
            c'
              | HashMap.size c.newer >= derivedCacheSize =
                  DerivedCache {newer = HashMap.singleton xpub d, older = c.newer}
              | otherwise = c {newer = HashMap.insert xpub d c.newer}
         in (c', d)

-- | Unused addresses to look at for an xpub with no transactions: 20, as
-- most wallets do (docs\/architecture.md, Extended public keys).
xpubGapInit :: Word32
xpubGapInit = 20
