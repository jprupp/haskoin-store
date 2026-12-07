module Haskoin.Store.Web.EventsSpec (spec) where

import Control.Monad (forM_)
import Control.Concurrent.STM (atomically, newTVarIO, orElse, readTVarIO, stateTVar)
import Data.ByteString qualified as B
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Data.Foldable (toList)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Either (isLeft)
import Data.Maybe (fromMaybe)
import Data.Word (Word32, Word8)
import Haskoin
import Haskoin.Store.Common (childKey, deriveFunction)
import Haskoin.Store.Data
import Haskoin.Store.Web.Events
import Test.Hspec

-- | An address that nothing else here has.
address :: Word8 -> Address
address n = PubKeyAddress (addressHash (B.replicate 33 n))

-- | A transaction that pays to addresses, told apart by a number.
paying :: Word32 -> [Address] -> Seen
paying n to =
  Seen {tx, addresses = HashSet.fromList to, size = 1000}
  where
    tx = Tx {version = 1, inputs = [], outputs = map out to, witness = [], locktime = n}
    out a = TxOut {value = 1000, script = fromMaybe (error "No script") (addressToScriptBS a)}

-- | A key, and its address at a place on a chain.
key :: DeriveType -> XPubSpec
key deriv = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 7))), deriv}

keyAddress :: XPubSpec -> Word32 -> Word32 -> Address
keyAddress x chain i =
  fromMaybe (error "No child, or no address") $
    childKey x.key chain >>= (`childKey` i) >>= deriveFunction btc x.deriv

-- | A balance of a key's address that has been paid to.
used :: XPubSpec -> Word32 -> Word32 -> XPubBal
used x chain i =
  XPubBal
    { path = [chain, i],
      balance =
        Balance
          { address = keyAddress x chain i,
            confirmed = 1,
            unconfirmed = 0,
            utxo = 1,
            txs = 1,
            received = 1
          }
    }

