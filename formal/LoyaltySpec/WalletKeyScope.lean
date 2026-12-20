import Lean.Data.Json
import LoyaltySpec.State

/-! Sequential posting scope for well-typed wallet commands. Missing or empty posting
identifiers are rejected before index access. The local wallet model supplies accounting;
tenant-wide indexes decide identity and reference admission. Transport step and clock are not
business identity, but the clock still affects fresh posts. Campaign admission, retention
maintenance, and concurrent scheduling are separate obligations. -/

namespace LoyaltySpec.WalletKeyScope

open Lean (Json)

abbrev Index (α : Type) := List ((String × String) × α)

def lookup (index : Index α) (tenant key : String) : Option α :=
  match index with
  | [] => none
  | (pair, value) :: rest =>
    if (tenant, key) = pair then some value else lookup rest tenant key

def bind (index : Index α) (tenant key : String) (value : α) : Index α :=
  ((tenant, key), value) :: index

def occupied (index : Index α) (tenant key : String) : Bool :=
  (lookup index tenant key).isSome

theorem tenant_key_scope (index : Index α) (tenant other key otherKey : String) (value : α) :
    lookup (bind index tenant key value) tenant key = some value ∧
    ((other ≠ tenant ∨ otherKey ≠ key) →
      lookup (bind index tenant key value) other otherKey = lookup index other otherKey) := by
  refine ⟨by simp [lookup, bind], ?_⟩
  rintro (ht | hk)
  · simp [lookup, bind, ht]
  · simp [lookup, bind, hk]

structure Request where
  wallet : String
  business : String
  deriving DecidableEq

structure Receipt where
  request : Request
  payload : Json
  txId : String
  error : Option String
  available : Bool := true

inductive KeyDecision
  | fresh | replay (error : Option String) | conflict | expired
  deriving DecidableEq

def checkKey (prior : Option Receipt) (request : Request) : KeyDecision :=
  match prior with
  | none => .fresh
  | some prior =>
    if prior.request ≠ request then .conflict
    else if !prior.available then .expired
    else .replay prior.error

theorem full_payload_identity (prior : Receipt) (request : Request) (error : Option String) :
    (checkKey (some prior) request = .replay error ↔
      prior.request.wallet = request.wallet ∧ prior.request.business = request.business ∧
      prior.available = true ∧ prior.error = error) ∧
    (checkKey (some prior) request = .conflict ↔
      prior.request.wallet ≠ request.wallet ∨ prior.request.business ≠ request.business) := by
  have request_eq : prior.request = request ↔
      prior.request.wallet = request.wallet ∧ prior.request.business = request.business := by
    cases prior.request
    cases request
    simp
  by_cases h : prior.request = request
  · obtain ⟨hw, hb⟩ := request_eq.mp h
    simp [checkKey, h, hw, hb]
    cases prior.available <;> simp
  · have hne : prior.request.wallet ≠ request.wallet ∨ prior.request.business ≠ request.business := by
      by_cases hw : prior.request.wallet = request.wallet
      · exact .inr (fun hb => h (request_eq.mpr ⟨hw, hb⟩))
      · exact .inl hw
    refine ⟨?_, by simp [checkKey, h, hne]⟩
    constructor
    · simp [checkKey, h]
    · exact fun ⟨hw, hb, _, _⟩ => False.elim (h (request_eq.mpr ⟨hw, hb⟩))

structure TransactionRef where
  wallet : String
  kind : String
  earnLot : Option String
  refTx : Option String

structure LotRef where
  wallet : String
  source : String
  expires : Nat

def returnReference (txs : Index TransactionRef) (tenant wallet ref : String) : Bool :=
  match lookup txs tenant ref with
  | some tx => tx.wallet == wallet && tx.kind == "REDEEM"
  | none => false

theorem return_reference_scope (txs : Index TransactionRef) (tenant wallet ref : String) :
    returnReference txs tenant wallet ref = true ↔
      ∃ tx, lookup txs tenant ref = some tx ∧ tx.wallet = wallet ∧ tx.kind = "REDEEM" := by
  cases h : lookup txs tenant ref <;> simp [returnReference, h]

def clawbackTarget (txs : Index TransactionRef) (lots : Index LotRef)
    (tenant wallet ref : String) (target : Option String) : Option String := do
  let earn ← lookup txs tenant ref
  if earn.wallet ≠ wallet ∨ earn.kind ≠ "EARN" then none else
    let lotId ← target.orElse (fun _ => earn.earnLot)
    let lot ← lookup lots tenant lotId
    if lot.wallet = wallet ∧ lot.source = ref then some lotId else none

