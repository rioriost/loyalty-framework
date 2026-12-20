import Lean.Data.Json

namespace LoyaltySpec.ReviewLifecycle

open Lean (Json FromJson ToJson fromJson? toJson)

inductive Resolution where
  | waived
  | debtRecorded
  | recovered
  deriving DecidableEq

def Resolution.wireName : Resolution → String
  | .waived => "WAIVED"
  | .debtRecorded => "DEBT_RECORDED"
  | .recovered => "RECOVERED"

def parseResolution : String → Option Resolution
  | "WAIVED" => some .waived
  | "DEBT_RECORDED" => some .debtRecorded
  | "RECOVERED" => some .recovered
  | _ => none

def Resolution.releasedDebt (resolution : Resolution) (shortfall : Nat) : Nat :=
  match resolution with
  | .waived | .recovered => shortfall
  | .debtRecorded => 0

structure Audit where
  actor : String
  note : String
  server_time : String

inductive Status where
  | openCase
  | resolved (resolution : Resolution) (audit : Audit)

structure Identity where
  case_id : String
  wallet_id : String
  source_tx_id : String
  shortfall_points : Nat
  deriving FromJson

structure Review extends Identity where
  status : Status

structure Snapshot where
  review : Option Review
  review_debt_total : Nat

structure Request where
  id : String
  resolution : String
  signed_actor : String
  supplied_actor : String
  note : String
  server_time : String
  deriving FromJson

def Request.audit (request : Request) : Audit :=
  ⟨request.signed_actor, request.note, request.server_time⟩

inductive Rejection where
  | invalidResolution
  | missingCase
  | alreadyResolved
  | debtUnderflow

structure Observation where
  rejection : Option Rejection
  after : Snapshot

def resolve (before : Snapshot) (request : Request) : Observation :=
  match parseResolution request.resolution with
  | none => ⟨some .invalidResolution, before⟩
  | some resolution =>
    match before.review with
    | none => ⟨some .missingCase, before⟩
    | some review =>
      match review.status with
      | .resolved .. => ⟨some .alreadyResolved, before⟩
      | .openCase =>
        let released := resolution.releasedDebt review.shortfall_points
        if released ≤ before.review_debt_total then
          ⟨none, ⟨some {review with status := .resolved resolution request.audit},
            before.review_debt_total - released⟩⟩
        else
          -- PostgreSQL aborts the transaction if the wallet debt check fails.
          ⟨some .debtUnderflow, before⟩

theorem parse_resolution_iff (raw : String) (resolution : Resolution) :
    parseResolution raw = some resolution ↔ raw = resolution.wireName := by
  by_cases w : raw = "WAIVED"
  · subst raw
    cases resolution <;> decide
  by_cases d : raw = "DEBT_RECORDED"
  · subst raw
    cases resolution <;> decide
  by_cases r : raw = "RECOVERED"
  · subst raw
    cases resolution <;> decide
  have invalid : parseResolution raw = none := by
    simp [parseResolution, w, d, r]
  cases resolution <;> simp [invalid, Resolution.wireName, w, d, r]

theorem valid_commit_iff (before : Snapshot) (request : Request) :
    (resolve before request).rejection = none ↔
      ∃ (review : Review) (resolution : Resolution),
        before.review = some review ∧ review.status = .openCase ∧
        request.resolution = resolution.wireName ∧
        resolution.releasedDebt review.shortfall_points ≤ before.review_debt_total := by
  constructor
  · intro committed
    cases parsed : parseResolution request.resolution with
    | none => simp [resolve, parsed] at committed
    | some resolution =>
      cases stored : before.review with
      | none => simp [resolve, parsed, stored] at committed
      | some review =>
        cases stat : review.status with
        | resolved terminal audit => simp [resolve, parsed, stored, stat] at committed
        | openCase =>
          by_cases enough : resolution.releasedDebt review.shortfall_points ≤ before.review_debt_total
          · exact ⟨review, resolution, rfl, stat, (parse_resolution_iff _ _).mp parsed, enough⟩
          · simp [resolve, parsed, stored, stat, enough] at committed
  · rintro ⟨review, resolution, stored, stat, requested, enough⟩
    simp [resolve, (parse_resolution_iff _ _).mpr requested, stored, stat, enough]

