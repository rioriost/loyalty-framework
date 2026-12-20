import Lean.Data.Json

namespace LoyaltySpec.OutboxRelease

open Lean (Json FromJson ToJson fromJson? toJson)

structure Event where
  id : String
  seq : Nat
  watermark : Option Nat
  published : Bool := false
  generation : Nat := 0
  leaseUntil : Option Nat := none
  deriving Repr

structure Ticket where
  eventId : String
  generation : Nat
  deriving Repr

structure Attempt where
  ticket : Ticket
  status : Nat
  deriving Repr

def aboveWatermark (event : Event) : Bool :=
  event.watermark.any (· < event.seq)

def leaseActive (now : Nat) (event : Event) : Bool :=
  event.leaseUntil.any (now < ·)

def claimable (now : Nat) (event : Event) : Bool :=
  !event.published && aboveWatermark event && !leaseActive now event

def claimEvent (now : Nat) (event : Event) : Event :=
  if claimable now event then
    { event with generation := event.generation + 1, leaseUntil := some (now + 30) }
  else event

def successful (attempt : Attempt) : Bool :=
  200 ≤ attempt.status && attempt.status < 300

def canAck (now : Nat) (event : Event) (attempt : Attempt) : Bool :=
  successful attempt && !event.published && (attempt.ticket.eventId == event.id) &&
    (attempt.ticket.generation == event.generation) && leaseActive now event

def ackEvent (now : Nat) (event : Event) (attempt : Attempt) : Event :=
  if canAck now event attempt then { event with published := true, leaseUntil := none }
  else event

-- A missing wallet is ineligible for the relay's inner join, but retention preserves its event.
def retentionPending (event : Event) : Bool :=
  !event.published && (event.watermark.isNone || aboveWatermark event)

def canDropPartition (oldEnough : Bool) (events : List Event) : Bool :=
  oldEnough && !(events.any retentionPending)

def retainPartition (oldEnough : Bool) (events : List Event) : List Event :=
  if canDropPartition oldEnough events then [] else events

theorem expired_lease_retriable (now deadline : Nat) (event : Event)
    (pending : event.published = false) (deliverable : aboveWatermark event = true)
    (expires : event.leaseUntil = some deadline) (expired : deadline ≤ now) :
    claimable now event = true ∧
    (claimEvent now event).generation = event.generation + 1 ∧
    (claimEvent now event).leaseUntil = some (now + 30) := by
  have inactive : ¬ now < deadline := Nat.not_lt.mpr expired
  simp [claimEvent, claimable, pending, deliverable, leaseActive, expires, inactive]

theorem acknowledgment_iff_successful_current_lease (now : Nat) (event : Event)
    (attempt : Attempt) (pending : event.published = false) :
    (ackEvent now event attempt).published = true ↔
      (200 ≤ attempt.status ∧ attempt.status < 300) ∧
      attempt.ticket.eventId = event.id ∧ attempt.ticket.generation = event.generation ∧
      ∃ expires, event.leaseUntil = some expires ∧ now < expires := by
  cases lease : event.leaseUntil with
  | none => simp [ackEvent, canAck, leaseActive, pending, lease]
  | some expires =>
    simp [ackEvent, canAck, leaseActive, successful, pending, lease, and_assoc]
    split <;> simp_all

theorem stale_lease_cannot_ack_reclaim (claimTime ackTime : Nat) (event : Event) (attempt : Attempt)
    (available : claimable claimTime event = true)
    (previous : attempt.ticket.generation = event.generation) :
    ackEvent ackTime (claimEvent claimTime event) attempt = claimEvent claimTime event := by
  simp [claimEvent, available, ackEvent, canAck, previous]

private theorem watermark_ineligible (now watermark : Nat) (event : Event)
    (known : event.watermark = some watermark) (suppressed : event.seq ≤ watermark) :
    claimable now event = false := by
  have notAbove : ¬ watermark < event.seq := Nat.not_lt.mpr suppressed
  simp [claimable, aboveWatermark, known, notAbove]

theorem watermark_suppresses_claim (now watermark : Nat) (events : List Event) (event : Event)
    (known : event.watermark = some watermark) (suppressed : event.seq ≤ watermark) :
    events.find? (claimable now) ≠ some event := by
  intro selected
  have eligible : claimable now event = true := List.find?_some selected
  rw [watermark_ineligible now watermark event known suppressed] at eligible
  contradiction

theorem retention_preserves_pending_partition (oldEnough : Bool) (events : List Event)
    (event : Event) (inPartition : event ∈ events) (pending : event.published = false)
    (protect : event.watermark = none ∨ aboveWatermark event = true) :
    retainPartition oldEnough events = events := by
  have outstanding : retentionPending event = true := by
    rcases protect with missing | above <;> simp [retentionPending, pending, *]
  have blocked : events.any retentionPending = true :=
    List.any_eq_true.mpr ⟨event, inPartition, outstanding⟩
  simp [retainPartition, canDropPartition, blocked]

