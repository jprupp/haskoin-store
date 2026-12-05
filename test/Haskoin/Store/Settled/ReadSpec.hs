-- | The readers of the settled files ("Haskoin.Store.Settled.Read") on the
-- files that the first build writes from the regtest chain of
-- "Haskoin.Store.Settled.RegtestData", against a naive index of the same
-- blocks ("Haskoin.Store.Settled.ReadModel").
module Haskoin.Store.Settled.ReadSpec (spec) where

import Control.Monad (forM, forM_, (<=<))
import Data.Bits (complement)
import Data.ByteString.Short (toShort)
import Haskoin.Crypto.Hash (sha256)
import Data.Serialize (decode, encode)
import System.Directory (copyFile, listDirectory)
import Data.ByteString qualified as BS
import Data.Bytes.Put (runPutS)
import Data.Bytes.Serial (serialize)
import Data.List (sortBy, sortOn)
import Data.Maybe (mapMaybe)
import Data.Word (Word64)
import Data.Map.Strict qualified as Map
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Haskoin
  ( Address,
    Block (..),
    TxHash,
    TxOut (..),
    addressToScriptBS,
    btcRegTest,
    headerHash,
    scriptToAddressBS,
    txHash,
  )
import Haskoin.Store.Data (Balance (..), BlockData (..), BlockRef (..), TxRef (..), Unspent (..))
import Haskoin.Store.Settled.Build.Runs (builtIndex)
import Haskoin.Store.Settled.Files.Address.Record
  ( AddressData (..),
    Kind (..),
    Output (..),
    decodeRecord,
    encodeRecord,
    recordSizeAt,
  )
import Haskoin.Store.Settled.Files.Manifest
  ( Manifest (addresses),
    SortedFile (..),
    SortedFiles (..),
    decodeManifest,
    encodeManifest,
    fileNameText,
    manifestPath
  )
import Haskoin.Store.Settled.Files.Sorted (chunkRecords, collect, sortedStream, storedKeys)
import Haskoin.Store.Settled.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Store.Settled.Read
import Haskoin.Store.Settled.ReadModel
import Haskoin.Store.Settled.RegtestData (blocksFolder, withFolderOf)
import Haskoin.Store.Settled.Scan.AddressKey (AddressKey (..), addressKey, addressKeySize, scriptKey)
import Haskoin.Store.Bootstrap (Settings (..), bootstrap)
import Haskoin.Store.Bootstrap qualified as Bootstrap
import Haskoin.Store.Bootstrap.Chains (chain, script, writeChain)
import Haskoin.Store.Bootstrap.Model (chainOf, stillFolder)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck hiding (collect)
import Test.QuickCheck.Monadic (assert, monadicIO, monitor, pick, run)

-- | The settled files of the regtest chain, open, with the naive index of
-- the chain, for each test.
withRegtest :: ((Generation, Model, FilePath) -> IO ()) -> IO ()
withRegtest action = do
  blocks <- chainOf btcRegTest blocksFolder
  let model = modelOf btcRegTest blocks
  builtIndex id blocksFolder $ \out _ -> do
    folder <- openBlocksFolder btcRegTest blocksFolder
    either (fail . describeOpenFailure) pure =<< withGeneration (out </> "index") folder
          (\g -> action (g, model, out </> "index"))

-- | The value of a lookup, or a failure of the test.
ok :: IO (Either Failure a) -> IO a
ok = (either (fail . describeFailure) pure =<<)

-- | The addresses that the chain pays, in the model.
addressesOf :: Model -> [Address]
addressesOf model = Map.keys model.history

-- | The page of a list as the store cuts it: from where it starts, then
-- the offset, then the limit (0 for all).
cut :: Int -> Int -> [a] -> [a]
cut offset limit = (if limit == 0 then id else take limit) . drop offset

spec :: Spec
spec = do
  aroundAll withRegtest regtestSpec
  madeUpSpec

