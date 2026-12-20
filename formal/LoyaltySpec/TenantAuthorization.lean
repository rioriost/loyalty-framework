import Lean.Data.Json

namespace LoyaltySpec.TenantAuthorization

open Lean (Json FromJson ToJson fromJson? toJson)

inductive Operation where
  | earn | redeem | returnPoints | adjust | wallet | transaction | listReviews | resolveReview
  deriving DecidableEq

instance : FromJson Operation where
  fromJson? j := do
    match ← j.getStr? with
    | "earn" => pure .earn
    | "redeem" => pure .redeem
    | "return" => pure .returnPoints
    | "adjust" => pure .adjust
    | "wallet" => pure .wallet
    | "transaction" => pure .transaction
    | "list-reviews" => pure .listReviews
    | "resolve-review" => pure .resolveReview
    | name => throw s!"Unknown protected operation: {name}"

def requiredRole : Operation → String
  | .earn | .redeem | .returnPoints => "loyalty.write"
  | .adjust => "loyalty.adjust"
  | .wallet | .transaction | .listReviews => "loyalty.read"
  | .resolveReview => "loyalty.review"

structure AdjustmentPayload where
  wallet_id : String
  tx_id : String
  lot_id : String
  delta_points : Int
  expires_epoch : Int
  reason : String
  deriving DecidableEq, FromJson

structure Approval where
  approver_id : String
  adjustment : AdjustmentPayload
  deriving FromJson

structure Claims where
  sub : String
  tenant_id : String
  roles : List String
  /-- Normalized independent approval, not a claim received in the actor JWT. -/
  approval : Option Approval
  deriving FromJson

structure Request where
  operation : Operation
  /-- The bearer token and required registered claims passed the JWT verifier. -/
  jwt_valid : Bool
  /-- Decoded application claims, if they had the required shape. -/
  claims : Option Claims
  tenant_header : Option String
  stamp_tenant : Option String
  client_actor : Option String
  client_approver : Option String
  client_role : Option String
  client_isolation_mode : Option String
  adjustment : Option AdjustmentPayload
  deriving FromJson

structure EffectiveClaims where
  tenant_id : String
  actor_id : String
  isolation_mode : String
  deriving ToJson

structure Authorized where
  effective : EffectiveClaims
  approver_id : Option String
  deriving ToJson

inductive Rejection where
  | unauthorized | forbidden | invalidApproval

def validIdentifier (id : String) : Bool :=
  !id.isEmpty && id.utf8ByteSize <= 128 &&
    id.toList.all (fun c => c.isAlphanum || ['-', '_', '.', '@', ':'].contains c)

def effectiveClaims (r : Request) (c : Claims) : EffectiveClaims :=
  ⟨c.tenant_id, c.sub, if r.stamp_tenant.isSome then "DeploymentStamp" else "SharedRls"⟩

def admit (r : Request) : Except Rejection EffectiveClaims :=
  match r.claims with
  | none => .error .unauthorized
  | some c =>
    if r.jwt_valid = true ∧ validIdentifier c.sub = true ∧ validIdentifier c.tenant_id = true then
      if (r.tenant_header = none ∨ r.tenant_header = some c.tenant_id) ∧
          (r.stamp_tenant = none ∨ r.stamp_tenant = some c.tenant_id) ∧
          requiredRole r.operation ∈ c.roles then
        .ok (effectiveClaims r c)
      else .error .forbidden
    else .error .unauthorized

theorem admit_iff_authenticated_role_scope (r : Request) (e : EffectiveClaims) :
    admit r = .ok e ↔ ∃ c, r.claims = some c ∧
      r.jwt_valid = true ∧ validIdentifier c.sub = true ∧ validIdentifier c.tenant_id = true ∧
      (r.tenant_header = none ∨ r.tenant_header = some c.tenant_id) ∧
      (r.stamp_tenant = none ∨ r.stamp_tenant = some c.tenant_id) ∧
      requiredRole r.operation ∈ c.roles ∧ e = effectiveClaims r c := by
  cases h : r.claims with
  | none => simp [admit, h]
  | some c =>
    simp only [admit, h, Option.some.injEq]
    split <;> rename_i hAuth
    · split <;> rename_i hScope
      · constructor
        · intro he
          cases he
          exact ⟨c, rfl, hAuth.1, hAuth.2.1, hAuth.2.2, hScope.1, hScope.2.1, hScope.2.2, rfl⟩
        · rintro ⟨_, rfl, _, _, _, _, _, _, rfl⟩
          rfl
      · constructor
        · intro he
          cases he
        · rintro ⟨_, rfl, _, _, _, ht, hs, hr, _⟩
          exact (hScope ⟨ht, hs, hr⟩).elim
    · constructor
      · intro he
        cases he
      · rintro ⟨_, rfl, hv, ha, ht, _⟩
        exact (hAuth ⟨hv, ha, ht⟩).elim

