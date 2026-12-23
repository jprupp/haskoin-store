-- |
-- Module      : Haskoin.Store.JsonSpec
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The JSON that the store itself writes and reads, byte for byte. The types
-- of the web API have their JSON in haskoin-client, and are recorded there.
--
-- Two files of @test\/data\/json@ hold what is right:
--
-- * @written.txt@: a line for each value of 'writings', its name and the
--   bytes that are written for it, with a tab between.
-- * @read.txt@: a line for each document, with three fields between tabs:
--   what reads it (a name of 'readers'), the document, and @refused@ or
--   what was read. Every byte of the document that is not printable ASCII,
--   and the percent sign, is written as a percent sign and two digits.
--   Lines that are empty or begin with @#@ are comments.
--
-- A double-spend proof is read as the node shows it, and what was read is
-- given as the bytes that go into Redis for it, where the other stores of
-- the fleet, of this version or another, read them: so the lines of
-- @proof@ in @read.txt@ are also what is written of proofs.
--
-- Run with @HASKOIN_STORE_WRITE_JSON=1@ the module writes the files and
-- does not compare: @written.txt@ whole, and the results of @read.txt@ for
-- the documents that it has. To add a document, add a line without the
-- third field, and run it so.
module Haskoin.Store.JsonSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson qualified as A
import Data.Aeson.Types (parseMaybe)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C8
import Data.ByteString.Lazy qualified as BL
import Data.Char (chr, digitToInt)
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.List (sortOn)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word64)
import Database.Redis qualified as Redis
import Haskoin
  ( BlockHash,
    KnownNetwork,
    Network,
    TxHash,
    bch,
    bchRegTest,
    btc,
    btcRegTest,
    hexToBlockHash,
    hexToTxHash,
    txHashToHex,
  )
import Haskoin.Bitcoind.Rpc.Protocol (Method (..))
import Haskoin.Store.Data
import Haskoin.Store.Fleet.Proofs (ProofEntry (..), proofEntry, proofValue, readProof, writeProofSet)
import Haskoin.Store.Fleet.Redis (FleetKeys (..))
import Haskoin.Store.Fleet.RedisSpec (keeperTenure, withRedis)
import Haskoin.Store.Node.Rpc
  ( getChainStates,
    getCoinStatsIndex,
    getDsProofList,
    getTxOutSetInfoAt,
    getTxOutSetInfoUnindexed,
  )
import Haskoin.Store.Resolve (unvalidatedSnapshot)
import Haskoin.Store.Web.Preparing (PreparingWeb (..), preparingHealth)
import Haskoin.Store.Web.State (quotedHex, strictBytes)
import System.Environment (lookupEnv)
import Test.Hspec

-- | The bytes that the store writes for a value.
writtenAs :: (A.ToJSON a) => a -> ByteString
writtenAs = BL.toStrict . A.encode

-- | What the store reads from bytes.
readAs :: (A.FromJSON a) => ByteString -> Either String a
readAs = A.eitherDecodeStrict

spec :: Spec
spec = describe "the JSON of the store" $ do
  it "is written, byte for byte, as recorded" $ do
    let file = C8.unlines [TE.encodeUtf8 name <> "\t" <> bytes | (name, bytes) <- writings]
    recording >>= \case
      True -> B.writeFile writtenFile file
      False -> do
        recorded <- B.readFile writtenFile
        differing (C8.lines recorded) (C8.lines file) `shouldBe` []
  it "is read as recorded, and refused where it was" $ do
    recorded <- B.readFile readFile'
    now <- mapM (either fail return . again) (C8.lines recorded)
    recording >>= \case
      True -> B.writeFile readFile' (C8.unlines now)
      False -> differing (C8.lines recorded) now `shouldBe` []
  around withRedis . it "is kept in Redis for a double-spend proof as recorded, and read from it" $ \(conn, fresh) ->
    recording >>= \case
      True -> return ()
      False -> do
        keys <- fresh
        tenure <- keeperTenure conn keys
        proofs <- acceptedProofs
        length proofs `shouldSatisfy` (> 20)
        forM_ proofs $ \(document, kept) -> do
          entry <- either fail return (readAs document >>= proofEntry)
          let place = keys.prefix <> "fleet:dsproofs"
              dspid = TE.encodeUtf8 entry.dspid
          writeProofSet conn keys tenure [entry] `shouldReturn` True
          Redis.runRedis conn (Redis.hgetall place) `shouldReturn` Right [(dspid, kept)]
          -- as another store of the fleet, of any version, wrote it
          Redis.runRedis conn (Redis.hset place (pure (dspid, kept))) `shouldReturn` Right 0
          readProof conn keys entry.dspid `shouldReturn` Just entry
          readProof conn keys (txHashToHex entry.txid) `shouldReturn` Just entry

