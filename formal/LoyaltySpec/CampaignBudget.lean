import Lean.Data.Json

namespace LoyaltySpec.CampaignBudget

open Lean (FromJson Json ToJson fromJson? toJson)

/- One tenant and campaign, with wallet-valid positive earns and retained receipts.
The mapping supplies the index selected by PostgreSQL; it does not model its hash or locking. -/

structure Window where
  starts_at : Int
  ends_at : Int
  deriving FromJson

def Window.active (w : Window) (now : Int) : Prop :=
  w.starts_at ≤ now ∧ now < w.ends_at

instance (w : Window) (now : Int) : Decidable (w.active now) :=
  inferInstanceAs (Decidable (w.starts_at ≤ now ∧ now < w.ends_at))

/-- The request identity for this subset of campaign earns excludes the trace step and clock. -/
structure Request where
  wallet_id : String
  tx_id : String
  lot_id : String
  expires_at : Int
  points : Nat
  deriving DecidableEq, FromJson

structure Command where
  idempotency_key : String
  tx_time : Int
  request : Request
  deriving FromJson

structure State where
  remaining : Nat → Option Nat
  receipt : String → Option Request

inductive Outcome where
  | posted | replay | conflict | inactive | exhausted
  deriving DecidableEq

def debit (s : State) (c : Command) (shard before : Nat) : State :=
  { remaining := fun i => if i = shard then some (before - c.request.points) else s.remaining i
    receipt := fun key => if key = c.idempotency_key then some c.request else s.receipt key }

def step (shardOf : String → Nat) (w : Window) (s : State) (c : Command) : Outcome × State :=
  match s.receipt c.idempotency_key with
  | some prior => (if prior = c.request then .replay else .conflict, s)
  | none =>
    if w.active c.tx_time then
      let shard := shardOf c.request.wallet_id
      match s.remaining shard with
      | some before =>
        if c.request.points ≤ before then (.posted, debit s c shard before) else (.exhausted, s)
      | none => (.exhausted, s)
    else (.inactive, s)

theorem posted_spec (shardOf : String → Nat) (w : Window) (s : State) (c : Command) :
    (step shardOf w s c).1 = .posted ↔
      s.receipt c.idempotency_key = none ∧ w.starts_at ≤ c.tx_time ∧ c.tx_time < w.ends_at ∧
      ∃ before after, s.remaining (shardOf c.request.wallet_id) = some before ∧
        (step shardOf w s c).2.remaining (shardOf c.request.wallet_id) = some after ∧
        after + c.request.points = before := by
  cases hr : s.receipt c.idempotency_key with
  | some prior => by_cases he : prior = c.request <;> simp [step, hr, he]
  | none =>
    by_cases ht : w.active c.tx_time
    · rcases ht with ⟨hs, he⟩
      cases hb : s.remaining (shardOf c.request.wallet_id) with
      | none => simp [step, hr, hb, Window.active, hs, he]
      | some before =>
        by_cases hp : c.request.points ≤ before
        · simp [step, hr, hb, Window.active, hs, he, hp, debit, Nat.sub_add_cancel hp]
        · simp [step, hr, hb, Window.active, hs, he, hp]
          omega
    · simp [step, hr, ht]
      exact fun hs he _ _ _ _ _ => ht ⟨hs, he⟩

theorem sibling_unchanged (shardOf : String → Nat) (w : Window) (s : State) (c : Command)
    (i : Nat) (hi : i ≠ shardOf c.request.wallet_id) :
    (step shardOf w s c).2.remaining i = s.remaining i := by
  cases hr : s.receipt c.idempotency_key with
  | some prior => simp [step, hr]
  | none =>
    by_cases ht : w.active c.tx_time
    · cases hb : s.remaining (shardOf c.request.wallet_id) with
      | none => simp [step, hr, ht, hb]
      | some before =>
        by_cases hp : c.request.points ≤ before <;> simp [step, hr, ht, hb, hp, debit, hi]
    · simp [step, hr, ht]

