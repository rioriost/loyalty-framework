import Lean.Data.Json

namespace LoyaltySpec.WalletConcurrency

open Lean (Json FromJson ToJson fromJson? toJson)

structure Snapshot where
  wallet_seq : Nat
  available_balance : Nat
  deriving DecidableEq, FromJson, ToJson

inductive Mutation where
  | earn (points : Nat)
  | redeem (points : Nat)

def commit (s : Snapshot) (points : Nat) : Snapshot :=
  ⟨s.wallet_seq + 1, points⟩

def post (s : Snapshot) : Mutation → Option Snapshot
  | .earn points => some (commit s (s.available_balance + points))
  | .redeem points => if points ≤ s.available_balance then
      some (commit s (s.available_balance - points)) else none

def postState (s : Snapshot) (m : Mutation) : Snapshot :=
  (post s m).getD s

theorem successful_posts_have_distinct_sequences (s first second : Snapshot)
    (a b : Mutation) (ha : post s a = some first) (hb : post first b = some second) :
    first.wallet_seq = s.wallet_seq + 1 ∧ second.wallet_seq = s.wallet_seq + 2 := by
  have advances (state next : Snapshot) (op : Mutation) (h : post state op = some next) :
      next.wallet_seq = state.wallet_seq + 1 := by
    cases op with
    | earn points => simp [post] at h; subst next; rfl
    | redeem points =>
      by_cases hEnough : points ≤ state.available_balance
      · simp [post, hEnough] at h; subst next; rfl
      · simp [post, hEnough] at h
  exact ⟨advances s first a ha, by rw [advances first second b hb, advances s first a ha]⟩

theorem concurrent_earn_does_not_lose_credit (s : Snapshot) (a b : Nat) :
    (postState (postState s (.earn a)) (.earn b)).available_balance =
    s.available_balance + (a + b) := by simp [postState, post, commit, Nat.add_assoc]

theorem serialized_debits_cannot_overconsume (s : Snapshot) (a b : Nat)
    (canPostFirst : a ≤ s.available_balance) (cannotPostBoth : s.available_balance < a + b) :
    post (postState s (.redeem a)) (.redeem b) = none ∧
    (postState (postState s (.redeem a)) (.redeem b)).available_balance + a = s.available_balance := by
  have h : ¬ b ≤ s.available_balance - a := by omega
  simp [postState, post, commit, canPostFirst, h, Nat.sub_add_cancel canPostFirst]

structure Command where
  kind : String
  points : Nat
  deriving FromJson

private structure Input where
  wallet : Snapshot
  commands : List Command
  deriving FromJson

private def replay (s : Snapshot) (commands : List Command) : Except String (List Json) := do
  match commands with
  | [] => return []
  | c :: rest =>
    let mutation ← match c.kind with
      | "Earn" => pure (.earn c.points : Mutation)
      | "Redeem" => pure (.redeem c.points)
      | other => throw s!"Unsupported concurrency command: {other}"
    let result := post s mutation
    let next := result.getD s
    let observed := Json.mkObj [
      ("status", toJson (if result.isSome then "OK" else "ERROR")),
      ("error_code", toJson (if result.isSome then none else some "INSUFFICIENT_BALANCE")),
      ("wallet_seq", toJson next.wallet_seq),
      ("available_balance", toJson next.available_balance)
    ]
    return observed :: (← replay next rest)

def runReleaseModel (input : Json) : Except String Json := do
  let scenario : Input ← fromJson? input
  return toJson (← replay scenario.wallet scenario.commands)

end LoyaltySpec.WalletConcurrency
