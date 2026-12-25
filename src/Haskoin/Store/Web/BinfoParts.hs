-- |
-- Module      : Haskoin.Store.Web.BinfoParts
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The endpoints of Blockchain.info that answer with one object that holds a
-- long list, @multiaddr@, @rawaddr@ and @unspent@, as the store serves them:
-- written in parts, first the object without its list and then the items of
-- the list, as they are read.
--
-- They are the endpoints of "Haskoin.Store.Api.Binfo" with another way to
-- write the answer. A client reads the same JSON, and the documentation has
-- the same schema. The list is always the last field: in @multiaddr@ it was
-- the third of five, and the order of fields means nothing in JSON.
--
-- @unconfirmed-transactions@ is an object with nothing but its list, which
-- needs no parts.
module Haskoin.Store.Web.BinfoParts
  ( getBinfoMultiAddr,
    getBinfoRawAddr,
    getBinfoUnspent,
    getBinfoMempool,
    inParts,
  )
where

import Data.Bytewise (put, runPutLazy)
import Data.Bytewise.Json (FromJSON (..), ToJSON (..), Value (..))
import Data.Bytewise.Json qualified as A
import Data.Bytewise.Json.KeyMap qualified as KM
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Haskoin.Address (addressHash160)
import Haskoin.Network (KnownNetwork, network)
import Haskoin.Store.Api.Binfo qualified as Api
import Haskoin.Store.Api.Common (utf8Json)
import Haskoin.Store.Api.Json.Binfo
import Haskoin.Store.Data
import Haskoin.Transaction (Satoshi (..))
import Haskoin.Util (MarshalJSON (..), hexEncoding)
import Warpy (Endpoint (..), Part (..), Stream, stream, streamOf)
import Warpy.Json (Json (..), jsonOf)
import Warpy.Response (Response (..), jsonStream, withContentType)
import Warpy.Schema (Schema)
import Warpy.Stream (JsonForm (..))

-- | @multiaddr@: each transaction with the form of the addresses in it,
-- which the request asks for.
getBinfoMultiAddr ::
  forall n.
  (KnownNetwork n) =>
  Endpoint (Api.BinfoMultiAddrRequest n) (Stream (Part (BinfoMultiAddr n) (BinfoAddrForm, BinfoTx n)))
getBinfoMultiAddr =
  partsOf (binfoMultiAddrJson @n) headJson "txs" formed transactions Api.getBinfoMultiAddr
  where
    transactions m = (binfoAddrForm m.cashAddr,) <$> m.txs
    headJson = without "txs" (binfoMultiAddrJson @n).schema $ \m ->
      A.pairs . mconcat $
        [ "addresses" `A.pair` A.list (marshalEncoding (binfoAddrForm m.cashAddr)) m.addresses,
          "wallet" `A.pair` toEncoding m.wallet,
          "info" `A.pair` toEncoding m.info,
          "recommend_include_fee" `A.pair` A.bool m.recommendFee,
          if m.cashAddr then "cash_addr" `A.pair` A.bool True else mempty
        ]
    formed =
      jsonOf
        "BinfoTx"
        (binfoTxJson @n).schema
        (\(form, tx) -> marshalEncoding form tx)
        (fmap (BinfoNetworkAddr,) . parseJSON)

-- | @rawaddr@.
getBinfoRawAddr ::
  forall n.
  (KnownNetwork n) =>
  Endpoint (Api.BinfoRawAddrRequest n) (Stream (Part (BinfoRawAddr n) (BinfoTx n)))
getBinfoRawAddr = partsOf (binfoRawAddrJson @n) headJson "txs" binfoTxJson (.txs) Api.getBinfoRawAddr
  where
    headJson = without "txs" (binfoRawAddrJson @n).schema $ \r ->
      let (h160, address) = case r.address of
            BinfoAddr a -> (hexEncoding . runPutLazy . put <$> addressHash160 a, toEncoding a)
            BinfoXpub x -> (Nothing, marshalEncoding (network @n) x)
       in A.pairs . mconcat $
            [ "hash160" `A.pair` fromMaybe A.null_ h160,
              "address" `A.pair` address,
              "n_tx" `A.pair` A.word64 r.ntx,
              "n_unredeemed" `A.pair` A.word64 r.utxo,
              "total_received" `A.pair` A.word64 r.received.get,
              "total_sent" `A.pair` A.int64 r.sent,
              "final_balance" `A.pair` A.word64 r.balance.get
            ]

-- | @unspent@: the object without its list says nothing.
getBinfoUnspent ::
  forall n.
  (KnownNetwork n) =>
  Endpoint (Api.BinfoUnspentRequest n) (Stream (Part (BinfoUnspents n) (BinfoUnspent n)))
getBinfoUnspent =
  partsOf (binfoUnspentsJson @n) headJson "unspent_outputs" binfoUnspentJson outputs Api.getBinfoUnspent
  where
    outputs (BinfoUnspents us) = us
    headJson = without "unspent_outputs" (binfoUnspentsJson @n).schema $ \_ ->
      A.pairs ("notice" `A.pair` A.text "")

-- | @unconfirmed-transactions@.
getBinfoMempool :: forall n. (KnownNetwork n) => Endpoint Api.BinfoMempoolRequest (Stream (BinfoTx n))
getBinfoMempool =
  e
    { response = listed {outcomes = e.response.outcomes},
      answerSamples = [streamOf txs | BinfoMempool txs <- e.answerSamples]
    }
  where
    e = Api.getBinfoMempool @n
    listed = withContentType utf8Json (jsonStream (binfoMempoolJson @n) (InField "txs" (ArrayOf binfoTxJson)))

-- | An endpoint that answers with an object, written in parts: the codec of
-- the whole object, that of the object without its list, the name of the
-- list, the codec of an item, and the items of an object. It is documented
-- as the endpoint that it is made from.
partsOf :: Json w -> Json w -> Text -> Json a -> (w -> [a]) -> Endpoint i w -> Endpoint i (Stream (Part w a))
partsOf whole bare name item items e =
  e
    { response = parts {outcomes = e.response.outcomes},
      answerSamples = [streamOf (Opens w : map Inside (items w)) | w <- e.answerSamples]
    }
  where
    parts = withContentType utf8Json (jsonStream whole (Headed bare name (ArrayOf item)))

-- | The codec of an object without its list, which reads as an empty one.
without :: (FromJSON w) => Text -> Schema -> (w -> A.Encoding) -> Json w
without name schema encoding = jsonOf "Head" schema encoding (parseJSON . emptied)
  where
    emptied = \case
      Object o -> Object (KM.insert name (Array []) o)
      v -> v

-- | An object and the pages of its list. The first page is read before the
-- answer begins, so that what fails there is answered as an error, and goes
-- with the object; a list of one page at most is answered in hand.
inParts :: h -> [IO [a]] -> IO (Stream (Part h a))
inParts h = \case
  [] -> return (streamOf [Opens h])
  page : pages -> do
    xs <- (Opens h :) . map Inside <$> page
    return $ case pages of
      [] -> streamOf xs
      _ -> stream (return xs : map (fmap (map Inside)) pages)
