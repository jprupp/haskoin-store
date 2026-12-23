-- | What a chain says, worked out plainly from its blocks alone: the
-- expected answers of the tests of the sediment folder. The blocks of a
-- step ("Haskoin.Store.Database.StepSpec") and the reads of a view
-- ("Haskoin.Store.Database.ChainSpec") are compared with it.
--
-- Nothing here is worked out block by block, as the import does it: every
-- transaction and every output of the whole chain is in a list, an output
-- knows the input that spends it, and a balance, a history or the tokens of
-- an address are sums over those lists. Only the scripts are read with the
-- functions of the store.
module Haskoin.Store.Database.PlainChain
  ( PlainChain (..),
    PlainBlock (..),
    PlainTx (..),
    PlainOutput (..),
    withPlainChain,
    chainFrom,
    expectedSubsidies,
    placeParts,

    -- * Addresses
    histories,
    balances,
    coinsOf,

    -- * Tokens
    tokenBalances,
    categories,
    categoryTxs,
    categoryCoins,
  )
where

import Control.Exception (bracket, throwIO)
import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.List (sort, sortOn, zip4)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust, isNothing, listToMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as S
import Data.Word (Word32, Word64)
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
    BlockHeader (..),
    KnownNetwork,
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxIn (..),
    TxOut (..),
    buildMerkleRoot,
    eitherToMaybe,
    genesisBlock,
    headerHash,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockFiles (BlockReader, closeBlockReader, openNodeReader, readUndoData)
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Data (BlockRef (..), scriptTokens)
import Haskoin.Store.Database.Types (BalVal (..), BlockFileVal (..), Entry (..), TokBalVal (..))
import Haskoin.Store.Integration.BlockWriter (maxBlockFileSize, newChainWriter, writeChainBlock)
import Haskoin.Store.Integration.Temp (withSystemTempDirectory)
import Haskoin.Store.Integration.Work (mineHeader)
import System.FilePath ((</>))

-- | A chain from the genesis block: its blocks, its transactions and its
-- outputs, each in the order of the chain.
data PlainChain n = PlainChain
  { blocks :: [PlainBlock n],
    txs :: [PlainTx n],
    outputs :: [PlainOutput n]
  }

-- | A block, where the node's files have it, and its undo record.
data PlainBlock n = PlainBlock
  { hash :: BlockHash,
    head :: BlockHead,
    block :: Block n,
    node :: BlockNode,
    places :: BlockFileVal,
    undo :: Maybe ByteString,
    -- | the outputs of the blocks before it
    firstOutput :: Word64
  }

-- | A transaction, with its number: how many come before it in the chain.
data PlainTx n = PlainTx
  { number :: Word64,
    place :: BlockRef,
    txid :: TxHash,
    tx :: Tx n,
    -- | the time of its block
    time :: Word64,
    -- | the outputs that it spends; none for a coinbase
    spends :: [PlainOutput n],
    fee :: Word64
  }

-- | An output, with its number: how many come before it in the chain.
data PlainOutput n = PlainOutput
  { number :: Word64,
    point :: OutPoint,
    -- | the number and the place of its transaction
    maker :: Word64,
    made :: BlockRef,
    value :: Word64,
    script :: ByteString,
    address :: Maybe (Address n),
    tokens :: Maybe TokenData,
    -- | the number of the transaction that spends it, and the input
    spender :: Maybe (Word64, Word32)
  }

-- | Blocks of these transactions on a block, each so many seconds after the
-- one before it.
chainFrom :: Word32 -> BlockNode -> [[Tx n]] -> [(Block n, BlockNode)]
chainFrom _ _ [] = []
chainFrom apart parent (txs : more) = (Block header txs, node) : chainFrom apart node more
  where
    merkle = either error id (buildMerkleRoot (map txHash txs))
    header =
      mineHeader
        (BlockHeader 0x20000000 (headerHash parent.header) merkle (parent.header.timestamp + apart) parent.header.bits)
    node = BlockNode {header, height = parent.height + 1, work = parent.work + headerWork header}

-- | Write a chain of the regression test network to the block files of a
-- made-up node, the genesis block and then the blocks given, and run an
-- action with the reader of the files and with what the chain says.
withPlainChain ::
  forall n a.
  (KnownNetwork n) =>
  Network n ->
  [(Block n, BlockNode)] ->
  (BlockReader n -> PlainChain n -> IO a) ->
  IO a
