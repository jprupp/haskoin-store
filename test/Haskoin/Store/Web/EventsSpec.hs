module Haskoin.Store.Web.EventsSpec (spec) where

import Control.Concurrent.STM (atomically, newTVarIO, orElse, readTVarIO, stateTVar)
import Control.Monad (forM_)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as LB
import Data.Bytewise (Serial, decode, encode, putBE, runPut)
import Data.Bytewise.Json (parseMaybe)
import Data.Bytewise.Json qualified as A
import Data.Either (isLeft, rights)
import Data.Foldable (toList)
import Data.HashMap.Strict qualified as HashMap
import Data.HashSet qualified as HashSet
import Data.Maybe (fromMaybe)
import Data.Sequence qualified as Seq
import Data.Word (Word32, Word8)
import Haskoin
import Haskoin.Store.Common (childKey, deriveFunction)
import Haskoin.Store.Data
import Haskoin.Store.Web.Events
import Test.Hspec

-- | An address that nothing else here has.
address :: Word8 -> Address n
address n = PubKeyAddress (addressHash (B.replicate 33 n))

-- | A transaction that pays to addresses, told apart by a number.
paying :: Word32 -> [Address n] -> Seen n
paying n to =
  Seen {tx, addresses = HashSet.fromList to, size = 1000}
  where
    tx = Tx {version = 1, inputs = [], outputs = map out to, witness = [], locktime = LockTime n}
    out a = TxOut {value = Satoshi 1000, script = fromMaybe (error "No script") (addressToScriptBS a)}

-- | A key, and its address at a place on a chain.
key :: DeriveType -> XPubSpec
key deriv = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 7))), deriv}

keyAddress :: XPubSpec -> Word32 -> Word32 -> Address 'Btc
keyAddress x chain i =
  fromMaybe (error "No child, or no address") $
    childKey x.key chain >>= (`childKey` i) >>= deriveFunction btc x.deriv

-- | What Bitcoin Cash knows of a transaction made for Bitcoin: the same
-- outputs, and the addresses that it reads in their scripts, as 'seenOf'
-- does. A SegWit script has no address there.
onBch :: Seen 'Btc -> Seen 'Bch
onBch s =
  Seen
    { tx =
        Tx
          { version = s.tx.version,
            inputs = s.tx.inputs,
            outputs = s.tx.outputs,
            witness = s.tx.witness,
            locktime = s.tx.locktime
          },
      addresses = HashSet.fromList (rights (map (scriptToAddressBS . (.script)) s.tx.outputs)),
      size = s.size
    }

-- | A balance of a key's address that has been paid to.
used :: XPubSpec -> Word32 -> Word32 -> XPubBal 'Btc
used x chain i =
  XPubBal
    { path = [chain, i],
      balance =
        Balance
          { address = keyAddress x chain i,
            confirmed = Satoshi 1,
            unconfirmed = Satoshi 0,
            utxo = 1,
            txs = 1,
            received = Satoshi 1
          }
    }

-- | A command as the socket reads it ("Haskoin.Store.Web"): JSON text, with
-- the decoder of the client for the network of the store. 'Nothing' closes
-- the connection.
heard :: (KnownNetwork n) => Network n -> LB.ByteString -> Maybe (EventCommand n)
heard _ bytes = A.decode bytes >>= parseMaybe A.parseJSON

-- | A hash of this many bytes, each of them this one.
filled :: (Serial h) => Int -> Word8 -> h
filled size n = either error id (decode (B.replicate size n))

-- | The key of 'key' as the test networks write it, and as Bitcoin does.
tpub, xpub :: LB.ByteString
tpub =
  "tpubD6NzVbkrYhZ4Y529GvCkRKDNJ6AAF8VptYbpg3GSbqTkUQnNi3cYTzzDtjPqfcoZdii14nQRPLt4A9LCHGUUzL6RC3z1ZPUdP1yCaAwR3nZ"
xpub =
  "xpub661MyMwAqRbcGGqHpjDfDPszxy4WFjzmLv1XKVDJFvhrj87fdpmTKZKPehK497rKqpB6TCtYrF41TxqatQdF6te88TEhsrpPo4Nnp4hPeBz"

