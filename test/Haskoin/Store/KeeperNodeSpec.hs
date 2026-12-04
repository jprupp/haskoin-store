-- |
-- Module      : Haskoin.Store.KeeperNodeSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- A store that keeps the pool with the mempool of the node
-- (@docs\/mempool.md@), against a real node in Podman: the scenarios of the
-- mempool tests of haskoin-core, at the level of a store. The node and
-- the store are given the same transactions in the same order, the node
-- over RPC and the store through its path into the pool or as a client
-- of its web server would submit them ('memberSubmit'), and each answer
-- of the store must be the node's, word for word:
--
-- * on Bitcoin Core, a replacement that pays more takes the place of
--   what it replaces, and one that pays less is refused for the same
--   reason;
-- * on Bitcoin Core, a parent with no fee and a child that pays for it,
--   which the node takes as a package, both end in the pool of the store;
-- * on Bitcoin Core, a transaction that a reorganisation takes out of a
--   block comes back to the pool;
-- * on Bitcoin Cash Node, a double spend is refused with the words of the
--   node, and the store makes the same double-spend proof.
--
-- Each test is a group with a pod of its own.
module Haskoin.Store.KeeperNodeSpec
  ( spec,

    -- * For the specs of the mirror of a node's mempool
    fund,
    spending,
    sendRaw,
    coin,
    waitUntil,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (readTVarIO)
import Control.Exception (try)
import Control.Monad (forM, forM_, unless, void, when)
import Data.Aeson (Value (..), toJSON)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as B
import Data.Foldable (toList)
import Data.List (sort)
import Data.Maybe (fromMaybe)
import Data.Serialize (encode)
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store hiding (Refused)
import Haskoin.Store.Fleet.Keeper (ProofEntry (..), isKeeper, keeperProofs, proofValue)
import Haskoin.Store.Fleet.Member (Member (..), memberProof, memberProofIds, memberSettled, memberSubmit)
import Haskoin.Store.Integration.Image (podmanReady)
import Haskoin.Store.Integration.Node hiding (nodeNetwork, nodeOf)
import Haskoin.Store.Keeper (Verdict (..))
import Haskoin.Store.MempoolSpec (Bed (..), withMember, withMemberOf, withPeerBed, withPeerBedOf)
import Haskoin.Store.Integration.Node qualified as Node
import Haskoin.Store.Integration.Temp (withRamDir)
import Test.Podman (ContainerSpec (..))
import Haskoin.Store.Scripted (payScript, testKey)
import Haskoin.Validation.BitcoinCashNode.Mempool.DoubleSpendProof (DoubleSpendProof (..), DspId (..))
import Test.Hspec

spec :: Spec
spec = do
  usable <- runIO podmanReady
  let real what kind test = case usable of
        Left why -> describe what (it "is as the node says" (pendingWith why))
        Right () -> describe what (it "is as the node says" (test kind))
  real "A replacement by fee, a store that keeps the pool, on Bitcoin Core" BitcoinCore replacement
  real "A package of a parent with no fee and its child, a store that keeps the pool, on Bitcoin Core" BitcoinCore
    packaged
  real "A reorganisation, a store that keeps the pool, on Bitcoin Core" BitcoinCore reorganised
  real "A double spend, a store that keeps the pool, on Bitcoin Cash Node" BitcoinCashNode doubleSpend
  real "A transaction with a witness, which the node names by its witness id, on Bitcoin Core" BitcoinCore
    witnessNamed
  real "A full mempool, a store that keeps the pool, on Bitcoin Core" BitcoinCore fullPool
  real "A full mempool, a store that keeps the pool, on Bitcoin Cash Node" BitcoinCashNode fullPool
  real "A fleet of two stores, the one that does not keep the pool, on Bitcoin Core" BitcoinCore fleetOfTwo
  real "A fleet of two stores, the one that does not keep the pool, on Bitcoin Cash Node" BitcoinCashNode fleetOfTwo

-- | Wait for something, a quarter of a second at a time, for so many
-- seconds at most.
waitUntil :: Int -> String -> IO Bool -> IO ()
waitUntil secs what check = go (secs * 4)
  where
    go n = do
      ok <- check
      unless ok $ do
        when (n <= (0 :: Int)) $ expectationFailure ("Gave up waiting for " <> what)
        threadDelay 250000
        go (n - 1)

-- | Coins of 1 coin each for the key of the tests, confirmed in a block:
-- the coins, and the block.
fund :: Bed -> Int -> IO ([OutPoint], BlockHash)
fund bed n = do
  let lock = payScript testKey
      address = fromMaybe (error "no address") (eitherToMaybe (scriptToAddressBS bed.net lock) >>= addrToText bed.net)
  coins <- forM [1 .. n] $ \_ -> do
    h <- sendTo bed.node address coin
    tx <- getRawTx bed.node h
    let outs = case field "vout" tx of
          Just (Array a) -> toList a
          _ -> []
        index = [round i :: Word32 | o <- outs, isLock lock o, Just (Number i) <- [field "n" o]]
    hash <- maybe (fail "not a transaction id") return (hexToTxHash h)
    case index of
      [i] -> return (OutPoint hash i)
      _ -> fail "the wallet did not pay the key once"
  block <- generateTo bed.node 1 bed.miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
  return (coins, block)
  where
    isLock lock o = (field "scriptPubKey" o >>= textField "hex") == Just (encodeHex lock)

-- | 1 coin, in satoshis.
coin :: Word64
coin = 100000000

-- | A transaction that spends outputs of the key of the tests, each of so
-- much, and pays outputs to that key.
spending :: Network -> [(OutPoint, Word64)] -> [Word64] -> Tx
spending net ins outs = either error id (signTx net unsigned sigs [testKey])
  where
    paid = PayPKHash (pubKeyHash (derivePublicKey (wrapSecKey True testKey)))
    unsigned = Tx 2 [TxIn op "" maxBound | (op, _) <- ins] [TxOut v (payScript testKey) | v <- outs] [] 0
    sigs = [SigInput paid v op sigHashAll Nothing | (op, v) <- ins]

-- | Give a transaction to the node over RPC: its id, or the message of
-- the refusal.
sendRaw :: Node -> Tx -> IO (Either Text Text)
sendRaw node tx =
  try (rpc node "sendrawtransaction" [String (encodeHex (encode tx))]) >>= \case
    Right (String t) -> return (Right t)
    Right v -> fail ("Unexpected answer to sendrawtransaction: " <> show v)
    Left (RpcError _ e) -> return (Left (fromMaybe "" (textField "message" e)))

-- | A store that keeps the pool, with its member, whose fleet tip has a
-- block.
keeping :: Bed -> BlockHash -> (Store -> Member -> IO a) -> IO a
keeping bed block go =
  withMember bed $ \store _ -> do
    member <- maybe (fail "the store is no member of a fleet") return store.fleet
    keeper <- maybe (fail "the store does not validate") return member.keeper
    waitUntil 120 "the store to keep the pool" (isKeeper keeper)
    waitUntil 120 "the fleet tip to reach the block of the coins" ((== Just block) <$> readTVarIO member.tip)
    go store member

-- | Whether the pool has each of some transactions.
pooled :: Member -> [Tx] -> IO [Bool]
pooled member txs = fromMaybe [] <$> memberSettled member (map txHash txs)

-- | The message of a refusal of the store to a client, or what it said.
submitted :: Member -> Tx -> IO (Either Text String)
submitted member tx =
  memberSubmit member tx >>= \case
    Just (Right (Refused _ why)) -> return (Left why)
    Just (Right (Missing _ why)) -> return (Left why)
    other -> return (Right (show other))

replacement :: NodeKind -> IO ()
replacement kind = withPeerBed kind $ \bed -> do
  ([c], block) <- fund bed 1
  let a = spending bed.net [(c, coin)] [coin - 10000]
      b = spending bed.net [(c, coin)] [coin - 20000]
      worse = spending bed.net [(c, coin)] [coin - 15000]
  keeping bed block $ \_ member -> do
    -- the node takes the first spend, and the store has it from the node
    sendRaw bed.node a `shouldReturn` Right (txHashToHex (txHash a))
    waitUntil 60 "the store to have the first spend" ((== [True]) <$> pooled member [a])
    -- a client gives the store a spend that pays more: it replaces the
    -- first, as it does in the node
    memberSubmit member b >>= \case
      Just (Right (Entered _)) -> return ()
      other -> expectationFailure ("not taken: " <> show other)
    sendRaw bed.node b `shouldReturn` Right (txHashToHex (txHash b))
    pooled member [a, b] `shouldReturn` [False, True]
    -- one that pays less than the replacement is refused by both, for the
    -- same reason
    said <- sendRaw bed.node worse
    said `shouldSatisfy` either (const True) (const False)
    submitted member worse `shouldReturn` either Left (Right . show) said
    pooled member [worse] `shouldReturn` [False]
    rawMempool bed.node `shouldReturn` [txHashToHex (txHash b)]

packaged :: NodeKind -> IO ()
packaged kind = withPeerBed kind $ \bed -> do
  ([c], block) <- fund bed 1
  let parent = spending bed.net [(c, coin)] [coin]
      child = spending bed.net [(OutPoint (txHash parent) 0, coin)] [coin - 50000]
  keeping bed block $ \_ member -> do
    -- alone, the parent is refused by both for its fee
    said <- sendRaw bed.node parent
    said `shouldSatisfy` either (const True) (const False)
    submitted member parent `shouldReturn` either Left (Right . show) said
    -- the node takes the two as a package; the store gets them from the
    -- node one at a time, and takes them as the node does
    void $ rpc bed.node "submitpackage" [toJSON [encodeHex (encode parent), encodeHex (encode child)]]
    sort <$> rawMempool bed.node `shouldReturn` sort [txHashToHex (txHash parent), txHashToHex (txHash child)]
    waitUntil 60 "the store to have the package" ((== [True, True]) <$> pooled member [parent, child])

reorganised :: NodeKind -> IO ()
reorganised kind = withPeerBed kind $ \bed -> do
  ([c], block) <- fund bed 1
  let r = spending bed.net [(c, coin)] [coin - 10000]
  keeping bed block $ \_ member -> do
    sendRaw bed.node r `shouldReturn` Right (txHashToHex (txHash r))
    waitUntil 60 "the store to have the transaction" ((== [True]) <$> pooled member [r])
    -- a block confirms it
    held <- generateTo bed.node 1 bed.miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
    waitUntil 60 "the fleet tip to reach the block" ((== Just held) <$> readTVarIO member.tip)
    pooled member [r] `shouldReturn` [False]
    -- the node leaves that block for a longer chain of empty blocks: the
    -- transaction is back in the mempool of the node, and in the pool
    void $ rpc bed.node "invalidateblock" [String (blockHashToHex held)]
    rawMempool bed.node `shouldReturn` [txHashToHex (txHash r)]
    tips <- forM [1 :: Int, 2] $ \_ ->
      rpc bed.node "generateblock" [String bed.miner, toJSON ([] :: [Text])] >>= \v ->
        maybe (fail "no block") return (textField "hash" v >>= hexToBlockHash)
    waitUntil 60 "the fleet tip to reach the longer chain" ((== Just (last tips)) <$> readTVarIO member.tip)
    waitUntil 60 "the transaction back in the pool" ((== [True]) <$> pooled member [r])
    rawMempool bed.node `shouldReturn` [txHashToHex (txHash r)]

doubleSpend :: NodeKind -> IO ()
doubleSpend kind = withPeerBed kind $ \bed -> do
  ([c], block) <- fund bed 1
  let a = spending bed.net [(c, coin)] [coin - 10000]
      b = spending bed.net [(c, coin)] [coin - 50000]
  keeping bed block $ \_ member -> do
    sendRaw bed.node a `shouldReturn` Right (txHashToHex (txHash a))
    waitUntil 60 "the store to have the first spend" ((== [True]) <$> pooled member [a])
    -- the second spend pays more, and is refused all the same, with the
    -- words of the node
    said <- sendRaw bed.node b
    said `shouldSatisfy` either (const True) (const False)
    submitted member b `shouldReturn` either Left (Right . show) said
    pooled member [a, b] `shouldReturn` [True, False]
    -- and both made the same proof of the double spend, attached to the
    -- first
    list <- rpc bed.node "getdsprooflist" [Number 2, Bool False]
    nodeProofs <- forM (items list) $ \p -> return (textField "dspid" p, textField "txid" p)
    keeper <- maybe (fail "no keeper") return member.keeper
    ours <- keeperProofs keeper
    sort [(Just (dspText d.dspId), Just (txHashToHex h)) | (d, h) <- ours] `shouldBe` sort nodeProofs
    length ours `shouldBe` 1
    -- the keeper writes it to Redis, where every store reads it as the
    -- node answers getdsproof, by its id or by its transaction
    waitUntil 60 "the proof in Redis" (not . null <$> memberProofIds member)
    ids <- memberProofIds member
    map Just ids `shouldBe` map fst nodeProofs
    forM_ nodeProofs $ \(dsp, txid) -> do
      -- the bytes are in the answer of verbosity 1, the spenders in that
      -- of verbosity 3, which has the rest of the default one too
      withHex <- rpc bed.node "getdsproof" [maybe Null String dsp, Number 1]
      full <- rpc bed.node "getdsproof" [maybe Null String dsp, Number 3]
      byId <- maybe (return Nothing) (memberProof member) dsp
      byTx <- maybe (return Nothing) (memberProof member) txid
      fmap (.txid) byTx `shouldBe` fmap (.txid) byId
      shown <- maybe (fail "no proof by its id") (return . proofValue) byId
      field "hex" shown `shouldBe` field "hex" withHex
      forM_ ["dspid", "txid", "outpoint"] $ \k -> field k shown `shouldBe` field k full
      let each v = [o | Just (Array xs) <- [field "spenders" v], Object o <- toList xs]
          spenders v = [Object (KeyMap.delete "pushdata" o) | o <- each v]
          pushes v = [field "hex" p | o <- each v, Just p <- [KeyMap.lookup "pushdata" o]]
      spenders shown `shouldBe` spenders full
      pushes shown `shouldBe` pushes full
  where
    items = \case
      Array xs -> toList xs
      _ -> []
    dspText (DspId h) = encodeHex (B.reverse (encode h))

-- | Two stores of one fleet, on one node: what a client submits to the
-- store that does not keep the pool is judged by the keeper, through its
-- inbox, and answered with the words of the node; what the node takes
-- reaches the pool through either.
fleetOfTwo :: NodeKind -> IO ()
fleetOfTwo kind = withPeerBed kind $ \bed -> do
  ([c, d], block) <- fund bed 2
  let a = spending bed.net [(c, coin)] [coin - 10000]
      b = spending bed.net [(c, coin)] [coin - 20000]
      worse = spending bed.net [(c, coin)] [coin - 15000]
      other = spending bed.net [(d, coin)] [coin - 10000]
  withMember bed $ \s1 _ -> withMember bed $ \s2 _ -> do
    m1 <- maybe (fail "no member") return s1.fleet
    m2 <- maybe (fail "no member") return s2.fleet
    h1 <- maybe (fail "no keeper") return m1.keeper
    h2 <- maybe (fail "no keeper") return m2.keeper
    waitUntil 120 "one store to keep the pool" ((||) <$> isKeeper h1 <*> isKeeper h2)
    first <- isKeeper h1
    let (keeper, follower) = if first then (m1, m2) else (m2, m1)
    isKeeper (if first then h2 else h1) `shouldReturn` False
    forM_' [keeper, follower] $ \m ->
      waitUntil 120 "the fleet tip to reach the block of the coins" ((== Just block) <$> readTVarIO m.tip)
    -- the store that does not keep the pool takes a client's transaction
    -- through the keeper
    memberSubmit follower a >>= \case
      Just (Right (Entered _)) -> return ()
      other' -> expectationFailure ("not taken through the keeper: " <> show other')
    pooled keeper [a] `shouldReturn` [True]
    sendRaw bed.node a `shouldReturn` Right (txHashToHex (txHash a))
    -- a spend of the same coin: a replacement on Bitcoin, a double spend
    -- on Bitcoin Cash; whatever the node says, the store says through
    -- the keeper
    said <- sendRaw bed.node b
    mine <- submitted follower b
    case said of
      Left why -> mine `shouldBe` Left why
      Right _ -> mine `shouldSatisfy` either (const False) (const True)
    when (kind == BitcoinCore) $ do
      saidWorse <- sendRaw bed.node worse
      submitted follower worse `shouldReturn` either Left (Right . show) saidWorse
    -- what the node takes reaches the pool, whichever store hears it
    sendRaw bed.node other `shouldReturn` Right (txHashToHex (txHash other))
    waitUntil 60 "the pool to have what the node took" ((== [True]) <$> pooled follower [other])
  where
    forM_' xs f = mapM_ f xs

