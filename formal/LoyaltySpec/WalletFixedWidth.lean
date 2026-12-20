import Lean.Data.Json
import LoyaltySpec.State

namespace LoyaltySpec.WalletFixedWidth

open Lean

def i64Min : Int := -9223372036854775808
def i64Max : Int := 9223372036854775807
def i32Max : Nat := 2147483647

def fitsI64 (value : Int) : Prop := i64Min ≤ value ∧ value ≤ i64Max

instance (value : Int) : Decidable (fitsI64 value) :=
  inferInstanceAs (Decidable (i64Min ≤ value ∧ value ≤ i64Max))

def checkedI64 (value : Int) : Option Int :=
  if fitsI64 value then some value else none

def checkedDeltaSum (deltas : List Int) : Option Int :=
  checkedI64 deltas.sum

theorem checked_delta_sum_exact (deltas : List Int) (value : Int) :
    checkedDeltaSum deltas = some value ↔
      value = deltas.sum ∧ i64Min ≤ deltas.sum ∧ deltas.sum ≤ i64Max := by
  unfold checkedDeltaSum checkedI64
  split <;> simp_all [fitsI64, eq_comm]

theorem checked_wallet_sequence_successor (seq : Nat) :
    checkedI64 (Int.ofNat (seq + 1)) = some (Int.ofNat (seq + 1)) ↔
      seq < i64Max.toNat := by
  unfold checkedI64
  simp [fitsI64, i64Min, i64Max]
  omega

def deltaSum (r : StepResult) : Int := (r.deltas.map (·.delta)).sum

def shortfall (before after : WalletState) : Int :=
  Int.ofNat after.review_debt_total - Int.ofNat before.review_debt_total

def preflightValues (before : WalletState) (rawPoints : Int) (cmd : Command) : List Int :=
  rawPoints ::
    if rawPoints > 0 then
      match cmd with
      | .Redeem _ _ time _ _ => [Int.ofNat (availableBalance before.lots time)]
      | .PartialReturn _ _ _ _ ref _ =>
        match findRedeemRecord ref before.redeem_records with
        | none => []
        | some r => [Int.ofNat ((r.allocs.map (fun a => a.allocated_points - a.returned_points)).sum)]
      | _ => []
    else []

def lotValues (l : PointLot) : List Int :=
  [Int.ofNat l.initial_points, Int.ofNat l.remaining_points, Int.ofNat l.expired_points,
   Int.ofNat l.clawed_back_points, Int.ofNat (l.remaining_points + l.expired_points)]

def postedValues (before after : WalletState) (r : StepResult) : List Int :=
  [Int.ofNat after.wallet_seq, Int.ofNat after.available_balance, Int.ofNat after.review_debt_total,
    shortfall before after, deltaSum r] ++ r.deltas.map (·.delta) ++ after.lots.flatMap lotValues

def allocationCount (r : StepResult) : Nat := r.deltas.countP (fun d => d.reason == "REDEEM_FEFO")

/-- Width checks for fresh commands on posting-generated state. Wallet and lot quantities
    are nonnegative in the mathematical model; SQL writes them as BIGINT. This projection
    assumes valid references, tenant context, representable explicit epochs and no campaign
    or idempotent replay. It is not a model of imports or arbitrary manually edited lots. -/
def mathematicallyRepresentable (before : WalletState) (rawPoints : Int) (cmd : Command) : Prop :=
  let (after, r) := stepFresh before cmd
  cmd.stepNo ≤ i32Max ∧
    (∀ value ∈ preflightValues before rawPoints cmd, fitsI64 value) ∧
    (r.status = "OK" →
      allocationCount r ≤ i32Max ∧ ∀ value ∈ postedValues before after r, fitsI64 value)

def checkedPosting (before : WalletState) (rawPoints : Int) (cmd : Command) :
    Option (WalletState × StepResult) :=
  let (after, r) := stepFresh before cmd
  if decide (cmd.stepNo ≤ i32Max) &&
     (preflightValues before rawPoints cmd).all (fun x => (checkedI64 x).isSome) &&
     (r.status != "OK" || (decide (allocationCount r ≤ i32Max) &&
        (postedValues before after r).all (fun x => (checkedI64 x).isSome))) then
    some (after, r)
  else none

private theorem checked_i64_isSome (value : Int) :
    (checkedI64 value).isSome = true ↔ fitsI64 value := by
  unfold checkedI64
  split <;> simp_all

theorem checked_posting_agrees_with_unbounded (before : WalletState) (rawPoints : Int)
    (cmd : Command) (after : WalletState) (r : StepResult) :
    checkedPosting before rawPoints cmd = some (after, r) ↔
      (after, r) = stepFresh before cmd ∧ mathematicallyRepresentable before rawPoints cmd := by
  unfold checkedPosting mathematicallyRepresentable
  cases stepFresh before cmd with
  | mk projected normalized =>
    simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true', bne, beq_eq_false_iff_ne,
      decide_eq_true_eq, List.all_eq_true, checked_i64_isSome]
    by_cases status : normalized.status = "OK" <;>
      simp [status, eq_comm, and_comm, and_left_comm, and_assoc]

def postingState (before : WalletState) (rawPoints : Int) (cmd : Command) : WalletState :=
  ((checkedPosting before rawPoints cmd).map Prod.fst).getD before