-- | A command about addresses as JSON text, and one about a key with its
-- type of address.
addressed :: LB.ByteString -> [LB.ByteString] -> LB.ByteString
addressed t as = "{\"type\":\"" <> t <> "\",\"addresses\":[" <> LB.intercalate "," (map quoted as) <> "]}"
  where
    quoted a = "\"" <> a <> "\""

keyed :: LB.ByteString -> LB.ByteString -> LB.ByteString -> LB.ByteString
keyed t k d = "{\"type\":\"" <> t <> "\",\"xpub\":\"" <> k <> "\",\"derive\":\"" <> d <> "\"}"

-- | The commands that name no address and no key read the same on every
-- network, and so do those that no network reads.
networkFree :: (KnownNetwork n) => Network n -> Expectation
networkFree net = do
  heard net "{\"type\":\"all\"}" `shouldBe` Just EventAll
  heard net "{\"type\":\"none\"}" `shouldBe` Just EventNone
  heard net "{\"type\":\"filterclear\"}" `shouldBe` Just EventFilterClear
  heard net "{\"type\":\"filteradd\",\"data\":\"00ff10\"}" `shouldBe` Just (EventFilterAdd (B.pack [0, 255, 16]))
  heard net "{\"type\":\"filterload\",\"filter\":\"0a0b0c\",\"functions\":5,\"tweak\":7,\"flags\":1}"
    `shouldBe` Just
      ( EventFilterLoad
          BloomFilter {array = Seq.fromList [10, 11, 12], functions = 5, tweak = 7, flags = BloomUpdateAll}
      )
  -- a type of command that there is not, and none at all
  heard net "{\"type\":\"subscribe\",\"addresses\":[]}" `shouldBe` Nothing
  heard net "{\"addresses\":[]}" `shouldBe` Nothing
  heard net "\"all\"" `shouldBe` Nothing
  -- a type of address that there is not
  heard net (keyed "watch" tpub "p2pkh") `shouldBe` Nothing
  -- a filter as no node takes it
  heard net "{\"type\":\"filteradd\",\"data\":\"xyz\"}" `shouldBe` Nothing
  heard net "{\"type\":\"filterload\",\"filter\":\"0a0b0c\",\"functions\":5,\"tweak\":7,\"flags\":3}"
    `shouldBe` Nothing
  heard net "{\"type\":\"filterload\",\"filter\":\"0a0b0c\",\"functions\":51,\"tweak\":7,\"flags\":1}"
    `shouldBe` Nothing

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
      let large :: Word32 -> Seen n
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
        unused :: XPubSpec -> IO [XPubBal n]
        unused _ = return []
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
          pay x i = Just (onBch (paying (500 + i) [keyAddress x 0 i]))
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
            PubKeyAddress h -> encode h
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
      command btc gap unused var (EventFilterAdd (encode (txHash two.tx))) `shouldReturn` Right ()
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
      let numbered n = PubKeyAddress (addressHash (runPut (putBE n)))
          many = map numbered [1 .. fromIntegral maxWatchAddresses :: Word32]
      command btc gap unused var (EventWatch many) `shouldReturn` Right ()
      command btc gap unused var (EventWatch [address 1]) `shouldReturn` Left "Too many addresses"
      -- a refused command changes nothing
      HashSet.size . (.plain) <$> readTVarIO var `shouldReturn` maxWatchAddresses

  -- The socket reads each message with the decoder of the client, for the
  -- network of the store ('heard'). These are the commands as a client
  -- writes them: the text of an address and of a key is that of the network.
  describe "commands as a client writes them" $ do
    let k = (key DeriveNormal).key
        one = "mfcGAzvis9JQAb6avB6WBGiGrgWzLxuGaC"
    it "reads the commands without addresses or keys, and refuses what is not a command" $ do
      networkFree btcRegTest
      networkFree bchRegTest
    it "reads the addresses and the keys of Bitcoin regtest" $ do
      let taproot = fromMaybe (error "No Taproot address") (witnessAddress 1 (B.replicate 32 4))
      heard
        btcRegTest
        ( addressed
            "watch"
            [ one,
              "2MsRqkB6xGbZ24uZvCSXikHM6MFLT9cMmMq",
              "bcrt1qqvpsxqcrqvpsxqcrqvpsxqcrqvpsxqcruj60yu",
              "bcrt1pqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszq8t4fdp"
            ]
        )
        `shouldBe` Just
          ( EventWatch
              [ PubKeyAddress (filled 20 1),
                ScriptAddress (filled 20 2),
                WitnessPubKeyAddress (filled 20 3),
                taproot
              ]
          )
      heard btcRegTest (addressed "unwatch" [one]) `shouldBe` Just (EventUnwatch [PubKeyAddress (filled 20 1)])
      forM_ [("legacy", DeriveNormal), ("compat", DeriveP2SH), ("segwit", DeriveP2WPKH), ("taproot", DeriveP2TR)] $
        \(name, deriv) -> do
          heard btcRegTest (keyed "watch" tpub name) `shouldBe` Just (EventWatchXPub XPubSpec {key = k, deriv})
          heard btcRegTest (keyed "unwatch" tpub name)
            `shouldBe` Just (EventUnwatchXPub XPubSpec {key = k, deriv})
    it "reads the addresses and the keys of Bitcoin Cash regtest" $ do
      let aware = fromMaybe (error "No token-aware address") (cashAddress 2 (B.replicate 20 6))
      -- CashAddr with its prefix and without, and the legacy form
      heard
        bchRegTest
        ( addressed
            "watch"
            [ "bchreg:qqqszqgpqyqszqgpqyqszqgpqyqszqgpqya267v9rm",
              "qqqszqgpqyqszqgpqyqszqgpqyqszqgpqya267v9rm",
              one,
              "bchreg:pqpqyqszqgpqyqszqgpqyqszqgpqyqszqg8zc96uhy",
              "bchreg:pvzs2pg9q5zs2pg9q5zs2pg9q5zs2pg9q5zs2pg9q5zs2pg9q5zs28ta9qnvy",
              "bchreg:zqrqvpsxqcrqvpsxqcrqvpsxqcrqvpsxqcc7480hdh"
            ]
        )
        `shouldBe` Just
          ( EventWatch
              [ PubKeyAddress (filled 20 1),
                PubKeyAddress (filled 20 1),
                PubKeyAddress (filled 20 1),
                ScriptAddress (filled 20 2),
                Script32Address (filled 32 5),
                aware
              ]
          )
      heard bchRegTest (addressed "unwatch" ["bchreg:pqpqyqszqgpqyqszqgpqyqszqgpqyqszqg8zc96uhy"])
        `shouldBe` Just (EventUnwatch [ScriptAddress (filled 20 2)])
      -- the type of address is read as it is written: 'command' makes
      -- the types of a key one on Bitcoin Cash
      heard bchRegTest (keyed "watch" tpub "segwit")
        `shouldBe` Just (EventWatchXPub XPubSpec {key = k, deriv = DeriveP2WPKH})
      heard bchRegTest (keyed "unwatch" tpub "legacy")
        `shouldBe` Just (EventUnwatchXPub XPubSpec {key = k, deriv = DeriveNormal})
    it "refuses an address or a key of another network, with the whole command" $ do
      -- of Bitcoin, in its legacy and in its SegWit form, and of Bitcoin Cash
      heard btcRegTest (addressed "watch" ["16Jswqk47s9PUcyCc88MMVwzgvHPvtEpf"]) `shouldBe` Nothing
      heard btcRegTest (addressed "watch" [one, "bc1qqvpsxqcrqvpsxqcrqvpsxqcrqvpsxqcr5ac3gx"]) `shouldBe` Nothing
      heard btcRegTest (addressed "unwatch" ["bchreg:qqqszqgpqyqszqgpqyqszqgpqyqszqgpqya267v9rm"])
        `shouldBe` Nothing
      heard btcRegTest (keyed "watch" xpub "legacy") `shouldBe` Nothing
      -- a SegWit address has no place on Bitcoin Cash, and the CashAddr of
      -- Bitcoin Cash is not that of its regtest
      heard bchRegTest (addressed "watch" [one, "bcrt1qqvpsxqcrqvpsxqcrqvpsxqcrqvpsxqcruj60yu"]) `shouldBe` Nothing
      heard bchRegTest (addressed "watch" ["bitcoincash:qqqszqgpqyqszqgpqyqszqgpqyqszqgpqyrygcdp8p"])
        `shouldBe` Nothing
      heard bchRegTest (addressed "watch" ["16Jswqk47s9PUcyCc88MMVwzgvHPvtEpf"]) `shouldBe` Nothing
      heard bchRegTest (keyed "unwatch" xpub "legacy") `shouldBe` Nothing