theorem uncharged_preserves_state (shardOf : String → Nat) (w : Window) (s : State)
    (c : Command) (h : (step shardOf w s c).1 ≠ .posted) :
    (step shardOf w s c).2 = s := by
  cases hr : s.receipt c.idempotency_key with
  | some prior => simp [step, hr]
  | none =>
    by_cases ht : w.active c.tx_time
    · cases hb : s.remaining (shardOf c.request.wallet_id) with
      | none => simp [step, hr, ht, hb]
      | some before =>
        by_cases hp : c.request.points ≤ before
        · simp [step, hr, ht, hb, hp] at h
        · simp [step, hr, ht, hb, hp]
    · simp [step, hr, ht]

theorem fresh_inactive_rejected (shardOf : String → Nat) (w : Window) (s : State)
    (c : Command) (fresh : s.receipt c.idempotency_key = none)
    (outside : c.tx_time < w.starts_at ∨ w.ends_at ≤ c.tx_time) :
    step shardOf w s c = (.inactive, s) := by
  have hn : ¬ w.active c.tx_time := by
    unfold Window.active
    omega
  simp [step, fresh, hn]

theorem fresh_exhausted_rejected (shardOf : String → Nat) (w : Window) (s : State)
    (c : Command) (fresh : s.receipt c.idempotency_key = none) (active : w.active c.tx_time)
    (short : ∀ before, s.remaining (shardOf c.request.wallet_id) = some before →
      before < c.request.points) :
    step shardOf w s c = (.exhausted, s) := by
  cases hb : s.remaining (shardOf c.request.wallet_id) with
  | none => simp [step, fresh, active, hb]
  | some before => simp [step, fresh, active, hb, Nat.not_le.mpr (short before hb)]

def balance (s : State) (i : Nat) : Nat :=
  (s.remaining i).getD 0

def charged (shardOf : String → Nat) (i : Nat) (c : Command) (o : Outcome) : Nat :=
  if o = .posted ∧ i = shardOf c.request.wallet_id then c.request.points else 0

private theorem step_shard_conservation (shardOf : String → Nat) (w : Window) (s : State)
    (c : Command) (i : Nat) :
    balance (step shardOf w s c).2 i + charged shardOf i c (step shardOf w s c).1 = balance s i := by
  by_cases h : (step shardOf w s c).1 = .posted
  · by_cases hi : i = shardOf c.request.wallet_id
    · obtain ⟨_, _, _, before, after, hb, ha, hsum⟩ := (posted_spec shardOf w s c).mp h
      simpa [charged, balance, h, hi, hb, ha] using hsum
    · simp [charged, balance, hi, sibling_unchanged shardOf w s c i hi]
  · simp [charged, h, uncharged_preserves_state shardOf w s c h]

structure Observation where
  command : Command
  outcome : Outcome
  state : State

def run (shardOf : String → Nat) (w : Window) (s : State) :
    List Command → State × List Observation
  | [] => (s, [])
  | c :: rest =>
    let (outcome, state) := step shardOf w s c
    let (final, following) := run shardOf w state rest
    (final, ⟨c, outcome, state⟩ :: following)

private theorem step_preserves_receipt (shardOf : String → Nat) (w : Window) (s : State)
    (c : Command) (key : String) (prior : Request) (h : s.receipt key = some prior) :
    (step shardOf w s c).2.receipt key = some prior := by
  by_cases hk : key = c.idempotency_key
  · subst key
    simp [step, h]
  · cases hr : s.receipt c.idempotency_key with
    | some r => simp [step, hr, h]
    | none =>
      by_cases ht : w.active c.tx_time
      · cases hb : s.remaining (shardOf c.request.wallet_id) with
        | none => simp [step, hr, ht, hb, h]
        | some before =>
          by_cases hp : c.request.points ≤ before <;> simp [step, hr, ht, hb, hp, debit, hk, h]
      · simp [step, hr, ht, h]

