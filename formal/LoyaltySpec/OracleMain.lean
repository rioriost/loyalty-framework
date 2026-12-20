/-
  LoyaltySpec/OracleMain.lean
  Executable differential testing CLI (`loyalty-oracle`) conforming to
  `contracts/diff-trace-protocol.json`.
  Accepts `TraceInput` JSON on stdin or `--input <path>` and emits `TraceOutput` JSON on stdout.
-/

import Lean.Data.Json
import LoyaltySpec.State
import LoyaltySpec.Theorems
import LoyaltySpec.AdjustmentDualControl
import LoyaltySpec.BffProduction
import LoyaltySpec.CampaignBudget
import LoyaltySpec.DurableReceipt
import LoyaltySpec.LegacyRuleTranslation
import LoyaltySpec.MigrationReconciliation
import LoyaltySpec.OutboxRelease
import LoyaltySpec.PiiProjection
import LoyaltySpec.ReviewLifecycle
import LoyaltySpec.TenantAuthorization
import LoyaltySpec.TenantPersistence
import LoyaltySpec.WalletConcurrency
import LoyaltySpec.WalletFixedWidth
import LoyaltySpec.WalletKeyScope
import LoyaltySpec.WalletPostingAtomicity
import LoyaltySpec.WalletSnapshot

open Lean (Json ToJson toJson)
open LoyaltySpec

/-- Look up an optional field in a JSON object. -/
def getObjField? (j : Json) (key : String) : Option Json :=
  match j.getObjVal? key with
  | .ok v =>
    match v with
    | .null => none
    | _ => some v
  | .error _ => none

/-- Look up a `String` field in a JSON object with a fallback default. -/
def getStrFieldD (j : Json) (key : String) (defaultVal : String := "") : String :=
  match getObjField? j key with
  | some v =>
    match v.getStr? with
    | .ok s => s
    | .error _ => defaultVal
  | none => defaultVal

/-- Look up a `Nat` field in a JSON object with a fallback default. -/
def getNatFieldD (j : Json) (key : String) (defaultVal : Nat := 0) : Nat :=
  match getObjField? j key with
  | some v =>
    match v.getNat? with
    | .ok n => n
    | .error _ => defaultVal
  | none => defaultVal

/-- Parse a single JSON command object into a `LoyaltySpec.Command`. -/
def parseCommand (j : Json) (idx : Nat) : Except String Command := do
  let stepNo := getNatFieldD j "step" (idx + 1)
  let idemKey := getStrFieldD j "idempotency_key" s!"cmd-{stepNo}"
  let txTime := getNatFieldD j "tx_time" 0
  let kind :=
    let k := getStrFieldD j "kind" ""
    if k == "" then getStrFieldD j "op" "" else k
  let txId := getStrFieldD j "tx_id" s!"tx-{stepNo}"
  match kind with
  | "Earn" | "EARN" =>
    let rawLotId := getStrFieldD j "lot_id" ""
    let lotId := if rawLotId == "" then s!"lot-{txId}" else rawLotId
    let pts := getNatFieldD j "points" 0
    let expAt := getNatFieldD j "expires_at" (txTime + 86400)
    return Command.Earn stepNo idemKey txTime txId lotId pts expAt
  | "Redeem" | "REDEEM" =>
    let pts := getNatFieldD j "points" 0
    return Command.Redeem stepNo idemKey txTime txId pts
  | "PartialReturn" | "PARTIAL_RETURN" =>
    let refTxId := getStrFieldD j "ref_tx_id" ""
    let pts := getNatFieldD j "points" 0
    return Command.PartialReturn stepNo idemKey txTime txId refTxId pts
  | "Clawback" | "CLAWBACK" =>
    let refTxId := getStrFieldD j "ref_tx_id" ""
    let targetLotId := getStrFieldD j "target_lot_id" ""
    let pts := getNatFieldD j "points" 0
    return Command.Clawback stepNo idemKey txTime txId refTxId targetLotId pts
  | "AdminAdjust" | "ADJUSTMENT" =>
    let rawLotId := getStrFieldD j "lot_id" ""
    let lotId := if rawLotId == "" then s!"adj-{txId}" else rawLotId
    let pts ← match getObjField? j "points" with
      | some v => v.getInt?
      | none => throw "AdminAdjust requires signed integer points"
    let expAt := getNatFieldD j "expires_at" (txTime + 86400 * 365)
    return Command.AdminAdjust stepNo idemKey txTime txId lotId pts expAt
  | "ExpireSweep" | "EXPIRE_SWEEP" =>
    return Command.ExpireSweep stepNo idemKey txTime txId
  | other =>
    throw s!"Unsupported command kind: {other}"