theorem clawback_reference_binding (txs : Index TransactionRef) (lots : Index LotRef)
    (tenant wallet ref lotId : String) (target : Option String) :
    clawbackTarget txs lots tenant wallet ref target = some lotId ↔
      ∃ earn, lookup txs tenant ref = some earn ∧ earn.wallet = wallet ∧ earn.kind = "EARN" ∧
        target.orElse (fun _ => earn.earnLot) = some lotId ∧
        ∃ lot, lookup lots tenant lotId = some lot ∧ lot.wallet = wallet ∧ lot.source = ref := by
  unfold clawbackTarget
  cases he : lookup txs tenant ref with
  | none => simp
  | some earn =>
    by_cases h : earn.wallet ≠ wallet ∨ earn.kind ≠ "EARN"
    · simp [h]
      intro hw hk
      exact False.elim (h.elim (· hw) (· hk))
    · have ⟨hw, hk⟩ : earn.wallet = wallet ∧ earn.kind = "EARN" := by simpa using h
      cases ht : target.orElse (fun _ => earn.earnLot) with
      | none => simp [hw, hk, ht]
      | some chosen =>
        by_cases hc : chosen = lotId
        · subst chosen
          cases hl : lookup lots tenant lotId <;> simp [hw, hk, ht, hl]
        · cases hl : lookup lots tenant chosen <;> simp [hw, hk, ht, hl, hc]

def checkAdjustment (prior : Option LotRef) (wallet : String) (points : Int) (now : Nat) :
    Except String Unit :=
  match prior with
  | some lot =>
    if lot.wallet ≠ wallet then .error "L0006"
    else if points < 0 ∧ lot.expires ≤ now then .error "L0007" else .ok ()
  | none => if points < 0 then .error "L0007" else .ok ()

theorem adjustment_reference_scope (lots : Index LotRef) (tenant wallet lotId : String)
    (points : Int) (now : Nat) :
    (checkAdjustment (lookup lots tenant lotId) wallet points now = .error "L0006" ↔
      ∃ lot, lookup lots tenant lotId = some lot ∧ lot.wallet ≠ wallet) ∧
    (points < 0 → (checkAdjustment (lookup lots tenant lotId) wallet points now = .ok () ↔
      ∃ lot, lookup lots tenant lotId = some lot ∧ lot.wallet = wallet ∧ now < lot.expires)) := by
  cases h : lookup lots tenant lotId with
  | none => by_cases hp : points < 0 <;> simp [checkAdjustment, hp]
  | some lot =>
    by_cases hw : lot.wallet = wallet
    · by_cases hp : points < 0
      · by_cases he : lot.expires ≤ now
        · have hlt : ¬ now < lot.expires := by omega
          simp [checkAdjustment, hw, hp, he, hlt]
        · have hlt : now < lot.expires := by omega
          simp [checkAdjustment, hw, hp, he, hlt]
      · simp [checkAdjustment, hw, hp]
    · simp [checkAdjustment, hw]

private def normalizeNumber (mantissa : Int) : Nat → Lean.JsonNumber
  | 0 => ⟨mantissa, 0⟩
  | n + 1 => if mantissa % 10 = 0 then normalizeNumber (mantissa / 10) n else ⟨mantissa, n + 1⟩

private partial def normalizeJson : Json → Json
  | .num n => .num (if n.mantissa = 0 then ⟨0, 0⟩ else normalizeNumber n.mantissa n.exponent)
  | .arr a => .arr (a.map normalizeJson)
  | .obj o => Json.mkObj (o.fold (init := []) (fun acc k v => (k, normalizeJson v) :: acc))
  | other => other

def businessFields (fields : List (String × Json)) : List (String × Json) :=
  fields.filter (fun field => field.1 != "step" && field.1 != "tx_time")

theorem metadata_not_payload (fields : List (String × Json)) (step clock : Json) :
    businessFields (("step", step) :: ("tx_time", clock) :: fields) = businessFields fields := by
  simp [businessFields]

structure Post where
  tenant : String
  context : String
  request : Request
  body : Json
  cmd : Command
  txId : String
  refTx : Option String
  kind : String

