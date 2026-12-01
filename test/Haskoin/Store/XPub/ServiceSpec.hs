-- | The door to the cache of xpubs ('xpubAsk'), in front of a cache that
-- answers as the test says: what a request is told when the job of its
-- xpub is too long, held by another store, done meanwhile, or never done.
module Haskoin.Store.XPub.ServiceSpec (spec) where

import Control.Concurrent (threadDelay)
import Data.ByteString qualified as B
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Haskoin (deriveXPubKey, makeXPrvKey)
import Haskoin.Store.Data (DeriveType (..), XPubSpec (..))
import Haskoin.Store.XPub.Service
import Test.Hspec

-- | Any xpub: the cache of these tests answers the same for all.
anyKey :: XPubSpec
anyKey = XPubSpec {key = deriveXPubKey (either error id (makeXPrvKey (B.replicate 32 7))), deriv = DeriveNormal}

-- | A cache whose indexer gives these answers in turn (the last one for
-- ever), whose job of another store is done after so many waits (never
-- with 'Nothing'), and whose lock says this estimate. It counts the
-- questions to the indexer.
cache :: [Answer] -> Maybe Int -> Maybe Int -> IO (Backend, IO Int)
cache answers doneAfter estimate = do
  asked <- newIORef (0 :: Int)
  waits <- newIORef (0 :: Int)
  let next = atomicModifyIORef' asked (\n -> (n + 1, n))
      answer n = case drop (min n (length answers - 1)) answers of
        a : _ -> a
        [] -> Failed
      backend =
        Backend
          { ask = \_ _ -> answer <$> next,
            await = \_ us -> do
              n <- atomicModifyIORef' waits (\k -> (k + 1, k + 1))
              -- a wait that is not done takes its time, as Redis would
              let done = maybe False (n >=) doneAfter
              if done then return True else False <$ threadDelay us,
            eta = \_ -> return estimate,
            delete = \_ -> return True
          }
  return (backend, readIORef asked)

-- | A door that waits a third of a second at most.
door :: Backend -> XPubs
door b = XPubs {backend = b, patience = 300000}

-- | A door that waits a second and a half: a wait for another store is
-- in pieces of a second, after each of which the indexer is asked again.
patientDoor :: Backend -> XPubs
patientDoor b = XPubs {backend = b, patience = 1500000}

spec :: Spec
spec = describe "the door to the cache of xpubs" $ do
  it "refuses at once a job whose estimate is past the wait, without asking the indexer" $ do
    (b, asked) <- cache [Indexed] Nothing (Just 400000)
    xpubAsk (door b) anyKey `shouldReturn` Refused TooLong 400000
    asked `shouldReturn` 0
  it "gives the answer of the indexer for a job within the wait" $ do
    (b, asked) <- cache [Indexed] Nothing (Just 1000)
    xpubAsk (door b) anyKey `shouldReturn` Indexed
    asked `shouldReturn` 1
  it "refuses at once, with its estimate, a job of another store past the wait" $ do
    (b, _) <- cache [Refused OtherStore 5000000] Nothing Nothing
    xpubAsk (door b) anyKey >>= \case
      Refused OtherStore t -> (t > 4000000 && t <= 5000000) `shouldBe` True
      a -> expectationFailure ("answered " <> show a)
  it "waits for the job of another store within the wait, and has the entry when it is done" $ do
    (b, _) <- cache [Refused OtherStore 100000] (Just 1) Nothing
    xpubAsk (door b) anyKey `shouldReturn` Indexed
  it "asks again when the other store does not finish, and takes what the indexer then says" $ do
    -- the holder died: the second question takes its dibs, and the job runs here
    (b, asked) <- cache [Refused OtherStore 100000, Indexed] Nothing Nothing
    xpubAsk (patientDoor b) anyKey `shouldReturn` Indexed
    asked `shouldReturn` 2
  it "tells a client to come back in a second at least when the other store never finishes" $ do
    (b, _) <- cache [Refused OtherStore 0] Nothing (Just 0)
    xpubAsk (door b) anyKey >>= \case
      Refused OtherStore t -> t `shouldSatisfy` (>= 1000000)
      a -> expectationFailure ("answered " <> show a)
  it "gives a request that waited out the job the estimate of the lock" $ do
    (b, _) <- cache [Refused WaitedOut 1] Nothing (Just 250000)
    xpubAsk (door b) anyKey `shouldReturn` Refused WaitedOut 250000