/-- Parse an array of JSON command objects. -/
def parseCommandList (arr : Array Json) : Except String (List Command) := do
  let mut cmds : List Command := []
  for i in [:arr.size] do
    if h : i < arr.size then
      let cmd ← parseCommand arr[i] i
      cmds := cmds ++ [cmd]
  return cmds

/-- Escape and quote a JSON string using Lean's built-in JSON compressor. -/
def jsonStr (s : String) : String :=
  (Json.str s).compress

/-- Render an `Option String` as JSON `null` or `"..."`. -/
def jsonOptStr : Option String → String
  | none => "null"
  | some s => jsonStr s

/-- Render a `Bool` as JSON `true` or `false`. -/
def jsonBool (b : Bool) : String :=
  if b then "true" else "false"

/-- Render a `PointLot` in canonical field order matching `contracts/diff-trace-protocol.json`. -/
def renderLotJson (l : PointLot) : String :=
  "{ \"lot_id\": " ++ jsonStr l.lot_id ++
  ", \"earned_at\": " ++ toString l.earned_at ++
  ", \"expires_at\": " ++ toString l.expires_at ++
  ", \"initial_points\": " ++ toString l.initial_points ++
  ", \"remaining_points\": " ++ toString l.remaining_points ++
  ", \"expired_points\": " ++ toString l.expired_points ++ " }"

/-- Render a `DeltaEntry` in canonical field order matching `contracts/diff-trace-protocol.json`. -/
def renderDeltaJson (d : DeltaEntry) : String :=
  "{ \"lot_id\": " ++ jsonStr d.lot_id ++
  ", \"delta\": " ++ toString d.delta ++
  ", \"reason\": " ++ jsonStr d.reason ++ " }"

/-- Render a `StepResult` in canonical field order matching `contracts/diff-trace-protocol.json`. -/
def renderStepJson (r : StepResult) : String :=
  let lotsBody :=
    if r.lots.isEmpty then
      "[]"
    else
      "[\n        " ++ String.intercalate ",\n        " (r.lots.map renderLotJson) ++ "\n      ]"
  let deltasBody :=
    if r.deltas.isEmpty then
      "[]"
    else
      "[\n        " ++ String.intercalate ",\n        " (r.deltas.map renderDeltaJson) ++ "\n      ]"
  "    {\n" ++
  "      \"step\": " ++ toString r.step ++ ",\n" ++
  "      \"idempotency_key\": " ++ jsonStr r.idempotency_key ++ ",\n" ++
  "      \"status\": " ++ jsonStr r.status ++ ",\n" ++
  "      \"error_code\": " ++ jsonOptStr r.error_code ++ ",\n" ++
  "      \"idempotent_replay\": " ++ jsonBool r.idempotent_replay ++ ",\n" ++
  "      \"wallet_seq\": " ++ toString r.wallet_seq ++ ",\n" ++
  "      \"available_balance\": " ++ toString r.available_balance ++ ",\n" ++
  "      \"review_debt_total\": " ++ toString r.review_debt_total ++ ",\n" ++
  "      \"lots\": " ++ lotsBody ++ ",\n" ++
  "      \"deltas\": " ++ deltasBody ++ "\n" ++
  "    }"

