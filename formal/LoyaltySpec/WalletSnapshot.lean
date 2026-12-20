import Lean.Data.Json

namespace LoyaltySpec.WalletSnapshot

open Lean (Json FromJson ToJson fromJson? toJson)

structure Lot where
  lot_id : String
  earned_at : Nat
  expires_at : Nat
  remaining_points : Nat
  deriving DecidableEq, FromJson, ToJson

structure Transaction where
  tx_id : String
  wallet_seq : Nat
  deriving FromJson, ToJson

structure Snapshot where
  wallet_seq : Nat
  lots : List Lot
  recent_transactions : List Transaction
  deriving FromJson

structure View extends Snapshot where
  available_balance : Nat
  fefo_lots : List Lot
  deriving ToJson

def spendable (asOf : Nat) (lot : Lot) : Bool :=
  decide (0 < lot.remaining_points ∧ asOf < lot.expires_at)

def project (asOf : Nat) (snapshot : Snapshot) : View :=
  let active := snapshot.lots.filter (spendable asOf)
  ⟨snapshot, (active.map Lot.remaining_points).sum, active⟩

inductive Cut where
  | before
  | after

def read (asOf : Nat) (before after : Snapshot) : Cut → View
  | .before => project asOf before
  | .after => project asOf after

theorem read_one_revision (asOf : Nat) (before after : Snapshot) (cut : Cut) :
    (read asOf before after cut).toSnapshot = before ∨
    (read asOf before after cut).toSnapshot = after := by
  cases cut
  · exact Or.inl rfl
  · exact Or.inr rfl

theorem read_spendable_balance (asOf : Nat) (before after : Snapshot) (cut : Cut) :
    let view := read asOf before after cut
    (∀ lot, lot ∈ view.fefo_lots ↔
      lot ∈ view.lots ∧ 0 < lot.remaining_points ∧ asOf < lot.expires_at) ∧
    view.available_balance = (view.fefo_lots.map Lot.remaining_points).sum := by
  have consistent (snapshot : Snapshot) :
      (∀ lot, lot ∈ (project asOf snapshot).fefo_lots ↔
        lot ∈ (project asOf snapshot).lots ∧ 0 < lot.remaining_points ∧ asOf < lot.expires_at) ∧
      (project asOf snapshot).available_balance =
        ((project asOf snapshot).fefo_lots.map Lot.remaining_points).sum := by
    constructor
    · intro lot
      simp [project, spendable]
    · rfl
  cases cut
  · exact consistent before
  · exact consistent after

private structure Input where
  as_of : Nat
  before : Snapshot
  after : Snapshot
  deriving FromJson

def runReleaseModel (input : Json) : Except String Json := do
  let scenario : Input ← fromJson? input
  return toJson ([Cut.before, Cut.after].map (read scenario.as_of scenario.before scenario.after))

end LoyaltySpec.WalletSnapshot