-- | The readers on the files of the regtest chain.
regtestSpec :: SpecWith (Generation, Model, FilePath)
regtestSpec = do
  describe "blocks" $ do
    it "gives each block of the chain by height and by hash, with its transactions, and none above" $ \(g, model, _)
          -> do
      let byHeight = Map.fromListWith (<>)
            [(t.ref.height, [(t.ref.position, txid)]) | (txid, t) <- Map.toList model.txs]
      wrong <- forM (Map.toList byHeight) $ \(height, txs) -> do
        found <- ok (blockAtHeight g EveryTx height)
        byHash <- maybe (pure Nothing) (\b -> ok (blockByHash g CoinbaseOnly (headerHash b.header))) found
        let ids = map snd (sortOn fst txs)
            good = (fmap (.txs) found == Just ids) && (fmap (.txs) byHash == Just (take 1 ids)) &&
                  (fmap (.height) found == Just height)
        pure [height | not good]
      concat wrong `shouldBe` []
      ok (blockAtHeight g EveryTx 241) `shouldReturn` Nothing
    it "gives each block raw, as the bytes of the network, in one read" $ \(g, _, _) -> do
      blocks <- chainOf btcRegTest blocksFolder
      wrong <- forM blocks $ \(height, block) -> do
        raw <- ok (rawBlock g (headerHash block.header))
        pure [height | raw /= Just (runPutS (serialize block))]
      concat wrong `shouldBe` []
    it "gives the transactions of a block with their spent outputs and spenders" $ \(g, model, _) -> do
      blocks <- chainOf btcRegTest blocksFolder
      wrong <- forM blocks $ \(height, block) -> do
        found <- ok (blockTransactions g (headerHash block.header))
        let expected = [(txHash t, modelTxData model (txHash t)) | t <- block.txs]
        pure [height | fmap (map (fmap Just)) found /= Just expected]
      concat wrong `shouldBe` []

  describe "transactions" $ do
    it "gives every transaction with its spent outputs and its spenders, and its raw bytes" $ \(g, model, _) -> do
      wrong <- forM (Map.toList model.txs) $ \(txid, t) -> do
        found <- ok (txData g txid)
        raw <- ok (rawTx g txid)
        ref <- ok (txRef g txid)
        pure [txid | found /= modelTxData model txid || raw /= Just (runPutS (serialize t.tx)) || ref /= Just t.ref]
      concat wrong `shouldBe` []
    it "gives several transactions in the order of their ids" $ \(g, model, _) -> do
      let ids = take 20 (Map.keys model.txs)
      found <- ok (txDataMany g (reverse ids))
      (found == map (modelTxData model) (reverse ids)) `shouldBe` True
    it "knows no transaction of an id that it does not have, even with the same 8 first bytes" $ \(g, model, _) -> do
      ok (txData g (fakeId (head' (Map.keys model.txs)))) `shouldReturn` Nothing
    it "gives the spender of every output, and every unspent output" $ \(g, model, _) -> do
      wrong <- forM (Map.toList model.outputs) $ \(outpoint, (ref, o)) -> do
        spender <- ok (spenderOf g outpoint)
        unspent <- ok (unspentAt g outpoint)
        let expectedSpender = Map.lookup outpoint model.spenders
            expectedUnspent = case expectedSpender of
              Just _ -> Nothing
              Nothing -> Just (ref, o.value, o.script)
        pure [outpoint | spender /= expectedSpender || fmap (\u -> (u.block, u.value, u.script)) unspent /=
              expectedUnspent]
      concat wrong `shouldBe` []

  describe "addresses" $ do
    it "gives the balance, the whole history and every unspent output of every address" $ \(g, model, _) -> do
      wrong <- forM (addressesOf model) $ \address -> do
        b <- ok (balance g address)
        h <- ok (addressTxs g [address] everyTx)
        n <- ok (addressTxCount g [address])
        u <- ok (addressUnspents g [address] wantAll)
        pure [address | b /= modelBalance model address || h /= modelHistory model address || u /= modelUnspent model
              address || n /= fromIntegral (length (modelHistory model address))]
      concat wrong `shouldBe` []
    it "pages the history of addresses as the store does, from a start, with an offset and a limit" $ \(g, model, _) ->
      property $ forAll (txPageCase model) $ \(addresses, page) -> ioProperty $ do
        found <- ok (addressTxs g addresses page)
        pure (found === modelPage model addresses page)
    it "pages the history of addresses as the store does when the manifest lists some of their keys" $
          \(g, model, _) ->
      property $ forAll (txPageCase model) $ \(addresses, page) -> forAll (sublistOf addresses) $ \listed ->
        ioProperty $ do
          let g' = g {exactKeys = Set.fromList (mapMaybe (keyIn g) listed)}
          found <- ok (addressTxs g' addresses page)
          count <- ok (addressTxCount g' addresses)
          pure (found === modelPage model addresses page .&&. count === modelCount model addresses)
    it "counts the distinct transactions of addresses" $ \(g, model, _) ->
      property $ forAll (txPageCase model) $ \(addresses, _) -> ioProperty $ do
        count <- ok (addressTxCount g addresses)
        pure (count === modelCount model addresses)
    it "pages the unspent outputs of addresses as the store does" $ \(g, model, _) ->
      property $ forAll (pageCase model) $ \(addresses, from, offset, limit) -> ioProperty $ do
        found <- ok (addressUnspents g addresses Want {from, count = offset + limitOr limit})
        let expected = sortOnOrder (concatMap (modelUnspent model) (Set.toList (Set.fromList addresses)))
        pure (cut offset limit found === cut offset limit (pageAt (.block) from expected))
    it "gives nothing for no address" $ \(g, _, _) -> do
      ok (addressTxs g [] everyTx) `shouldReturn` []
      ok (addressTxCount g []) `shouldReturn` 0
    it "gives no transaction and a count of 0 to an address that no block pays, with the key of one that some do" $
          \(g, model, _) -> case addressesOf model of
      a : _ -> do
        let unpaid = madeUpAddress
            collide s' = if Just s' == addressToScriptBS unpaid then keyIn g a else addressKey btcRegTest s'
            g' = g {keyOf = collide}
        ok (addressTxs g' [unpaid] everyTx) `shouldReturn` []
        ok (addressTxCount g' [unpaid]) `shouldReturn` 0
        ok (addressTxs g' [unpaid, a] everyTx) `shouldReturn` modelHistory model a
        ok (addressTxCount g' [a, unpaid]) `shouldReturn` fromIntegral (length (modelHistory model a))
      [] -> expectationFailure "the regtest chain pays no address"

  describe "sharedBy" $
    it "lists a key with two scripts among new outputs, and one whose record is of another script, and no other" $
          \(g, model, _) -> case addressesOf model of
      a : b : _ -> do
        let digestOf address = maybe (error "no script") (encode . sha256) (addressToScriptBS address)
            keyFor address = AddressKey (toShort (BS.take addressKeySize (digestOf address)))
            fresh = AddressKey (toShort (BS.replicate addressKeySize 9))
            other = BS.map complement (digestOf a)
            found outputs = Set.fromList <$> ok (sharedBy g outputs)
        -- the scripts of their own records, and a key that no record has
        found [(keyFor a, digestOf a), (keyFor b, digestOf b), (fresh, BS.replicate 32 9)] `shouldReturn` Set.empty
        -- another script with the key of a record
        found [(keyFor a, other), (keyFor b, digestOf b)] `shouldReturn` Set.singleton (keyFor a)
        -- two scripts with a key that no record has
        found [(fresh, BS.replicate 32 9), (fresh, BS.replicate 32 8)] `shouldReturn` Set.singleton fresh
        -- a key that the generation lists already
        Set.fromList <$> ok (sharedBy g {exactKeys = Set.singleton (keyFor a)} [(keyFor a, other)])
          `shouldReturn` Set.empty
      _ -> expectationFailure "the regtest chain has fewer than two addresses"

  describe "two scripts with one key" $
    it "keeps to the address asked when its record holds another address, and adds both in its balance" $
          \(_, model, index) -> do
      let candidates = [a | a <- addressesOf model, not (null (modelUnspent model a))]
      case candidates of
        a : b : _ -> withShared model index a b $ \shared -> do
          ok (addressUnspents shared [a] wantAll) `shouldReturn` modelUnspent model a
          ok (addressTxs shared [a] everyTx) `shouldReturn` modelHistory model a
          ok (addressTxs shared [a] TxPage {from = Nothing, skip = 0, limit = 1})
            `shouldReturn` take 1 (modelHistory model a)
          ok (addressTxs shared [a] TxPage {from = Nothing, skip = 2, limit = 3})
            `shouldReturn` take 3 (drop 2 (modelHistory model a))
          ok (addressTxCount shared [a]) `shouldReturn` fromIntegral (length (modelHistory model a))
          ok (addressTxCount shared [b]) `shouldReturn` fromIntegral (length (modelHistory model b))
          ok (addressTxCount shared [a, b, a]) `shouldReturn` modelCount model [a, b]
          let union = Set.size (Set.fromList (modelHistory model a <> modelHistory model b))
              added x y = x
                    {confirmed = x.confirmed + y.confirmed, utxo = x.utxo + y.utxo, txs = fromIntegral union,
                          received = x.received + y.received}
          -- the manifest lists the key: the balance is counted on the
          -- exact path
          ok (balance shared a) `shouldReturn` modelBalance model a
          ok (balance shared b) `shouldReturn` modelBalance model b
          -- not listed, the balance alone is the start of the shared
          -- record: both
          let unlisted = shared {exactKeys = Set.empty}
          ok (balance unlisted a) `shouldReturn` (added <$> modelBalance model a <*> modelBalance model b)
          ok (balance unlisted b)
            `shouldReturn` (rename b <$> (added <$> modelBalance model a <*> modelBalance model b))
          ok (addressUnspents shared [b] wantAll) `shouldReturn` modelUnspent model b
          ok (addressTxs shared [b] everyTx) `shouldReturn` modelHistory model b
          ok (addressTxs shared [a, b] everyTx) `shouldReturn` modelPage model [a, b] everyTx
          pages <- generate (vectorOf 100 (txPageWith [a, b] model))
          forM_ pages $ \page -> ok (addressTxs shared [b, a, b] page) `shouldReturn` modelPage model [a, b] page
        _ -> expectationFailure "the regtest chain has fewer than two addresses with unspent outputs"
  where
    limitOr limit = if limit == 0 then maxBound - 1000 else limit
    madeUpAddress =
      either error id (scriptToAddressBS btcRegTest (BS.pack ([0x76, 0xa9, 20] <> replicate 20 7 <> [0x88, 0xac])))
    head' = \case
      x : _ -> x
      [] -> error "an empty list in a test"
    sortOnOrder = sortBy unspentOrder

-- | The key of an address in a generation.
keyIn :: Generation -> Address -> Maybe AddressKey
keyIn g address = addressToScriptBS address >>= g.keyOf

-- | A balance given to another address.
rename :: Address -> Balance -> Balance
rename address x = Balance
      {address, confirmed = x.confirmed, unconfirmed = x.unconfirmed, utxo = x.utxo, txs = x.txs, received =
            x.received}

-- | An id that is not in the chain and has the first 8 bytes of one that
-- is: its other bytes flipped.
fakeId :: TxHash -> TxHash
fakeId txid = either (const txid) id (decode (BS.take 8 bytes <> BS.map complement (BS.drop 8 bytes)))
  where
    bytes = encode txid

-- | The settled files of a folder copied, with the records of two
-- addresses joined into one under the key of the first, as if the scripts
-- of the two had the same key, opened.
withShared :: Model -> FilePath -> Address -> Address -> (Generation -> IO ()) -> IO ()
withShared _ index a b action = withFolderOf [] $ \copy -> do
  names <- listDirectory index
  forM_ names (\name -> copyFile (index </> name) (copy </> name))
  manifest <- either fail pure . decodeManifest =<< BS.readFile (manifestPath copy)
  let file = copy </> fileNameText manifest.addresses.base.records
  bytes <- BS.readFile file
  records <- either fail pure (sequence (chunkRecords (`recordSizeAt` 0) [bytes]))
  datas <- either fail pure (traverse (fmap fst . decodeRecord Base) records)
  let keyA = keyOfAddress a
      keyB = keyOfAddress b
      ra = filter (\d -> d.key == keyA) datas
      rb = filter (\d -> d.key == keyB) datas
  joined <- case (ra, rb) of
    ([x], [y]) -> pure (joinRecords x y)
    _ -> fail "the two addresses do not have one record each"
  let others = [d | d <- datas, d.key /= keyA, d.key /= keyB]
      sorted = sortOn (\d -> d.key) (joined : others)
  encoded <- either fail pure (traverse (encodeRecord Base) sorted)
  (newBytes, keys) <- either fail pure (collect (sortedStream addressKeySize encoded))
  BS.writeFile file newBytes
  BS.writeFile (copy </> fileNameText manifest.addresses.base.keys) (storedKeys keys)
  let base = manifest.addresses.base
  let resized = SortedFile {records = base.records, keys = base.keys, size = BS.length newBytes}
  BS.writeFile (manifestPath copy) (encodeManifest manifest {addresses = manifest.addresses {base = resized}})
  folder <- openBlocksFolder btcRegTest blocksFolder
  -- the script of the second address has the key of the first
  let collide s'
        | Just s' == addressToScriptBS b = Just keyA
        | otherwise = addressKey btcRegTest s'
  -- and the manifest lists the key, as a build lists the keys that two
  -- scripts share
  either (fail . describeOpenFailure) pure =<<
    withGeneration copy folder (\g -> action g {keyOf = collide, exactKeys = Set.insert keyA g.exactKeys})
  where
    keyOfAddress address = maybe (AddressKey mempty) scriptKey (addressToScriptBS address)

-- | One record of two: the totals added, the history and the unspent
-- outputs merged in their orders.
joinRecords :: AddressData -> AddressData -> AddressData
joinRecords x y =
  AddressData
    { key = x.key,
      received = x.received + y.received,
      history = VU.fromList (Set.toDescList (Set.fromList (VU.toList x.history <> VU.toList y.history))),
      unspent = VU.fromList (sortOn (\o -> (Down o.tx, o.position)) (VU.toList x.unspent <> VU.toList y.unspent)),
      spent = VU.empty
    }

-- | A random page: some addresses, a start at a place of the chain or
-- none, an offset and a limit.
pageCase :: Model -> Gen ([Address], Maybe BlockRef, Int, Int)
pageCase model = do
  addresses <- sublistOf (addressesOf model) `suchThat` (not . null) >>= \as -> take <$> choose (1, 3) <*> shuffle as
  from <- oneof [pure Nothing, Just <$> (BlockRef <$> choose (0, 245) <*> elements [0, 1, 2, maxBound])]
  offset <- elements [0, 0, 1, 2, 5]
  limit <- elements [0, 1, 2, 3, 10]
  pure (addresses, from, offset, limit)

-- | Some addresses of the model, one to five, with repeats, and a page of
-- their history: a start at a place of the chain or none, an offset and a
-- limit, both past the end at times.
txPageCase :: Model -> Gen ([Address], TxPage)
txPageCase model = do
  count <- choose (1, 5)
  addresses <- vectorOf count (elements (addressesOf model))
  page <- txPageWith addresses model
  pure (addresses, page)

-- | A page of the history of addresses.
txPageWith :: [Address] -> Model -> Gen TxPage
txPageWith addresses model = do
  let refs = concatMap (map (.block) . modelHistory model) addresses
  from <-
    oneof
      [ pure Nothing,
        Just <$> (BlockRef <$> choose (0, 250) <*> elements [0, 1, 2, maxBound]),
        if null refs then pure Nothing else Just <$> elements refs
      ]
  skip <- elements [0, 0, 1, 2, 5, 17, 1000]
  limit <- elements [0, 1, 2, 3, 10, maxBound]
  pure TxPage {from, skip, limit}

-- | The page of the history of addresses in the model, as the store
-- orders it: newest first, each transaction once.
modelPage :: Model -> [Address] -> TxPage -> [TxRef]
modelPage model addresses page =
  take page.limit (drop page.skip (pageAt (.block) page.from (modelUnion model addresses)))

-- | The distinct transactions of addresses in the model, newest first.
modelUnion :: Model -> [Address] -> [TxRef]
modelUnion model addresses =
  sortOn (\r -> Down (r.block, Down r.txid)) (Set.toList (Set.fromList (concatMap (modelHistory model) addresses)))

-- | The count of the distinct transactions of addresses in the model.
modelCount :: Model -> [Address] -> Word64
modelCount model addresses = fromIntegral (length (modelUnion model addresses))

-- | The readers on made-up chains whose outputs pay a few scripts, so
-- that their addresses share many transactions: the history of
-- addresses, paged, and its count, against the model, with the keys of
-- some of the addresses asked listed for the exact path.
madeUpSpec :: Spec
madeUpSpec = describe "addresses of made-up chains" . modifyMaxSuccess (const 10) $
  it "pages and counts the history of addresses as the model does" $
    property . forAllBlind (choose (5, 40) >>= chain fewScripts) $ \made -> monadicIO $ do
      cases <- pick (vectorOf 40 ((,,) <$> addressCase <*> sublistOf poolAddresses <*> elements [1, 2, 3, 7, 4096]))
      wrong <- run . withFolderOf [] $ \node -> withFolderOf [] $ \out -> do
        writeChain node made
        let settings =
              Settings
                { net = btcRegTest,
                  source = stillFolder node,
                  indexDir = out </> "index",
                  buildDir = out </> "build",
                  dbDir = out </> "db",
                  processors = Just 2,
                  memory = Nothing,
                  margin = 0,
                  bestBlock = Nothing,
                  nodeCoins = Nothing,
                  keepTemporary = False
                }
        _ <- either (fail . Bootstrap.describeFailure) pure =<< bootstrap settings (\_ -> pure ())
        let model = modelOf btcRegTest (zip [1 ..] (map fst made))
        folder <- openBlocksFolder btcRegTest node
        either (fail . describeOpenFailure) pure <=< withGeneration settings.indexDir folder $ \g ->
          fmap concat . forM cases $ \((addresses, page), listed, pieceSize) -> do
            let g' = g {exactKeys = Set.fromList (mapMaybe (keyIn g) listed), pieceSize}
            found <- ok (addressTxs g' addresses page)
            count <- ok (addressTxCount g' addresses)
            pure
              [ (addresses, page, listed, pieceSize)
              | found /= modelPage model addresses page || count /= modelCount model addresses
              ]
      monitor (counterexample (show wrong))
      assert (null wrong)
  where
    hashes = [BS.replicate 20 n | n <- [1 .. 6]]
    -- six keys and two scripts, and now and then any script of the
    -- generator of the bootstrap
    poolScripts =
      [BS.pack [0x76, 0xa9, 20] <> h <> BS.pack [0x88, 0xac] | h <- hashes]
        <> [BS.pack [0xa9, 20] <> h <> BS.singleton 0x87 | h <- take 2 hashes]
    fewScripts = frequency [(8, elements poolScripts), (1, script)]
    poolAddresses = [a | s' <- poolScripts, Right a <- [scriptToAddressBS btcRegTest s']]
    addressCase = do
      count <- choose (1, 5)
      addresses <- vectorOf count (elements poolAddresses)
      from <- oneof [pure Nothing, Just <$> (BlockRef <$> choose (0, 45) <*> elements [0, 1, 2, 3, maxBound])]
      skip <- elements [0, 0, 1, 2, 3, 7, 30, 1000]
      limit <- elements [0, 1, 2, 5, 30, maxBound]
      pure (addresses, TxPage {from, skip, limit})

