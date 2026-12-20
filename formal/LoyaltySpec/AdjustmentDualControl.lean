import LoyaltySpec.TenantAuthorization

namespace LoyaltySpec.AdjustmentDualControl

open Lean (Json FromJson ToJson fromJson? toJson)
open TenantAuthorization (AdjustmentPayload validIdentifier)

structure Principal where
  sub : String
  tenant_id : String
  roles : List String
  deriving FromJson

structure Approval where
  /-- The separate approver token passed the configured JWT verifier. -/
  jwt_valid : Bool
  principal : Principal
  actor_id : String
  iat : Nat
  exp : Nat
  adjustment : AdjustmentPayload
  deriving FromJson

structure Request where
  id : String
  actor_jwt_valid : Bool
  actor : Option Principal
  approval : Option Approval
  now : Nat
  tenant_header : Option String
  stamp_tenant : Option String
  idempotency_key : String
  adjustment : AdjustmentPayload
  deriving FromJson

def actorAuthenticated (r : Request) (a : Principal) : Bool :=
  r.actor_jwt_valid && validIdentifier a.sub && validIdentifier a.tenant_id

def actorAuthorized (r : Request) (a : Principal) : Bool :=
  (r.tenant_header.isNone || r.tenant_header == some a.tenant_id) &&
  (r.stamp_tenant.isNone || r.stamp_tenant == some a.tenant_id) &&
  a.roles.contains "loyalty.adjust"

def approvalValid (r : Request) (a : Principal) (p : Approval) : Bool :=
  p.jwt_valid && validIdentifier p.principal.sub &&
  decide (p.principal.sub ≠ a.sub) && decide (p.principal.tenant_id = a.tenant_id) &&
  p.principal.roles.contains "loyalty.adjust.approve" && decide (p.actor_id = a.sub) &&
  decide (p.iat ≤ r.now) && decide (r.now < p.exp) && decide (p.exp ≤ p.iat + 300) &&
  decide (p.adjustment = r.adjustment)

theorem approval_valid_iff (r : Request) (a : Principal) (p : Approval) :
    approvalValid r a p = true ↔
      p.jwt_valid = true ∧ validIdentifier p.principal.sub = true ∧
      p.principal.sub ≠ a.sub ∧ p.principal.tenant_id = a.tenant_id ∧
      "loyalty.adjust.approve" ∈ p.principal.roles ∧ p.actor_id = a.sub ∧
      p.iat ≤ r.now ∧ r.now < p.exp ∧ p.exp ≤ p.iat + 300 ∧ p.adjustment = r.adjustment := by
  simp [approvalValid, and_assoc]

structure Audit where
  tenant_id : String
  actor_id : String
  approver_id : String
  idempotency_key : String
  adjustment : AdjustmentPayload
  deriving DecidableEq

def Audit.ofVerified (r : Request) (a : Principal) (p : Approval) : Audit :=
  ⟨a.tenant_id, a.sub, p.principal.sub, r.idempotency_key, r.adjustment⟩

inductive Rejection where
  | unauthorized
  | forbidden
  | invalidApproval
  | idempotencyConflict

def authorize (r : Request) : Except Rejection Audit :=
  match r.actor with
  | none => .error .unauthorized
  | some a =>
    if !actorAuthenticated r a then .error .unauthorized
    else if !actorAuthorized r a then .error .forbidden
    else
      match r.approval with
      | none => .error .invalidApproval
      | some p =>
        if approvalValid r a p then .ok (Audit.ofVerified r a p)
        else .error .invalidApproval

theorem authorization_requires_independent_approval (r : Request) (audit : Audit) :
    authorize r = .ok audit ↔
      ∃ a p, r.actor = some a ∧ r.approval = some p ∧
        actorAuthenticated r a = true ∧ actorAuthorized r a = true ∧
        approvalValid r a p = true ∧ Audit.ofVerified r a p = audit := by
  cases ha : r.actor with
  | none => simp [authorize, ha]
  | some a =>
    cases hp : r.approval with
    | none =>
      by_cases hAuth : actorAuthenticated r a <;>
        by_cases hRole : actorAuthorized r a <;>
        simp [authorize, ha, hp, hAuth, hRole]
    | some p =>
      by_cases hAuth : actorAuthenticated r a <;>
        by_cases hRole : actorAuthorized r a <;>
        by_cases hApproval : approvalValid r a p <;>
        simp [authorize, ha, hp, hAuth, hRole, hApproval]

