-- | The coins kernel against the decoder of haskoin-core: the same unspent
-- outputs of a block, with the same ids, whatever the bits say and whatever
-- implementation of SHA-256 the processor has.
module Haskoin.Store.Settled.Kernel.CoinsSpec (spec) where

import Data.ByteString qualified as B
import Data.ByteString.Short (fromShort)
import Data.Bytewise (decode)
import Data.Word (Word32, Word64)
import Haskoin
import Haskoin.Store.Settled.Kernel.Coins
import Haskoin.Util.Arbitrary (arbitraryTx)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck

-- | A block as the kernel is given one: its bytes, the places of its
-- transactions, the count of its outputs, the bits, the number of its
-- first output in them; and the bytes and the bits of each transaction.
data Case = Case
  { block :: B.ByteString,
    places :: B.ByteString,
    outputTotal :: Word32,
    unspentBits :: B.ByteString,
    first :: Word64,
    txs :: [(B.ByteString, [Bool])]
  }
  deriving (Show)

little :: (Integral a) => Int -> a -> B.ByteString
little width n = B.pack [fromIntegral (toInteger n `div` 256 ^ i `mod` 256) | i <- [0 .. width - 1]]

-- | Bits as the join writes them: bit N modulo 8 of byte N divided by 8.
packed :: [Bool] -> B.ByteString
packed [] = B.empty
packed flags = B.cons (sum [2 ^ i | (i, True) <- zip [0 :: Int ..] now]) (packed later)
  where
    (now, later) = splitAt 8 flags

-- | A block of up to this count of transactions, of both formats and of
-- both chains. One transaction in three has no unspent output, as most
-- have on a chain.
blockOf :: Int -> Gen Case
blockOf most = do
  count <- choose (0, most)
  made <- vectorOf count (oneof [written <$> arbitraryTx @'Btc, written <$> arbitraryTx @'Bch])
  flags <- mapM (\(_, outs) -> frequency [(1, pure (replicate outs False)), (2, vectorOf outs arbitrary)]) made
  header <- B.pack <$> vectorOf 81 arbitrary
  ahead <- choose (0, 40)
  behind <- choose (0, 20)
  let raws = map fst made
      offsets = scanl (+) (B.length header) (map B.length raws)
      firsts = scanl (+) 0 (map snd made)
  pure
    Case
      { block = header <> B.concat raws,
        places = B.concat [little 4 offset <> little 4 output | (offset, output, _) <- zip3 offsets firsts raws],
        outputTotal = fromIntegral (sum (map snd made)),
        unspentBits = packed (replicate ahead True <> concat flags <> replicate behind True),
        first = fromIntegral ahead,
        txs = zip raws flags
      }

-- | The bytes of a transaction, which are the same on every network, and
-- the count of its outputs.
written :: Tx n -> (B.ByteString, Int)
written tx = (encodeTx tx, length tx.outputs)

-- | What the kernel must give: for each unspent output, the position of
-- its transaction, its index, its amount, its script and the id. The
-- decoder is the one of Bitcoin, which reads both formats.
expected :: Case -> Maybe [(Word32, Word32, Word64, B.ByteString, B.ByteString)]
expected c = concat <$> mapM one (zip [0 ..] c.txs)
  where
    one (position, (raw, flags))
      | not (or flags) = Just []
      | otherwise = do
          tx <- either (const Nothing) Just (decode @(Tx 'Btc) raw)
          let txid = txHash tx
              outs = tx.outputs
          pure
            [ (position, index, out.value.get, out.script, fromShort txid.get.get)
            | (index, out, True) <- zip3 [0 ..] outs flags
            ]

-- | What the kernel gives, in the same form.
given :: Case -> Either (Int, CoinsRefusal) [(Word32, Word32, Word64, B.ByteString, B.ByteString)]
given c = do
  records <- unspentOutputs c.block c.places c.outputTotal c.unspentBits c.first
  pure
    [ (out.tx, out.index, out.value, B.take out.scriptSize (B.drop out.scriptAt c.block), out.txid)
    | n <- [0 .. recordCount records - 1],
      let out = outputAt records n
    ]

-- | A block with a transaction, whose every transaction has an output:
-- the kernel reads no transaction without one.
withOutputs :: Case -> Bool
withOutputs c = not (null c.txs) && all (not . null . snd) c.txs

spec :: Spec
spec = describe "the coins kernel" $ do
  prop "gives the unspent outputs that the decoder of haskoin-core gives, with their ids" $
    forAll (blockOf 12) $
      \c -> fmap Right (expected c) === Just (given c)
  -- More transactions than the kernel hashes at once
  prop "does so in a block of hundreds of transactions" $
    forAll (blockOf 300) $
      \c -> fmap Right (expected c) === Just (given c)
  prop "reads no output past the end of the bits" $
    forAll (blockOf 12) $ \c ->
      let cut = c {unspentBits = B.take (fromIntegral (c.first `div` 8)) c.unspentBits}
       in given cut === Right []
  prop "refuses a transaction that does not end where the next one starts" $
    forAll (blockOf 12 `suchThat` withOutputs) $ \c ->
      -- every transaction is kept: a block one byte longer has a last
      -- transaction with a byte after it
      let whole = c {unspentBits = B.replicate (B.length c.unspentBits + 8) 0xff, block = c.block <> "\0"}
       in either (Just . snd) (const Nothing) (given whole) === Just NoTransaction
  prop "refuses places that are not in the block, and a count of outputs that is not the one of the places" $
    forAll (blockOf 12 `suchThat` withOutputs) $ \c ->
      let whole = c {unspentBits = B.replicate (B.length c.unspentBits + 8) 0xff}
          outside = whole {places = little 4 (B.length c.block + 1) <> B.drop 4 c.places}
          fewer = whole {outputTotal = c.outputTotal + 1}
       in conjoin
            [ either (Just . snd) (const Nothing) (given outside) === Just BadPlace,
              either (Just . snd) (const Nothing) (given fewer) === Just OutputsDiffer
            ]
  it "gives no output for a block of no transaction" $
    fmap recordCount (unspentOutputs (B.replicate 81 0) "" 0 "" 0) `shouldBe` Right 0
  it "refuses places that are not whole" $
    unspentOutputs "" "1234567" 0 "" 0 `shouldBe` Left (0, BadCall)
