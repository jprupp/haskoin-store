{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The transactions that a later transaction with the same id
-- replaced: the rule on ids that are made up, since no node makes two
-- transactions with one id any more, and the transactions of the
-- regtest chain as they are read again from the node's files.
module Haskoin.Store.Settled.Build.ReplacedSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Functor.Identity (Identity (..))
import Data.Map.Strict qualified as Map
import Data.Word (Word32)
import Haskoin.Store.Settled.Build.Replaced
import Haskoin.Store.Settled.Build.Runs (inOrder, spent)
import Haskoin.Store.Settled.Build.ScanFiles (ScanFolders (..))
import Haskoin.Store.Settled.Build.SpendersFiles (blocksFile)
import Haskoin.Store.Settled.Files.Blocks (Blocks, blocksTable)
import Haskoin.Store.Settled.Hex (txHash)
import Haskoin.Store.Settled.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Store.Settled.RegtestData
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (TxHash)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "replacedAmong" $ do
    it "gives the earlier of two transactions with one id" $
      replacedAmong [(3, idA), (9, idA)] `shouldBe` [3]
    it "gives none for two transactions whose ids differ" $
      replacedAmong [(3, idA), (9, idB)] `shouldBe` []
    it "gives all but the last of three transactions with one id" $
      replacedAmong [(1, idA), (5, idA), (8, idA)] `shouldBe` [1, 5]
    it "gives the earlier one of each id, whatever the order of the list" $
      replacedAmong [(9, idA), (4, idB), (3, idA), (2, idB)] `shouldBe` [2, 3]
    it "gives none for one transaction" $
      replacedAmong [(3, idA)] `shouldBe` []

  describe "replacedTxs" $ do
    it "reads the id of each transaction of each group, and gives the replaced ones of all the groups, rising" $
      -- 3 and 9 have one id. 4 and 7 share a start only. 1, 2 and 6
      -- have another id.
      runIdentity (replacedTxs idOf [[3, 9], [4, 7], [1, 2, 6]]) `shouldBe` Right [1, 2, 3]
    it "gives none when there is no group" $
      runIdentity (replacedTxs idOf []) `shouldBe` Right []
    it "ends with the error of the first id that cannot be read" $
      runIdentity (replacedTxs idOf [[3, 9], [4, 50]]) `shouldBe` Left "no transaction 50"

  describe "nodeTx, on the regtest chain" $ do
    it "reads the coinbase of the first block: its id, output 0, and 1 output" $
      withTable $ \_ blocks -> do
        folder <- openBlocksFolder btcRegTest blocksFolder
        nodeTx folder blocks 0 `shouldReturn` Right (ChainTx (txHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b") 0 1)
    it "reads each of the 530 transactions of chain.json: its id, the count of the outputs before it, and the count of its outputs" $
      withTable $ \_ blocks -> do
        folder <- openBlocksFolder btcRegTest blocksFolder
        txs <- concatMap (.transactions) <$> loadChain
        let firsts = scanl (+) 0 (map (length . (.outputs)) txs)
        found <- mapM (nodeTx folder blocks) [0 .. 529]
        found `shouldBe` [Right (ChainTx (txHash tx.txid) (fromIntegral first) (length tx.outputs)) | (tx, first) <- zip txs firsts]
    it "has no transaction 530" $
      withTable $ \_ blocks -> do
        folder <- openBlocksFolder btcRegTest blocksFolder
        nodeTx folder blocks 530 >>= (`shouldSatisfy` isLeft)
    it "refuses a block file whose bytes at the place of the block are those of another header" $
      withTable $ \_ blocks ->
        withFolderOf regtestFiles $ \copy -> do
          -- The first block starts at byte 8 of the first file, after
          -- the 8 bytes of its frame: byte 12 is in its header
          changeByte (copy </> "blk00000.dat") 12
          folder <- openBlocksFolder btcRegTest copy
          nodeTx folder blocks 0 `shouldReturn` Left "the node's file holds another block at the place of its block"
  where
    idA = txHash "70bb11d65fec669cc21aa0a1e78a2723055035787c4276e66bae411c15048fee"
    idB = txHash "5b3b270bed0ae35a0b88e50e2c309eba48bd9326f4b0bc0998d71be1ef6dd4eb"
    idC = txHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"
    ids :: Map.Map Word32 TxHash
    ids = Map.fromList [(3, idA), (9, idA), (4, idB), (7, idC), (1, idC), (2, idC), (6, idC)]
    idOf :: Word32 -> Identity (Either String TxHash)
    idOf number = Identity (maybe (Left ("no transaction " <> show number)) Right (Map.lookup number ids))

-- | The table of blocks that steps 2 and 3 leave for the regtest chain,
-- with the temporary folder of the two steps.
withTable :: (FilePath -> Blocks -> IO a) -> IO a
withTable action =
  spent inOrder 1 1000000000 $ \folders _ -> do
    bytes <- BS.readFile (blocksFile folders)
    blocks <- either fail pure (blocksTable 241 bytes)
    action folders.build blocks
