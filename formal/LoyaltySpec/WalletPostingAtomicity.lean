import Lean.Data.Json
import LoyaltySpec.State

namespace LoyaltySpec.WalletPostingAtomicity

open Lean (Json FromJson ToJson fromJson? toJson)

structure Wallet where
  wallet_id : String
  wallet_seq : Nat
  available_balance : Nat
  review_debt_total : Nat
  deriving ToJson

structure Lot where
  wallet_id : String
  lot_id : String
  source_tx_id : String
  earned_at : Nat
  expires_at : Nat
  initial_points : Nat
  remaining_points : Nat
  expired_points : Nat
  clawed_back_points : Nat
  deriving ToJson

structure Delta where
  lot_id : String
  delta : Int
  reason : String
  deriving ToJson

structure Entry where
  wallet_id : String
  tx_id : String
  lot_id : String
  delta : Int
  reason : String
  returnable_remaining : Nat
  alloc_seq : Nat
  deriving ToJson

structure Ledger where
  wallet_id : String
  tx_id : String
  wallet_seq : Nat
  tx_kind : String
  net_points : Int
  ref_tx_id : Option String
  idempotency_key : String
  tx_time : Nat
  deltas : List Delta
  review_shortfall : Nat
  deriving ToJson

structure Review where
  wallet_id : String
  case_id : String
  source_tx_id : String
  shortfall_points : Nat
  status : String
  deriving ToJson

structure OutboxPayload where
  wallet_id : String
  tx_id : String
  wallet_seq : Nat
  net_points : Int
  deltas : List Delta
  deriving ToJson

structure Outbox where
  wallet_id : String
  event_id : String
  wallet_seq : Nat
  event_type : String
  payload : OutboxPayload
  published : Bool
  leased : Bool
  deriving ToJson

structure Receipt where
  wallet_id : String
  idempotency_key : String
  tx_id : String
  status_code : Nat
  deriving ToJson

structure Lookup where
  wallet_id : String
  tx_id : String
  tx_kind : String
  deriving ToJson

structure Snapshot where
  wallet : Option Wallet := none
  lots : List Lot := []
  ledger : List Ledger := []
  entries : List Entry := []
  reviews : List Review := []
  outbox : List Outbox := []
  keys : List Receipt := []
  receipts : List Receipt := []
  lookup : List Lookup := []
  deriving ToJson

structure Posting where
  wallet : Wallet
  lots : List Lot
  tx_id : String
  tx_kind : String
  idempotency_key : String
  tx_time : Nat
  ref_tx_id : Option String
  deltas : List Delta
  review_shortfall : Nat

def Posting.payload (p : Posting) : OutboxPayload :=
  ⟨p.wallet.wallet_id, p.tx_id, p.wallet.wallet_seq, (p.deltas.map Delta.delta).sum, p.deltas⟩

def Posting.ledger (p : Posting) : Ledger :=
  ⟨p.payload.wallet_id, p.payload.tx_id, p.payload.wallet_seq, p.tx_kind, p.payload.net_points,
    p.ref_tx_id, p.idempotency_key, p.tx_time, p.payload.deltas, p.review_shortfall⟩

def Posting.outbox (p : Posting) : Outbox :=
  ⟨p.wallet.wallet_id, "tx:" ++ p.tx_id, p.wallet.wallet_seq, p.tx_kind, p.payload, false, false⟩

def Posting.review (p : Posting) : List Review :=
  if p.review_shortfall > 0 then
    [⟨p.wallet.wallet_id, "REV-" ++ p.tx_id, p.tx_id, p.review_shortfall, "OPEN"⟩]
  else []

private def entriesOf (walletId txId : String) (allocation : Nat) : List Delta → List Entry
  | [] => []
  | d :: ds =>
    if d.reason = "REDEEM_FEFO" then
      ⟨walletId, txId, d.lot_id, d.delta, d.reason, d.delta.natAbs, allocation + 1⟩ ::
        entriesOf walletId txId (allocation + 1) ds
    else
      ⟨walletId, txId, d.lot_id, d.delta, d.reason, 0, 0⟩ :: entriesOf walletId txId allocation ds

def Posting.entries (p : Posting) : List Entry :=
  entriesOf p.wallet.wallet_id p.tx_id 0 p.deltas

def Posting.receipt (p : Posting) : Receipt :=
  ⟨p.wallet.wallet_id, p.idempotency_key, p.tx_id, 200⟩

def stage (before : Snapshot) (p : Posting) : Snapshot :=
  { wallet := some p.wallet
    lots := p.lots
    ledger := p.ledger :: before.ledger
    entries := p.entries ++ before.entries
    reviews := p.review ++ before.reviews
    outbox := p.outbox :: before.outbox
    keys := p.receipt :: before.keys
    receipts := p.receipt :: before.receipts
    lookup := ⟨p.wallet.wallet_id, p.tx_id, p.tx_kind⟩ :: before.lookup }

inductive EndTransaction where
  | commit
  | rollback
  | outboxFailure

structure Observation where
  writer_pending : Option Snapshot
  observer_pending : Snapshot
  observer_finished : Snapshot
  sqlstate : Option String
  deriving ToJson

def observe (before : Snapshot) (p : Posting) (ending : EndTransaction) : Observation :=
  let staged := stage before p
  match ending with
  | .commit => ⟨some staged, before, staged, none⟩
  | .rollback => ⟨some staged, before, before, none⟩
  | .outboxFailure => ⟨none, before, before, some "23505"⟩

theorem pending_post_is_invisible (before : Snapshot) (p : Posting) (ending : EndTransaction) :
    (observe before p ending).observer_pending = before := by
  cases ending <;> rfl

