import Lean.Data.Json

namespace LoyaltySpec.PiiProjection

open Lean (Json FromJson ToJson fromJson? toJson)

inductive Role where
  | ledger | relay | support | auditor

structure MaskedContact where
  masked_display_name : String
  masked_email : String
  masked_phone : String
  deriving DecidableEq, FromJson, ToJson

structure Record where
  masked : MaskedContact
  -- Private ciphertext and blind-index fields are abstract opaque values.
  private_fields : List String
  deriving FromJson

structure Projection extends MaskedContact where
  email_hmac_blind_idx : String
  phone_hmac_blind_idx : String
  deriving DecidableEq, ToJson

structure Access where
  private_read : List Bool
  can_shred : Bool
  vault_published : Bool
  projection : Option Projection
  deriving DecidableEq, ToJson

def restricted : Access := ⟨List.replicate 5 false, false, false, none⟩

def maskedPortal (c : MaskedContact) : Projection :=
  ⟨c, "<REDACTED_HMAC>", "<REDACTED_HMAC>"⟩

def observe (role : Role) (row : Record) : Access :=
  match role with
  | .ledger | .relay => restricted
  | .support => { restricted with projection := some (maskedPortal row.masked) }
  | .auditor => ⟨List.replicate 5 true, true, false, some (maskedPortal row.masked)⟩

theorem ledger_and_relay_have_no_vault_access (row : Record) :
    observe .ledger row = restricted ∧ observe .relay row = restricted :=
  ⟨rfl, rfl⟩

theorem masked_projection_ignores_private_fields (role : Role) (a b : Record)
    (sameMasked : a.masked = b.masked) :
    observe role a = observe role b := by
  cases role <;> simp [observe, sameMasked]

def runReleaseModel (input : Json) : Except String Json := do
  let role ← match ← (← input.getObjVal? "role").getStr? with
    | "ledger" => pure Role.ledger
    | "relay" => pure Role.relay
    | "support" => pure Role.support
    | "auditor" => pure Role.auditor
    | other => throw s!"Unknown PII fixture role: {other}"
  let row : Record ← fromJson? (← input.getObjVal? "record")
  return toJson (observe role row)

end LoyaltySpec.PiiProjection