spec :: Spec
spec = do
  describe "log of events" $ do
    it "gives a reader what came after its place, and waits at the end" $ do
      events <- newEventLog
      let one = paying 1 [address 1]
          h1 = txHash one.tx
          block = BlockHash (txHash (paying 2 []).tx).get
      start <- atomically (eventsEnd events)
      atomically $ do
        appendEvent events (TxEntered h1 (Just one))
        appendEvent events (BlockArrived block)
        appendEvent events (TxLeft h1)
      Just (Just read') <- atomically ((Just <$> readEvents events start) `orElse` return Nothing)
      map (.event) (toList read') `shouldBe` [EventTx h1, EventBlock block, EventTx h1]
      -- a transaction that leaves is known as it was when it entered
      map (.seen) (toList read') `shouldBe` [Just one, Nothing, Just one]
      end <- atomically (eventsEnd events)
      waiting <- atomically ((Just <$> readEvents events end) `orElse` return Nothing)
      fmap (fmap length) waiting `shouldBe` Nothing
    it "takes up after the first event about a hash, and not after one it does not have" $ do
      events <- newEventLog
      let seen n = paying n [address 1]
          hashes = map (txHash . (.tx) . seen) [1 .. 3]
          h1 = hashes !! 0
          h2 = hashes !! 1
      atomically $ do
        mapM_ (\n -> appendEvent events (TxEntered (txHash (seen n).tx) (Just (seen n)))) [1 .. 3]
        appendEvent events (TxLeft h1)
      Just from <- atomically (eventsAfter events Nothing (Just h1))
      Just later <- atomically (readEvents events from)
      map (.event) (toList later) `shouldBe` map EventTx [h2, hashes !! 2, h1]
      -- a hash is that of a block or of a transaction, as the caller reads it
      atomically (eventsAfter events (Just (BlockHash h1.get)) Nothing) `shouldReturn` Nothing
      atomically (eventsAfter events Nothing (Just (txHash (seen 9).tx))) `shouldReturn` Nothing
    it "forgets the oldest events, and tells a reader that fell off the start" $ do
      events <- newEventLog
      let seen n = paying n [address 1]
          enter n = appendEvent events (TxEntered (txHash (seen n).tx) (Just (seen n)))
          extra = 5
      atomically (mapM_ enter [1 .. fromIntegral logLength + extra])
      atomically (readEvents events 0) `shouldReturn` Nothing
      Just kept <- atomically (readEvents events (fromIntegral extra))
      length kept `shouldBe` logLength
      atomically (eventsAfter events Nothing (Just (txHash (seen 1).tx))) `shouldReturn` Nothing
      -- the transaction of a forgotten event is not known when it leaves
      atomically (appendEvent events (TxLeft (txHash (seen 1).tx)))
      end <- atomically (eventsEnd events)
      Just left <- atomically (readEvents events (end - 1))
      map (.seen) (toList left) `shouldBe` [Nothing]
    it "gets shorter when its transactions are large" $ do
      events <- newEventLog
      let large :: Word32 -> Seen
          large n =
            let s = paying n [address 1]
             in Seen {tx = s.tx, addresses = s.addresses, size = logWeight `div` 4}
      atomically (mapM_ (\n -> appendEvent events (TxEntered (txHash (large n).tx) (Just (large n)))) [1 .. 10])
      end <- atomically (eventsEnd events)
      atomically (readEvents events (end - 5)) `shouldReturn` Nothing
      Just kept <- atomically (readEvents events (end - 4))
      length kept `shouldBe` 4

  describe "choice of a client" $ do
    let gap = 3 :: Word32
        unused _ = return [] :: IO [XPubBal]
        told var seen = atomically (stateTVar var (relevant btc gap seen))
    it "is everything until the client chooses, and again when it says so" $ do
      var <- newTVarIO everything
      told var (Just (paying 1 [address 1])) `shouldReturn` True
      command btc gap unused var (EventWatch [address 2]) `shouldReturn` Right ()
      told var (Just (paying 1 [address 1])) `shouldReturn` False
      told var (Just (paying 2 [address 1, address 2])) `shouldReturn` True
      -- what the server does not know is told
      told var Nothing `shouldReturn` True
      command btc gap unused var (EventUnwatch [address 2]) `shouldReturn` Right ()
      told var (Just (paying 2 [address 1, address 2])) `shouldReturn` False
      command btc gap unused var EventAll `shouldReturn` Right ()
      readTVarIO var `shouldReturn` everything
      -- blocks alone, which are events without a transaction
      command btc gap unused var EventNone `shouldReturn` Right ()
      told var (Just (paying 1 [address 1])) `shouldReturn` False
      told var Nothing `shouldReturn` True
    it "watches a key up to its gap, which moves on with its payments" $ do
      var <- newTVarIO everything
      let x = key DeriveNormal
          pay chain i = Just (paying (chain * 1000 + i) [keyAddress x chain i])
      -- used up to the second address of the external chain
      command btc gap (\_ -> return [used x 0 1]) var (EventWatchXPub x) `shouldReturn` Right ()
      w <- readTVarIO var
      HashMap.lookup x w.keys `shouldBe` Just (5, 3)
      HashMap.size w.derived `shouldBe` 8
      told var (pay 0 5) `shouldReturn` False
      told var (pay 1 3) `shouldReturn` False
      told var (pay 0 4) `shouldReturn` True
      -- the payment to the fifth address moved the gap to the eighth
      told var (pay 0 7) `shouldReturn` True
      told var (pay 0 11) `shouldReturn` False
      told var (pay 1 2) `shouldReturn` True
      told var (pay 1 5) `shouldReturn` True
      -- the same key with another type of address is another key
      let y = key DeriveP2WPKH
          other = Just (paying 77 [keyAddress y 0 0])
      told var other `shouldReturn` False
      command btc gap unused var (EventWatchXPub y) `shouldReturn` Right ()
      told var other `shouldReturn` True
      command btc gap unused var (EventUnwatchXPub x) `shouldReturn` Right ()
      told var (pay 0 0) `shouldReturn` False
      told var other `shouldReturn` True
      -- and so is its Taproot type, which a payment to it finds
      let z = key DeriveP2TR
          taproot = Just (paying 78 [keyAddress z 0 0])
      told var taproot `shouldReturn` False
      command btc gap unused var (EventWatchXPub z) `shouldReturn` Right ()
      told var taproot `shouldReturn` True
    it "watches the four types of a key as one key of legacy addresses on Bitcoin Cash" $ do
      var <- newTVarIO everything
      let legacy = key DeriveNormal
          toldBch seen = atomically (stateTVar var (relevant bch gap seen))
          pay x i = Just (paying (500 + i) [keyAddress x 0 i])
      forM_ [DeriveP2SH, DeriveP2TR, DeriveP2WPKH, DeriveNormal] $ \d ->
        command bch gap unused var (EventWatchXPub (key d)) `shouldReturn` Right ()
      w <- readTVarIO var
      HashMap.keys w.keys `shouldBe` [legacy]
      toldBch (pay legacy 1) `shouldReturn` True
      -- no SegWit address of the key is watched, nested, native or Taproot
      toldBch (pay (key DeriveP2WPKH) 2) `shouldReturn` False
      toldBch (pay (key DeriveP2SH) 2) `shouldReturn` False
      toldBch (pay (key DeriveP2TR) 2) `shouldReturn` False
      -- and unwatching it with any type unwatches it
      command bch gap unused var (EventUnwatchXPub (key DeriveP2SH)) `shouldReturn` Right ()
      HashMap.null . (.keys) <$> readTVarIO var `shouldReturn` True
    it "matches a Bloom filter as a node does, next to the addresses" $ do
      var <- newTVarIO everything
      let element = \case
            PubKeyAddress h -> runPutS (serialize h)
            _ -> error "Not the hash of a key"
          filter' = bloomInsert (bloomCreate 10 0.0000001 0 BloomUpdateAll) (element (address 1))
          one = paying 1 [address 1]
          two = paying 2 [address 2]
          three = paying 3 [address 3]
      command btc gap unused var (EventFilterAdd "x") `shouldReturn` Left "No filter to add to"
      command btc gap unused var (EventFilterLoad filter') `shouldReturn` Right ()
      command btc gap unused var (EventWatch [address 3]) `shouldReturn` Right ()
      told var (Just one) `shouldReturn` True
      told var (Just two) `shouldReturn` False
      told var (Just three) `shouldReturn` True
      -- the server does not add to the filter by itself
      (.bloom) <$> readTVarIO var `shouldReturn` Just filter'
      -- by the hash of the transaction, and by what the client adds
      command btc gap unused var (EventFilterAdd (runPutS (serialize (txHash two.tx)))) `shouldReturn` Right ()
      told var (Just two) `shouldReturn` True
      command btc gap unused var EventFilterClear `shouldReturn` Right ()
      told var (Just one) `shouldReturn` False
      told var (Just three) `shouldReturn` True
    it "refuses a key too deep to derive its addresses, and changes nothing" $ do
      var <- newTVarIO everything
      let k = (key DeriveNormal).key
          deeper d = XPubKey {depth = d, parent = k.parent, index = k.index, chain = k.chain, key = k.key}
          deep d = XPubSpec {key = deeper d, deriv = DeriveNormal}
      command btc gap unused var (EventWatchXPub (deep 254)) >>= (`shouldSatisfy` isLeft)
      command btc gap unused var (EventWatchXPub (deep 255)) >>= (`shouldSatisfy` isLeft)
      readTVarIO var `shouldReturn` everything
      command btc gap unused var (EventWatchXPub (deep 253)) `shouldReturn` Right ()
    it "refuses more addresses or keys than a client may name" $ do
      var <- newTVarIO everything
      let numbered n = PubKeyAddress (addressHash (runPutS (serialize n)))
          many = map numbered [1 .. fromIntegral maxWatchAddresses :: Word32]
      command btc gap unused var (EventWatch many) `shouldReturn` Right ()
      command btc gap unused var (EventWatch [address 1]) `shouldReturn` Left "Too many addresses"
      -- a refused command changes nothing
      HashSet.size . (.plain) <$> readTVarIO var `shouldReturn` maxWatchAddresses