theorem commit_posts_whole_bundle (before : Snapshot) (p : Posting) :
    let after := (observe before p .commit).observer_finished
    (observe before p .commit).writer_pending = some after ∧
    after.wallet = some p.wallet ∧ after.lots = p.lots ∧
    after.ledger = p.ledger :: before.ledger ∧ after.entries = p.entries ++ before.entries ∧
    after.reviews = p.review ++ before.reviews ∧ after.outbox = p.outbox :: before.outbox ∧
    after.keys = p.receipt :: before.keys ∧ after.receipts = p.receipt :: before.receipts :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem commit_links_ledger_review_and_outbox (before : Snapshot) (p : Posting) :
    let after := (observe before p .commit).observer_finished
    ∃ ledger ∈ after.ledger, ∃ event ∈ after.outbox,
      ledger.tx_id = p.tx_id ∧ event.event_id = "tx:" ++ ledger.tx_id ∧
      event.wallet_id = ledger.wallet_id ∧ event.wallet_seq = ledger.wallet_seq ∧
      event.event_type = ledger.tx_kind ∧ event.payload.tx_id = ledger.tx_id ∧
      event.payload.wallet_id = ledger.wallet_id ∧ event.payload.wallet_seq = ledger.wallet_seq ∧
      event.payload.net_points = ledger.net_points ∧ event.payload.deltas = ledger.deltas ∧
      (0 < ledger.review_shortfall → ∃ review ∈ after.reviews,
        review.wallet_id = ledger.wallet_id ∧ review.source_tx_id = ledger.tx_id ∧
        review.shortfall_points = ledger.review_shortfall) := by
  refine ⟨p.ledger, List.mem_cons_self .., p.outbox, List.mem_cons_self ..,
    rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_⟩
  intro h
  change 0 < p.review_shortfall at h
  refine ⟨⟨p.wallet.wallet_id, "REV-" ++ p.tx_id, p.tx_id, p.review_shortfall, "OPEN"⟩, ?_,
    rfl, rfl, rfl⟩
  change _ ∈ p.review ++ before.reviews
  simp [Posting.review, h]

theorem rollback_and_outbox_failure_preserve_snapshot (before : Snapshot) (p : Posting) :
    (observe before p .rollback).writer_pending = some (stage before p) ∧
    (observe before p .rollback).observer_finished = before ∧
    (observe before p .outboxFailure).writer_pending = none ∧
    (observe before p .outboxFailure).observer_finished = before :=
  ⟨rfl, rfl, rfl, rfl⟩

private structure WireCommand where
  kind : String
  step : Nat
  idempotency_key : String
  tx_time : Nat
  tx_id : String
  points : Nat
  lot_id : Option String
  expires_at : Option Nat
  ref_tx_id : Option String
  target_lot_id : Option String
  deriving FromJson

private def WireCommand.toCommand (w : WireCommand) : Except String (Command × String) :=
  match w.kind, w.lot_id, w.expires_at, w.ref_tx_id, w.target_lot_id with
  | "Earn", some lot, some expires, none, none =>
    pure (.Earn w.step w.idempotency_key w.tx_time w.tx_id lot w.points expires, "EARN")
  | "Redeem", none, none, none, none =>
    pure (.Redeem w.step w.idempotency_key w.tx_time w.tx_id w.points, "REDEEM")
  | "Clawback", none, none, some ref, some lot =>
    pure (.Clawback w.step w.idempotency_key w.tx_time w.tx_id ref lot w.points, "CLAWBACK")
  | _, _, _, _, _ => throw s!"Unsupported atomicity command: {w.kind}"

private def modelPost (before : WalletState) (wire : WireCommand) :
    Except String (WalletState × Posting) := do
  let (cmd, kind) ← wire.toCommand
  let (after, result) := LoyaltySpec.step before cmd
  if result.status != "OK" || result.idempotent_replay then
    throw s!"Atomicity requires a fresh successful ledger operation: {wire.tx_id}"
  let wallet : Wallet :=
    ⟨after.wallet_id, after.wallet_seq, after.available_balance, after.review_debt_total⟩
  let lots : List Lot := after.lots.map fun l =>
    ⟨after.wallet_id, l.lot_id, l.source_tx_id, l.earned_at, l.expires_at,
      l.initial_points, l.remaining_points, l.expired_points, l.clawed_back_points⟩
  let deltas : List Delta := result.deltas.map fun d => ⟨d.lot_id, d.delta, d.reason⟩
  return (after, ⟨wallet, lots, wire.tx_id, kind, wire.idempotency_key, wire.tx_time,
    wire.ref_tx_id, deltas, after.review_debt_total - before.review_debt_total⟩)

private structure Input where
  wallet_id : String
  seed : List WireCommand
  command : WireCommand
  ending : String
  deriving FromJson

def runReleaseModel (input : Json) : Except String Json := do
  let scenario : Input ← fromJson? input
  let ending ← match scenario.ending with
    | "commit" => pure EndTransaction.commit
    | "rollback" => pure EndTransaction.rollback
    | "outbox-failure" => pure EndTransaction.outboxFailure
    | _ => throw s!"Unknown transaction ending: {scenario.ending}"
  let mut wallet : WalletState := { wallet_id := scenario.wallet_id }
  let mut snapshot : Snapshot := {}
  for cmd in scenario.seed do
    let (nextWallet, posting) ← modelPost wallet cmd
    wallet := nextWallet
    snapshot := (observe snapshot posting .commit).observer_finished
  let (_, posting) ← modelPost wallet scenario.command
  return toJson (observe snapshot posting ending)

end LoyaltySpec.WalletPostingAtomicity