-- | A node and a store with a small mempool, given the same transactions
-- in the same order, the store first, each paying another fee rate: the
-- node and the store refuse the same transactions with the same words,
-- once the pool is full, and evict the same, so that they end with the
-- same mempool. Bitcoin Core has 5 MB of mempool, Bitcoin Cash Node 1 MB.
fullPool :: NodeKind -> IO ()
fullPool kind = withPeerBedOf small kind $ \bed -> do
  -- one coin of the key of the tests, split into many: each transaction
  -- of the test spends one of them, so that none depends on another
  (cs, _) <- fund bed 10
  let per = count `div` 10
      piece = coin `div` fromIntegral per - 1000
      splits = [spending bed.net [(c, coin)] (replicate per piece) | c <- cs]
      pieces = [OutPoint (txHash t) (fromIntegral i) | t <- splits, i <- [0 .. per - 1]]
  forM_' splits $ \t -> sendRaw bed.node t `shouldReturn` Right (txHashToHex (txHash t))
  block <- generateTo bed.node 1 bed.miner >>= \hs -> maybe (fail "no block") return (hexToBlockHash (last hs))
  let txs =
        [ spending bed.net [(op, piece)] (replicate outs ((piece - fee) `div` fromIntegral outs))
        | (i, op) <- zip [0 :: Int ..] pieces,
          let rate = 1 + fromIntegral ((i * 7919) `mod` 20) :: Word64
              fee = rate * fromIntegral (outs * 34 + 160)
        ]
  withRamDir $ \dir ->
    withMemberOf (\cfg -> cfg {maxMempool = megabytes}) bed dir $ \store _ -> do
      member <- maybe (fail "the store is no member of a fleet") return store.fleet
      keeper <- maybe (fail "the store does not validate") return member.keeper
      waitUntil 120 "the store to keep the pool" (isKeeper keeper)
      waitUntil 120 "the fleet tip to reach the block of the coins" ((== Just block) <$> readTVarIO member.tip)
      answers <- forM txs $ \tx -> do
        mine <- submitted member tx
        theirs <- sendRaw bed.node tx
        return (either Left (const (Right ())) mine, either Left (const (Right ())) theirs)
      -- every answer the same, and some refused for a full pool
      take 5 [(i, mine, theirs) | (i, (mine, theirs)) <- zip [0 :: Int ..] answers, mine /= theirs] `shouldBe` []
      length [() | (Left _, _) <- answers] `shouldSatisfy` (> 0)
      -- the same mempool at the end: the same transactions were evicted
      inNode <- rawMempool bed.node
      let nodeHas = [txHashToHex (txHash t) `elem` inNode | t <- txs]
      length (filter not nodeHas) `shouldSatisfy` (> 0)
      waitUntil 30 "the pool to have what the node has" ((== nodeHas) <$> pooled member txs)
  where
    forM_' xs f = mapM_ f xs
    (count, outs, megabytes) = case kind of
      BitcoinCore -> (600, 250, 5 :: Int)
      BitcoinCashNode -> (300, 80, 1)
    small =
      let c = Node.nodeContainer kind
       in c {name = c.name <> "-small", command = c.command <> ["-maxmempool=" <> show megabytes]}

-- | A transaction with a witness, sent to the node after the store is
-- connected: the node names it to the store by its witness id, as it
-- does to a peer that negotiated wtxidrelay (BIP 339), and the store asks
-- for it by that id (@MSG_WTX@) and has it in its pool. With the RPC of
-- the node not given to the store, announcement and request are the only
-- way.
witnessNamed :: NodeKind -> IO ()
witnessNamed kind = withPeerBed kind $ \bed -> do
  ([_], block) <- fund bed 1
  keeping bed block $ \_ member -> do
    -- the wallet of the node spends its coins of version 0 witness
    -- programs: the transaction has a witness
    to <- getNewAddress bed.node
    h <- sendTo bed.node to coin
    tx <- getRawTx bed.node h
    let wid = textField "hash" tx
    wid `shouldSatisfy` maybe False (/= h)
    txid <- maybe (fail "not a transaction id") return (hexToTxHash h)
    waitUntil 60 "the store to have the transaction" $
      (== Just [True]) <$> memberSettled member [txid]