theorem out_of_range_cannot_post (before : WalletState) (rawPoints : Int) (cmd : Command)
    (h : ¬ mathematicallyRepresentable before rawPoints cmd) :
    checkedPosting before rawPoints cmd = none ∧ postingState before rawPoints cmd = before := by
  cases outcome : checkedPosting before rawPoints cmd with
  | none => simp [postingState, outcome]
  | some result =>
    exact False.elim (h ((checked_posting_agrees_with_unbounded _ _ _ _ _).1 outcome).2)

private structure RawCommand where
  kind : String
  idempotency_key : String
  tx_time : Nat
  tx_id : String
  points : Option Int
  lot_id : Option String
  expires_at : Option Nat
  ref_tx_id : Option String
  target_lot_id : Option String
  step : Option Nat
  deriving FromJson

private def RawCommand.pointOperand (c : RawCommand) : Int := c.points.getD 0

private def RawCommand.command (c : RawCommand) : Except String Command :=
  let step := c.step.getD 1
  let points := c.pointOperand
  let ref := c.ref_tx_id.getD ""
  match c.kind with
  | "Earn" => do
    let some expiresAt := c.expires_at | throw "Earn requires an explicit expires_at"
    let some lot := c.lot_id | throw "Earn requires an explicit lot_id"
    return .Earn step c.idempotency_key c.tx_time c.tx_id lot points.toNat expiresAt
  | "Redeem" => pure (.Redeem step c.idempotency_key c.tx_time c.tx_id points.toNat)
  | "PartialReturn" =>
    pure (.PartialReturn step c.idempotency_key c.tx_time c.tx_id ref points.toNat)
  | "Clawback" =>
    pure (.Clawback step c.idempotency_key c.tx_time c.tx_id ref (c.target_lot_id.getD "") points.toNat)
  | "AdminAdjust" => do
    let some expiresAt := c.expires_at | throw "AdminAdjust requires an explicit expires_at"
    let some lot := c.lot_id | throw "AdminAdjust requires an explicit lot_id"
    return .AdminAdjust step c.idempotency_key c.tx_time c.tx_id lot points expiresAt
  | "ExpireSweep" => pure (.ExpireSweep step c.idempotency_key c.tx_time c.tx_id)
  | kind => throw s!"Unsupported fixed-width command: {kind}"

private structure RawCase where
  id : String
  seed : Array RawCommand
  commands : Array RawCommand
  seed_wallet_seq : Option Nat := none
  deriving FromJson

private def lotJson (l : PointLot) : Json :=
  Json.mkObj [("lot_id", toJson l.lot_id), ("earned_at", toJson l.earned_at),
    ("expires_at", toJson l.expires_at), ("initial_points", toJson l.initial_points),
    ("remaining_points", toJson l.remaining_points), ("expired_points", toJson l.expired_points)]

private def deltaJson (d : DeltaEntry) : Json :=
  Json.mkObj [("lot_id", toJson d.lot_id), ("delta", toJson d.delta), ("reason", toJson d.reason)]

private def allocJson (a : RedeemAlloc) (index : Nat) : Json :=
  Json.mkObj [("lot_id", toJson a.lot_id), ("alloc_seq", toJson (index + 1)),
    ("delta", toJson (-(Int.ofNat a.allocated_points))),
    ("returnable_remaining", toJson (a.allocated_points - a.returned_points))]

private def resultJson (before after : WalletState) (r : StepResult) : Json :=
  let posted := r.status == "OK"
  Json.mkObj [("step", toJson r.step), ("status", toJson r.status), ("error_code", toJson r.error_code),
    ("wallet_seq", toJson r.wallet_seq), ("available_balance", toJson r.available_balance),
    ("review_debt_total", toJson r.review_debt_total), ("lots", toJson (r.lots.map lotJson)),
    ("deltas", toJson (r.deltas.map deltaJson)),
    ("clawed_back_points", Json.mkObj (r.lots.map fun l => (l.lot_id, toJson l.clawed_back_points))),
    ("allocations", Json.mkObj (after.redeem_records.map fun redeem =>
      (redeem.tx_id, toJson (redeem.allocs.enum.map fun (index, alloc) => allocJson alloc index)))),
    ("net_points", if posted then toJson (deltaSum r) else Json.null),
    ("review_shortfall", if posted then toJson (shortfall before after) else Json.null)]

private def runCase (raw : RawCase) : Except String Json := do
  let mut state : WalletState := {}
  let mut seedResults := #[]
  for seed in raw.seed do
    let cmd ← seed.command
    let some (next, r) := checkedPosting state seed.pointOperand cmd
      | throw s!"Seed range failure for {raw.id}: {seed.tx_id}"
    unless r.status = "OK" do
      throw s!"Seed business rejection for {raw.id}: {seed.tx_id}"
    seedResults := seedResults.push (resultJson state next r)
    state := next
  if let some seq := raw.seed_wallet_seq then
    unless !raw.seed.isEmpty && fitsI64 (Int.ofNat seq) do
      throw "The sequence fixture requires an existing wallet and representable sequence"
    state := { state with wallet_seq := seq }
  let mut results := #[]
  for rawCmd in raw.commands do
    let cmd ← rawCmd.command
    match checkedPosting state rawCmd.pointOperand cmd with
    | none => results := results.push (Json.mkObj [("sqlstate", toJson "22003")])
    | some (next, r) =>
      results := results.push (resultJson state next r)
      state := next
  return Json.mkObj [("id", toJson raw.id), ("seed_results", toJson seedResults),
    ("results", toJson results)]

def runReleaseModel (input : Json) : Except String Json := do
  let cases : Array RawCase ← fromJson? input
  return toJson (← cases.mapM runCase)

end LoyaltySpec.WalletFixedWidth