writtenFile, readFile' :: FilePath
writtenFile = "test/data/json/written.txt"
readFile' = "test/data/json/read.txt"

-- | Whether to write the files, not to compare.
recording :: IO Bool
recording = isJust <$> lookupEnv "HASKOIN_STORE_WRITE_JSON"

-- | The lines that are not alike, as recorded and as they are now.
differing :: [ByteString] -> [ByteString] -> [(Maybe ByteString, Maybe ByteString)]
differing (a : as) (b : bs) = [(Just a, Just b) | a /= b] <> differing as bs
differing as bs = [(Just a, Nothing) | a <- as] <> [(Nothing, Just b) | b <- bs]

-- | The documents of proofs that are accepted, each with the bytes that are
-- kept for it.
acceptedProofs :: IO [(ByteString, ByteString)]
acceptedProofs = do
  recorded <- B.readFile readFile'
  sequence
    [ either fail (return . (,kept)) (unescaped document)
    | ["proof", document, result] <- C8.split '\t' <$> C8.lines recorded,
      Just kept <- [B.stripPrefix "read " result]
    ]

--------------------------------------------------------------------------------
-- What is read
--------------------------------------------------------------------------------

-- | A line of the file of documents, with what is read today.
again :: ByteString -> Either String ByteString
again line
  | B.null line || "#" `B.isPrefixOf` line = Right line
  | kind : document : _ <- C8.split '\t' line = do
      reader <- maybe (Left ("No reader " <> show kind)) Right (lookup kind readers)
      bytes <- unescaped document
      Right (C8.intercalate "\t" [kind, document, either (const "refused") ("read " <>) (reader bytes)])
  | otherwise = Left ("Not a line of documents: " <> show line)

-- | The bytes of a document.
unescaped :: ByteString -> Either String ByteString
unescaped = fmap C8.pack . go . C8.unpack
  where
    go = \case
      '%' : a : b : rest -> (chr (16 * digitToInt a + digitToInt b) :) <$> go rest
      '%' : _ -> Left "A percent sign without two digits"
      c : rest -> (c :) <$> go rest
      [] -> Right []

-- | What reads a document, by its name in the file, and what is read, in
-- bytes.
readers :: [(ByteString, ByteString -> Either String ByteString)]
readers =
  [ -- a proof of the node's list, and of Redis: its bytes in Redis
    ("proof", \b -> writtenAs . proofValue <$> (readAs b >>= proofEntry)),
    -- the fields that a proof is filed under
    ("proof-place", \b -> shown . (\e -> (e.dspid, e.txid, e.outpoint)) <$> (readAs b >>= proofEntry)),
    ("getdsprooflist", fmap (shown . map (.dspid)) . answerOf getDsProofList),
    ("getchainstates", fmap (shown . unvalidatedSnapshot) . answerOf getChainStates),
    ("getindexinfo", fmap shown . answerOf getCoinStatsIndex),
    ("ticker", fmap (shown . sortOn fst . HashMap.toList) . readAs @(HashMap Text BinfoTicker)),
    ("rates", fmap shown . readAs @[BinfoRate]),
    ("command-btc", commandOf btcRegTest),
    ("command-bch", commandOf bchRegTest)
  ]
  where
    shown :: (Show a) => a -> ByteString
    shown = C8.pack . show
    answerOf :: Method a -> ByteString -> Either String a
    answerOf m b = readAs b >>= first T.unpack . m.result

-- | What the server reads from a message of a client of the events.
commandOf :: forall n. (KnownNetwork n) => Network n -> ByteString -> Either String ByteString
commandOf _ b = do
  tree <- readAs b
  maybe (Left "Not a command") (Right . writtenAs) (parseMaybe A.parseJSON tree :: Maybe (EventCommand n))

--------------------------------------------------------------------------------
-- What is written
--------------------------------------------------------------------------------

