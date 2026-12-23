-- | Tests of the histories of addresses
-- ("Haskoin.Store.Database.Types"): the codec of a row, and the rows that
-- the import of blocks writes, in spans of 8 numbers, so that a few blocks
-- cross spans: a number at the edge of a span, a block
-- that crosses one, a block of Bitcoin Cash whose child stands before its
-- parent, and a coinbase that is in the chain already.
module Haskoin.Store.Database.HistorySpec (spec) where

import Conduit (runConduit, sinkList, (.|))
import Control.Monad (forM_, replicateM_)
import Data.Bits (shiftL)
import Data.ByteString qualified as B
import Data.List (nub, sort)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin
  ( Address,
    Block (..),
    KnownNetwork,
    LockTime (..),
    Net (..),
    Network,
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    bchRegTest,
    btcRegTest,
    finalSequence,
    headerHash,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.Data (BlockData (..), BlockRef (..))
import Haskoin.Store.Database.Chain qualified as C
import Haskoin.Store.Database.Query qualified as Q
import Haskoin.Store.Database.Reader (DatabaseReader (..), withChain)
import Haskoin.Store.Database.Types
  ( Entry (..),
    decodeEntries,
    encodeEntries,
    entryOf,
    newerBytes,
    newestEntries,
    rowNumbers,
  )
import Haskoin.Store.Histories (importWritten, mine, openLayered, startChain)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.TestBlocks (coinbaseTx, nextBlock, script)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

spec :: Spec
spec = describe "the histories of addresses" $ do
  prop "read back the entries of a row, in spans of any width" $
    forAll (choose (3, 16)) $ \bits ->
      forAll (entriesOf bits) $ \(sp, es) ->
        decodeEntries bits sp (encodeEntries bits es) === Right es
  prop "read the newest entries of a row without the rest of it" $
    forAll (choose (3, 16)) $ \bits ->
      forAll (entriesOf bits `suchThat` (not . null . snd)) $ \(sp, es) ->
        -- a row cut after its first entry still gives that entry
        let cut = B.take (B.length (encodeEntries bits (take 1 es)) + 1) (encodeEntries bits es)
         in take 1 (newestEntries bits sp cut) === map Right (take 1 es)
  prop "read the numbers of a row alone, as its entries give them" $
    forAll (choose (3, 16)) $ \bits ->
      forAll (entriesOf bits) $ \(sp, es) ->
        rowNumbers bits sp (encodeEntries bits es) === Right (VU.fromList (map (.number) es))
  it "refuse the numbers of a row out of order, or twice the same" $
    forM_ [2, 1] $ \n ->
      rowNumbers 3 0 (encodeEntries 3 [Entry 1 1 0 0] <> encodeEntries 3 [Entry n 1 0 0])
        `shouldBe` Left "entries of a history out of order"
  it "refuse the numbers of a row outside its span, whether or not they are in order" $
    forM_ [[9, 1], [1, 9], [9, 12]] $ \ns ->
      rowNumbers 3 0 (B.concat [encodeEntries 4 [Entry n 1 0 0] | n <- ns])
        `shouldBe` Left "entry of a history: low bits outside a span of 3 bits"
  it "read back amounts and fees of every length, none to eight bytes" $
    forM_ [0 .. 8 :: Int] $ \len -> do
      let n = if len == 0 then 0 else 1 `shiftL` (8 * len - 1) + 0x0102030405060708 `mod` (1 `shiftL` (8 * len - 1))
          es = [entryOf 7 n 0 0, entryOf 6 0 n n, entryOf 5 n 1 n]
      decodeEntries 3 0 (encodeEntries 3 es) `shouldBe` Right es
  prop "take the entries at or after a number off the front of a row, as a filter does" $
    forAll (choose (3, 16)) $ \bits ->
      forAll (entriesOf bits) $ \(sp, es) ->
        let base = fromIntegral sp `shiftL` bits :: Word64
            row = encodeEntries bits es
         in forAll (oneof [choose (base, base + 1 `shiftL` bits), pure 0, pure maxBound]) $ \n ->
              fmap (`B.drop` row) (newerBytes bits sp n row)
                === Right (encodeEntries bits (filter (\e -> e.number < n) es))
  it "refuse to cut a row cut short" $
    newerBytes 3 0 0 (B.take 4 (encodeEntries 3 [Entry 2 1000 0 0])) `shouldSatisfy` either (const True) (const False)
  it "refuse a row whose entries are out of order" $
    decodeEntries 3 0 (encodeEntries 3 [Entry 1 1 0 0] <> encodeEntries 3 [Entry 2 1 0 0])
      `shouldSatisfy` either (const True) (const False)
  it "refuse a row cut short, or with an entry of a number outside the span" $ do
    decodeEntries 3 0 (B.take 4 (encodeEntries 3 [Entry 2 1000 0 0])) `shouldSatisfy` either (const True) (const False)
    decodeEntries 3 0 (encodeEntries 4 [Entry 9 1 0 0]) `shouldSatisfy` either (const True) (const False)

  describe "as the import of blocks writes them" $ do
    it "have a number at the edge of a span, and a block that crosses a span" $
      withDB btcRegTest $ \db -> do
        startChain db
        -- numbers 1 to 6: the coinbases of six blocks
        replicateM_ 6 (mine db [])
        -- the block of numbers 7 to 9: its coinbase, at the end of the
        -- first span, then two in the second
        top <- mine db [payment, child]
        Q.getBlockHead db top >>= (`shouldBe` Just 7) . fmap (.first)
        Q.getHistoryRow db miner 0 `shouldReturn` [Entry n 5000000000 0 0 | n <- [7, 6 .. 1]]
        Q.getHistoryRow db miner 1 `shouldReturn` [Entry 8 (5000000000 - 2000) 5000000000 1000]
        Q.getHistoryRow db payee 0 `shouldReturn` []
        Q.getHistoryRow db payee 1 `shouldReturn` [Entry 9 500 1000 500, Entry 8 1000 0 0]
        -- the places of the numbers, newest first, from the top or from a place
        refs db payee Nothing `shouldReturn` [BlockRef 7 2, BlockRef 7 1]
        refs db payee (Just (BlockRef 7 1)) `shouldReturn` [BlockRef 7 1]
        refs db miner (Just (BlockRef 6 0)) `shouldReturn` [BlockRef h 0 | h <- [6, 5 .. 1]]
        withChain db (`C.startNumber` BlockRef 7 1) `shouldReturn` Just 8
        withChain db (`C.startNumber` BlockRef 8 0) `shouldReturn` Nothing
        Q.getTxHeads db 2 [miner, payee] `shouldReturn` [[BlockRef 7 1, BlockRef 7 0], [BlockRef 7 2, BlockRef 7 1]]
    it "keep the order of numbers in a block of Bitcoin Cash whose child stands before its parent" $
      withDB bchRegTest $ \db -> do
        startChain db
        _ <- mine db []
        -- numbers 2 to 4: the coinbase, the child, then its parent
        _ <- mine db [child, payment]
        Q.getHistoryRow db payee 0 `shouldReturn` [Entry 4 1000 0 0, Entry 3 500 1000 500]
        refs db payee Nothing `shouldReturn` [BlockRef 2 2, BlockRef 2 1]
    -- A step adds the later coinbase of an id as a transaction like any
    -- other ("Haskoin.Store.Database.Step"), so the row keeps the entry of
    -- the earlier one: two blocks have a transaction of that id. That is
    -- right for a chain that a node accepts: it takes an id again only when
    -- the outputs of the earlier transaction are all spent (BIP 30). The
    -- two exceptions, of 2010 on Bitcoin, pay to a public key, which has no
    -- address and so no row.
    it "give a coinbase that is in the chain already an entry of its new number, and keep that of the old one" $
      withDB btcRegTest $ \db -> do
        startChain db
        -- numbers 1 to 9, the first the coinbase that comes again
        replicateM_ 9 (mine db [])
        best <- Q.getBestBlock db >>= maybe (fail "no best block") return
        parent <- Q.getBlock db best >>= maybe (fail "no data for the best block") return
        let (Block header _, node) = nextBlock parent.height parent.header []
            twice = Block header [coinbaseTx 1]
        importWritten db.net db twice node >>= either (fail . show) return
        Q.getBlockHead db (headerHash header) >>= (`shouldBe` Just 10) . fmap (.first)
        Q.getTxRef db (txHash (coinbaseTx 1)) `shouldReturn` Just (BlockRef 10 0)
        Q.getHistoryRow db miner 0 `shouldReturn` [Entry n 5000000000 0 0 | n <- [7, 6 .. 1]]
        Q.getHistoryRow db miner 1 `shouldReturn` [Entry n 5000000000 0 0 | n <- [10, 9, 8]]
        refs db miner Nothing `shouldReturn` [BlockRef h 0 | h <- [10, 9 .. 1]]
        -- both places name the one id, and a read by id gives the later
        Q.getTxIdsAt db [BlockRef 10 0, BlockRef 1 0] `shouldReturn` replicate 2 (txHash (coinbaseTx 1))
  where
    miner :: Address 'BtcRegTest
    miner = either error id (scriptToAddressBS script)
    payee :: (KnownNetwork n) => Address n
    payee = either error id (scriptToAddressBS payeeScript)
    payeeScript = "\x76\xa9\x14" <> B.replicate 20 0x22 <> "\x88\xac"
    -- spends the coinbase of the block at height 1, paying 1000 to the
    -- payee and the change back
    payment :: Tx n
    payment =
      Tx
        1
        [TxIn (OutPoint (txHash (coinbaseTx 1)) 0) "" finalSequence]
        [TxOut (Satoshi 1000) payeeScript, TxOut (Satoshi (5000000000 - 2000)) script]
        []
        (LockTime 0)
    -- spends what the payment paid to the payee, paying it 500
    child :: Tx n
    child =
      Tx 1 [TxIn (OutPoint (txHash payment) 0) "" finalSequence] [TxOut (Satoshi 500) payeeScript] [] (LockTime 0)

-- | The places of the history of an address, newest first, from a
-- place or from the top.
refs :: (KnownNetwork n) => DatabaseReader n -> Address n -> Maybe BlockRef -> IO [BlockRef]
refs db a start =
  withChain db $ \c ->
    C.withPlaces c $ \places ->
      map fst <$> runConduit (C.chainTxsC c places start a .| sinkList)

-- | A span and the entries of a row of it, newest first, in spans of so
-- many bits: any of its numbers, with any amounts.
entriesOf :: Int -> Gen (Word32, [Entry])
entriesOf bits = do
  sp <- choose (0, 0xffffff)
  lows <- reverse . nub . sort <$> listOf (choose (0, 1 `shiftL` bits - 1 :: Word64))
  es <- mapM (\l -> entryOf (fromIntegral sp `shiftL` bits + l) <$> amount <*> amount <*> amount) lows
  return (sp, es)
  where
    amount = oneof [arbitrary, pure 0, pure maxBound, choose (0, 0xffff)]

-- | A new database with spans of 8 numbers.
withDB :: Network n -> (DatabaseReader n -> IO a) -> IO a
withDB net action =
  withSystemTempDirectory "haskoin-store-history-" $ \dir ->
    openLayered net dir $ \db -> action db {spanBits = 3}
