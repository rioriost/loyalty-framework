import Lean.Data.Json

namespace LoyaltySpec.BffProduction

open Lean (Json toJson)

inductive Route where
  | denyDemo
  | local
  | proxy (target : String)
  deriving DecidableEq

def demoPath (path : String) : Bool :=
  path.startsWith "/v1/demo/" || path.startsWith "/v1/debug/" || path == "/v1/trace/execute"

def healthPath (method path : String) : Bool :=
  method == "GET" && (["/healthz", "/bff/health", "/bff/rust-health"].contains path)

def upstreamPath (path : String) : Bool :=
  path.startsWith "/v1/" || path.startsWith "/control-plane/v1/"

def route (method path query : String) : Route :=
  if demoPath path then .denyDemo
  else if healthPath method path then .proxy "/healthz"
  else if upstreamPath path then .proxy (path ++ query)
  else .local

theorem production_routing (method path query : String) :
    (demoPath path = true → route method path query = .denyDemo) ∧
    (demoPath path = false → healthPath method path = true →
      route method path query = .proxy "/healthz") ∧
    (demoPath path = false → healthPath method path = false → upstreamPath path = true →
      route method path query = .proxy (path ++ query)) := by
  refine ⟨fun h => ?_, fun hd hh => ?_, fun hd hh hu => ?_⟩
  · simp [route, h]
  · simp [route, hd, hh]
  · simp [route, hd, hh, hu]

inductive UpstreamResult where
  | response (status : Nat)
  | timeout
  | unavailable

structure ProxyResponse where
  status : Nat
  engine : String
  error_code : Option String := none
  deriving Lean.ToJson

def finishProxy : UpstreamResult → ProxyResponse
  | .response status => ⟨status, "rust-api-proxy", none⟩
  | .timeout => ⟨504, "rust-api-proxy-error", some "UPSTREAM_OUTCOME_UNKNOWN"⟩
  | .unavailable => ⟨502, "rust-api-proxy-error", some "UPSTREAM_RUST_API_UNAVAILABLE"⟩

theorem proxy_preserves_upstream_and_fails_closed (result : UpstreamResult) :
    match result with
    | .response status =>
      (finishProxy result).status = status ∧ (finishProxy result).engine = "rust-api-proxy"
    | .timeout =>
      finishProxy result = ⟨504, "rust-api-proxy-error", some "UPSTREAM_OUTCOME_UNKNOWN"⟩
    | .unavailable =>
      finishProxy result = ⟨502, "rust-api-proxy-error", some "UPSTREAM_RUST_API_UNAVAILABLE"⟩ := by
  cases result
  · exact ⟨rfl, rfl⟩
  · rfl
  · rfl

private def runRequest (input : Json) : Except String Json := do
  let method ← (← input.getObjVal? "method").getStr?
  let path ← (← input.getObjVal? "path").getStr?
  let query ← (← input.getObjVal? "query").getStr?
  let output ← match route method path query with
    | .denyDemo => pure (none, ⟨403, "rust-api-proxy-error", some "DEMO_ENDPOINT_DISABLED_IN_PRODUCTION"⟩)
    | .local => pure (none, ⟨404, "rust-api-proxy-error", some "ENDPOINT_NOT_FOUND"⟩)
    | .proxy target => do
      let result ← match ← (← input.getObjVal? "outcome").getStr? with
        | "response" => pure (.response (← (← input.getObjVal? "status").getNat?))
        | "timeout" => pure .timeout
        | "unavailable" => pure .unavailable
        | other => throw s!"Unknown upstream outcome: {other}"
      pure (some target, finishProxy result)
  let (target, response) : Option String × ProxyResponse := output
  return Json.mkObj [("target", toJson target), ("response", toJson response)]

/-- Canonical request paths only; the local cases in this model are unknown non-portal paths. -/
def runReleaseModel (input : Json) : Except String Json := do
  let requests ← input.getArr?
  return Json.arr (← requests.mapM runRequest)

end LoyaltySpec.BffProduction
