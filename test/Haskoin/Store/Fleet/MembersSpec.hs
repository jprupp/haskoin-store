-- | The members of a fleet, two on one chain in RocksDB and a Redis in
-- Podman: the chain layers of extended public keys that they make and
-- share, answers that are what the chain at the tip and the pool give
-- across a change of the pool, a move of the tip and a reorganisation, the
-- pool filled again after Redis lost its data, the pool's own rules (what
-- is settled, orphans, strangers, the tokens of the chain), and random
-- histories after which every answer for a key is what the chain at the
-- tip and the pool give.
module Haskoin.Store.Fleet.MembersSpec (spec) where

import Control.Concurrent.STM (readTVarIO)
import Control.Monad (forM_, replicateM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Default (def)
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.List (find, sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Serialize (decode, encode)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word32, Word64, Word8)
import Database.Redis qualified as Redis
import Haskoin
  ( Block (..),
    BlockHash,
    BlockHeader (..),
    BlockNode (..),
    NFToken (..),
    Network,
    OutPoint (..),
    TokenCapability (..),
    TokenData (..),
    Tx (..),
    TxHash (..),
    TxIn (..),
    TxOut (..),
    addressToScriptBS,
    bchRegTest,
    btcRegTest,
    buildMerkleRoot,
    deriveXPubKey,
    doubleSHA256,
    encodeTokenPrefix,
    isValidPOW,
    makeXPrvKey,
    maxTokenAmount,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin qualified as H
import Haskoin.Store.Common (Limits (..), Start (..), StoreRead (..), sortTxs, xPubTxCount)
import Haskoin.Store.Data
  ( BlockData (..),
    DeriveType (..),
    TokenBalance (..),
    TxData (..),
    TxRef (..),
    Unspent (..),
    XPubBal,
    XPubSpec (..),
    XPubUnspent (..),
    confirmed,
  )
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Query.Pooled (pooledRead)
import Haskoin.Store.Database.Reader (DatabaseReader (..), Derived (..), derivedAddrs)
import Haskoin.Store.Fleet.Member
import Haskoin.Store.Fleet.Redis (FleetKeys (..), poolLeaving)
import Haskoin.Store.Fleet.RedisSpec (withRedis)
import Haskoin.Store.Histories (openLayered, revert, run, startChain)
import Haskoin.Store.Ingest (Verdict (..))
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Logic (importBlock)
import Haskoin.Store.TestBlocks (script)
import Haskoin.Store.XPub.Heads (decodeHeads, headSize, headsFit, readHeads)
import Haskoin.Store.XPub.Layer (Written (..), decodeLayer, headsFetch, layerFetch, layerId)
import Haskoin.Store.XPub.Steps (Base (..), baseOf)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.Podman (podmanUsable)
import Test.QuickCheck

spec :: Spec
spec = do
  usable <- runIO podmanUsable
  describe "the members of a fleet" $ case usable of
    Left why -> it "answer keys as the chain and the pool give them" (pendingWith why)
    Right () -> aroundAll withRedis $ do
      it "make the layer of a key at once, and both members answer it" (`withBed` layerTest)
      it "answer the pool's change to a key at once, and a move of the tip with a layer of the old tip" $
        (`withBed` poolChangeTest)
      it "answer a key without what a block took out of the pool, before the pool has let go of it" $
        (`withBed` leavingTest)
      it "answer a key without what a block made invalid, before the pool has let go of it" $
        (`withBed` conflictTest)
      it "answer a key as the chain and the pool give it across a reorganisation" (`withBed` reorgTest)
      it "make the layer of a block from that of a block before it, the same as a scan makes it" (`withBed` advanceTest)
      it "keep the heads of the addresses of a key beside its layers, made by page requests only" (`withBed` headsTest)
      it "fills the pool again after Redis lost its data" (`withBed` refillTest)
      it "fills the pool again after it started again, once after Redis lost its data" (`withBed` restartTest)
      it "counts a start of the pool again before it notes the tip that the start moved to" (`withBed` farTest)
      it "keeps what an abandoned block gave back when the chain moves under a move of the tip" $
        (`withBed` unsettledTest)
      it "counts as settled, for every member, what the pool has decided on" (`withBed` seenTest)
      it "replaces a rival only by a transaction that pays more than it and what spends it" (`withBed` outbidTest)
      it "keeps the first of two rivals where no node replaces by fee" (\r -> withBedOn bchRegTest r firstTest)
      it "says which transaction an orphan waits for, and takes it after that one" (`withBed` orphanTest)
      it "looks at what no node of the operator vouches for, and takes anything that one does" $
        (`withBed` strangerTest)
      it "answers the tokens of the chain with what the pool does to them" (\r -> withBedOn bchRegTest r tokenTest)
      modifyMaxSuccess (const 10) $
        it "answers every key as the chain at the tip and the pool give it" $ \r ->
          property $ \steps -> ioProperty (withBed r (\bed -> modelTest bed (take 12 steps)) >> return True)

-------------------------------------------------------------------------------
-- The tests
-------------------------------------------------------------------------------

-- | The layer of a key is made by the first request, from the database and
-- the pool, and is in Redis after it: the second member answers it from
-- there, and what both answer is what the chain and the pool give. A key
-- that is forgotten is made again.
layerTest :: Bed -> IO ()
layerTest bed = do
  let x = xpub 1
  payKey bed x [0, 3] True
  layered bed x `shouldReturn` False
  sameAsChain bed bed.a x
  layered bed x `shouldReturn` True
  sameAsChain bed bed.b x
  forgetXPub bed.a x `shouldReturn` True
  layered bed x `shouldReturn` False
  sameAsChain bed bed.b x
  layered bed x `shouldReturn` True

-- | What the pool does to a key shows in the answer at once, with the
-- layer of the tip as it was, and so does a move of the tip, which leaves
-- the layer of the old block behind.
poolChangeTest :: Bed -> IO ()
poolChangeTest bed = do
  let x = xpub 4
  payKey bed x [0] True
  sameAsChain bed bed.a x
  payKey bed x [1] False
  sameAsChain bed bed.a x
  sameAsChain bed bed.b x
  -- a payment of the next block: the tip moves, the layer of the old tip
  -- is left behind, and the pool's payment is still on top
  payKey bed x [2] True
  poolTxs bed >>= (`shouldSatisfy` (not . null))
  sameAsChain bed bed.a x
  sameAsChain bed bed.b x

reorgTest :: Bed -> IO ()
reorgTest bed = do
  let x = xpub 7
  payKey bed x [0] True
  sameAsChain bed bed.a x
  payKey bed x [1] True
  payKey bed x [2] True
  sameAsChain bed bed.a x
  -- the two blocks with the payments to 1 and 2 are abandoned for three
  -- empty ones: the payments come back to the pool
  reorganise bed 2
  forM_ [bed.a, bed.b] $ \m -> sameAsChain bed m x
  layered bed x `shouldReturn` True

-- | Blocks pay a key whose layer the cache has, one of them past the
-- addresses that the layer had: the layer of the new tip is made from the
-- old one and what the blocks between touched, and it is, byte for byte,
-- the layer that a member with nothing of the key makes by a scan. A block
-- that is not before the tip is not one to start from.
advanceTest :: Bed -> IO ()
advanceTest bed = do
  let x = xpub 61
  payKey bed x [0, 2] True
  sameAsChain bed bed.a x
  old <- fleetTipOf bed
  cachedAt bed x old >>= (`shouldSatisfy` isJust)
  payKey bed x [2, 7] True
  payKey bed x [1] True
  tip <- fleetTipOf bed
  found <-
    answeringAt
      bed.a
      tip
      ( \r _ _ -> do
          hash <- either fail return (decode tip)
          height <- maybe (fail "No block of the tip") (return . (.height)) =<< Q.getBlock r hash
          let at = Written {height = height - 2, block = old}
              stranger = Written {height = height - 1, block = B.replicate 32 9}
          here <- baseOf bed.a.steps r hash height [stranger, at]
          none <- baseOf bed.a.steps r hash height [stranger]
          return (fmap (.block) here, fmap (.block) none)
      )
  found `shouldBe` Just (Just old, Nothing)
  sameAsChain bed bed.a x
  advanced <- cachedNow bed x
  advanced `shouldSatisfy` isJust
  cachedAt bed x old >>= (`shouldSatisfy` isJust)
  forgetXPub bed.a x `shouldReturn` True
  cachedAt bed x old `shouldReturn` Nothing
  sameAsChain bed bed.b x
  cachedNow bed x `shouldReturn` advanced

-- | The heads of the addresses of a key ("Haskoin.Store.XPub.Heads") are in
-- the cache beside its layer, and only a request for a page puts them
-- there: a request for balances alone leaves the layer and no heads. They
-- are written once for a block, fit the layer, are what the index gives
-- (for the newest block, whether made by a read or from the heads of the
-- block before), and go with the layer of their block when the cache keeps
-- no more of them, or when the key is dropped.
headsTest :: Bed -> IO ()
headsTest bed = do
  let x = xpub 81
  payKey bed x [0, 2] True
  payKey bed x [1] True
  first <- fleetTipOf bed
  _ <-
    answeringAt bed.a first (\r pool _ -> fleetQuery bed.a first r pool >>= \q -> q.xPubBals x)
      >>= maybe (fail "No view of the tip") return
  cachedAt bed x first >>= (`shouldSatisfy` isJust)
  headsAt bed x first `shouldReturn` Nothing
  sameAsChain bed bed.a x
  made <- headsAt bed x first
  made `shouldSatisfy` isJust
  sameAsChain bed bed.b x
  headsAt bed x first `shouldReturn` made
  fits x first
  -- a block, and a request for pages: the layer and heads of the new block,
  -- the heads made from the old ones
  let next = payKey bed x [3] True >> sameAsChain bed bed.a x >> fleetTipOf bed
  second <- next
  third <- next
  forM_ [second, third] $ \t -> headsAt bed x t >>= (`shouldSatisfy` isJust) >> fits x t
  -- of the heads of the first block, none: its layer went, and they with it
  cachedAt bed x first `shouldReturn` Nothing
  headsAt bed x first `shouldReturn` Nothing
  indexed <- do
    layer <- cachedAt bed x third >>= maybe (fail "No layer") (either fail return . decodeLayer)
    readHeads (Q.getTxHeads bed.db headSize) layer
  (headsAt bed x third >>= maybe (fail "No heads") (either fail return . decodeHeads)) `shouldReturn` indexed
  forgetXPub bed.a x `shouldReturn` True
  forM_ [second, third] $ \t -> headsAt bed x t `shouldReturn` Nothing
  where
    fits x t = do
      layer <- cachedAt bed x t >>= maybe (fail "No layer") (either fail return . decodeLayer)
      heads <- headsAt bed x t >>= maybe (fail "No heads") (either fail return . decodeHeads)
      headsFit layer heads `shouldBe` True

-- | What the pool has decided on is settled for every store of the fleet,
-- which then does not fetch it when a peer names it: both ask the same
-- sets in Redis. What no store offered is not.
seenTest :: Bed -> IO ()
seenTest bed = do
  coin : _ <- coins bed
  let tx = spend [coin] [(script, 100000)]
      other = TxHash (doubleSHA256 ("never sent" :: ByteString))
      asked = [txHash tx, other]
  settle bed
  memberSettled bed.a asked `shouldReturn` Just [False, False]
  memberSettled bed.b asked `shouldReturn` Just [False, False]
  offer bed tx
  inPool bed tx `shouldReturn` True
  memberSettled bed.a asked `shouldReturn` Just [True, False]
  memberSettled bed.b asked `shouldReturn` Just [True, False]

-- | Two members whose nodes hold rival transactions: the pool takes the
-- one that pays more, once, and the other is outbid however often its
-- member offers it again. Each member took its own node's side before, so
-- the two took the pool from each other at every reading of their nodes.
-- A replacement pays more than all that it pushes out: the rival and what
-- spends it.
outbidTest :: Bed -> IO ()
outbidTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let cheap = paying coin 1000
      child = Tx 1 [TxIn (OutPoint (txHash cheap) 0) "" maxBound] [TxOut (coin.value - 1000 - 5000) script] [] 0
      -- more than the rival, less than the rival with what spends it
      middle = paying coin 3000
      dear = paying coin 7000
      -- as much as the dear one, to another script
      same = Tx 1 [TxIn coin.outpoint "" maxBound] [TxOut (coin.value - 7000) "\x51"] [] 0
  settle bed
  memberOffer bed.a now cheap `shouldReturn` Settled
  memberOffer bed.a now child `shouldReturn` Settled
  memberOffer bed.b now middle `shouldReturn` Outbid
  mapM (inPool bed) [cheap, child, middle] `shouldReturn` [True, True, False]
  memberOffer bed.b now dear `shouldReturn` Settled
  mapM (inPool bed) [cheap, child, dear] `shouldReturn` [False, False, True]
  -- the other member's node still has the first: offered again, at each
  -- reading of that node, it stays out
  replicateM_ 3 (memberOffer bed.a now cheap `shouldReturn` Outbid)
  memberOffer bed.a now same `shouldReturn` Outbid
  mapM (inPool bed) [cheap, same, dear] `shouldReturn` [False, False, True]

-- | Where no node replaces transactions by fee (Bitcoin Cash), the first
-- of two rivals stays in the pool, whatever the other pays.
firstTest :: Bed -> IO ()
firstTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let first = paying coin 1000
      dear = paying coin 9000
  settle bed
  memberOffer bed.a now first `shouldReturn` Settled
  memberOffer bed.b now dear `shouldReturn` Outbid
  mapM (inPool bed) [first, dear] `shouldReturn` [True, False]

-- | A coin spent whole, less a fee, to the script of the bed.
paying :: Unspent -> Word64 -> Tx
paying coin fee = Tx 1 [TxIn coin.outpoint "" maxBound] [TxOut (coin.value - fee) script] [] 0

-- | A transaction that only strangers named is looked at before it is
-- offered ('memberOfferTimed' with no voucher): one whose signature does
-- not verify is forged, one that spends a coin locked by a script cannot
-- be verified, and neither is in the pool after. One that spends a coin
-- locked to a key, with the signature of that key, is taken.
--
-- The same transactions with a voucher are all taken, the forged one
-- too: a node of the operator took them, and the store takes what its
-- node takes. That is what became of every transaction, from any peer,
-- before the store told its own nodes from strangers.
strangerTest :: Bed -> IO ()
strangerTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let key = fromMaybe (error "No key") (H.secKey (B.replicate 31 0 <> "\x07"))
      toKey = H.PayPKHash (H.addressHash (H.exportPubKey True (H.derivePubKey key)))
      keyScript = H.encodeSerial toKey
      -- pay to the hash of a script: only a node runs the script
      toScript = "\xa9\x14" <> B.replicate 20 7 <> "\x87"
      fund = spend [coin] [(keyScript, 100000), (keyScript, 100000), (toScript, 100000)]
      out = OutPoint (txHash fund)
      pay n = Tx 1 [TxIn (out n) "" maxBound] [TxOut 90000 script] [] 0
      allOf = if isJust bed.net.sigHashForkId then H.setForkIdFlag H.sigHashAll else H.sigHashAll
      sign n = either error id (H.signTx bed.net (pay n) [H.SigInput toKey 100000 (out n) allOf Nothing] [key])
      good = sign 0
      -- signed, and then made to pay a satoshi less
      forged = (sign 1) {outputs = [TxOut 89999 script]} :: Tx
      scripted = pay 2
      offer vouched tx = fst <$> memberOfferTimed bed.a vouched now tx
  settle bed
  memberOffer bed.a now fund `shouldReturn` Settled
  offer False forged `shouldReturn` Forged
  offer False scripted `shouldReturn` Unverified
  mapM (inPool bed) [forged, scripted] `shouldReturn` [False, False]
  offer False good `shouldReturn` Settled
  inPool bed good `shouldReturn` True
  -- vouched for, they are taken as they are
  offer True scripted `shouldReturn` Settled
  offer True forged `shouldReturn` Settled
  mapM (inPool bed) [forged, scripted] `shouldReturn` [True, True]
  -- and what the pool has is not doubted, whoever names it again
  offer False scripted `shouldReturn` Settled

-- | A transaction offered before the one that it spends from is an
-- orphan, and the member says which transaction it lacks: what the path
-- into the pool waits for before it offers the orphan again
-- ("Haskoin.Store.Ingest").
orphanTest :: Bed -> IO ()
orphanTest bed = do
  coin : _ <- coins bed
  now <- round <$> getPOSIXTime
  let parent = spend [coin] [(script, 100000)]
      child = Tx 1 [TxIn (OutPoint (txHash parent) 0) "" maxBound] [TxOut 1000 script] [] 0
  settle bed
  memberOffer bed.a now child `shouldReturn` Orphan [txHash parent]
  memberOffer bed.a now parent `shouldReturn` Settled
  memberOffer bed.a now child `shouldReturn` Settled
  inPool bed child `shouldReturn` True

-- | Each member counts a refill when the pool starts again, which the count
-- of restarts says; and one only, not two, when Redis loses its data with
-- that count in it.
restartTest :: Bed -> IO ()
restartTest bed = do
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 0
  -- what a restart of the pool does to the count
  void (Redis.runRedis bed.conn (Redis.incr (bed.prefix <> "fleet:restarts")))
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 1
  readTVarIO bed.b.refills `shouldReturn` 1
  lost <- Redis.runRedis bed.conn (Redis.keys (bed.prefix <> "*"))
  forM_ (either (const []) id lost) $ \k -> void (Redis.runRedis bed.conn (Redis.del (k :| [])))
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 2
  readTVarIO bed.b.refills `shouldReturn` 2

-- | The chain moves by more than 'farthest' blocks, and the member that
-- moves the tip starts the pool again there. It counts the refill in the
-- same turn, before it notes the new tip: the path into the pool reads
-- the tip and then the count ("Haskoin.Store.Ingest.Run"), and said that
-- the mempool was in sync for the turn in which it saw the tip without
-- the emptying. The other member counts it in its next turn, before it
-- notes the tip too.
farTest :: Bed -> IO ()
farTest bed = do
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 0
  replicateM_ (farthest + 1) (mineBlock bed [])
  h <- best bed
  -- the other member reports the new blocks; this one reports them and
  -- moves the tip, the way too long for a move
  memberTick bed.b
  memberTick bed.a
  memberTip bed.a `shouldReturn` Just (encode h)
  readTVarIO bed.a.tip `shouldReturn` Just h
  readTVarIO bed.a.refills `shouldReturn` 1
  memberTick bed.b
  readTVarIO bed.b.tip `shouldReturn` Just h
  readTVarIO bed.b.refills `shouldReturn` 1
  -- and it is counted once
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 1
  readTVarIO bed.b.refills `shouldReturn` 1

refillTest :: Bed -> IO ()
refillTest bed = do
  let x = xpub 8
  payKey bed x [0] True
  dest <- addressScript bed x 1
  coin : _ <- coins bed
  let tx = spend [coin] [(dest, 100000)]
  offer bed tx
  settle bed
  inPool bed tx `shouldReturn` True
  -- Redis loses the fleet's data
  lost <- Redis.runRedis bed.conn (Redis.keys (bed.prefix <> "*"))
  forM_ (either (const []) id lost) $ \k -> void (Redis.runRedis bed.conn (Redis.del (k :| [])))
  settle bed
  readTVarIO bed.a.refills `shouldReturn` 1
  readTVarIO bed.b.refills `shouldReturn` 1
  inPool bed tx `shouldReturn` False
  -- what the web server does then: the peers and the node announce their
  -- mempools again, and the member offers what they send
  offer bed tx
  settle bed
  inPool bed tx `shouldReturn` True
  sameAsChain bed bed.a x
  layered bed x `shouldReturn` True

-- | A store alone in its fleet reports a block, and reverts it before it
-- moves the tip there, as a block store does in a reorganisation while the
-- member takes its turn. The tip waits for the next report instead of
-- moving with an emptied pool: a payment of an abandoned block that no
-- node has any more comes back to the pool, and is never in the pool while
-- the tip still has it confirmed.
unsettledTest :: Bed -> IO ()
unsettledTest bed = do
  -- the oldest coin, of a block that is not abandoned
  coin : _ <- sortOn (.block) <$> coins bed
  let tx = spend [coin] [(script, 100000)]
      confirmedAtTip = atTip bed $ \q -> maybe False (confirmed . (.block)) <$> q.getTxData (txHash tx)
  mineBlock bed [tx]
  settle bed
  confirmedAtTip `shouldReturn` True
  -- the other member stops: this one is alone
  void . Redis.runRedis bed.conn $ do
    void $ Redis.hdel bed.a.keys.lease ("b" :| [])
    Redis.hdel bed.a.keys.recent ("b" :| [])
  -- the block of the payment is reverted, and the store reports its parent
  revert bed.db >> noted bed
  void (report bed.a)
  -- and reverts the parent too before it moves the tip
  revert bed.db
  moveTip bed.a `shouldReturn` False
  confirmedAtTip `shouldReturn` True
  noted bed
  replicateM_ 3 (mineBlock bed [])
  settle bed
  inPool bed tx `shouldReturn` True

-------------------------------------------------------------------------------
-- The model test
-------------------------------------------------------------------------------

-- | A step of a random history.
data Step
  = -- | pay to an address of a key, in a block or in the pool
    Pay !Int !Word32 !Bool
  | -- | spend an output of a key, in a block or in the pool
    Spend !Int !Bool
  | -- | mine what the pool has
    Mine
  | -- | abandon so many blocks for one more
    Reorg !Int
  | -- | ask for a key, which makes its layer
    Build !Int
  deriving (Eq, Show)

instance Arbitrary Step where
  arbitrary =
    frequency
      [ (4, Pay <$> choose (0, 1) <*> choose (0, 27) <*> arbitrary),
        (2, Spend <$> choose (0, 1) <*> arbitrary),
        (2, pure Mine),
        (1, Reorg <$> choose (1, 4)),
        (3, Build <$> choose (0, 1))
      ]

-- | After every step of a history, what each member answers for each key,
-- from the layer in Redis or made anew, is what the chain at the fleet tip
-- and the pool give.
modelTest :: Bed -> [Step] -> IO ()
modelTest bed steps =
  forM_ steps $ \s -> do
    step s
    forM_ keys $ \x -> forM_ [bed.a, bed.b] $ \m -> do
      seen <- seenBy bed m x
      e <- expected bed x
      (s, seen) `shouldBe` (s, e)
  where
    keys = [xpub 101, xpub 102]
    key i = keys !! i
    step = \case
      Pay i n inBlock -> payKey bed (key i) [n] inBlock
      Spend i inBlock -> do
        let x = key i
        outs <-
          atTip bed $ \q -> do
            bals <- q.xPubBals x
            q.xPubUnspents x bals def
        let usable = [u.unspent | u <- outs, not inBlock || confirmed u.unspent.block]
        case usable of
          [] -> return ()
          u : _ -> do
            let tx = spend [u] [(script, 1000)]
            if inBlock then mineBlock bed [tx] else offer bed tx
            settle bed
      Mine -> poolTxs bed >>= mineBlock bed >> settle bed
      Reorg n -> do
        height <- best bed >>= Q.getBlock bed.db <&> maybe 0 (.height)
        when (fromIntegral height > n + 1) (reorganise bed n)
      Build i -> void (seenBy bed bed.a (key i))

-- | The token balances, holders, transactions and unspent outputs of a
-- category, from the chain with the pool on top (CashTokens). A block makes
-- a supply of the largest amount and a non-fungible token; in the pool the
-- supply moves twice, which sums that counted it each time would not hold.
-- Once a block confirms the pool, the chain alone gives what the pool did.
tokenTest :: Bed -> IO ()
tokenTest bed = do
  c : _ <- coins bed
  let cat = c.outpoint.hash
      (alice, bob, carol) = (p2pkh 0x11, p2pkh 0x22, p2pkh 0x33)
      p2pkh n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
      holding amount nft lock = fromMaybe (error "Bad tokens") (encodeTokenPrefix (TokenData cat amount nft)) <> lock
      addr lock = either error id (scriptToAddressBS bed.net lock)
      most = maxTokenAmount
      badge = Just (NFToken MutableCapability "x")
      minted = spend [c] [(holding most Nothing alice, 1000000), (holding 0 badge bob, 1000000)]
      -- one input and some outputs
      tx p outs = Tx 1 [TxIn p "" maxBound] [TxOut v lock | (lock, v) <- outs] [] 0
      moved =
        tx
          (OutPoint (txHash minted) 0)
          [(holding 1000 Nothing bob, 400000), (holding (most - 1000) Nothing alice, 400000)]
      onward = tx (OutPoint (txHash moved) 1) [(holding (most - 1000) Nothing carol, 300000)]
  mineBlock bed [minted]
  settle bed
  offer bed moved
  settle bed
  offer bed onward
  settle bed
  poolTxs bed >>= \txs -> map txHash txs `shouldMatchList` map txHash [moved, onward]
  let balance lock inBlocks unconfirmed nfts utxo txs received =
        TokenBalance
          { address = addr lock,
            category = cat,
            confirmedTokens = inBlocks,
            unconfirmedTokens = unconfirmed,
            nfts,
            tokenUtxo = utxo,
            tokenTxs = txs,
            receivedTokens = received
          }
      unsettled =
        [ balance alice 0 0 0 0 3 (most + most - 1000),
          balance bob 0 1000 1 2 2 1000,
          balance carol 0 (most - 1000) 0 1 1 (most - 1000)
        ]
      byAddress = sortOn (encode . (.address))
  -- an address: what the block gave it, with what the pool did
  forM_ unsettled $ \b -> atTip bed (\q -> q.getAddressTokens b.address) `shouldReturn` [b]
  -- the holders, in the order of their addresses, by the page
  atTip bed (\q -> q.getTokenHolders cat def) `shouldReturn` byAddress unsettled
  atTip bed (\q -> q.getTokenHolders cat def {offset = 1, limit = 1})
    `shouldReturn` take 1 (drop 1 (byAddress unsettled))
  -- the transactions: the two of the pool, then the block's
  txs <- atTip bed (\q -> q.getTokenTxs cat def)
  map (.txid) (take 2 txs) `shouldMatchList` map txHash [moved, onward]
  map (.txid) (drop 2 txs) `shouldBe` [txHash minted]
  -- from one of the pool: the page starts there
  later <- atTip bed (\q -> q.getTokenTxs cat def {start = Just (AtTx (txs !! 1).txid)})
  map (.txid) later `shouldBe` map (.txid) (drop 1 txs)
  -- the unspent outputs: those that the pool makes and keeps, then the
  -- block's that the pool does not spend
  outs <- atTip bed (\q -> q.getTokenUnspents cat def)
  map (.outpoint) (take 2 outs) `shouldMatchList` [OutPoint (txHash moved) 0, OutPoint (txHash onward) 0]
  map (.outpoint) (drop 2 outs) `shouldBe` [OutPoint (txHash minted) 1]
  map (.address) outs `shouldMatchList` map (Just . addr) [bob, carol, bob]
  -- confirmed, the chain alone gives the same, with what was unconfirmed
  -- now confirmed
  mineBlock bed [moved, onward]
  settle bed
  poolTxs bed `shouldReturn` []
  let settled = [b {confirmedTokens = b.confirmedTokens + b.unconfirmedTokens, unconfirmedTokens = 0} | b <- unsettled]
  forM_ settled $ \b -> atTip bed (\q -> q.getAddressTokens b.address) `shouldReturn` [b]
  outs' <- atTip bed (\q -> q.getTokenUnspents cat def)
  map (.outpoint) outs' `shouldMatchList` map (.outpoint) outs

-------------------------------------------------------------------------------
-- The test bed
-------------------------------------------------------------------------------

-- | Two members of a fleet on one database and one Redis.
data Bed = Bed
  { net :: !Network,
    conn :: !Redis.Connection,
    prefix :: !ByteString,
    db :: !DatabaseReader,
    a :: !Member,
    b :: !Member,
    salt :: !(IORef Word32)
  }

-- | A new chain with a few blocks of coins, in a new database, and two
-- members on keys of Redis that no other test uses.
withBed :: (Redis.Connection, IO FleetKeys) -> (Bed -> IO x) -> IO x
withBed = withBedOn btcRegTest

-- | 'withBed' on a network.
withBedOn :: Network -> (Redis.Connection, IO FleetKeys) -> (Bed -> IO x) -> IO x
withBedOn net (conn, fresh) go = do
  keys <- fresh
  withSystemTempDirectory "haskoin-store-fleet-cache" $ \dir ->
    openLayered net dir $ \db -> do
      startChain db
      a <- newMember (config keys.prefix "a") conn db
      b <- newMember (config keys.prefix "b") conn db
      salt <- newIORef 0
      let bed = Bed {net, conn, prefix = keys.prefix, db, a, b, salt}
      noted bed
      replicateM_ 3 (mineBlock bed [])
      settle bed
      go bed
  where
    config p name =
      MemberConfig
        { prefix = p,
          name,
          lease = 60000,
          depth = 10,
          expiry = 0,
          cacheMax = 100,
          stats = Nothing,
          note = \_ _ -> return ()
        }

-- | A key of the tests.
xpub :: Word8 -> XPubSpec
xpub n = XPubSpec {key = deriveXPubKey (makeXPrvKey (B.replicate 32 n)), deriv = DeriveNormal}

-- | The best block of the database.
best :: Bed -> IO BlockHash
best bed = Q.getBestBlock bed.db >>= maybe (fail "No best block") return

-- | The fleet tip, as Redis has it.
fleetTipOf :: Bed -> IO ByteString
fleetTipOf bed = memberTip bed.a >>= maybe (fail "No fleet tip") return

-- | Both members take a view of the best block, as the block store has
-- them do after each block.
-- | A block confirms a transaction of the pool at an address of a key, and
-- the store that moves the tip stops right after: the transaction is
-- marked as leaving, and still in the pool. The chain at the tip has it;
-- what the pool keeps for the address still counts it. A read of the key
-- takes it out, and answers what the chain and the pool give.
--
-- The address is one that the key has used already, so that the layer of
-- the old tip has it.
leavingTest :: Bed -> IO ()
leavingTest bed = do
  let x = xpub 9
  payKey bed x [0] True
  dest <- addressScript bed x 0
  c : other : _ <- filter ((> 101000) . (.value)) <$> coins bed
  -- one that the block confirms, and one that stays in the pool: while
  -- the pool has a transaction at the key, what it keeps for each
  -- address is read
  let tx = spend [c] [(dest, 100000)]
      staying = spend [other] [(dest, 100000)]
  offer bed tx
  offer bed staying
  settle bed
  inPool bed tx `shouldReturn` True
  sameAsChain bed bed.a x
  -- the block, and a move of the tip with nothing after it
  mineBlock bed [tx]
  noted bed
  forM_ [bed.a, bed.b] (\m -> report m `shouldReturn` True)
  moveTip bed.a `shouldReturn` True
  poolLeaving bed.conn bed.a.keys `shouldReturn` [encode (txHash tx)]
  -- the key is read, which takes the transaction out
  sameAsChain bed bed.a x
  poolLeaving bed.conn bed.a.keys `shouldReturn` []
  settle bed
  sameAsChain bed bed.b x

-- | A block confirms a transaction that the pool never had, and that
-- spends what a transaction of the pool spends: the one of the pool pays
-- an address of a key, and is no longer valid. The store that
-- moves the tip stops right after, so it is marked as leaving and still
-- in the pool, with what it pays the key.
--
-- The chain does not have it and never will, so nothing of the chain's
-- side of the layer says that it is gone: only the mark does. A read of
-- the key takes it out, and answers what the chain and the pool give,
-- without the payment.
conflictTest :: Bed -> IO ()
conflictTest bed = do
  let x = xpub 11
  payKey bed x [0] True
  dest <- addressScript bed x 0
  away <- addressScript bed (xpub 12) 0
  c : other : _ <- filter ((> 101000) . (.value)) <$> coins bed
  let loser = spend [c] [(dest, 100000)]
      winner = spend [c] [(away, 90000)]
      staying = spend [other] [(dest, 100000)]
  offer bed loser
  offer bed staying
  settle bed
  inPool bed loser `shouldReturn` True
  sameAsChain bed bed.a x
  before <- expected bed x
  -- the block with the other spend of the same coin, and a move of the
  -- tip with nothing after it
  mineBlock bed [winner]
  noted bed
  forM_ [bed.a, bed.b] (\m -> report m `shouldReturn` True)
  moveTip bed.a `shouldReturn` True
  poolLeaving bed.conn bed.a.keys `shouldReturn` [encode (txHash loser)]
  -- the key is read, which takes the transaction out
  sameAsChain bed bed.a x
  poolLeaving bed.conn bed.a.keys `shouldReturn` []
  inPool bed loser `shouldReturn` False
  inPool bed staying `shouldReturn` True
  -- and the key no longer has what the transaction paid it
  after <- expected bed x
  after `shouldNotBe` before
  settle bed
  sameAsChain bed bed.b x

noted :: Bed -> IO ()
noted bed = best bed >>= \h -> mapM_ (`noteBest` h) [bed.a, bed.b]

-- | Turns of both members until the fleet tip is the best block and both
-- know it.
settle :: Bed -> IO ()
settle bed = go (10 :: Int)
  where
    go n = do
      memberTick bed.a
      memberTick bed.b
      h <- best bed
      tip <- memberTip bed.a
      ta <- readTVarIO bed.a.tip
      tb <- readTVarIO bed.b.tip
      unless (tip == Just (encode h) && ta == Just h && tb == Just h) $
        if n > 0 then go (n - 1) else expectationFailure "The fleet tip did not reach the best block"

-- | Import a block with these transactions on the best block, with a
-- coinbase of its own, so that a block mined again at a height is another.
mineBlock :: Bed -> [Tx] -> IO ()
mineBlock bed txs = do
  n <- atomicModifyIORef' bed.salt (\s -> (s + 1, s))
  h <- best bed
  parent <- Q.getBlock bed.db h >>= maybe (fail "No data for the best block") return
  let height = parent.height + 1
      coinbase = Tx 1 [TxIn nullOutPoint (encode height <> encode n) maxBound] [TxOut 5000000000 script] [] 0
      included = coinbase : map snd (sortTxs txs)
      merkle = either error id (buildMerkleRoot (map txHash included))
      candidate = BlockHeader 0x20000000 h merkle (parent.header.timestamp + 600) parent.header.bits
      header = fromMaybe (error "No nonce") (find (isValidPOW bed.net) (map candidate [0 ..]))
  run bed.db (\w -> importBlock w (Block header included) (BlockNode header height 0 h))
    >>= either (fail . show) (void . return)
  noted bed

-- | Abandon so many blocks for one more, empty, and move the tip there.
reorganise :: Bed -> Int -> IO ()
reorganise bed n = do
  replicateM_ n (revert bed.db >> noted bed)
  replicateM_ (n + 1) (mineBlock bed [])
  settle bed

-- | Read with the queries of the view at the fleet tip and the pool.
atTip :: Bed -> (StoreRead -> IO x) -> IO x
atTip bed f =
  answering bed.a (\r pool -> f (pooledRead r pool)) >>= \case
    Answered x -> return x
    _ -> fail "No view of the fleet tip"

-- | Confirmed outputs to the script of the coinbases that the pool does
-- not spend.
coins :: Bed -> IO [Unspent]
coins bed = do
  let coinAddress = either error id (scriptToAddressBS bed.net script)
  filter (confirmed . (.block)) <$> atTip bed (\q -> q.getAddressUnspents coinAddress def)

-- | The output script of an address of the external chain of a key.
addressScript :: Bed -> XPubSpec -> Word32 -> IO ByteString
addressScript bed x i = do
  Derived ext _ <- derivedAddrs bed.db x
  maybe (fail "No address") return (lookup i ext >>= addressToScriptBS)

-- | A transaction that spends outputs and pays amounts to scripts, with
-- the change to the script of the coinbases.
spend :: [Unspent] -> [(ByteString, Word64)] -> Tx
spend us outs =
  Tx 1 [TxIn u.outpoint "" maxBound | u <- us] ([TxOut v s | (s, v) <- outs] <> [TxOut change script]) [] 0
  where
    change = sum (map (.value) us) - sum (map snd outs) - 1000

-- | Pay to addresses of a key from a coin, in a block or in the pool, and
-- move the tip.
payKey :: Bed -> XPubSpec -> [Word32] -> Bool -> IO ()
payKey bed x ns inBlock = do
  dests <- mapM (addressScript bed x) ns
  -- a coin that pays for all of it, not the change of a small spend
  filter ((> 100000 * fromIntegral (length ns) + 1000) . (.value)) <$> coins bed >>= \case
    [] -> return ()
    c : _ -> do
      let tx = spend [c] [(d, 100000) | d <- dests]
      if inBlock then mineBlock bed [tx] else offer bed tx
      settle bed

-- | Offer a transaction to the pool through member a, as the path into
-- the pool does with what a peer sent: the pool has it, unless it is an
-- orphan. A member that has no view of the fleet tip yet takes a turn
-- first.
offer :: Bed -> Tx -> IO ()
offer bed tx = go (5 :: Int)
  where
    go n = do
      now <- round <$> getPOSIXTime
      memberOffer bed.a now tx >>= \case
        Again | n > 0 -> settle bed >> go (n - 1)
        Again -> expectationFailure "The member could not offer a transaction"
        _ -> return ()

-- | Whether the pool has a transaction.
inPool :: Bed -> Tx -> IO Bool
inPool bed tx = atTip bed $ \q -> do
  found <- q.getTxData (txHash tx)
  return (maybe False (not . confirmed . (.block)) found)

-- | The transactions of the pool.
poolTxs :: Bed -> IO [Tx]
poolTxs bed = atTip bed $ \q -> do
  hs <- map snd <$> q.getMempool
  map (.tx) . catMaybes <$> q.getManyTxData hs

-- | What a request reads of a key: balances, transactions, unspent outputs
-- and count.
data Seen = Seen ![XPubBal] ![TxRef] ![XPubUnspent] !Word64
  deriving (Eq, Show)

-- | What the queries give for a key.
seenIn :: StoreRead -> XPubSpec -> IO Seen
seenIn q x = do
  bals <- q.xPubBals x
  Seen bals <$> q.xPubTxs x bals def <*> q.xPubUnspents x bals def <*> pure (xPubTxCount bals)

-- | What the chain at the fleet tip and the pool give for a key, by the
-- queries of the view and the pool alone.
expected :: Bed -> XPubSpec -> IO Seen
expected bed x = atTip bed (`seenIn` x)

-- | What a member answers for a key: the queries of a request of the fleet
-- ('fleetQuery'), which use the layer in Redis if it has one and make it
-- if not.
seenBy :: Bed -> Member -> XPubSpec -> IO Seen
seenBy bed m x = do
  tip <- fleetTipOf bed
  answeringAt m tip (\r pool _ -> fleetQuery m tip r pool >>= (`seenIn` x)) >>= maybe (fail "No view of the tip") return

-- | A member answers for a key what the chain at the fleet tip and the
-- pool give.
sameAsChain :: Bed -> Member -> XPubSpec -> IO ()
sameAsChain bed m x = do
  seen <- seenBy bed m x
  e <- expected bed x
  seen `shouldBe` e

-- | Whether Redis has the layer of a key at the fleet tip.
layered :: Bed -> XPubSpec -> IO Bool
layered bed x = isJust <$> cachedNow bed x

-- | The layer of a key that the cache has for a block, as bytes.
cachedAt :: Bed -> XPubSpec -> ByteString -> IO (Maybe ByteString)
cachedAt bed x = layerFetch bed.conn bed.a.keys.prefix (layerId bed.a.db.initGap bed.a.db.maxGap x)

-- | The heads of a key that the cache has for a block, as bytes.
headsAt :: Bed -> XPubSpec -> ByteString -> IO (Maybe ByteString)
headsAt bed x = headsFetch bed.conn bed.a.keys.prefix (layerId bed.a.db.initGap bed.a.db.maxGap x)

-- | The layer of a key that the cache has for the fleet tip.
cachedNow :: Bed -> XPubSpec -> IO (Maybe ByteString)
cachedNow bed x = fleetTipOf bed >>= cachedAt bed x
