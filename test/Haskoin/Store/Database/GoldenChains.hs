{-# LANGUAGE AllowAmbiguousTypes #-}

-- | Fixed chains, and the questions asked of a reader of the chain about
-- them. The answers were written once from the RocksDB reader, and are kept
-- in @test\/data\/chains\/@: "Haskoin.Store.Database.ChainGoldenSpec" asks
-- the reader of the sediment folder the same questions and compares.
--
-- It holds the chains (the same bytes in every run), the blocks mined from
-- them, and 'answers', which turns the reads of a reader into text, one line
-- for each question. The writer of the files needed RocksDB and went with it:
-- it is in the history of the repository, in the test module
-- @ChainGoldenRecordSpec@.
--
-- A chain has a trunk: blocks from height 1, imported first. Then the
-- trunk is taken back to the height @keep@ and the @branch@ is imported on
-- it, so that the reorganisation takes back blocks that had spends,
-- outputs and token moves, and the branch spends some of the same outputs.
module Haskoin.Store.Database.GoldenChains
  ( Golden (..),
    bitcoinGolden,
    cashGolden,
    Reads (..),
    mined,
    mainChain,
    answers,
    goldenFile,

    -- * To make other chains
    coinbase,
    spend,
    pay,
    pkh,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise (putBE, runPut)
import Data.Int (Int64)
import Data.List (nub)
import Data.Maybe (fromJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64, Word8)
import Haskoin
  ( Address,
    Block (..),
    BlockHash,
    BlockHeader (..),
    KnownNetwork,
    LockTime (..),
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
    encodeTokenPrefix,
    finalSequence,
    genesisBlock,
    headerHash,
    nullOutPoint,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.BlockHead (BlockHead (..))
import Haskoin.Store.BlockNode (BlockNode (..), genesisNode, headerWork)
import Haskoin.Store.Data (Balance, BlockData (..), BlockRef (..), Spender, TxRef, Unspent)
import Haskoin.Store.Database.Records (Entry)
import Haskoin.Store.Database.Types (TokBalVal)
import Haskoin.Store.Integration.Work (mineHeader)

-- | A chain, as the blocks after the genesis block: the transactions of
-- each, the coinbase first.
data Golden n = Golden
  { name :: String,
    -- | The blocks from height 1, imported first.
    trunk :: [[Tx n]],
    -- | The height that the trunk is taken back to.
    keep :: Int,
    -- | The blocks after that height, imported after the trunk is taken
    -- back.
    branch :: [[Tx n]],
    -- | The categories of tokens that the chain moves.
    categories :: [TxHash]
  }

-- | What a reader answers: one function for each read of the store's
-- queries that the golden files cover.
data Reads n = Reads
  { bestBlock :: IO (Maybe BlockHash),
    blocksAt :: Word32 -> IO [BlockHash],
    blockHead :: BlockHash -> IO (Maybe BlockHead),
    blockData :: BlockHash -> IO (Maybe (BlockData n)),
    txRef :: TxHash -> IO (Maybe BlockRef),
    spender :: OutPoint -> IO (Maybe Spender),
    unspent :: OutPoint -> IO (Maybe (Unspent n)),
    balance :: Address n -> IO (Maybe (Balance n)),
    -- | The history of an address from a transaction number, past some
    -- entries, newest first.
    history :: Address n -> Maybe Word64 -> Int -> IO [Entry],
    unspents :: Address n -> IO [Unspent n],
    addressTokens :: Address n -> IO [(TxHash, TokBalVal)],
    tokenBalance :: Address n -> TxHash -> IO (Maybe TokBalVal),
    holders :: TxHash -> IO [(Address n, TokBalVal)],
    categoryTxs :: TxHash -> IO [TxRef],
    categoryOutputs :: TxHash -> IO [(BlockRef, OutPoint, Word64, ByteString)]
  }

-- ---------------------------------------------------------------------
-- The chains

heightBytes :: Int -> ByteString
heightBytes h = runPut (putBE (fromIntegral h :: Int64))

-- | A coinbase: the branch it is of and its height make it different from
-- every other.
coinbase :: Word8 -> Int -> ByteString -> Tx n
coinbase tag h script =
  Tx
    1
    [TxIn nullOutPoint (heightBytes h <> B.singleton tag) finalSequence]
    [TxOut (Satoshi 5000000000) script]
    []
    (LockTime 0)

-- | A transaction that spends outputs and pays outputs.
spend :: [(Tx n, Word32)] -> [TxOut] -> Tx n
spend ins outs =
  Tx 2 [TxIn (OutPoint (txHash t) i) "" finalSequence | (t, i) <- ins] outs [] (LockTime 0)

pay :: Word64 -> ByteString -> TxOut
pay v = TxOut (Satoshi v)

pkh, sh, sh32, wpkh :: Word8 -> ByteString
pkh n = "\x76\xa9\x14" <> B.replicate 20 n <> "\x88\xac"
sh n = "\xa9\x14" <> B.replicate 20 n <> "\x87"
sh32 n = "\xaa\x20" <> B.replicate 32 n <> "\x87"
wpkh n = "\x00\x14" <> B.replicate 20 n

coin :: Word64
coin = 100000000

-- | Bitcoin: spends of outputs of the same block, addresses of all types
-- that Bitcoin has used again and again, and a trunk of 5 blocks of which
-- 3 stay: the blocks 4 and 5 are taken back, and the branch spends one of
-- the outputs that they spent, and one that they did not.
bitcoinGolden :: Golden n
bitcoinGolden = Golden {name = "bitcoin", trunk, keep = 3, branch, categories = []}
  where
    a = pkh 0xA1
    b = pkh 0xB2
    c = pkh 0xC3
    d = sh 0xD4
    e = wpkh 0xE5
    f = pkh 0xF6
    cb t h s = coinbase t h s
    cb1 = cb 0 1 a
    cb2 = cb 0 2 b
    t1 = spend [(cb1, 0)] [pay (20 * coin) c, pay (20 * coin) d, pay (9 * coin) a]
    cb3 = cb 0 3 c
    t2 = spend [(t1, 0)] [pay (19 * coin) e]
    -- spends an output of t2, which is of the same block, and one of cb2
    t3 = spend [(t2, 0), (cb2, 0)] [pay (30 * coin) f, pay (38 * coin) c]
    cb4 = cb 0 4 a
    t4 = spend [(t1, 1)] [pay (10 * coin) b, pay (9 * coin) d]
    cb5 = cb 0 5 b
    t5 = spend [(t3, 1)] [pay (37 * coin) e]
    trunk = [[cb1], [cb2, t1], [cb3, t2, t3], [cb4, t4], [cb5, t5]]
    cb4' = cb 1 4 f
    t4' = spend [(t1, 1)] [pay (19 * coin) c]
    t6 = spend [(t3, 0)] [pay (15 * coin) a, pay (14 * coin) a]
    cb5' = cb 1 5 a
    t7 = spend [(t4', 0)] [pay (18 * coin) e]
    -- spends an output of t7, of the same block
    t8 = spend [(t7, 0)] [pay (17 * coin) b]
    cb6' = cb 1 6 d
    branch = [[cb4', t4', t6], [cb5', t7, t8], [cb6']]

-- | Bitcoin Cash: the same, with a category of tokens that goes from
-- holder to holder, split and joined, in the blocks that are taken back and
-- in those that replace them.
cashGolden :: Golden n
cashGolden = Golden {name = "bitcoin-cash", trunk, keep = 3, branch, categories = [category]}
  where
    a = pkh 0xA1
    b = pkh 0xB2
    c = sh 0xC3
    d = sh32 0xD4
    e = pkh 0xE5
    cb1 = coinbase 0 1 a
    category = txHash cb1
    held n = fromJust (encodeTokenPrefix (TokenData category (TokenAmount n) Nothing))
    token n sats script = pay sats (held n <> script)
    cb2 = coinbase 0 2 b
    -- the category is made: it goes to a and b
    g = spend [(cb1, 0)] [token 600 (4 * coin) a, token 400 (4 * coin) b, pay (40 * coin) c]
    cb3 = coinbase 0 3 c
    m1 = spend [(g, 0)] [token 250 (2 * coin) c, token 350 (2 * coin) d]
    -- spends an output of m1, of the same block
    m2 = spend [(m1, 0)] [token 100 coin e, token 150 coin c]
    cb4 = coinbase 0 4 a
    m3 = spend [(g, 1)] [token 400 (3 * coin) d]
    cb5 = coinbase 0 5 b
    m4 = spend [(m2, 1)] [token 150 (coin `div` 2) b]
    trunk = [[cb1], [cb2, g], [cb3, m1, m2], [cb4, m3], [cb5, m4]]
    cb4' = coinbase 1 4 e
    m3' = spend [(g, 1)] [token 100 coin a, token 300 (2 * coin) e]
    cb5' = coinbase 1 5 a
    m4' = spend [(m3', 1)] [token 300 coin c]
    -- spends an output of m3', of the same block
    m5' = spend [(m3', 0)] [token 100 (coin `div` 2) d]
    cb6' = coinbase 1 6 b
    branch = [[cb4', m3'], [cb5', m4', m5'], [cb6']]

-- ---------------------------------------------------------------------
-- The blocks

-- | The blocks of the trunk and those of the branch, each with its node:
-- the headers are the same in every run.
mined :: Network n -> Golden n -> ([(Block n, BlockNode)], [(Block n, BlockNode)])
mined net g = (trunkBlocks, branchBlocks)
  where
    trunkBlocks = chain (genesisNode net) g.trunk
    parent
      | g.keep == 0 = genesisNode net
      | otherwise = snd (trunkBlocks !! (g.keep - 1))
    branchBlocks = chain parent g.branch
    chain _ [] = []
    chain p (txs : more) =
      let header =
            mineHeader $
              BlockHeader
                0x20000000
                (headerHash p.header)
                (either error id (buildMerkleRoot (map txHash txs)))
                (p.header.timestamp + 600)
                p.header.bits
          node = BlockNode {header, height = p.height + 1, work = p.work + headerWork header}
       in (Block header txs, node) : chain node more

-- | The blocks that stay in the chain at the end: the trunk to its kept
-- height, then the branch.
mainChain :: Network n -> Golden n -> [(Block n, BlockNode)]
mainChain net g = take g.keep (fst blocks) <> snd blocks
  where
    blocks = mined net g

-- | Where the golden file of a chain is, from the root of the package.
goldenFile :: Golden n -> FilePath
goldenFile g = "test/data/chains/" <> g.name <> ".txt"

-- ---------------------------------------------------------------------
-- The questions

-- | Ask a reader every question about a chain, and give the answers as
-- lines of text. A hash and an address are named by the block and the
-- place where the chain has it, so that a line is read at a glance:
-- @trunk4#1@ is the second transaction of the fourth block of the trunk.
answers :: forall n. (KnownNetwork n) => Network n -> Golden n -> Reads n -> IO [Text]
answers net g r = do
  let (trunkBlocks, branchBlocks) = mined net g
      genesisHeader = case genesisBlock @n of Block h _ -> h
      blocks =
        ("genesis", genesisHeader, [])
          : [("trunk" <> show i, headerOf b, txsOf b) | (i, (b, _)) <- zip [1 :: Int ..] trunkBlocks]
            <> [("branch" <> show i, headerOf b, txsOf b) | (i, (b, _)) <- zip [(g.keep + 1) ..] branchBlocks]
      blockLabels = [(headerHash h, T.pack l) | (l, h, _) <- blocks]
      txs = [(l <> "#" <> show p, t) | (l, _, ts) <- blocks, (p, t) <- zip [0 :: Int ..] ts]
      txLabels = [(txHash t, T.pack l) | (l, t) <- txs]
      outpoints = [(l, OutPoint (txHash t) i) | (l, t) <- txs, i <- [0 .. fromIntegral (length t.outputs)]]
      addrs = nub [a | (_, t) <- txs, o <- t.outputs, Right a <- [scriptToAddressBS o.script]]
      addrLabels = zip (map (T.pack . plain) addrs) [T.pack ("address " <> show i) | i <- [1 :: Int ..]]
      top = fromIntegral (length (mainChain net g)) :: Word32
      unknownTx = txHash (Tx 9 [] [] [] (LockTime 0))
      unknownBlock = case genesisHeader of BlockHeader v p m _ b n -> headerHash (BlockHeader v p m 12345 b n)
      -- the text of a value, with the hashes and the addresses in it named
      named :: (Show a) => a -> Text
      named = nameWith needles
      needles =
        [(T.pack (plain h), l) | (h, l) <- txLabels]
          <> [(T.pack (plain h), l) | (h, l) <- blockLabels]
          <> addrLabels
      line key value = key <> ": " <> value
  best <- line "best block" . named <$> r.bestBlock
  atHeights <- mapM (\h -> line ("blocks at height " <> T.pack (show h)) . named <$> r.blocksAt h) [0 .. top + 1]
  heads <-
    mapM (\(l, h, _) -> line ("head of " <> T.pack l) . named . fmap headOf <$> r.blockHead (headerHash h)) blocks
  datas <- mapM (\(l, h, _) -> line ("block " <> T.pack l) . named . fmap dataOf <$> r.blockData (headerHash h)) blocks
  unknownHead <- line "head of an unknown block" . named . fmap headOf <$> r.blockHead unknownBlock
  refs <- mapM (\(l, t) -> line ("place of " <> T.pack l) . named <$> r.txRef (txHash t)) txs
  unknownRef <- line "place of an unknown transaction" . named <$> r.txRef unknownTx
  spenders <-
    mapM
      (\(l, p) -> line ("spender of " <> T.pack l <> ":" <> T.pack (show p.index)) . named <$> r.spender p)
      outpoints
  unspents <-
    mapM
      (\(l, p) -> line ("unspent output " <> T.pack l <> ":" <> T.pack (show p.index)) . named <$> r.unspent p)
      outpoints
  perAddress <- concat <$> mapM (addressLines needles) (zip addrs (map snd addrLabels))
  perCategory <- concat <$> mapM (categoryLines needles) g.categories
  let names = [line (T.pack ("address " <> show i)) (T.pack (plain a)) | (a, i) <- zip addrs [1 :: Int ..]]
  return $
    names
      <> [best]
      <> atHeights
      <> heads
      <> datas
      <> [unknownHead]
      <> refs
      <> [unknownRef]
      <> spenders
      <> unspents
      <> perAddress
      <> perCategory
  where
    headerOf (Block h _) = h
    txsOf (Block _ ts) = ts
    -- a value as 'show' gives it, without the quotes of a string
    plain :: (Show a) => a -> String
    plain = filter (/= '"') . show
    headOf b = (b.height, b.main, b.work, b.header, b.size, b.weight, b.count, b.first, b.outputs, b.fee, b.subsidy)
    dataOf b = (b.height, b.main, b.header, b.txs, b.outputs, b.fee, b.subsidy)
    addressLines needles (a, l) = do
      bal <- r.balance a
      hist <- r.history a Nothing 0
      skipped <- r.history a Nothing 1
      from <- r.history a (Just 3) 0
      outs <- r.unspents a
      toks <- r.addressTokens a
      cats <- mapM (\c -> (,) c <$> r.tokenBalance a c) g.categories
      let k what = what <> " of " <> l <> ": "
          named :: (Show b) => b -> Text
          named = nameWith needles
      return $
        [ k "balance" <> named bal,
          k "history" <> named hist,
          k "history past one entry" <> named skipped,
          k "history from number 3" <> named from,
          k "unspent outputs" <> named outs,
          k "token balances" <> named toks
        ]
          <> [k "token balance of a category" <> named c | c <- cats]
    categoryLines needles c = do
      hs <- r.holders c
      ts <- r.categoryTxs c
      os <- r.categoryOutputs c
      let named :: (Show b) => b -> Text
          named = nameWith needles
      return
        [ "holders of the category: " <> named hs,
          "transactions of the category: " <> named ts,
          "outputs of the category: " <> named os
        ]

-- | The text of a value, with each needle in it replaced by its label.
nameWith :: (Show a) => [(Text, Text)] -> a -> Text
nameWith needles v =
  foldl (\acc (needle, label) -> T.replace needle ("<" <> label <> ">") acc) (T.pack (show v)) needles