private def jsonField (j : Json) (key : String) : Json :=
  (j.getObjVal? key).toOption.getD .null

private def optString (j : Json) (key : String) : Except String (Option String) :=
  match jsonField j key with
  | .null => pure none
  | value => some <$> value.getStr?

private def nonempty (s : String) : Option String :=
  if s.isEmpty then none else some s

private def parsePost (row : Json) : Except String Post := do
  let tenant ← (← row.getObjVal? "tenant_id").getStr?
  let context := (← optString row "context").getD tenant
  let wallet ← (← row.getObjVal? "wallet_id").getStr?
  let j ← row.getObjVal? "command"
  let fields ← j.getObj?
  let business := normalizeJson (Json.mkObj (businessFields
    (fields.fold (init := []) (fun acc k v => (k, v) :: acc))))
  let key := (← optString j "idempotency_key").getD ""
  let tx := (← optString j "tx_id").getD ""
  let request : Request := ⟨wallet, business.compress⟩
  if tx = "" ∨ key = "" then
    return ⟨tenant, context, request, business, .ExpireSweep 0 key 0 tx, tx, none, ""⟩
  let time ← (← j.getObjVal? "tx_time").getNat?
  let step ← match jsonField j "step" with
    | .null => pure 1
    | v => v.getNat?
  let pts ← match jsonField j "points" with
    | .null => pure 0
    | v => v.getInt?
  let lot := (← optString j "lot_id").bind nonempty
  let exp ← match jsonField j "expires_at" with
    | .null => pure none
    | v => some <$> v.getNat?
  let ref ← optString j "ref_tx_id"
  let target ← optString j "target_lot_id"
  let tag ← (← j.getObjVal? "kind").getStr?
  let (cmd, kind) ← match tag with
    | "Earn" => pure (.Earn step key time tx (lot.getD ("lot-" ++ tx)) pts.toNat
        (exp.getD (time + 86400)), "EARN")
    | "Redeem" => pure (.Redeem step key time tx pts.toNat, "REDEEM")
    | "PartialReturn" => pure (.PartialReturn step key time tx (ref.getD "") pts.toNat, "PARTIAL_RETURN")
    | "Clawback" => pure (.Clawback step key time tx (ref.getD "") (target.getD "") pts.toNat, "CLAWBACK")
    | "AdminAdjust" => pure (.AdminAdjust step key time tx (lot.getD ("adj-" ++ tx)) pts
        (exp.getD (time + 86400 * 365)), "ADJUSTMENT")
    | "ExpireSweep" => pure (.ExpireSweep step key time tx, "EXPIRE_SWEEP")
    | _ => throw s!"Unsupported posting kind: {tag}"
  return ⟨tenant, context, request, business, cmd, tx, ref, kind⟩

structure State where
  receipts : Index Receipt := []
  txs : Index TransactionRef := []
  lots : Index LotRef := []
  wallets : Index WalletState := []

private def asJson (s : Option String) : Json :=
  s.elim .null .str

private def sqlError (code message : String) : Json :=
  Json.mkObj [("sqlstate", .str code), ("message", .str message)]

private def lotJson (l : PointLot) : Json :=
  Json.mkObj [("lot_id", .str l.lot_id), ("earned_at", l.earned_at), ("expires_at", l.expires_at),
    ("initial_points", l.initial_points), ("remaining_points", l.remaining_points),
    ("expired_points", l.expired_points)]

private def deltasJson (deltas : List DeltaEntry) : Json :=
  .arr (deltas.toArray.map fun d =>
    Json.mkObj [("lot_id", .str d.lot_id), ("delta", d.delta), ("reason", .str d.reason)])

private def stepJson (cmd : Command) (wallet : WalletState) (error : Option String)
    (replay : Bool) (deltas : List DeltaEntry) (record : Option Json) : Json :=
  Json.mkObj ([
    ("status", .str (if error.isNone then "OK" else "ERROR")), ("error_code", asJson error),
    ("idempotent_replay", .bool replay), ("wallet_seq", wallet.wallet_seq),
    ("available_balance", wallet.available_balance), ("review_debt_total", wallet.review_debt_total),
    ("step", cmd.stepNo), ("idempotency_key", .str cmd.idempotencyKey),
    ("lots", .arr ((sortLotsById wallet.lots).toArray.map lotJson)), ("deltas", deltasJson deltas)
  ] ++ record.toList.map (fun r => ("transaction", r)))