private theorem run_preserves_receipt (shardOf : String → Nat) (w : Window) (s : State)
    (commands : List Command) (key : String) (prior : Request)
    (h : s.receipt key = some prior) :
    (run shardOf w s commands).1.receipt key = some prior := by
  induction commands generalizing s with
  | nil => exact h
  | cons c rest ih =>
    exact ih _ (step_preserves_receipt shardOf w s c key prior h)

theorem exact_retry_after_post (shardOf : String → Nat) (w : Window) (s : State)
    (c retry : Command) (intervening : List Command) (posted : (step shardOf w s c).1 = .posted)
    (same_key : retry.idempotency_key = c.idempotency_key) (same_request : retry.request = c.request) :
    let current := (run shardOf w (step shardOf w s c).2 intervening).1
    step shardOf w current retry = (.replay, current) := by
  obtain ⟨hr, hs, he, before, after, hb, _, hsum⟩ := (posted_spec shardOf w s c).mp posted
  have hp : c.request.points ≤ before := by omega
  have installed : (step shardOf w s c).2.receipt c.idempotency_key = some c.request := by
    simp [step, Window.active, hr, hs, he, hb, hp, debit]
  have retained := run_preserves_receipt shardOf w _ intervening c.idempotency_key c.request installed
  have replay (t : State) (h : t.receipt retry.idempotency_key = some retry.request) :
      step shardOf w t retry = (.replay, t) := by
    simp [step, h]
  exact replay _ (by simpa only [same_key, same_request] using retained)

def totalCharged (shardOf : String → Nat) (i : Nat) (observations : List Observation) : Nat :=
  (observations.map (fun o => charged shardOf i o.command o.outcome)).sum

/-- For every shard and trace (including any prefix), no more than its initial balance can be charged. -/
theorem trace_shard_conservation (shardOf : String → Nat) (w : Window) (s : State)
    (commands : List Command) (i : Nat) :
    balance (run shardOf w s commands).1 i +
      totalCharged shardOf i (run shardOf w s commands).2 = balance s i := by
  induction commands generalizing s with
  | nil => simp [run, totalCharged]
  | cons c rest ih =>
    have ht := ih (step shardOf w s c).2
    have hs := step_shard_conservation shardOf w s c i
    simp only [run, totalCharged, List.map_cons, List.sum_cons]
    unfold totalCharged at ht
    omega

private structure Shard where
  shard_id : Nat
  remaining_points : Nat
  deriving FromJson, ToJson

private structure ModelInput where
  window : Window
  wallet_id : String
  selected_shard : Nat
  shards : List Shard
  commands : List Command
  deriving FromJson

private def outcomeName : Outcome → String
  | .posted => "posted"
  | .replay => "replay"
  | .conflict => "conflict"
  | .inactive => "inactive"
  | .exhausted => "exhausted"

def runReleaseModel (input : Json) : Except String Json := do
  let args : ModelInput ← fromJson? input
  let ids := args.shards.map (·.shard_id)
  unless ids.length == ids.eraseDups.length do
    throw "Duplicate campaign shard"
  unless args.commands.all (fun c => c.request.wallet_id == args.wallet_id && c.request.points > 0) do
    throw "Expected positive campaign earns for the specified wallet"
  let s : State := {
    remaining := fun i => (args.shards.find? (·.shard_id == i)).map (·.remaining_points)
    receipt := fun _ => none }
  let (_, observations) := run (fun _ => args.selected_shard) args.window s args.commands
  let steps := observations.map fun o =>
    let shards := ids.filterMap fun i => (o.state.remaining i).map fun r => (⟨i, r⟩ : Shard)
    Json.mkObj [("outcome", toJson (outcomeName o.outcome)), ("shards", toJson shards)]
  return Json.mkObj [("steps", toJson steps)]

end LoyaltySpec.CampaignBudget