-- | Every value whose JSON is recorded, with its name.
writings :: [(Text, ByteString)]
writings =
  -- the arguments of the calls of the node
  [ ("params getchainstates", writtenAs getChainStates.params),
    ("params getdsprooflist", writtenAs getDsProofList.params),
    ("params gettxoutsetinfo at a block", writtenAs (getTxOutSetInfoAt block).params),
    ("params gettxoutsetinfo unindexed", writtenAs getTxOutSetInfoUnindexed.params),
    ("params getindexinfo", writtenAs getCoinStatsIndex.params)
  ]
    -- the body of a request for the prices of the past
    <> [ ("times " <> name, writtenAs (times :: [Word64]))
       | (name, times) <-
           [ ("none", []),
             ("one", [1231006505]),
             ("smallest and largest", [minBound, maxBound]),
             ("around the powers of ten", [10 ^ i + d - 1 | i <- [1 .. 19 :: Int], d <- [0, 1]]),
             ("many", [1500000000, 1500086400 .. 1525920000])
           ]
       ]
    -- the health of a store that is not ready
    <> [("preparing " <> name, health) | (name, health) <- preparations]
    -- errors, with the codes and the texts of this package
    <> [ ("error " <> name, writtenAs e)
       | (name, e) <-
           [ ("behind the fleet", BehindFleet),
             ("not found", ThingNotFound),
             ("parameter", UserError "Parameter filter needs functions, tweak and flags"),
             ("of a node, quoted", UserError "A node refused the transaction: \"bad-txns\" \\ <&> /"),
             ("of a node, odd text", UserError (T.unpack oddText)),
             ("empty", UserError ""),
             ("key exposure", KeyExposure "exempt exceeded")
           ]
       ]
    -- the events of a WebSocket
    <> [ ("event of a transaction", writtenAs (EventTx transaction)),
         ("event of a block", writtenAs (EventBlock block))
       ]
    -- bytes that go out as they are stored
    <> [ ("hex " <> name, strictBytes (quotedHex bytes))
       | (name, bytes) <- [("none", ""), ("one", "\0"), ("every byte", B.pack [minBound .. maxBound])]
       ]

preparations :: [(Text, ByteString)]
preparations =
  [ ("mainnet of Bitcoin, " <> T.pack (show phase), at btc 1700000000 bare {phase})
  | phase <- [minBound .. maxBound]
  ]
    <> [ ("mainnet of Bitcoin Cash", at bch 1700000000 bare),
         ("test chain of Bitcoin", at btcRegTest 0 bare),
         ("test chain of Bitcoin Cash", at bchRegTest maxBound bare),
         ("every field", at btc 1700000000 full),
         ("least numbers", at btc 1700000000 full {headers = Just 0, blocks = Just 0, index = Just 0}),
         ("greatest numbers", at btc 1700000000 full {headers = Just maxBound, blocks = Just maxBound, index = Just maxBound}),
         ("odd text", at btc 1700000000 full {step = Just oddText, problem = Just "", rebuild = Just "\"\\/"})
       ]
  where
    at net now p = writtenAs (preparingHealth PreparingWeb {net, version = "1.2.3", tls = Nothing, refresh = return ()} now p)
    bare =
      PreparationHealth
        { phase = PrepareStarting,
          rpc = False,
          synced = False,
          headers = Nothing,
          blocks = Nothing,
          index = Nothing,
          step = Nothing,
          problem = Nothing,
          rebuild = Nothing
        }
    full =
      PreparationHealth
        { phase = PrepareBootstrap,
          rpc = True,
          synced = True,
          headers = Just 900000,
          blocks = Just 899999,
          index = Just 1,
          step = Just "reading the blocks",
          problem = Just "the node does not answer",
          rebuild = Just "a bootstrap did not end"
        }

-- | Every control character of ASCII and DEL, quotes and slashes, what HTML
-- would escape, and characters of two, three and four bytes in UTF-8, the
-- separators that JavaScript does not take in a string among them.
oddText :: Text
oddText = T.pack (['\0' .. '\x1f'] <> "\x7f\"\\/<>&'\x80\xe9\xff\x20ac\x2028\x2029\xfffd\xffff\x10000\x1f600\x10ffff")

block :: BlockHash
block = fromMaybe (error "Not a hash") (hexToBlockHash (T.replicate 8 "00c1f9e7"))

transaction :: TxHash
transaction = fromMaybe (error "Not a hash") (hexToTxHash (T.replicate 8 "a1b2c3d4"))