private def admission (s : State) (p : Post) : Except (String × String) (Except String Command) :=
  let wallet := p.request.wallet
  let t := p.tenant
  match p.cmd with
  | .Earn _ _ _ _ lot points _ =>
    .ok (if points > 0 && occupied s.lots t lot then .error "DUPLICATE_LOT_ID" else .ok p.cmd)
  | .AdminAdjust _ _ now _ lot points _ =>
    match checkAdjustment (lookup s.lots t lot) wallet points now with
    | .error code => .error (code, if code = "L0006" then "DUPLICATE_LOT_ID" else "LOT_NOT_FOUND")
    | .ok () => .ok (.ok p.cmd)
  | .PartialReturn _ _ _ _ ref points =>
    .ok (if points > 0 && !returnReference s.txs t wallet ref then .error "REF_TX_NOT_FOUND" else .ok p.cmd)
  | .Clawback step key time tx ref lot points =>
    .ok (if points = 0 then .ok p.cmd else
      match clawbackTarget s.txs s.lots t wallet ref (nonempty lot) with
      | none => .error "LOT_NOT_FOUND"
      | some target => .ok (.Clawback step key time tx ref target points))
  | _ => .ok (.ok p.cmd)

def applyPost (s : State) (p : Post) : State × Json := Id.run do
  let t := p.tenant
  let w := p.request.wallet
  let key := p.cmd.idempotencyKey
  if p.context ≠ t then
    return (s, sqlError "42501" "Tenant context mismatch")
  if p.txId = "" ∨ key = "" then
    return (s, sqlError "22023" "POSTING_IDENTIFIERS_REQUIRED")
  let wallet := (lookup s.wallets t w).getD { wallet_id := w }
  match checkKey (lookup s.receipts t key) p.request with
  | .conflict => return (s, sqlError "L0001" "IDEMPOTENCY_CONFLICT")
  | .expired => return (s, sqlError "L0002" "IDEMPOTENCY_RECEIPT_EXPIRED")
  | .replay error => return (s, stepJson p.cmd wallet error true [] none)
  | .fresh => pure ()
  if occupied s.txs t p.txId then
    return (s, sqlError "L0003" "DUPLICATE_TRANSACTION_ID")
  let (nextWallet, error, deltas) ← match admission s p with
    | .error (code, msg) => return (s, sqlError code msg)
    | .ok (.error err) => pure (wallet, some err, [])
    | .ok (.ok cmd) =>
      let (next, r) := stepFresh wallet cmd
      pure ({ next with idempotency_records := [] }, r.error_code, r.deltas)
  let mut next : State := { s with
    receipts := bind s.receipts t key ⟨p.request, p.body, p.txId, error, true⟩
    wallets := bind (s.wallets.filter (fun row => row.1 != (t, w))) t w nextWallet
  }
  if error.isSome then
    return (next, stepJson p.cmd nextWallet error false [] none)
  let earnLot := match p.cmd with
    | .Earn _ _ _ _ lot _ _ => some lot
    | _ => none
  next := { next with txs := bind next.txs t p.txId ⟨w, p.kind, earnLot, p.refTx⟩ }
  for lot in nextWallet.lots do
    if !(occupied next.lots t lot.lot_id) then
      next := { next with lots := bind next.lots t lot.lot_id ⟨w, lot.source_tx_id, lot.expires_at⟩ }
  let net := deltas.foldl (fun n d => n + d.delta) (0 : Int)
  let record := Json.mkObj [
    ("tenant_id", .str t), ("wallet_id", .str w), ("tx_id", .str p.txId),
    ("wallet_seq", nextWallet.wallet_seq), ("tx_kind", .str p.kind), ("ref_tx_id", asJson p.refTx),
    ("idempotency_key", .str key), ("tx_time", p.cmd.txTime),
    ("net_points", net),
    ("review_shortfall", nextWallet.review_debt_total - wallet.review_debt_total),
    ("actor_id", jsonField p.body "actor_id"), ("approver_id", jsonField p.body "approver_id"),
    ("deltas", deltasJson deltas)]
  return (next, stepJson p.cmd nextWallet none false deltas (some record))

theorem invalid_posting_keys_reject_without_effects (s : State) (p : Post)
    (context : p.context = p.tenant) (invalid : p.txId = "" ∨ p.cmd.idempotencyKey = "") :
    applyPost s p = (s, Json.mkObj [("sqlstate", .str "22023"), ("message", .str "POSTING_IDENTIFIERS_REQUIRED")]) := by
  simp [applyPost, context, invalid, sqlError, Id.run]

