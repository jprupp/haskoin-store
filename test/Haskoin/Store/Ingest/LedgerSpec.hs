-- | What the ledger of the path into the pool guarantees
-- ("Haskoin.Store.Ingest.Ledger"), T1 and T2 of
-- @docs\/mempool-ingestion.md@, as properties over random sequences of
-- every function that changes a ledger. They replace the refinement types
-- that Liquid Haskell once checked of the same functions. Each was seen to
-- fail with a fault put into the ledger once: 'put' without its check of
-- the room, and 'leave' that forgot to say so.
module Haskoin.Store.Ingest.LedgerSpec (spec) where

import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Haskoin.Store.Ingest.Ledger
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, elements, forAll, listOf, oneof)

-- | A ledger of peers, ids and bodies that are small numbers.
type Small = Ledger Int Int Int

-- | A call that changes a ledger.
data Call
  = Put Int (Place Int Int Int)
  | Retarget Int (Place Int Int Int)
  | Rehold Int (Hold Int)
  | Retime
  | Leave Int End
  deriving (Show)

ident :: Gen Int
ident = chooseInt (0, 7)

place :: Gen (Place Int Int Int)
place =
  oneof
    [ Wanted . Map.fromList <$> listOf ((,) <$> chooseInt (0, 2) <*> chooseInt (0, 9)),
      Asked <$> chooseInt (0, 2) <*> chooseInt (0, 9) <*> (Set.fromList <$> listOf (chooseInt (0, 2))),
      Held <$> chooseInt (0, 9) <*> chooseInt (0, 9) <*> hold
    ]

hold :: Gen (Hold Int)
hold =
  oneof
    [ pure Ready,
      pure Offering,
      Waiting . Set.fromList <$> listOf ident <*> chooseInt (0, 9),
      pure Later,
      Doubted <$> chooseInt (0, 9)
    ]

call :: Gen Call
call =
  oneof
    [ Put <$> ident <*> place,
      Put <$> ident <*> place,
      Retarget <$> ident <*> place,
      Rehold <$> ident <*> hold,
      pure Retime,
      Leave <$> ident <*> elements [Done, GaveUp NoRoom, GaveUp PeerGone]
    ]

-- | What a call must do to the ids that have a place, and what it says,
-- or a fault.
judge :: Small -> Call -> (Small, [String])
judge l c = case c of
  Put h p -> case put h p l of
    Just l' -> (l', [ "put did not add only its id" | keys l' /= Set.insert h (keys l) ])
    Nothing -> (l, [])
  Retarget h p -> kept (retarget h p l)
  Rehold h x -> kept (rehold h x l)
  Retime -> kept (retime (+ 1) l)
  Leave h end -> case leave h end l [Sweep 9] of
    (l', said) ->
      ( l',
        [ "leave did not take only its id" | keys l' /= Set.delete h (keys l) ]
          <> [ "leave did not say so" | said /= [Gone h end, Sweep 9] ]
      )
  where
    kept l' = (l', [ "an id lost or got a place" | keys l' /= keys l ])

keys :: Small -> Set.Set Int
keys = Map.keysSet . placesOf

-- | The bounds, and that the count of what is held is what the places say.
bounded :: Int -> Int -> Small -> [String]
bounded room heldRoom l =
  [ "more ids than the room" | Map.size (placesOf l) > room ]
    <> [ "more held than the room" | heldOf l > heldRoom ]
    <> [ "held miscounted" | heldOf l /= length [() | Held {} <- Map.elems (placesOf l)] ]

spec :: Spec
spec = describe "the ledger of the path into the pool" $ do
  prop "keeps every id but through put and leave, and leave says so (T1)" $
    forAll (listOf call) $ \calls -> do
      let go (l, faults) x = let (l', more) = judge l x in (l', faults <> more)
      snd (foldl' go (newLedger 5 3, []) calls) `shouldBe` []
  prop "holds no more ids, nor transactions held, than its room (T2)" $
    forAll (chooseInt (0, 6)) $ \room -> forAll (chooseInt (0, 4)) $ \heldRoom ->
      forAll (listOf call) $ \calls -> do
        let ledgers = scanl (\l x -> fst (judge l x)) (newLedger room heldRoom) calls
        concatMap (bounded room heldRoom) ledgers `shouldBe` []
  it "refuses a new id when the room is full, and a body when that room is" $ do
    case put 1 (Wanted Map.empty) (newLedger 1 0 :: Small) of
      Nothing -> expectationFailure "No room for the first id"
      Just one -> do
        fmap keys (put 2 (Wanted Map.empty) one) `shouldBe` Nothing
        fmap keys (put 1 (Held 0 0 Ready) one) `shouldBe` Nothing
