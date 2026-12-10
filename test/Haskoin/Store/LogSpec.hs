-- | The lines of the log, and their priority for the journal
-- ("Haskoin.Store.Log"): the journal shows what the store logs at the
-- level that it logged it, and a terminal or a file gets plain lines.
module Haskoin.Store.LogSpec (spec) where

import Data.ByteString.Char8 qualified as C
import Data.IORef (modifyIORef', newIORef, readIORef)
import Haskoin.Store.Log
import System.Log.FastLogger (fromLogStr)
import Test.Hspec

spec :: Spec
spec = describe "Haskoin.Store.Log" $ do
  it "marks each level for the journal as syslog does: 7 debug, 6 information, 4 warning, 3 error" $ do
    linesOf True (map fst levels')
      `shouldReturn` [C.pack m <> "[" <> C.pack n <> "#Test] x\n" | (_, (m, n)) <- levels']
    -- an error must show under `journalctl -p warning`, information not
    mapM_ (\(l, p) -> fromLogStr (priorityMark l) `shouldBe` C.pack p) marks
  it "writes plain lines when the journal does not read them" $
    linesOf False (map fst levels')
      `shouldReturn` [C.pack ("[" <> n <> "#Test] x\n") | (_, (_, n)) <- levels']
  where
    levels' =
      [ (LevelDebug, ("<7>", "Debug")),
        (LevelInfo, ("<6>", "Info")),
        (LevelWarn, ("<4>", "Warn")),
        (LevelError, ("<3>", "Error"))
      ]
    marks = [(l, m) | (l, (m, _)) <- levels']
    linesOf on ls = do
      seen <- newIORef []
      let push l = modifyIORef' seen (fromLogStr l :)
          logger = Logger {level = LevelDebug, source = "Test", priorities = on, push}
      mapM_ (\l -> logAt l logger "x") ls
      reverse <$> readIORef seen
