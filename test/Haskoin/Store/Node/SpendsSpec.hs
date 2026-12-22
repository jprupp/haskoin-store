-- | The coins that a block spends, as the store's database knows them as
-- of the block's parent ("Haskoin.Store.Node.Spends"), through a
-- reorganisation: the outputs of the branch left are not found, those that
-- the stale block spent are, and so are those that the block itself spent
-- once the store took it in.
module Haskoin.Store.Node.SpendsSpec (spec) where

import Data.ByteString qualified as B
import Haskoin
  ( BlockHash (..),
    Hash256,
    LockTime (..),
    OutPoint (..),
    Satoshi (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
    btcRegTest,
    finalSequence,
    sha256,
    txHash,
  )
import Haskoin.Store.Data (BlockData (..))
import Haskoin.Store.Database.Rocks.Query qualified as Q
import Haskoin.Store.Histories (mine, openLayered, revert, startChain)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Node.Spends (storeSpends)
import Haskoin.Store.Node.Watch (Coin (..), Spent (..))
import Haskoin.Store.TestBlocks (script)
import Test.Hspec

spec :: Spec
spec = describe "storeSpends" $
  it "gives the coins of the parent's chain, through a reorganisation between two blocks of the parent" $
    withSystemTempDirectory "haskoin-store-spends-" $ \dir ->
      openLayered btcRegTest dir $ \db -> do
        startChain db
        let coinbaseOf b =
              Q.getBlock db b >>= \case
                Just bd | h : _ <- bd.txs -> pure h
                _ -> fail "no coinbase"
        first <- mine db []
        coinbase <- coinbaseOf first
        let spend op value = Tx 1 [TxIn op "" finalSequence] [TxOut (Satoshi value) script] [] (LockTime 0)
            funding =
              Tx
                1
                [TxIn (OutPoint coinbase 0) "" finalSequence]
                [TxOut (Satoshi 1000) script, TxOut (Satoshi 2000) script]
                []
                (LockTime 0)
            one = OutPoint (txHash funding) 0
            two = OutPoint (txHash funding) 1
            staleTx = spend one 900
            ownTx = spend two 1900
            madeStale = OutPoint (txHash staleTx) 0
            madeOwn = OutPoint (txHash ownTx) 0
            -- an unspent coin, with where it was made; a spent one, as the
            -- transaction that spent it kept it
            coin value height = Just Coin {output = TxOut (Satoshi value) script, made = Just (height, False)}
            spent value = Just Coin {output = TxOut (Satoshi value) script, made = Nothing}
            asked parent ops = fmap (.coins) <$> storeSpends db parent ops
            heightOf parent = fmap (.height) <$> storeSpends db parent []
        parent <- mine db [funding]
        stale <- mine db [staleTx]
        -- the follower takes the stale block back before it looks for the
        -- block of the new branch: its parent is the best block
        revert db
        asked parent [one, two, madeStale] `shouldReturn` Just [coin 1000 2, coin 2000 2, Nothing]
        _ <- mine db [ownTx]
        -- at a start of the store, the block is in the store's chain: the
        -- output that it spent is found in its transaction, the one that
        -- the stale block made is gone, and the one that it made itself is
        -- above the parent
        asked parent [one, two, madeStale, madeOwn] `shouldReturn` Just [coin 1000 2, spent 2000, Nothing, Nothing]
        -- a coin that a coinbase made, which the next block spent, and
        -- which a block two above does not see
        asked first [OutPoint coinbase 0] `shouldReturn` Just [spent 5000000000]
        asked parent [OutPoint coinbase 0] `shouldReturn` Just [Nothing]
        -- an unspent coin that a coinbase made
        reward <- coinbaseOf parent
        asked parent [OutPoint reward 0]
          `shouldReturn` Just [Just Coin {output = TxOut (Satoshi 5000000000) script, made = Just (2, True)}]
        heightOf parent `shouldReturn` Just 2
        -- a block that is not on the chain, and one that the store does
        -- not have, have no coins
        heightOf stale `shouldReturn` Nothing
        heightOf (BlockHash (sha256 (B.pack [1]) :: Hash256)) `shouldReturn` Nothing