private structure InputEvent where
  id : String
  seq : Nat
  watermark : Option Nat
  published : Bool
  deriving FromJson

private structure Input where
  protocol_version : Nat
  case_id : String
  old_partition : Bool
  events : List InputEvent
  steps : List Json
  deriving FromJson

private structure EventView where
  id : String
  published : Bool
  leased : Bool
  active : Bool
  deriving ToJson

private structure StepView where
  claimed : Bool
  acknowledged : Bool
  dropped : Bool
  events : List EventView
  deriving ToJson

private structure RequestView where
  event_id : String
  status : Nat
  deriving ToJson

private structure State where
  now : Nat := 0
  partitionPresent : Bool := true
  oldEnough : Bool
  events : List Event
  tickets : List (String × Ticket) := []
  attempts : List (String × Attempt) := []
  requests : List RequestView := []

private def State.claim (state : State) (name : String) : State × Bool :=
  match state.events.find? (claimable state.now) with
  | none => (state, false)
  | some event =>
    let claimed := claimEvent state.now event
    let ticket : Ticket := ⟨claimed.id, claimed.generation⟩
    ({ state with
      events := state.events.map fun row => if row.id == event.id then claimed else row
      tickets := (name, ticket) :: state.tickets }, true)

private def State.send (state : State) (name : String) (status : Nat) : Except String State := do
  let some (_, ticket) := state.tickets.find? (·.1 == name)
    | throw s!"unknown Outbox ticket {name}"
  return { state with
    attempts := (name, ⟨ticket, status⟩) :: state.attempts
    requests := ⟨ticket.eventId, status⟩ :: state.requests }

private def State.ack (state : State) (name : String) : State × Bool :=
  match state.attempts.find? (·.1 == name) with
  | none => (state, false)
  | some (_, attempt) =>
    let event := state.events.find? (·.id == attempt.ticket.eventId)
    let acknowledged := event.any (fun row => canAck state.now row attempt)
    ({ state with events := state.events.map fun row => ackEvent state.now row attempt }, acknowledged)

private def State.step (state : State) (command : Json) : Except String (State × StepView) := do
  let op ← (← command.getObjVal? "op").getStr?
  let ticket := fun () => (command.getObjVal? "ticket").bind Json.getStr?
  let (next, claimed, acknowledged, dropped) ← match op with
    | "claim" =>
      let (s, c) := state.claim (← ticket ())
      pure (s, c, false, false)
    | "send" =>
      let s ← state.send (← ticket ()) (← (← command.getObjVal? "status").getNat?)
      pure (s, false, false, false)
    | "ack" =>
      let (s, a) := state.ack (← ticket ())
      pure (s, false, a, false)
    | "tick" => do
      let name ← ticket ()
      let (s, c) := state.claim name
      if c then
        let s ← s.send name (← (← command.getObjVal? "status").getNat?)
        let (s, a) := s.ack name
        pure (s, c, a, false)
      else pure (s, false, false, false)
    | "advance" =>
      let seconds ← (← command.getObjVal? "seconds").getNat?
      pure ({ state with now := state.now + seconds }, false, false, false)
    | "maintain" =>
      let dropped := state.partitionPresent && canDropPartition state.oldEnough state.events
      pure ({ state with
        partitionPresent := state.partitionPresent && !dropped
        events := retainPartition state.oldEnough state.events }, false, false, dropped)
    | other => throw s!"unknown Outbox release-model operation {other}"
  return (next, {
    claimed, acknowledged, dropped
    events := next.events.map fun row =>
      ⟨row.id, row.published, row.leaseUntil.isSome, leaseActive next.now row⟩
  })

/-- Trace execution over one tenant and partition, in claim order. Clock and lease generations are logical. -/
def runReleaseModel (input : Json) : Except String Json := do
  let trace : Input ← fromJson? input
  unless trace.protocol_version == 1 do throw "unsupported Outbox release-model protocol version"
  let events : List Event := trace.events.map fun row => ⟨row.id, row.seq, row.watermark,
    row.published, 0, none⟩
  unless (events.map Event.id).Nodup do throw "duplicate Outbox event IDs"
  let mut state : State := { oldEnough := trace.old_partition, events }
  let mut steps : Array StepView := #[]
  for cmd in trace.steps do
    let (next, view) ← state.step cmd
    state := next
    steps := steps.push view
  return Json.mkObj [
    ("protocol_version", toJson trace.protocol_version), ("case_id", toJson trace.case_id),
    ("steps", toJson steps), ("requests", toJson state.requests.reverse)]

end LoyaltySpec.OutboxRelease
