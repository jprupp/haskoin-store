-- | The modules of the handlers read nothing but the pinned state of their
-- request ("Haskoin.Store.Web.Pinned"): none of them imports a module that
-- could read the database, Redis, the fleet, the node or the store as it
-- is now. The types give a handler no such value; this keeps a handler
-- from importing a way to make one.
module Haskoin.Store.Web.PinnedSpec (spec) where

import Data.List (isPrefixOf, sort, (\\))
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import System.Directory (listDirectory)
import System.FilePath (takeBaseName, takeExtension, (</>))
import Test.Hspec

-- | The modules of the handlers, and those that they share.
handlers :: [String]
handlers =
  [ "Addresses",
    "Binfo",
    "BinfoParts",
    "Blocks",
    "DocsHead",
    "Events",
    "Exposure",
    "Finish",
    "Mempool",
    "Paging",
    "Pieces",
    "Pinned",
    "Preparing",
    "Publish",
    "State",
    "Transactions",
    "XPubs"
  ]

-- | The other modules of the web server, which may read the store: the
-- server, which makes the pinned state; the reports of the store's own
-- state; the line of requests; the listening socket; the send to the node;
-- and the certificates that the requests for prices trust, which serve no
-- request.
others :: [String]
others = ["Admission", "Certificates", "Config", "Congestion", "Health", "Listen", "ToNode"]

-- | The modules of the store that a module of the handlers may import:
-- one another, and modules of types and pure functions that hold no way
-- to read the store ("Haskoin.Store.Common" has the queries as a record
-- of functions, t'Haskoin.Store.Common.StoreRead', and makes none of a
-- database; "Haskoin.Store.ChainView" is such a record too, and the only
-- one made is of a reader of a request; "Haskoin.Store.Database.RefPage"
-- has the type of a page read already and writes its JSON). Any other
-- module of the store is refused, a new one included: those that read the
-- database, Redis, the fleet or the node, and the server and its
-- configuration, which hold the store.
allowed :: [String]
allowed =
  [ "Haskoin.Store.BlockHead",
    "Haskoin.Store.ChainView",
    "Haskoin.Store.Codec",
    "Haskoin.Store.Common",
    "Haskoin.Store.Data",
    "Haskoin.Store.Database.RefPage",
    "Haskoin.Store.Exception",
    "Haskoin.Store.Log",
    "Haskoin.Store.NodeHealth",
    "Haskoin.Store.WebCommon",
    "Haskoin.Store.Web.Admission"
  ]
    <> map ("Haskoin.Store.Web." <>) handlers

-- | Whether a module imported by a module of the handlers is refused: a
-- module of the store not allowed, the RPC of a node, or a client of
-- Redis or sediment. The endpoints of haskoin-core
-- (@Haskoin.Store.Api.*@) are allowed: they are values that say a route.
refused :: String -> Bool
refused m
  | under "Haskoin.Store.Api" m = False
  | under "Haskoin.Store" m = m `notElem` allowed
  | otherwise = any (`under` m) ["Haskoin.Bitcoind", "Database.Redis", "Sediment"]

-- | The modules that a source file imports.
imports :: T.Text -> [String]
imports = mapMaybe imported . T.lines
  where
    imported l = case T.words l of
      "import" : "qualified" : m : _ -> Just (T.unpack m)
      "import" : m : _ -> Just (T.unpack m)
      _ -> Nothing

-- | Whether a module is one of a name, or under it.
under :: String -> String -> Bool
under name m = m == name || (name <> ".") `isPrefixOf` m

spec :: Spec
spec = describe "the modules of the handlers" $ do
  it "are every module of the web server but the ones that may read the store" $ do
    files <- listDirectory "src/Haskoin/Store/Web"
    let modules = sort [takeBaseName f | f <- files, takeExtension f == ".hs"]
    (modules \\ (handlers <> others), (handlers <> others) \\ modules) `shouldBe` ([], [])
  it "import no module of the store but those of types and pure functions, and no client of a database" $ do
    found <- mapM bad handlers
    concat found `shouldBe` []
  where
    bad name = do
      source <- T.readFile ("src/Haskoin/Store/Web" </> name <> ".hs")
      return [(name, m) | m <- imports source, refused m]