withPlainChain net later action =
  withSystemTempDirectory "haskoin-store-plain-" $ \dir -> do
    let folder = dir </> "blocks"
    writer <- newChainWriter net folder maxBlockFileSize
    written <- forM ((genesisBlock @n, genesisNode net) : later) $ \(block, node) ->
      (block,node,) <$> writeChainBlock writer node.height block
    bracket (openNodeReader net folder >>= either throwIO return) closeBlockReader $ \reader -> do
      found <- forM written $ \(block, node, places) -> do
        undo <- forM places.undo $ \at -> readUndoData reader at block.header.prev >>= either fail return
        return (block, node, places, undo)
      action reader (plainChain net found)

-- | What a chain says, from its blocks.
plainChain ::
  forall n.
  (KnownNetwork n) =>
  Network n ->
  [(Block n, BlockNode, BlockFileVal, Maybe ByteString)] ->
  PlainChain n
plainChain net given = PlainChain {blocks, txs, outputs}
  where
    numbered =
      zip
        [0 ..]
        [ (BlockRef node.height position, block, tx)
        | (block, node, _, _) <- given,
          (position, tx) <- zip [0 ..] block.txs
        ]
    coinbase place = snd (placeParts place) == 0
    spenders =
      M.fromList
        [ (i.outpoint, (number, index))
        | (number, (place, _, tx)) <- numbered,
          not (coinbase place),
          (index, i) <- zip [0 ..] tx.inputs
        ]
    outputs =
      [ PlainOutput
          { number,
            point,
            maker,
            made,
            value = o.value.get,
            script = o.script,
            address = eitherToMaybe (scriptToAddressBS o.script),
            tokens = scriptTokens net o.script,
            spender = M.lookup point spenders
          }
      | (number, (maker, made, point, o)) <-
          zip
            [0 ..]
            [ (maker, made, OutPoint (txHash tx) index, o)
            | (maker, (made, _, tx)) <- numbered,
              (index, o) <- zip [0 ..] tx.outputs
            ]
      ]
    byPoint = M.fromList [(o.point, o) | o <- outputs]
    txs =
      [ PlainTx
          { number,
            place,
            txid = txHash tx,
            tx,
            time = fromIntegral block.header.timestamp,
            spends,
            fee = sum (map (.value) spends) - (if null spends then 0 else paidBy tx)
          }
      | (number, (place, block, tx)) <- numbered,
        let spends = if coinbase place then [] else [byPoint M.! i.outpoint | i <- tx.inputs]
      ]
    paidBy tx = sum [o.value.get | o <- tx.outputs]
    blocks =
      [ PlainBlock
          { hash = headerHash block.header,
            head = headOf block node first subsidy,
            block,
            node,
            places,
            undo,
            firstOutput
          }
      | ((block, node, places, undo), subsidy, first, firstOutput) <-
          zip4
            given
            (expectedSubsidies net [block.header.timestamp | (block, _, _, _) <- given])
            (scanl (+) 0 [fromIntegral (length block.txs) | (block, _, _, _) <- given])
            (scanl (+) 0 [fromIntegral (sum (map (length . (.outputs)) block.txs)) | (block, _, _, _) <- given])
      ]
    headOf block node first subsidy =
      BlockHead
        { height = node.height,
          main = True,
          work = node.work,
          header = block.header,
          size = bytes block,
          weight = if net.segWit then bytes block + 3 * bytes (withoutWitnesses block) else 0,
          count = length block.txs,
          first,
          slot = first,
          outputs = sum (map paidBy (drop 1 block.txs)),
          fee = sum [t.fee | t <- txs, fst (placeParts t.place) == node.height],
          subsidy
        }
    bytes :: Block n -> Word32
    bytes = fromIntegral . B.length . encode
    withoutWitnesses block = Block block.header [Tx t.version t.inputs t.outputs [] t.locktime | t <- block.txs]

-- | The height and the position of a place in the chain.
placeParts :: BlockRef -> (Word32, Word32)
placeParts = \case
  BlockRef {height, position} -> (height, position)
  MemRef {} -> error "a place of the pool in a chain"