theorem existing_key_preserves_state (s : State) (p : Post) (prior : Receipt)
    (loaded : lookup s.receipts p.tenant p.cmd.idempotencyKey = some prior) :
    (applyPost s p).1 = s := by
  by_cases context : p.context = p.tenant
  · by_cases invalid : p.txId = "" ∨ p.cmd.idempotencyKey = ""
    · rw [invalid_posting_keys_reject_without_effects s p context invalid]
    · by_cases payload : prior.request = p.request
      · cases available : prior.available <;>
          simp [applyPost, context, invalid, loaded, checkKey, payload, available, Id.run]
      · simp [applyPost, context, invalid, loaded, checkKey, payload, Id.run]
  · simp [applyPost, context, Id.run]

theorem tenant_transaction_collision (s : State) (p : Post)
    (context : p.context = p.tenant)
    (valid : ¬ (p.txId = "" ∨ p.cmd.idempotencyKey = ""))
    (fresh : lookup s.receipts p.tenant p.cmd.idempotencyKey = none)
    (found : occupied s.txs p.tenant p.txId = true) :
    applyPost s p = (s, Json.mkObj [("sqlstate", .str "L0003"), ("message", .str "DUPLICATE_TRANSACTION_ID")]) := by
  simp [applyPost, context, valid, fresh, checkKey, found, sqlError, Id.run]

theorem tenant_earn_lot_collision (s : State) (p : Post) (step time points expires : Nat) (key tx lot : String)
    (earn : p.cmd = .Earn step key time tx lot points expires) (positive : 0 < points) :
    admission s p = .ok (.error "DUPLICATE_LOT_ID") ↔ occupied s.lots p.tenant lot = true := by
  cases h : occupied s.lots p.tenant lot <;> simp [admission, earn, positive, h]

private def tenantRows (tenant : String) (idx : Index α) : List (String × α) :=
  idx.filterMap (fun ((t, key), v) => if t = tenant then some (key, v) else none)

private def snapshot (s : State) (tenant : String) : Json :=
  let wallets := tenantRows tenant s.wallets
  let transactions := tenantRows tenant s.txs
  let receipts := tenantRows tenant s.receipts
  Json.mkObj [
    ("wallets", Json.mkObj (wallets.map fun (id, w) => (id, Json.mkObj [
      ("wallet_seq", w.wallet_seq), ("available_balance", w.available_balance),
      ("review_debt_total", w.review_debt_total)]))),
    ("lots", Json.mkObj (wallets.flatMap fun (id, w) => w.lots.map fun l => (l.lot_id, Json.mkObj [
      ("wallet_id", .str id), ("source_tx_id", .str l.source_tx_id), ("expires_at", l.expires_at),
      ("remaining_points", l.remaining_points), ("clawed_back_points", l.clawed_back_points)]))),
    ("transactions", Json.mkObj (transactions.map fun (id, tx) => (id, Json.mkObj [
      ("wallet_id", .str tx.wallet), ("tx_kind", .str tx.kind),
      ("target_lot_id", asJson tx.earnLot), ("ref_tx_id", asJson tx.refTx)]))),
    ("keys", Json.mkObj (receipts.map fun (id, r) => (id, Json.mkObj [
      ("wallet_id", .str r.request.wallet), ("tx_id", .str r.txId),
      ("status_code", if r.error.isNone then 200 else 409),
      ("request_payload", Json.mkObj [
        ("wallet_id", .str r.request.wallet), ("command", r.payload)])]))),
    ("receipt_count", receipts.length), ("ledger_count", transactions.length),
    ("outbox_count", transactions.length)]

def runReleaseModel (input : Json) : Except String Json := do
  let tenants ← (← input.getObjVal? "tenants").getArr?
  let commands ← (← input.getObjVal? "posts").getArr?
  let mut state : State := {}
  let mut results := #[]
  for raw in commands do
    let post ← parsePost raw
    let (next, output) := applyPost state post
    state := next
    results := results.push output
  let tenants ← tenants.toList.mapM Json.getStr?
  return Json.mkObj [("steps", .arr results),
    ("snapshots", Json.mkObj (tenants.map (fun tenant => (tenant, snapshot state tenant))))]

end LoyaltySpec.WalletKeyScope