/-- Runtime invariant check on final wallet state and step results. -/
def checkTraceInvariants (finalState : WalletState) (steps : List StepResult) : Bool × Bool × Bool × Bool × Bool :=
  let inv1 :=
    finalState.lots.all (fun l =>
      l.remaining_points + l.expired_points ≤ l.initial_points &&
      l.remaining_points ≤ l.initial_points) &&
    steps.all (fun s =>
      s.lots.all (fun l => l.remaining_points ≤ l.initial_points))
  let inv2 :=
    steps.all (fun s =>
      s.deltas.all (fun d => d.reason != "REDEEM_FEFO" || d.delta < 0))
  let inv3 :=
    finalState.redeem_records.all (fun r =>
      r.returned_points ≤ r.redeemed_points &&
      r.allocs.all (fun a => a.returned_points ≤ a.allocated_points))
  let inv4 :=
    finalState.lots.all (fun l => l.clawed_back_points ≤ l.initial_points)
  let inv5 :=
    steps.all (fun s => !s.idempotent_replay || s.deltas.isEmpty)
  (inv1, inv2, inv3, inv4, inv5)

/-- Render full `TraceOutput` JSON in canonical format. -/
def renderTraceOutput (protocolVersion : String) (seed : Nat) (walletId : String)
    (finalState : WalletState) (steps : List StepResult) : String :=
  let (inv1, inv2, inv3, inv4, inv5) := checkTraceInvariants finalState steps
  let stepsStr :=
    if steps.isEmpty then
      "[]"
    else
      "[\n" ++ String.intercalate ",\n" (steps.map renderStepJson) ++ "\n  ]"
  "{\n" ++
  "  \"protocol_version\": " ++ jsonStr protocolVersion ++ ",\n" ++
  "  \"seed\": " ++ toString seed ++ ",\n" ++
  "  \"wallet_id\": " ++ jsonStr walletId ++ ",\n" ++
  "  \"steps\": " ++ stepsStr ++ ",\n" ++
  "  \"invariants\": {\n" ++
  "    \"lot_conservation_and_nonneg\": " ++ jsonBool inv1 ++ ",\n" ++
  "    \"fefo_deterministic_and_unexpired\": " ++ jsonBool inv2 ++ ",\n" ++
  "    \"partial_refund_bounded_and_post_exp_neutral\": " ++ jsonBool inv3 ++ ",\n" ++
  "    \"clawback_accounting_identity\": " ++ jsonBool inv4 ++ ",\n" ++
  "    \"idempotency\": " ++ jsonBool inv5 ++ "\n" ++
  "  }\n" ++
  "}"

/-- Parse CLI arguments to extract optional `--input <path>`. -/
def parseInputPath : List String → Option String
  | [] => none
  | "--input" :: path :: _ => some path
  | "-i" :: path :: _ => some path
  | [path] =>
    if path.startsWith "-" then none else some path
  | _ :: rest => parseInputPath rest

/-- Check if a CLI flag is present. -/
def hasFlag (args : List String) (flag : String) : Bool :=
  args.any (· == flag)

/-- Read all lines from `stdin` until EOF. -/
partial def readAllStdin (acc : String := "") : IO String := do
  let stdin ← IO.getStdin
  let line ← stdin.getLine
  if line.isEmpty then
    return acc
  else
    readAllStdin (acc ++ line)

/-- Evaluate a single raw JSON string and return rendered TraceOutput JSON (pretty or compact). -/
def evaluateRawJson (rawJson : String) (compact : Bool := false) : Except String String := do
  let root ← Json.parse rawJson
  let traceObj := match getObjField? root "commands" with
    | some _ => root
    | none =>
      match getObjField? root "input" with
      | some inner => inner
      | none => root
  let protocolVersion := getStrFieldD traceObj "protocol_version" "1.0"
  let seed := getNatFieldD traceObj "seed" 1
  let walletId := getStrFieldD traceObj "wallet_id" "w-default"
  let cmdsJson ← match getObjField? traceObj "commands" with
    | some (.arr arr) => pure arr
    | _ => throw "Missing or invalid 'commands' array in TraceInput JSON"
  let cmds ← parseCommandList cmdsJson
  let initState : WalletState := { wallet_id := walletId }
  let (finalState, stepResults) := runTrace initState cmds
  let rendered := renderTraceOutput protocolVersion seed walletId finalState stepResults
  if compact then
    let parsedOut ← Json.parse rendered
    return parsedOut.compress
  else
    return rendered