structure Observation where
  rejection : Option Rejection
  idempotent_replay : Option Bool
  after : Option Audit

/-- A fresh, valid adjustment in an isolated wallet, or a retry in the same idempotency slot.
Wallet arithmetic and operational DB failures are modeled separately. -/
def observe (before : Option Audit) (r : Request) : Observation :=
  match authorize r with
  | .error rejection => ⟨some rejection, none, before⟩
  | .ok audit =>
    match before with
    | none => ⟨none, some false, some audit⟩
    | some prior =>
      if prior = audit then ⟨none, some true, before⟩
      else ⟨some .idempotencyConflict, none, before⟩

theorem rejected_adjustment_preserves_state (before : Option Audit) (r : Request)
    (rejection : Rejection) (rejected : (observe before r).rejection = some rejection) :
    (observe before r).after = before := by
  cases h : authorize r with
  | error denied => simp [observe, h]
  | ok audit =>
    cases before with
    | none => simp [observe, h] at rejected
    | some prior => by_cases eq : prior = audit <;> simp [observe, h, eq]

theorem verified_adjustment_commits_matching_audit (r : Request) (a : Principal) (p : Approval)
    (actor : r.actor = some a) (approval : r.approval = some p)
    (authenticated : actorAuthenticated r a = true) (authorized : actorAuthorized r a = true)
    (bound : approvalValid r a p = true) :
    observe none r = ⟨none, some false,
      some ⟨a.tenant_id, a.sub, p.principal.sub, r.idempotency_key, r.adjustment⟩⟩ := by
  simp [observe, authorize, actor, approval, authenticated, authorized, bound, Audit.ofVerified]

theorem retry_cannot_change_audit (prior : Audit) (r : Request) :
    (observe (some prior) r).after = some prior := by
  cases h : authorize r with
  | error denied => simp [observe, h]
  | ok audit => by_cases eq : prior = audit <;> simp [observe, h, eq]

private def Audit.json (audit : Audit) : Json :=
  Json.mkObj [
    ("tenant_id", toJson audit.tenant_id), ("actor_id", toJson audit.actor_id),
    ("approver_id", toJson audit.approver_id), ("idempotency_key", toJson audit.idempotency_key),
    ("wallet_id", toJson audit.adjustment.wallet_id), ("tx_id", toJson audit.adjustment.tx_id),
    ("lot_id", toJson audit.adjustment.lot_id), ("net_points", toJson audit.adjustment.delta_points),
    ("expires_epoch", toJson audit.adjustment.expires_epoch),
    ("adjustment_reason", toJson audit.adjustment.reason)]

private def Observation.json (observation : Observation) (id : String) : Json :=
  let (status, errorCode) : Nat × Option String := match observation.rejection with
    | none => (200, none)
    | some .unauthorized => (401, some "UNAUTHORIZED")
    | some .forbidden => (403, some "FORBIDDEN")
    | some .invalidApproval => (403, some "SEGREGATION_OF_DUTIES_VIOLATION")
    | some .idempotencyConflict => (409, some "IDEMPOTENCY_CONFLICT")
  Json.mkObj [
    ("id", toJson id), ("status", toJson status), ("error_code", toJson errorCode),
    ("idempotent_replay", toJson observation.idempotent_replay),
    ("audit", toJson (observation.after.map Audit.json))]

def runReleaseModel (input : Json) : Except String Json := do
  let scenarios : List (List Request) ← fromJson? input
  return toJson <| scenarios.map fun requests =>
    let (_, results) := requests.foldl (fun (before, results) request =>
      let observation := observe before request
      (observation.after, observation.json request.id :: results)) (none, [])
    results.reverse

end LoyaltySpec.AdjustmentDualControl
