-- |
-- Module      : Haskoin.Store.Database.Step
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- What the import of one block adds to the folder of flat files: a step of
-- the library ("Sediment.Schema"), made of the records of the tables of
-- "Haskoin.Store.Database.Schema", in the formats of
-- "Haskoin.Store.Database.Records".
--
-- 'blockStep' reads and writes nothing: it is in 'IO' only to make the
-- records on all cores. It is given what the import has of a block: the
-- block worked out once, a t'PreparedBlock'; its node; its places in the
-- node's files and its undo record; the numbers of the chain before it;
-- and, for each output that the block spends from an earlier block, where
-- that output is, a t'Source'. That is the one read that an import makes,
-- and the caller makes it: a t'StepInput' holds it. Everything else comes
-- from the block and its undo record: the amount, script and address of
-- each spent output are in the undo record, so no unspent output is ever
-- read.
--
-- = What a step holds
--
-- * @blocks@: one record. @txs@: one record per transaction, in the
--   order of the block.
-- * @txids@: one entry per transaction, its id and its number.
-- * @spenders@: grows by the outputs of the block; one fill per input,
--   at the output number of what it spends; its bound is the count of
--   transactions after the block.
-- * @addresses@: per address touched, the change of its balance; per
--   address and span, the entries of the block's transactions, newest
--   first, as one row record.
-- * @coins@: an unspent output of each output with an address, and an
--   empty record (a deletion) for each output with an address that the
--   block spends from an earlier block.
-- * @tokens@, on Bitcoin Cash: the token balances and holders that
--   change, the transactions of each category, and the unspent outputs
--   of each category, made and spent.
--
-- Each key comes once in a step: what the block does to it is worked out
-- here, with the same sums as the combines of the runs. An output that the
-- block makes and spends has no @coins@ record at all: its key never was
-- in the folder. Tags are not set here: the caller adds @left-for-good@
-- when it moves.
--
-- = On all cores
--
-- Making the records is most of the work, and it is split twice. First by
-- transaction: a piece of the block makes its records of @txs@ and
-- @txids@, and a @Touch@ for each output with an address, with the keyed
-- hash of the address. Each piece deals its touches into 64 shards, by the
-- first bits of that hash. Then by shard: one shard has all that the block
-- does to its addresses, so its records of @addresses@ and @coins@ need
-- nothing of another. The shards in their order give the records in the
-- order of their keys, with a small sort in each and no merge.
--
-- = Two coinbases with one id
--
-- Two coinbases of 2010 on Bitcoin have the id of an earlier one. A step
-- adds the later as a transaction like any other, with an entry in
-- @txids@, and the lookup takes the highest number, as the bootstrap does
-- ("Haskoin.Store.Settled.Build.Twins"). Those blocks are deep under the
-- bootstrap, which every folder starts from, so no step meets them.
module Haskoin.Store.Database.Step
  ( -- * The step of a block
    blockStep,
    StepInput (..),
    Source (..),
  )