/-- The JWT issuer is trusted to attest the approver; digest equality is modeled as payload equality. -/
def approveAdjustment (r : Request) (e : EffectiveClaims) : Except Rejection (Option String) :=
  if r.operation = .adjust then
    match r.claims.bind (·.approval) with
    | none => .error .invalidApproval
    | some a =>
      if validIdentifier a.approver_id = true ∧ a.approver_id ≠ e.actor_id ∧
          r.adjustment = some a.adjustment then
        .ok (some a.approver_id)
      else .error .invalidApproval
  else .ok none

def authorize (r : Request) : Except Rejection Authorized :=
  match admit r with
  | .error rejection => .error rejection
  | .ok e =>
    match approveAdjustment r e with
    | .error rejection => .error rejection
    | .ok approver => .ok ⟨e, approver⟩

theorem authorize_preserves_admission (r : Request) (a : Authorized) :
    authorize r = .ok a → admit r = .ok a.effective := by
  unfold authorize
  split
  · simp
  · split
    · simp
    · intro h
      cases h
      assumption

theorem client_context_cannot_override (r : Request) (actor approver role mode : Option String) :
    authorize { r with
      client_actor := actor, client_approver := approver, client_role := role,
      client_isolation_mode := mode } =
    authorize r := rfl

theorem adjustment_requires_distinct_bound_approval (r : Request) (a : Authorized)
    (hOperation : r.operation = .adjust) (hAuthorized : authorize r = .ok a) :
    ∃ approval, r.claims.bind (·.approval) = some approval ∧
      a.approver_id = some approval.approver_id ∧ validIdentifier approval.approver_id = true ∧
      approval.approver_id ≠ a.effective.actor_id ∧ r.adjustment = some approval.adjustment := by
  have hAdmit := authorize_preserves_admission r a hAuthorized
  have hApprove : approveAdjustment r a.effective = .ok a.approver_id := by
    cases h : approveAdjustment r a.effective with
    | error _ => simp [authorize, hAdmit, h] at hAuthorized
    | ok approver =>
      have hEq : (⟨a.effective, approver⟩ : Authorized) = a := by
        simpa [authorize, hAdmit, h] using hAuthorized
      exact congrArg Except.ok (congrArg Authorized.approver_id hEq)
  rw [approveAdjustment, if_pos hOperation] at hApprove
  split at hApprove
  · cases hApprove
  · rename_i approval hClaim
    split at hApprove
    · rename_i hValid
      exact ⟨approval, hClaim, (Except.ok.inj hApprove).symm, hValid.1, hValid.2.1, hValid.2.2⟩
    · cases hApprove

structure ReleaseCase where
  id : String
  request : Request
  /-- Known owners of a point resource, or `none` for writes and list operations. -/
  resource_tenants : Option (List String)
  deriving FromJson

def evaluateReleaseCase (c : ReleaseCase) : Json :=
  let (status, errorCode, auth) :=
    match authorize c.request with
    | .error .unauthorized => (401, some "UNAUTHORIZED", none)
    | .error .forbidden => (403, some "FORBIDDEN", none)
    | .error .invalidApproval => (403, some "SEGREGATION_OF_DUTIES_VIOLATION", none)
    | .ok a =>
      if c.resource_tenants.all (fun owners : List String => owners.contains a.effective.tenant_id) then
        (200, none, some a)
      else (404, some "NOT_FOUND", none)
  Json.mkObj [
    ("id", toJson c.id), ("status", toJson (status : Nat)), ("error_code", toJson errorCode),
    ("authorization", toJson auth)]

def runReleaseModel (input : Lean.Json) : Except String Lean.Json := do
  let cases : Array ReleaseCase ← fromJson? input
  return .arr (cases.map evaluateReleaseCase)

end LoyaltySpec.TenantAuthorization