-- | The subsidy of each block of a chain of regtest, from the times of its
-- blocks, stated without the functions of haskoin-core: 50 coins up to the
-- first block whose median time past (of the eleven blocks up to it) is at
-- or after the switch of the network, that one included, and 5 coins, a
-- tenth, after it. A chain of the tests is shorter than the 150 blocks of a
-- halving of regtest.
expectedSubsidies :: Network n -> [Word32] -> [Word64]
expectedSubsidies net times
  | length times > 150 = error "a chain longer than a halving of regtest"
  | otherwise = [if maybe False (h >) switched then 500000000 else 5000000000 | h <- [0 .. length times - 1]]
  where
    mtp h =
      let window = take (min h 10 + 1) (drop (h - min h 10) times)
       in sort window !! (length window `div` 2)
    switched = case net.fasterBlocksTime of
      Nothing -> Nothing
      Just time -> listToMaybe [h | h <- [0 .. length times - 1], mtp h >= time]

-------------------------------------------------------------------------------
-- Addresses
-------------------------------------------------------------------------------

-- | The history of each address, newest first: what each transaction pays
-- it and spends of it, with the fee if it spends any.
histories :: (KnownNetwork n) => PlainChain n -> Map (Address n) [Entry]
histories c =
  M.fromListWith
    (flip (<>))
    [ (a, [Entry {number = t.number, paid, spent, fee = if spent > 0 then t.fee else 0}])
    | t <- reverse c.txs,
      (a, (paid, spent)) <- M.toList (amounts t)
    ]
  where
    amounts t =
      M.fromListWith
        (\(p, s) (p', s') -> (p + p', s + s'))
        ( [(a, (o.value.get, 0)) | o <- t.tx.outputs, Right a <- [scriptToAddressBS o.script]]
            <> [(a, (0, o.value)) | o <- t.spends, Just a <- [o.address]]
        )

-- | The balance of each address of the chain.
balances :: (KnownNetwork n) => PlainChain n -> Map (Address n) BalVal
balances c = M.mapWithKey balance (histories c)
  where
    unspent = coinsOf c
    balance a entries =
      BalVal
        { confirmed = sum (map (.value) coins),
          unconfirmed = 0,
          utxo = fromIntegral (length coins),
          txs = fromIntegral (length entries),
          received = sum (map (.paid) entries)
        }
      where
        coins = M.findWithDefault [] a unspent

-- | The outputs of each address that no transaction spends, in the order of
-- the store.
coinsOf :: PlainChain n -> Map (Address n) [PlainOutput n]
coinsOf c = storeOrder <$> M.fromListWith (<>) [(a, [o]) | o <- c.outputs, isNothing o.spender, Just a <- [o.address]]

-- | The newest transaction first, and the outputs of one by the bytes of
-- their index, the least significant first: output 256 before output 1.
storeOrder :: [PlainOutput n] -> [PlainOutput n]
storeOrder = sortOn (\o -> (Down o.maker, encode o.point))

-------------------------------------------------------------------------------
-- Tokens
-------------------------------------------------------------------------------

-- | What each address has of each category that it ever held.
tokenBalances :: PlainChain n -> Map (Address n, TxHash) TokBalVal
tokenBalances c =
  balance
    <$> M.fromListWith (<>) [((a, t.category), [(o, t)]) | o <- c.outputs, Just a <- [o.address], Just t <- [o.tokens]]
  where
    balance held =
      TokBalVal
        { amount = sum [t.amount.get | (_, t) <- unspent],
          nfts = fromIntegral (length [() | (_, t) <- unspent, isJust t.nft]),
          outputs = fromIntegral (length unspent),
          count =
            fromIntegral (S.size (S.fromList (concat [o.maker : [n | Just (n, _) <- [o.spender]] | (o, _) <- held]))),
          -- what it received stops at the most that the field holds
          received = fromInteger (min (2 ^ (64 :: Int) - 1) (sum [toInteger t.amount.get | (_, t) <- held]))
        }
      where
        unspent = [h | h@(o, _) <- held, isNothing o.spender]

-- | The categories of the chain.
categories :: PlainChain n -> [TxHash]
categories c = S.toList (S.fromList [t.category | o <- c.outputs, Just t <- [o.tokens]])

-- | The transactions that make or spend tokens of a category, newest first.
categoryTxs :: PlainChain n -> TxHash -> [PlainTx n]
categoryTxs c category = reverse [t | t <- c.txs, S.member t.number numbers]
  where
    numbers =
      S.fromList
        ( concat
            [o.maker : [n | Just (n, _) <- [o.spender]] | o <- c.outputs, Just t <- [o.tokens], t.category == category]
        )

-- | The outputs with tokens of a category that no transaction spends, in the
-- order of the store.
categoryCoins :: PlainChain n -> TxHash -> [PlainOutput n]
categoryCoins c category =
  storeOrder [o | o <- c.outputs, isNothing o.spender, Just t <- [o.tokens], t.category == category]