where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (foldM)
import Data.Bifunctor qualified as Bifunctor
import Data.Bits (complement, shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (encode)
import Data.HashMap.Strict qualified as HashMap
import Data.List (sortBy, zip4)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Maybe (isJust)
import Data.Ord (Down (..), comparing)
import Data.Set qualified as S
import Data.Vector (Vector, (!))
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as U
import Data.Word (Word32, Word64, byteSwap32)
import Haskoin
  ( Address,
    KnownNetwork,
    Network,
    OutPoint (..),
    Satoshi (..),
    TokenAmount (..),
    TokenData (..),
    Tx (..),
    TxHash,
    TxOut (..),
    VarInt (..),
    eitherToMaybe,
    headerHash,
    scriptToAddressBS,
  )
import Haskoin.Store.BlockNode (BlockNode (..))
import Haskoin.Store.Cores (onAllCores)
import Haskoin.Store.Data (scriptTokens)
import Haskoin.Store.Database.Places (blockTxPlaces)
import Haskoin.Store.Database.Records
  ( AddressKey,
    BalVal (..),
    BlockRecord (..),
    Entry (..),
    OutVal (..),
    TokBalVal (..),
    TokensKey (..),
    TxRecord (..),
    addBalVal,
    addTokBalVal,
    addressBytes,
    addressKey,
    addressKeyBytes,
    balanceKey,
    coinKey,
    encodeBalance,
    encodeBlockRecord,
    encodeCatOut,
    encodeCatTx,
    encodeCoin,
    encodeEntries,
    encodeSpender,
    encodeTokBal,
    encodeTxNumber,
    encodeTxRecord,
    plusEntry,
    rowKey,
    spanOf,
    tokensKey,
    txNumber32,
    txidKey,
  )
import Haskoin.Store.Database.Schema
  ( addressesName,
    blocksName,
    coinsName,
    spendersName,
    tokensName,
    txidsName,
    txsName,
  )
import Haskoin.Store.Database.Types (BlockFileVal (..), txPlace)
import Haskoin.Store.NodeFiles (UndoError (..), Utxo (..), decodeUndo)
import Haskoin.Store.Prepared (ImportException (..), PreparedBlock (..), PreparedTx (..))
import Haskoin.Store.Settled.Files.Spenders (Spender (..))
import Sediment.Schema (Step (..), StepId (..))

-- | Where an output that a block spends is in the chain: the number of the
-- transaction that made it, and its output number (the slot of its
-- spender in @spenders@).
data Source = Source
  { number :: !Word32,
    output :: !Word64
  }
  deriving stock (Eq, Show)

-- | What the step of a block needs besides the block and its node.
data StepInput n = StepInput
  { net :: !(Network n),
    -- | the seeded hash of the folder, for the keys of addresses
    -- ('addressKey')
    keyed :: ByteString -> ByteString,
    -- | bits of a tx number below its span: those of the reader
    spanBits :: !Int,
    -- | the number of the block's first transaction: the count of
    -- transactions before it in the chain
    first :: !Word64,
    -- | the output number of the block's first output: the count of
    -- outputs before it in the chain
    firstOutput :: !Word64,
    -- | the new coins of the block, in satoshis
    subsidy :: !Word64,
    -- | where the node's files hold the block and its undo record
    places :: !BlockFileVal,
    -- | the undo record, without its checksum; a block of only a coinbase
    -- may have none
    undo :: !(Maybe ByteString),
    -- | where an output of an earlier block is, if it is in the chain and
    -- unspent: 'Nothing' for one that is not there, or that the chain has
    -- as spent. Outputs of the block itself are not asked for.
    source :: OutPoint -> Maybe Source
  }

-- | A transaction of the block with what its records need: its tx number, the position of its first output among the
-- outputs of the block, and the outputs that it spends, each with its
-- place and the coin that the undo record has of it.
data Placed n = Placed
  { number :: !Word32,
    firstOut :: !Word32,
    prepared :: !(PreparedTx n),
    spent :: ![(OutPoint, Source, TxOut)]
  }

-- | A block with every output that it spends in its place, from which its
-- records are made.
data PlacedBlock n = PlacedBlock
  { -- | its transactions, each with its place in the block and that of its
    -- coins in the undo record
    txs :: ![(Placed n, (Word32, Word32))],
    -- | the spender of each output spent, by the number of the output
    filled :: !(Map Word64 ByteString),
    outputCount :: !Int
  }

-- | The step of a block, with its records made, or why it cannot be
-- imported: 'OrphanInput' for an output that is not in the chain, is
-- spent, or is spent twice in the block; 'UndoNotRead' for an undo record
-- that is missing, does not decode, or does not have one coin for each
-- input.
blockStep ::
  (KnownNetwork n) =>
  StepInput n ->
  PreparedBlock n ->
  BlockNode ->
  IO (Either ImportException Step)
blockStep inp pb node = traverse (stepOf inp pb node) (placeBlock inp pb node)

-- | Find the place of every output that a block spends, or why it cannot be
-- imported ('blockStep').
placeBlock ::
  StepInput n ->
  PreparedBlock n ->
  BlockNode ->
  Either ImportException (PlacedBlock n)
placeBlock inp pb node = do
  let txs = pb.txs
      count = length txs
      start = B.length (encode node.header) + B.length (encode (VarInt (fromIntegral count)))
      outCounts = map (length . (.tx.outputs)) txs
      firstOuts = scanl (+) 0 outCounts
      outputCount = sum outCounts
      numbers = [txNumber (inp.first + fromIntegral i) | i <- [0 .. count - 1]]
      -- by position in the block, for the outputs that the block spends itself
      outCountV = U.fromList outCounts
      firstOutV = U.fromList firstOuts
      numberV = U.fromList numbers
      ours = HashMap.fromList [(p.txid, i) | (i, p) <- zip [0 :: Int ..] txs]
      local o = do
        i <- HashMap.lookup o.hash ours
        outs <- outCountV U.!? i
        firstOut <- firstOutV U.!? i
        number <- numberV U.!? i
        if fromIntegral o.index < outs
          then
            Just
              Source
                { number,
                  output = inp.firstOutput + fromIntegral firstOut + fromIntegral o.index
                }
          else Nothing
      locate o = maybe (inp.source o) Just (local o)
  places <- Bifunctor.first UndoNotRead (blockTxPlaces inp.net start (map (.size) txs) inp.undo)
  coins <- undoCoins inp.net txs inp.undo
  placed <-
    sequence
      [ do
          sources <- mapM (\o -> maybe (Left (OrphanInput o)) (Right . (o,)) (locate o)) p.spends
          if length us /= length p.spends
            then
              Left . UndoNotRead $
                unwords
                  [ "it has",
                    show (length us),
                    "coins for the",
                    show (length p.spends),
                    "inputs of transaction",
                    show p.txid
                  ]
            else
              Right
                Placed
                  { number = n,
                    firstOut = fromIntegral fo,
                    prepared = p,
                    spent = zipWith (\(o, s) u -> (o, s, u.output)) sources us
                  }
      | (p, n, fo, us) <- zip4 txs numbers firstOuts coins
      ]
  -- one spender an output: a second one is refused
  let fill m (t, ix, o, s) =
        M.alterF
          (maybe (Right (Just (encodeSpender Spender {tx = t.number, input = ix}))) (const (Left (OrphanInput o))))
          s.output
          m
  filled <- foldM fill M.empty [(t, ix, o, s) | t <- placed, (ix, (o, s, _)) <- zip [0 ..] t.spent]
  places' <-
    maybe
      (Left (UndoNotRead "it does not place the coins of every transaction"))
      Right
      (mapM (txPlace places) [0 .. count - 1])
  return PlacedBlock {txs = zip placed places', filled, outputCount}

-- | The step of a block whose outputs are in their places, with its records
-- made on all cores.
stepOf :: (KnownNetwork n) => StepInput n -> PreparedBlock n -> BlockNode -> PlacedBlock n -> IO Step
stepOf inp pb node block = do
  pieces <- onAllCores 4 64 (evaluate . txPiece inp) block.txs
  made <- onAllCores 4 1 (evaluate . force . map (shardOf pieces)) [0 .. shards - 1]
  let (addresses, coins) = unzip (concat made)
  return
    Step
      { id = StepId {height = node.height, hash = encode record.hash},
        appended =
          [ (blocksName, encodeBlockRecord record),
            (txsName, B.concat (map (.records) pieces))
          ],
        grown = [(spendersName, fromIntegral block.outputCount)],
        fills = [(spendersName, M.toList block.filled)],
        bounds = [(spendersName, inp.first + fromIntegral record.count)],
        entries = [(txidsName, concatMap (.ids) pieces)],
        records =
          [(addressesName, concat addresses), (coinsName, concat coins)]
            <> [(tokensName, tokenRecords inp effects) | hasTokens effects],
        tags = []
      }
  where
    placed = map fst block.txs
    effects = foldl' (addTx inp) noEffects placed
    shardOf pieces n =
      let touches = concatMap ((! n) . (.touches)) pieces
       in (addressRecords inp touches, coinRecords inp spentHere touches)
    spentHere position = M.member (inp.firstOutput + fromIntegral position) block.filled
    record =
      BlockRecord
        { header = node.header,
          hash = headerHash node.header,
          work = node.work,
          size = fromIntegral pb.size,
          weight = if inp.net.segWit then fromIntegral pb.weight else 0,
          count = fromIntegral (length placed),
          first = inp.first,
          firstOutput = inp.firstOutput,
          outputCount = fromIntegral block.outputCount,
          outputs = sum [o.value.get | t <- drop 1 placed, o <- t.prepared.tx.outputs],
          fee = sum (map fee placed),
          subsidy = inp.subsidy,
          block = inp.places.block,
          undo = inp.places.undo
        }

-- | What a piece of the block gives.
data Piece n = Piece
  { -- | its records of @txs@
    records :: !ByteString,
    -- | its entries of @txids@
    ids :: ![(ByteString, ByteString)],
    -- | its touches, by the shard of their address
    touches :: !(Vector [Touch n])
  }

-- | Work out a piece of the block, given its transactions.
txPiece :: (KnownNetwork n) => StepInput n -> [(Placed n, (Word32, Word32))] -> Piece n
txPiece inp txs =
  Piece
    { records =
        B.concat
          [ encodeTxRecord TxRecord {txid = t.prepared.txid, offset, coins, firstOutput = t.firstOut}
          | (t, (offset, coins)) <- txs
          ],
      ids = force [(txidKey t.prepared.txid, encodeTxNumber t.number) | (t, _) <- txs],
      -- the order in a shard does not matter: its records are sorted
      touches =
        V.accum (flip (:)) (V.replicate shards []) [(shard touch, touch) | (t, _) <- txs, touch <- txTouches inp t]
    }
  where
    shard touch = let KeyOrder high _ = touch.place in fromIntegral (high `shiftR` 58)

-- | How many shards the addresses are dealt into, by the first six bits of
-- their keys: enough that a core that is slower leaves work to the others.
shards :: Int
shards = 64

-- | The coins that each transaction of a block spends, from its undo
-- record, in the order of the block: none for the coinbase, which comes
-- first.
undoCoins :: Network n -> [PreparedTx n] -> Maybe ByteString -> Either ImportException [[Utxo]]
undoCoins net txs = \case
  Nothing
    | all (null . (.spends)) txs -> Right (map (const []) txs)
    | otherwise -> Left (UndoNotRead "the block spends coins and has none")
  Just bytes -> case decodeUndo net bytes of
    Right lists
      | length lists + 1 == length txs -> Right ([] : lists)
      | otherwise ->
          Left . UndoNotRead $
            unwords ["it has the coins of", show (length lists), "transactions, for a block of", show (length txs)]
    Left (BadUndoData why) -> Left (UndoNotRead why)

-- | A tx number in the 4 bytes that the tables keep: an error past
-- 2^32 - 2 (the largest that fits), which no chain will reach for a long
-- time.
txNumber :: Word64 -> Word32
txNumber n
  | Left why <- txNumber32 n = error why
  | otherwise = fromIntegral n

-- | The fee of a transaction: what it spends less what it pays, 0 if it
-- pays more ('Haskoin.Store.Data.txDataFee'), and 0 for a coinbase.
fee :: Placed n -> Word64
fee t
  | null t.spent = 0
  | ins >= outs = ins - outs
  | otherwise = 0
  where
    ins = sum [o.value.get | (_, _, o) <- t.spent]
    outs = sum [o.value.get | o <- t.prepared.tx.outputs]

-------------------------------------------------------------------------------
-- What the transactions of a block do
-------------------------------------------------------------------------------

-- | An output with an address, as one transaction of the block makes it or
-- spends it. A block has thousands: each is made once, with the key of its
-- address, and the records come from a sort of those of a shard.
data Touch n = Touch
  { place :: {-# UNPACK #-} !KeyOrder,
    key :: !AddressKey,
    address :: !(Address n),
    -- | the transaction of the block, with what this output adds to its
    -- entry in the history of the address
    entry :: {-# UNPACK #-} !Entry,
    -- | what it does to the balance, without the count of transactions
    change :: !BalVal,
    coin :: !Coin
  }

-- | The order of address keys, in numbers: the 12 bytes, most significant
-- first.
data KeyOrder = KeyOrder !Word64 !Word32
  deriving stock (Eq, Ord)

-- | What a transaction does to an unspent output of an address.
data Coin
  = -- | makes it: its tx number and index, its position among the outputs
    -- of the block, its txid, amount and script
    Made !Word32 !Word32 !Word32 !TxHash !Word64 !ByteString
  | -- | spends it: its tx number and index
    Taken !Word32 !Word32

-- | The outputs with an address that a transaction makes and spends.
txTouches :: (KnownNetwork n) => StepInput n -> Placed n -> [Touch n]
txTouches inp t =
  [ touch a (Entry number v 0) (balance v 1 0 v) (Made t.number i (t.firstOut + i) p.txid v o.script)
  | (i, o, Just a) <- zip3 [0 ..] p.tx.outputs p.paid,
    let v = o.value.get
  ]
    <> [ touch a (Entry number 0 v) (balance (negate v) (negate 1) 0 0) (Taken s.number o.index)
       | (o, s, out) <- t.spent,
         Right a <- [scriptToAddressBS out.script],
         let v = out.value.get
       ]
  where
    p = t.prepared
    number = fromIntegral t.number
    touch a = let k = addressKey inp.keyed a in Touch (keyOrder k) k a

-- | Where an address key comes among all.
keyOrder :: AddressKey -> KeyOrder
keyOrder k = KeyOrder (number (B.take 8 bytes)) (number (B.drop 8 bytes))
  where
    bytes = addressKeyBytes k
    number :: (Num a) => ByteString -> a
    number = B.foldl' (\n b -> n * 256 + fromIntegral b) 0

-- | What the transactions of a block do to the tokens, by key: summed as
-- the combines of the runs sum them.
data Effects n = Effects
  { tokBals :: !(Map (Address n, TxHash) TokBalVal),
    -- | with the txid of each
    catTxs :: !(Map (TxHash, Word32) TxHash),
    catMade :: !(Map (TxHash, Word32, Word32) (TxHash, OutVal)),
    catTaken :: !(S.Set (TxHash, Word32, Word32))
  }

-- | A block that does nothing to the tokens.
noEffects :: Effects n
noEffects = Effects M.empty M.empty M.empty S.empty

-- | Whether a block touches the tokens.
hasTokens :: Effects n -> Bool
hasTokens e = not (M.null e.tokBals && M.null e.catTxs && M.null e.catMade && S.null e.catTaken)

-- | Add what one transaction does to the tokens.
addTx :: (KnownNetwork n) => StepInput n -> Effects n -> Placed n -> Effects n
addTx inp e t =
  Effects
    { tokBals = foldl' (\m (k, v) -> M.insertWith (flip addTokBalVal) k v m) e.tokBals tokenChanges,
      catTxs = foldl' (\m c -> M.insert (c, n) txid m) e.catTxs categories,
      catMade = foldl' (\m (k, v) -> M.insert k v m) e.catMade catOutsMade,
      catTaken = foldl' (flip S.insert) e.catTaken catOutsTaken
    }
  where
    p = t.prepared
    txid = p.txid
    n = t.number
    addressOf script = eitherToMaybe (scriptToAddressBS script)
    tokensOf = scriptTokens inp.net
    outs = zip3 [0 :: Word32 ..] p.tx.outputs p.paid
    ins = [(o, s, out, addressOf out.script) | (o, s, out) <- t.spent]
    spentTokens = [(a, tk, o, s) | (o, s, out, a) <- ins, Just tk <- [tokensOf out.script]]
    madeTokens = [(a, tk, i, o) | ((i, o, a), Just tk) <- zip outs p.tokens]
    categories =
      S.toList
        (S.fromList ([tk.category | (_, tk, _, _) <- spentTokens] <> [tk.category | (_, tk, _, _) <- madeTokens]))
    holders =
      S.toList
        ( S.fromList
            ( [(a, tk.category) | (Just a, tk, _, _) <- spentTokens]
                <> [(a, tk.category) | (Just a, tk, _, _) <- madeTokens]
            )
        )
    tokenChanges =
      [((a, c), TokBalVal 0 0 0 1 0) | (a, c) <- holders]
        <> [ ((a, tk.category), addTokBalVal (tokensIn tk) (TokBalVal 0 0 0 0 tk.amount.get))
           | (Just a, tk, _, _) <-
               madeTokens
           ]
        <> [((a, tk.category), tokensOut tk) | (Just a, tk, _, _) <- spentTokens]
    catOutsMade = [((tk.category, n, i), (txid, OutVal o.value.get o.script)) | (_, tk, i, o) <- madeTokens]
    catOutsTaken = [(tk.category, s.number, o.index) | (_, tk, o, s) <- spentTokens]

-- | A change of a balance: confirmed amount, unspent outputs,
-- transactions, amount received; nothing unconfirmed, as the chain has
-- none.
balance :: Word64 -> Word64 -> Word64 -> Word64 -> BalVal
balance confirmed utxo txs received = BalVal confirmed 0 utxo txs received

-- | What an output that holds tokens adds to the token balance of its
-- address: its fungible amount, its non-fungible token if any, and one
-- output.
tokensIn :: TokenData -> TokBalVal
tokensIn tk = TokBalVal tk.amount.get (if isJust tk.nft then 1 else 0) 1 0 0

-- | What an output that holds tokens takes off the token balance of its
-- address when it is spent: 'tokensIn', each number by its two's
-- complement. The amount received stays.
tokensOut :: TokenData -> TokBalVal
tokensOut tk = TokBalVal (negate i.amount) (negate i.nfts) (negate i.outputs) 0 0
  where
    i = tokensIn tk

-------------------------------------------------------------------------------
-- Records
-------------------------------------------------------------------------------

-- | The records of @addresses@, in the order of their keys: for each
-- address its balance, then its rows, the newest first.
addressRecords :: StepInput n -> [Touch n] -> [(ByteString, ByteString)]
addressRecords inp touches =
  concatMap ofAddress . NE.groupBy (same (.place)) $
    sortBy (comparing (.place) <> comparing (Down . (.entry.number))) touches
  where
    same f a b = f a == f b
    ofAddress ts@(t :| _) =
      (balanceKey t.key, encodeBalance total)
        : [ (rowKey t.key (rowSpan e), encodeEntries inp.spanBits (NE.toList es))
          | es@(e :| _) <- NE.groupBy (same rowSpan) entries
          ]
      where
        -- one a transaction
        entries = map (foldl1 plusEntry) (NE.groupBy (same (.number)) (NE.map (.entry) ts))
        total = foldl' (\v x -> addBalVal v x.change) (balance 0 0 (fromIntegral (length entries)) 0) ts
    rowSpan e = spanOf inp.spanBits e.number

-- | The records of @coins@, in the order of their keys: an output made and
-- spent in the block has none, as its key never was in the folder. Given
-- whether the block spends an output of its own.
coinRecords :: StepInput n -> (Word32 -> Bool) -> [Touch n] -> [(ByteString, ByteString)]
coinRecords inp spentHere touches =
  map (.record) $
    sortBy
      (comparing (.order))
      [ CoinRecord (CoinOrder t.place (complement n) (byteSwap32 i)) (coinKey t.key n i, bytes)
      | t <- touches,
        (n, i, bytes) <- case t.coin of
          Made n i position txid v script
            | not (spentHere position) -> [(n, i, encodeCoin t.address txid v script)]
          Taken n i
            | fromIntegral n < inp.first -> [(n, i, B.empty)]
          _ -> []
      ]

-- | A record of @coins@ with its place among them.
data CoinRecord = CoinRecord
  { order :: {-# UNPACK #-} !CoinOrder,
    record :: !(ByteString, ByteString)
  }

-- | The order of the keys of @coins@ ('coinKey'), in numbers.
data CoinOrder = CoinOrder {-# UNPACK #-} !KeyOrder !Word32 !Word32
  deriving stock (Eq, Ord)

-- | The records of @tokens@, in the order of their keys.
tokenRecords :: (KnownNetwork n) => StepInput n -> Effects n -> [(ByteString, ByteString)]
tokenRecords inp e =
  M.toList . M.fromList $
    concat
      [ [ (tokensKey (TokBalOf (key inp a) c), encodeTokBal v),
          (tokensKey (HolderOf c (addressBytes a)), encodeTokBal v)
        ]
      | ((a, c), v) <- M.toList e.tokBals
      ]
      <> [(tokensKey (CatTxOf c n), encodeCatTx txid) | ((c, n), txid) <- M.toList e.catTxs]
      <> [ (tokensKey (CatOutOf c n i), encodeCatOut txid v)
         | (k@(c, n, i), (txid, v)) <- M.toList e.catMade,
           not (S.member k e.catTaken)
         ]
      <> [(tokensKey (CatOutOf c n i), B.empty) | k@(c, n, i) <- S.toList e.catTaken, not (M.member k e.catMade)]

-- | The key of an address in the runs.
key :: (KnownNetwork n) => StepInput n -> Address n -> AddressKey
key inp = addressKey inp.keyed