/-- Stream newline-delimited JSON traces from stdin until EOF. -/
partial def runBatchJsonlStdin (stdout : IO.FS.Stream) : IO UInt32 := do
  let stdin ← IO.getStdin
  let line ← stdin.getLine
  if line.isEmpty then
    return 0
  let trimmed := line.trim
  if trimmed.isEmpty then
    runBatchJsonlStdin stdout
  else
    match evaluateRawJson trimmed true with
    | .error err =>
      IO.eprintln s!"Failed to evaluate batch line: {err}"
      return 1
    | .ok compactOut =>
      stdout.putStrLn compactOut
      stdout.flush
      runBatchJsonlStdin stdout

/-- Main entry point for `loyalty-oracle`. -/
def main (args : List String) : IO UInt32 := do
  if let "--release-model" :: rest := args then
    let [name] := rest
      | IO.eprintln "--release-model requires exactly one model name"; return 1
    let model : Option (Json → Except String Json) := match name with
      | "adjustment-dual-control" => some AdjustmentDualControl.runReleaseModel
      | "bff-production" => some BffProduction.runReleaseModel
      | "campaign-budget" => some CampaignBudget.runReleaseModel
      | "durable-receipt" => some DurableReceipt.runReleaseModel
      | "legacy-rule-translation" => some LegacyRuleTranslation.runReleaseModel
      | "migration-reconciliation" => some MigrationReconciliation.runReleaseModel
      | "outbox" => some OutboxRelease.runReleaseModel
      | "pii-projection" => some PiiProjection.runReleaseModel
      | "review-lifecycle" => some ReviewLifecycle.runReleaseModel
      | "tenant-authorization" => some TenantAuthorization.runReleaseModel
      | "tenant-persistence" => some TenantPersistence.runReleaseModel
      | "wallet-concurrency" => some WalletConcurrency.runReleaseModel
      | "wallet-fixed-width" => some WalletFixedWidth.runReleaseModel
      | "wallet-key-scope" => some WalletKeyScope.runReleaseModel
      | "wallet-posting-atomicity" => some WalletPostingAtomicity.runReleaseModel
      | "wallet-snapshot" => some WalletSnapshot.runReleaseModel
      | _ => none
    let some runModel := model
      | IO.eprintln s!"Unknown release model: {name}"; return 1
    let input ← readAllStdin
    match Json.parse input >>= runModel with
    | .error err =>
      IO.eprintln s!"Failed to evaluate release model {name}: {err}"
      return 1
    | .ok output =>
      IO.println output.compress
      return 0

  if hasFlag args "--version" || hasFlag args "-v" then
    IO.println "loyalty-oracle 0.1.0 (lean4 v4.15.0)"
    return 0

  if hasFlag args "--batch-jsonl" then
    let stdout ← IO.getStdout
    match parseInputPath args with
    | some path =>
      let content ← IO.FS.readFile path
      for line in content.splitOn "\n" do
        let trimmed := line.trim
        if !trimmed.isEmpty then
          match evaluateRawJson trimmed true with
          | .error err =>
            IO.eprintln s!"Failed to evaluate batch line: {err}"
            return 1
          | .ok compactOut =>
            stdout.putStrLn compactOut
      stdout.flush
      return 0
    | none =>
      runBatchJsonlStdin stdout
  else
    let rawJson ← match parseInputPath args with
      | some path => IO.FS.readFile path
      | none => readAllStdin
    match evaluateRawJson rawJson false with
    | .error err =>
      IO.eprintln s!"Failed to evaluate input JSON: {err}"
      return 1
    | .ok rendered =>
      IO.println rendered
      return 0
