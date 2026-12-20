import Lean.Data.Json

namespace LoyaltySpec.DurableReceipt

open Lean (Json FromJson ToJson fromJson? toJson)

-- The model treats the key as the decoded identity and the body digest as opaque.
-- Conformance checks the concrete SHA-256 keys, digests, and Table timestamps.
structure Identity where
  tenant_id : String
  event_id : String
  deriving DecidableEq, FromJson, ToJson

structure Delivery where
  identity : Identity
  key_identity : Identity
  payload_sha256 : String
  deriving FromJson

structure Receipt where
  identity : Identity
  payload_sha256 : String
  first_received_at_step : Nat
  deriving ToJson

structure State where
  receipts : List Receipt := []
  storageOnline : Bool := true
  receiverGeneration : Nat := 0

def findReceipt (identity : Identity) (receipts : List Receipt) : Option Receipt :=
  receipts.find? fun row => decide (row.identity = identity)

private theorem find_new_receipt (receipts : List Receipt) (identity : Identity)
    (digest : String) (step : Nat) :
    findReceipt identity (⟨identity, digest, step⟩ :: receipts) = some ⟨identity, digest, step⟩ := by
  simp [findReceipt]

def restartReceiver (state : State) : State :=
  { state with receiverGeneration := state.receiverGeneration + 1 }

def deliver (state : State) (step : Nat) (request : Delivery) : Nat × State :=
  if request.key_identity ≠ request.identity then (400, state)
  else if !state.storageOnline then (503, state)
  else match findReceipt request.identity state.receipts with
  | none =>
    (201, { state with
      receipts := ⟨request.identity, request.payload_sha256, step⟩ :: state.receipts })
  | some existing =>
    (if existing.payload_sha256 = request.payload_sha256 then 204 else 409, state)

def acknowledged (status : Nat) : Prop :=
  200 ≤ status ∧ status < 300

theorem other_tenant_key_rejected (state : State) (step : Nat) (request : Delivery)
    (otherTenant : request.key_identity.tenant_id ≠ request.identity.tenant_id) :
    deliver state step request = (400, state) := by
  have wrongKey : request.key_identity ≠ request.identity :=
    fun equal => otherTenant (congrArg Identity.tenant_id equal)
  simp [deliver, wrongKey]

theorem different_tenant_receipts_are_independent (rows : List Receipt) (row : Receipt)
    (identity : Identity) (otherTenant : row.identity.tenant_id ≠ identity.tenant_id) :
    findReceipt identity (row :: rows) = findReceipt identity rows := by
  have different : row.identity ≠ identity :=
    fun equal => otherTenant (congrArg Identity.tenant_id equal)
  simp [findReceipt, different]

theorem duplicate_preserves_first_receipt_after_restart (state : State)
    (firstStep retryStep : Nat) (request : Delivery)
    (bound : request.key_identity = request.identity) (online : state.storageOnline = true)
    (new : findReceipt request.identity state.receipts = none) :
    let first := (deliver state firstStep request).2
    deliver (restartReceiver first) retryStep request = (204, restartReceiver first) ∧
    findReceipt request.identity (restartReceiver first).receipts =
      some ⟨request.identity, request.payload_sha256, firstStep⟩ := by
  simp [deliver, restartReceiver, bound, online, new, find_new_receipt]

theorem changed_payload_rejected (state : State) (step : Nat) (request : Delivery)
    (row : Receipt) (bound : request.key_identity = request.identity)
    (online : state.storageOnline = true)
    (persisted : findReceipt request.identity state.receipts = some row)
    (changed : row.payload_sha256 ≠ request.payload_sha256) :
    deliver state step request = (409, state) := by
  simp [deliver, bound, online, persisted, changed]

theorem storage_failure_is_not_acknowledgment (state : State) (step : Nat) (request : Delivery)
    (bound : request.key_identity = request.identity) (offline : state.storageOnline = false) :
    ¬ acknowledged (deliver state step request).1 ∧ (deliver state step request).2 = state := by
  simp [deliver, bound, offline, acknowledged]

theorem acknowledgment_requires_matching_receipt (state : State) (step : Nat)
    (request : Delivery) (ack : acknowledged (deliver state step request).1) :
    request.key_identity = request.identity ∧
    ∃ row, findReceipt request.identity (deliver state step request).2.receipts = some row ∧
      row.payload_sha256 = request.payload_sha256 := by
  by_cases bound : request.key_identity = request.identity
  · cases online : state.storageOnline
    · simp [deliver, bound, online, acknowledged] at ack
    · cases persisted : findReceipt request.identity state.receipts with
      | none =>
        refine ⟨bound, ⟨request.identity, request.payload_sha256, step⟩, ?_, rfl⟩
        simp [deliver, bound, online, persisted, find_new_receipt]
      | some row =>
        by_cases same : row.payload_sha256 = request.payload_sha256
        · exact ⟨bound, row, by simp [deliver, bound, online, persisted, same], same⟩
        · simp [deliver, bound, online, persisted, same, acknowledged] at ack
  · simp [deliver, bound, acknowledged] at ack

private structure Input where
  protocol_version : Nat
  case_id : String
  steps : List Json
  deriving FromJson

private structure StepView where
  status : Option Nat
  receipts : Option (List Receipt)
  deriving ToJson

private def State.step (state : State) (number : Nat) (step : Json) :
    Except String (State × StepView) := do
  let op ← (← step.getObjVal? "op").getStr?
  let (status, next) ← match op with
    | "deliver" => do
      let request : Delivery ← fromJson? step
      let (status, next) := deliver state number request
      pure (some status, next)
    | "restart_receiver" => pure (none, restartReceiver state)
    | "stop_storage" => pure (none, { state with storageOnline := false })
    | "start_storage" => pure (none, { state with storageOnline := true })
    | _ => throw s!"unknown durable receipt operation {op}"
  return (next, ⟨status, if next.storageOnline then some next.receipts.reverse else none⟩)

/-- Compare a receipt trace in insertion order, with timestamps represented by their first step. -/
def runReleaseModel (input : Json) : Except String Json := do
  let trace : Input ← fromJson? input
  unless trace.protocol_version == 1 do throw "unsupported durable receipt protocol version"
  let mut state : State := {}
  let mut steps : Array StepView := #[]
  for cmd in trace.steps do
    let (next, view) ← state.step (steps.size + 1) cmd
    state := next
    steps := steps.push view
  return Json.mkObj [
    ("protocol_version", toJson trace.protocol_version), ("case_id", toJson trace.case_id),
    ("steps", toJson steps)]

end LoyaltySpec.DurableReceipt
