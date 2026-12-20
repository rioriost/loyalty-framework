import Lean.Data.Json

namespace LoyaltySpec.TenantPersistence

open Lean (Json FromJson ToJson fromJson? toJson)

def effectiveTenant : Option String → Option String
  | none => none
  | some tenant => if tenant = "" then none else some tenant

-- SQL only admits TRUE, not UNKNOWN, for USING and WITH CHECK.
def permitted (context : Option String) (tenant : String) : Bool :=
  decide (effectiveTenant context = some tenant)

def visible (context : Option String) (tenants : List String) : List String :=
  tenants.filter (permitted context)

inductive Decision where
  | applied | hidden | rejected
  deriving DecidableEq

instance : ToJson Decision where
  toJson
    | .applied => toJson "applied"
    | .hidden => toJson "hidden"
    | .rejected => toJson "42501"

def insert (context : Option String) (newTenant : String) : Decision :=
  if permitted context newTenant then .applied else .rejected

def update (context : Option String) (oldTenant newTenant : String) : Decision :=
  if permitted context oldTenant then insert context newTenant else .hidden

theorem visible_iff_effective_tenant (context : Option String) (tenants : List String)
    (tenant : String) :
    tenant ∈ visible context tenants ↔ tenant ∈ tenants ∧ effectiveTenant context = some tenant := by
  simp [visible, permitted]

theorem insert_applied_iff_effective_tenant (context : Option String) (tenant : String) :
    insert context tenant = .applied ↔ effectiveTenant context = some tenant := by
  simp [insert, permitted, apply_ite]

theorem update_applied_iff_both_effective_tenant
    (context : Option String) (oldTenant newTenant : String) :
    update context oldTenant newTenant = .applied ↔
      effectiveTenant context = some oldTenant ∧ effectiveTenant context = some newTenant := by
  by_cases oldAllowed : effectiveTenant context = some oldTenant
  · simp [update, permitted, oldAllowed, insert_applied_iff_effective_tenant]
  · simp [update, permitted, oldAllowed, show Decision.hidden ≠ Decision.applied from by decide]

theorem update_cannot_reassign_tenant (context : Option String) (oldTenant newTenant : String)
    (applied : update context oldTenant newTenant = .applied) : oldTenant = newTenant := by
  obtain ⟨old, new⟩ := (update_applied_iff_both_effective_tenant ..).mp applied
  exact Option.some.inj (old.symm.trans new)

theorem missing_context_fails_closed (context : Option String) (tenants : List String)
    (oldTenant newTenant : String) (missing : context = none ∨ context = some "") :
    visible context tenants = [] ∧ insert context newTenant = .rejected ∧
      update context oldTenant newTenant = .hidden := by
  have normalized : effectiveTenant context = none := by
    rcases missing with rfl | rfl <;> simp [effectiveTenant]
  refine ⟨?_, ?_, ?_⟩
  · induction tenants with
    | nil => rfl
    | cons head tail ih =>
      simp [visible] at ih
      simp [visible, permitted, normalized, ih]
  · simp [insert, permitted, normalized]
  · simp [update, permitted, normalized]

structure BalanceRow where
  tenant : String
  balance : Nat
  deriving FromJson, ToJson

def incrementVisible (context : Option String) (row : BalanceRow) : BalanceRow :=
  if update context row.tenant row.tenant = .applied
  then { row with balance := row.balance + 1 }
  else row

theorem foreign_balance_unchanged (context : Option String) (row : BalanceRow)
    (foreign : effectiveTenant context ≠ some row.tenant) :
    incrementVisible context row = row := by
  simp [incrementVisible, update_applied_iff_both_effective_tenant, foreign]

structure Assignment where
  old_tenant : String
  new_tenant : String
  deriving FromJson

structure Fixture where
  context : Option String
  rows : List BalanceRow
  insert_targets : List String
  assignments : List Assignment
  deriving FromJson

def runReleaseModel (input : Json) : Except String Json := do
  let fixture : Fixture ← fromJson? input
  let selected := visible fixture.context (fixture.rows.map BalanceRow.tenant)
  return Json.mkObj [
    ("effective_context", toJson (effectiveTenant fixture.context)),
    ("selected", toJson selected),
    ("updated", toJson selected),
    ("balances", toJson (fixture.rows.map (incrementVisible fixture.context))),
    ("insert", toJson (fixture.insert_targets.map (insert fixture.context))),
    ("reassign", toJson (fixture.assignments.map fun assignment =>
      update fixture.context assignment.old_tenant assignment.new_tenant))
  ]

end LoyaltySpec.TenantPersistence
