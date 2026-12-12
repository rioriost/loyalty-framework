--------------------------- MODULE OutboxWorkerLease ---------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Formal TLA+ Specification of the HorizonDB Loyalty Transactional Outbox,
  Worker Lease Recovery (`SKIP LOCKED` + lease expiration), and Downstream
  Watermark Idempotency (`outbox_watermark_seq`).

  Models:
    - Committed wallet events with strictly increasing `wallet_seq \in 1..MaxSeq`
    - Multiple concurrent outbox workers `Workers` that may acquire leases,
      deliver events to the downstream projection/EventHubs consumer, crash
      mid-flight (after downstream delivery but before marking PUBLISHED),
      or let their lease expire when `clock` advances.
    - Downstream consumer enforcing `wallet_seq > consumer_watermark` so that
      re-delivered events after worker crash / lease expiry are suppressed
      with zero duplicate side effects.
*)

CONSTANTS
    Workers,        \* e.g. {"w1", "w2"}
    MaxSeq,         \* e.g. 2
    LeaseDuration,  \* e.g. 1
    MaxClock        \* e.g. 4

VARIABLES
    clock,              \* Discrete monotonic clock \in 0..MaxClock
    outbox_status,      \* [1..MaxSeq -> {"PENDING", "LEASED", "PUBLISHED"}]
    lease_owner,        \* [1..MaxSeq -> Workers \cup {"NONE"}]
    lease_expires_at,   \* [1..MaxSeq -> 0..(MaxClock + LeaseDuration)]
    in_flight_delivered,\* Subset of (Workers \X (1..MaxSeq)) delivered downstream before ACK
    consumer_watermark, \* Downstream highest applied wallet_seq \in 0..MaxSeq
    applied_count       \* [1..MaxSeq -> Nat] count of times each wallet_seq mutated downstream state

vars == <<clock, outbox_status, lease_owner, lease_expires_at,
          in_flight_delivered, consumer_watermark, applied_count>>

SeqDomain == 1..MaxSeq

TypeOK ==
    /\ clock \in 0..MaxClock
    /\ outbox_status \in [SeqDomain -> {"PENDING", "LEASED", "PUBLISHED"}]
    /\ lease_owner \in [SeqDomain -> Workers \cup {"NONE"}]
    /\ consumer_watermark \in 0..MaxSeq
    /\ \A s \in SeqDomain : applied_count[s] \in 0..2

Init ==
    /\ clock = 0
    /\ outbox_status = [s \in SeqDomain |-> "PENDING"]
    /\ lease_owner = [s \in SeqDomain |-> "NONE"]
    /\ lease_expires_at = [s \in SeqDomain |-> 0]
    /\ in_flight_delivered = {}
    /\ consumer_watermark = 0
    /\ applied_count = [s \in SeqDomain |-> 0]

\* Worker `w` claims the lowest-sequence available outbox row (`PENDING` or expired `LEASED`).
ClaimOutboxRow(w, s) ==
    /\ outbox_status[s] \in {"PENDING", "LEASED"}
    /\ (outbox_status[s] = "PENDING" \/ lease_expires_at[s] <= clock)
    \* Per-wallet ordering: earlier sequence numbers must already be PUBLISHED
    /\ \A prev \in 1..(s - 1) : outbox_status[prev] = "PUBLISHED"
    /\ outbox_status' = [outbox_status EXCEPT ![s] = "LEASED"]
    /\ lease_owner' = [lease_owner EXCEPT ![s] = w]
    /\ lease_expires_at' = [lease_expires_at EXCEPT ![s] = clock + LeaseDuration]
    /\ UNCHANGED <<clock, in_flight_delivered, consumer_watermark, applied_count>>

\* Worker `w` holding a valid lease delivers event `s` to downstream consumer.
\* Downstream consumer checks `s > consumer_watermark` (idempotent watermark guard).
DeliverDownstream(w, s) ==
    /\ outbox_status[s] = "LEASED"
    /\ lease_owner[s] = w
    /\ clock < lease_expires_at[s]
    /\ <<w, s>> \notin in_flight_delivered
    /\ in_flight_delivered' = in_flight_delivered \cup {<<w, s>>}
    /\ IF s = consumer_watermark + 1
       THEN /\ consumer_watermark' = s
            /\ applied_count' = [applied_count EXCEPT ![s] = @ + 1]
       ELSE \* Duplicate or already-watermarked delivery is suppressed!
            /\ UNCHANGED <<consumer_watermark, applied_count>>
    /\ UNCHANGED <<clock, outbox_status, lease_owner, lease_expires_at>>

\* Worker `w` commits `PUBLISHED` status in PostgreSQL outbox before lease expiry.
AckPublished(w, s) ==
    /\ outbox_status[s] = "LEASED"
    /\ lease_owner[s] = w
    /\ clock < lease_expires_at[s]
    /\ <<w, s>> \in in_flight_delivered
    /\ outbox_status' = [outbox_status EXCEPT ![s] = "PUBLISHED"]
    /\ lease_owner' = [lease_owner EXCEPT ![s] = "NONE"]
    /\ in_flight_delivered' = in_flight_delivered \ {<<w, s>>}
    /\ UNCHANGED <<clock, lease_expires_at, consumer_watermark, applied_count>>

\* Worker `w` crashes after downstream delivery (before AckPublished); lease remains until clock expires.
WorkerCrashAfterDelivery(w, s) ==
    /\ outbox_status[s] = "LEASED"
    /\ lease_owner[s] = w
    /\ <<w, s>> \in in_flight_delivered
    /\ in_flight_delivered' = in_flight_delivered \ {<<w, s>>}
    /\ UNCHANGED <<clock, outbox_status, lease_owner, lease_expires_at,
                   consumer_watermark, applied_count>>

\* Advance discrete clock up to MaxClock (enabling expired leases to be reclaimed).
TickClock ==
    /\ clock < MaxClock
    /\ clock' = clock + 1
    /\ UNCHANGED <<outbox_status, lease_owner, lease_expires_at,
                   in_flight_delivered, consumer_watermark, applied_count>>

Next ==
    \/ \E w \in Workers, s \in SeqDomain :
        \/ ClaimOutboxRow(w, s)
        \/ DeliverDownstream(w, s)
        \/ AckPublished(w, s)
        \/ WorkerCrashAfterDelivery(w, s)
    \/ TickClock

Spec == Init /\ [][Next]_vars

\* =============================================================================
\* Safety Invariants
\* =============================================================================

\* I1: Downstream consumer never applies any event more than once, even under
\*     worker crashes and lease takeover re-deliveries.
Inv_WatermarkIdempotency ==
    \A s \in SeqDomain : applied_count[s] <= 1

\* I2: Every PUBLISHED outbox event has been applied exactly once downstream
\*     and is covered by `consumer_watermark`.
Inv_PublishedImpliesAppliedOnce ==
    \A s \in SeqDomain :
        outbox_status[s] = "PUBLISHED" =>
            /\ applied_count[s] = 1
            /\ consumer_watermark >= s

\* I3: Prefix completeness — all events `1..consumer_watermark` are applied exactly once.
Inv_WatermarkPrefixConsistent ==
    \A s \in SeqDomain :
        (s <= consumer_watermark) <=> (applied_count[s] = 1)

=============================================================================