theorem committed_resolution_audit (before : Snapshot) (request : Request)
    (review : Review) (resolution : Resolution)
    (stored : before.review = some review) (openCase : review.status = .openCase)
    (requested : request.resolution = resolution.wireName)
    (enough : resolution.releasedDebt review.shortfall_points ≤ before.review_debt_total) :
    let audit : Audit := ⟨request.signed_actor, request.note, request.server_time⟩
    (resolve before request).after =
      ⟨some {review with status := .resolved resolution audit},
        match resolution with
        | .waived | .recovered => before.review_debt_total - review.shortfall_points
        | .debtRecorded => before.review_debt_total⟩ := by
  have parsed := (parse_resolution_iff _ _).mpr requested
  cases resolution <;>
    simp only [Resolution.releasedDebt] at enough <;>
    simp [resolve, parsed, stored, openCase, Resolution.releasedDebt, enough, Request.audit]

theorem rejected_resolution_preserves_state (before : Snapshot) (request : Request)
    (rejection : Rejection) (rejected : (resolve before request).rejection = some rejection) :
    (resolve before request).after = before := by
  cases parsed : parseResolution request.resolution with
  | none => simp [resolve, parsed]
  | some resolution =>
    cases stored : before.review with
    | none => simp [resolve, parsed, stored]
    | some review =>
      cases stat : review.status with
      | resolved terminal audit => simp [resolve, parsed, stored, stat]
      | openCase =>
        by_cases enough : resolution.releasedDebt review.shortfall_points ≤ before.review_debt_total
        · simp [resolve, parsed, stored, stat, enough] at rejected
        · simp [resolve, parsed, stored, stat, enough]

theorem terminal_resolution_is_final (before : Snapshot) (request : Request)
    (review : Review) (terminal : Resolution) (audit : Audit) (replacement : Resolution)
    (stored : before.review = some review) (closed : review.status = .resolved terminal audit)
    (requested : request.resolution = replacement.wireName) :
    resolve before request = ⟨some .alreadyResolved, before⟩ := by
  simp [resolve, (parse_resolution_iff _ _).mpr requested, stored, closed]

private def Review.json (review : Review) : Json :=
  let (status, audit) := match review.status with
    | .openCase => ("OPEN", none)
    | .resolved resolution audit => (resolution.wireName, some audit)
  Json.mkObj [
    ("case_id", toJson review.case_id), ("wallet_id", toJson review.wallet_id),
    ("source_tx_id", toJson review.source_tx_id), ("shortfall_points", toJson review.shortfall_points),
    ("status", toJson status), ("resolved_by", toJson (audit.map Audit.actor)),
    ("resolution_note", toJson (audit.map Audit.note)),
    ("resolved_at", toJson (audit.map Audit.server_time))]

private def Observation.json (observation : Observation) (id : String) : Json :=
  let (status, errorCode) : Nat × Option String := match observation.rejection with
    | none => (200, none)
    | some .invalidResolution => (400, some "INVALID_REQUEST")
    | some .missingCase => (404, some "NOT_FOUND")
    | some .alreadyResolved => (409, some "CONFLICT")
    | some .debtUnderflow => (503, some "LEDGER_UNAVAILABLE")
  Json.mkObj [
    ("id", toJson id), ("status", toJson status), ("error_code", toJson errorCode),
    ("review", toJson (observation.after.review.map Review.json)),
    ("review_debt_total", toJson observation.after.review_debt_total)]

private structure Scenario where
  review : Option Identity
  review_debt_total : Nat
  requests : List Request
  deriving FromJson

def runReleaseModel (input : Json) : Except String Json := do
  let scenarios : List Scenario ← fromJson? input
  return toJson <| scenarios.map fun scenario =>
    let initial : Snapshot :=
      ⟨scenario.review.map (fun identity => ⟨identity, .openCase⟩), scenario.review_debt_total⟩
    let (_, results) := scenario.requests.foldl (fun (before, results) request =>
      let observation := resolve before request
      (observation.after, observation.json request.id :: results)) (initial, [])
    results.reverse

end LoyaltySpec.ReviewLifecycle
