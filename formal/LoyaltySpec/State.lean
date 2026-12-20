/-
  LoyaltySpec/State.lean
  Formal state transition model for the Multi-Tenant Loyalty Point Ledger
  (Chapters 3, 4, 9 of docs/loyalty-system-design.html & contracts/diff-trace-protocol.json).
-/

namespace LoyaltySpec

/-- Default synchronous expiration sweep chunk limit per command. -/
def maxSyncExpireLots : Nat := 50

/-- A point lot granted by an `Earn` transaction.
    All point quantities are `Nat` (non-negative by construction). -/
structure PointLot where
  lot_id             : String
  source_tx_id       : String := ""
  source_is_earn     : Bool := false
  earned_at          : Nat
  expires_at         : Nat
  initial_points     : Nat
  remaining_points   : Nat
  expired_points     : Nat
  clawed_back_points : Nat := 0
  deriving Repr, DecidableEq, Inhabited

/-- A single lot delta entry emitted during a command step. -/
structure DeltaEntry where
  lot_id : String
  delta  : Int
  reason : String
  deriving Repr, DecidableEq, Inhabited

/-- Per-lot allocation recorded during a `Redeem` command, used for LIFO `PartialReturn`. -/
structure RedeemAlloc where
  lot_id           : String
  expires_at       : Nat := 0
  allocated_points : Nat
  returned_points  : Nat := 0
  deriving Repr, DecidableEq, Inhabited

/-- Recorded `Redeem` transaction metadata for LIFO partial return resolution. -/
structure RedeemRecord where
  tx_id           : String
  redeemed_points : Nat
  returned_points : Nat := 0
  allocs          : List RedeemAlloc
  deriving Repr, DecidableEq, Inhabited

/-- Recorded outcome for a processed `idempotency_key`. -/
structure IdempotencyRecord where
  idempotency_key : String
  payload_sig     : String := ""
  status          : String
  error_code      : Option String
  deriving Repr, DecidableEq, Inhabited

/-- Complete deterministic state of a single loyalty wallet. -/
structure WalletState where
  wallet_id           : String := ""
  wallet_seq          : Nat := 0
  available_balance   : Nat := 0
  review_debt_total   : Nat := 0
  lots                : List PointLot := []
  redeem_records      : List RedeemRecord := []
  idempotency_records : List IdempotencyRecord := []
  deriving Repr, DecidableEq, Inhabited

/-- Commands supported by the deterministic loyalty ledger state machine. -/
inductive Command where
  | Earn
      (step            : Nat)
      (idempotency_key : String)
      (tx_time         : Nat)
      (tx_id           : String)
      (lot_id          : String)
      (points          : Nat)
      (expires_at      : Nat)
  | Redeem
      (step            : Nat)
      (idempotency_key : String)
      (tx_time         : Nat)
      (tx_id           : String)
      (points          : Nat)
  | PartialReturn
      (step            : Nat)
      (idempotency_key : String)
      (tx_time         : Nat)
      (tx_id           : String)
      (ref_tx_id       : String)
      (points          : Nat)
  | Clawback
      (step            : Nat)
      (idempotency_key : String)
      (tx_time         : Nat)
      (tx_id           : String)
      (ref_tx_id       : String)
      (target_lot_id   : String)
      (points          : Nat)
  | AdminAdjust
      (step            : Nat)
      (idempotency_key : String)
      (tx_time         : Nat)
      (tx_id           : String)
      (lot_id          : String)
      (points          : Int)
      (expires_at      : Nat)
  | ExpireSweep
      (step            : Nat)
      (idempotency_key : String)
      (tx_time         : Nat)
      (tx_id           : String)
  deriving Repr, DecidableEq, Inhabited

/-- Normalized output of executing a single command step. -/
structure StepResult where
  step              : Nat
  idempotency_key   : String
  status            : String
  error_code        : Option String
  idempotent_replay : Bool
  wallet_seq        : Nat
  available_balance : Nat
  review_debt_total : Nat
  lots              : List PointLot
  deltas            : List DeltaEntry
  deriving Repr, DecidableEq, Inhabited

/-- Extract step number from any `Command`. -/
def Command.stepNo : Command → Nat
  | .Earn n _ _ _ _ _ _ => n
  | .Redeem n _ _ _ _ => n
  | .PartialReturn n _ _ _ _ _ => n
  | .Clawback n _ _ _ _ _ _ => n
  | .AdminAdjust n _ _ _ _ _ _ => n
  | .ExpireSweep n _ _ _ => n

/-- Extract `idempotency_key` from any `Command`. -/
def Command.idempotencyKey : Command → String
  | .Earn _ k _ _ _ _ _ => k
  | .Redeem _ k _ _ _ => k
  | .PartialReturn _ k _ _ _ _ => k
  | .Clawback _ k _ _ _ _ _ => k
  | .AdminAdjust _ k _ _ _ _ _ => k
  | .ExpireSweep _ k _ _ => k

/-- Extract `tx_time` from any `Command`. -/
def Command.txTime : Command → Nat
  | .Earn _ _ t _ _ _ _ => t
  | .Redeem _ _ t _ _ => t
  | .PartialReturn _ _ t _ _ _ => t
  | .Clawback _ _ t _ _ _ _ => t
  | .AdminAdjust _ _ t _ _ _ _ => t
  | .ExpireSweep _ _ t _ => t

/-- Canonical payload signature for `idempotency_key` conflict detection (`IDEMPOTENCY_CONFLICT`).
    Excludes `step`, `tx_time`, and `tx_id` so legitimate retries at a later timestamp replay cleanly,
    while any mutation to command kind, target lot/reference, or points is rejected. -/
def Command.payloadSig : Command → String
  | .Earn _ _ _ _ lot_id points _ => "Earn|" ++ lot_id ++ "|" ++ toString points
  | .Redeem _ _ _ _ points => "Redeem|" ++ toString points
  | .PartialReturn _ _ _ _ ref_tx_id points => "PartialReturn|" ++ ref_tx_id ++ "|" ++ toString points
  | .Clawback _ _ _ _ ref_tx_id target_lot_id points =>
      "Clawback|" ++ ref_tx_id ++ "|" ++ target_lot_id ++ "|" ++ toString points
  | .AdminAdjust _ _ _ _ lot_id points _ => "AdminAdjust|" ++ lot_id ++ "|" ++ toString points
  | .ExpireSweep _ _ _ _ => "ExpireSweep"

/-- Exact FEFO total ordering: `(expires_at ASC, earned_at ASC, lot_id ASC)`
    using ASCII codepoint comparison on `lot_id`. -/
def fefoLe (a b : PointLot) : Bool :=
  if a.expires_at != b.expires_at then
    decide (a.expires_at < b.expires_at)
  else if a.earned_at != b.earned_at then
    decide (a.earned_at < b.earned_at)
  else
    decide (a.lot_id ≤ b.lot_id)

/-- Canonical output ordering by ASCII `lot_id ASC` (`COLLATE "C"`). -/
def lotIdLe (a b : PointLot) : Bool :=
  decide (a.lot_id ≤ b.lot_id)

/-- Generic structural insertion into a sorted list. -/
def insertBy (le : α → α → Bool) (x : α) : List α → List α
  | [] => [x]
  | y :: ys => if le x y then x :: y :: ys else y :: insertBy le x ys

/-- Generic structural insertion sort. -/
def sortBy (le : α → α → Bool) : List α → List α
  | [] => []
  | x :: xs => insertBy le x (sortBy le xs)

/-- Sort lots in strict FEFO order `(expires_at ASC, earned_at ASC, lot_id ASC)`. -/
def sortLotsFefo (lots : List PointLot) : List PointLot :=
  sortBy fefoLe lots

/-- Sort lots in canonical ASCII `lot_id ASC` order. -/
def sortLotsById (lots : List PointLot) : List PointLot :=
  sortBy lotIdLe lots

/-- Whether a lot is strictly unexpired at `tx_time` (`tx_time < lot.expires_at`). -/
def isUnexpired (tx_time : Nat) (lot : PointLot) : Bool :=
  decide (tx_time < lot.expires_at)

/-- Unexpired remaining points contributed by a single lot at `tx_time`. -/
def lotUnexpiredPoints (tx_time : Nat) (lot : PointLot) : Nat :=
  if isUnexpired tx_time lot then lot.remaining_points else 0

/-- Sum of unexpired `remaining_points` across a list of lots at `tx_time`. -/
def sumUnexpiredRemaining (tx_time : Nat) : List PointLot → Nat
  | [] => 0
  | l :: ls => lotUnexpiredPoints tx_time l + sumUnexpiredRemaining tx_time ls

/-- Available balance of a list of lots at `tx_time`, defined as the sum of unexpired `remaining_points`. -/
def availableBalance (lots : List PointLot) (tx_time : Nat) : Nat :=
  sumUnexpiredRemaining tx_time lots

/-- Sum of all `remaining_points` across a list of lots. -/
def sumRemaining : List PointLot → Nat
  | [] => 0
  | l :: ls => l.remaining_points + sumRemaining ls

/-- Synchronous expiration sweep on FEFO-sorted lots:
    expires up to `budget` lots where `remaining_points > 0` and `expires_at <= tx_time`. -/
def sweepSortedLots (tx_time : Nat) (budget : Nat) : List PointLot → List PointLot × List DeltaEntry
  | [] => ([], [])
  | l :: ls =>
    if budget > 0 && l.remaining_points > 0 && decide (l.expires_at ≤ tx_time) then
      let amt := l.remaining_points
      let l' : PointLot := { l with
        remaining_points := 0
        expired_points   := l.expired_points + amt
      }
      let d : DeltaEntry := {
        lot_id := l.lot_id
        delta  := -(Int.ofNat amt)
        reason := "EXPIRE_SWEEP"
      }
      let (ls', ds) := sweepSortedLots tx_time (budget - 1) ls
      (l' :: ls', d :: ds)
    else
      let (ls', ds) := sweepSortedLots tx_time budget ls
      (l :: ls', ds)

/-- Run synchronous expiration sweep at step start (up to 50 lots in FEFO order). -/
def syncExpireSweep (tx_time : Nat) (lots : List PointLot) : List PointLot × List DeltaEntry :=
  sweepSortedLots tx_time maxSyncExpireLots (sortLotsFefo lots)

/-- Deterministic FEFO allocation pass over a FEFO-sorted list of lots.
    Never consumes from any lot with `expires_at <= tx_time`. -/
def fefoAllocateOnSorted (tx_time : Nat) (need : Nat) :
    List PointLot → List PointLot × List RedeemAlloc × List DeltaEntry × Nat
  | [] => ([], [], [], need)
  | l :: ls =>
    if need > 0 && isUnexpired tx_time l && l.remaining_points > 0 then
      let take := min need l.remaining_points
      let l' : PointLot := { l with remaining_points := l.remaining_points - take }
      let alloc : RedeemAlloc := {
        lot_id           := l.lot_id
        expires_at       := l.expires_at
        allocated_points := take
        returned_points  := 0
      }
      let d : DeltaEntry := {
        lot_id := l.lot_id
        delta  := -(Int.ofNat take)
        reason := "REDEEM_FEFO"
      }
      let (ls', allocs, ds, remNeed) := fefoAllocateOnSorted tx_time (need - take) ls
      (l' :: ls', alloc :: allocs, d :: ds, remNeed)
    else
      let (ls', allocs, ds, remNeed) := fefoAllocateOnSorted tx_time need ls
      (l :: ls', allocs, ds, remNeed)

/-- Sort lots in FEFO order and allocate `need` points from unexpired lots. -/
def fefoAllocate (tx_time : Nat) (need : Nat) (lots : List PointLot) :
    List PointLot × List RedeemAlloc × List DeltaEntry × Nat :=
  fefoAllocateOnSorted tx_time need (sortLotsFefo lots)

/-- Restore `remReq` points to a single `RedeemAlloc`, bounded by its unreturned allocation. -/
def refundSingleAlloc (remReq : Nat) (a : RedeemAlloc) : RedeemAlloc × Nat :=
  let unreturned := a.allocated_points - a.returned_points
  let give := min remReq unreturned
  ({ a with returned_points := a.returned_points + give }, give)

/-- Traverse allocations in LIFO order to compute per-lot restoration amounts. -/
def lifoRefundAllocs (remReq : Nat) : List RedeemAlloc → List RedeemAlloc × List (String × Nat)
  | [] => ([], [])
  | a :: as =>
    let (a', give) := refundSingleAlloc remReq a
    let (as', rest) := lifoRefundAllocs (remReq - give) as
    (a' :: as', if give > 0 then (a.lot_id, give) :: rest else rest)

/-- Restore the newest allocations first while retaining original order in the record. -/
def refundFromRedeem (points : Nat) (allocs : List RedeemAlloc) :
    List RedeemAlloc × List (String × Nat) :=
  let (updated, restores) := lifoRefundAllocs points allocs.reverse
  (updated.reverse, restores)

/-- Apply a partial return restoration of `x` points to a single lot at `tx_time`.
    If `tx_time >= lot.expires_at`, emits `(+x, RETURN_RESTORE)` and `(-x, IMMEDIATE_EXPIRE)`
    in the same step, increasing `expired_points` by `x`. Any remaining points
    not yet processed by the capped sweep are left for a later sweep. -/
def restoreLotAtTime (tx_time : Nat) (x : Nat) (lot : PointLot) : PointLot × List DeltaEntry :=
  if x == 0 then
    (lot, [])
  else if isUnexpired tx_time lot then
    ({ lot with remaining_points := lot.remaining_points + x },
     [{ lot_id := lot.lot_id, delta := Int.ofNat x, reason := "RETURN_RESTORE" }])
  else
    ({ lot with expired_points := lot.expired_points + x },
     [ { lot_id := lot.lot_id, delta := Int.ofNat x, reason := "RETURN_RESTORE" },
       { lot_id := lot.lot_id, delta := -(Int.ofNat x), reason := "IMMEDIATE_EXPIRE" } ])

/-- Apply a single `(lot_id, x)` restoration to the matching lot in `lots`. -/
def applyRestoreToLots (tx_time : Nat) (target_lot_id : String) (x : Nat) :
    List PointLot → List PointLot × List DeltaEntry
  | [] => ([], [])
  | l :: ls =>
    if l.lot_id == target_lot_id then
      let (l', ds1) := restoreLotAtTime tx_time x l
      (l' :: ls, ds1)
    else
      let (ls', ds2) := applyRestoreToLots tx_time target_lot_id x ls
      (l :: ls', ds2)

/-- Apply a sequence of LIFO `(lot_id, x)` restorations across `lots`. -/
def applyRestoreList (tx_time : Nat) (lots : List PointLot) :
    List (String × Nat) → List PointLot × List DeltaEntry
  | [] => (lots, [])
  | (lid, x) :: rest =>
    let (lots1, ds1) := applyRestoreToLots tx_time lid x lots
    let (lots2, ds2) := applyRestoreList tx_time lots1 rest
    (lots2, ds1 ++ ds2)

/-- Look up a `RedeemRecord` by `tx_id`. -/
def findRedeemRecord (tx_id : String) : List RedeemRecord → Option RedeemRecord
  | [] => none
  | r :: rs => if r.tx_id == tx_id then some r else findRedeemRecord tx_id rs

/-- Update a `RedeemRecord` in `redeem_records`. -/
def updateRedeemRecord (updated : RedeemRecord) : List RedeemRecord → List RedeemRecord
  | [] => []
  | r :: rs => if r.tx_id == updated.tx_id then updated :: rs else r :: updateRedeemRecord updated rs

/-- Compute Clawback accounting decomposition:
    `cancel_unused = min(c, remaining_points)`
    `offset_expired = min(c - cancel_unused, expired_points)`
    `review_shortfall = c - cancel_unused - offset_expired`. -/
def computeClawback (c rem exp : Nat) : Nat × Nat × Nat :=
  let cancel_unused := min c rem
  let offset_expired := min (c - cancel_unused) exp
  let review_shortfall := c - cancel_unused - offset_expired
  (cancel_unused, offset_expired, review_shortfall)

/-- An explicit target, if supplied, must agree with the referenced Earn. -/
def matchesClawbackTarget (ref_tx_id target_lot_id : String) (lot : PointLot) : Bool :=
  lot.source_is_earn && lot.source_tx_id == ref_tx_id &&
    (target_lot_id == "" || lot.lot_id == target_lot_id)

/-- Find the target lot for a Clawback command. -/
def findClawbackLot (ref_tx_id target_lot_id : String) : List PointLot → Option PointLot
  | [] => none
  | l :: ls =>
    if matchesClawbackTarget ref_tx_id target_lot_id l then
      some l
    else
      findClawbackLot ref_tx_id target_lot_id ls

/-- Apply a validated Clawback of amount `c` to the target lot in `lots`. -/
def applyClawbackToLots (ref_tx_id target_lot_id : String) (c : Nat) :
    List PointLot → List PointLot × List DeltaEntry × Nat
  | [] => ([], [], 0)
  | l :: ls =>
    if matchesClawbackTarget ref_tx_id target_lot_id l then
      let (cancel_unused, offset_expired, review_shortfall) :=
        computeClawback c l.remaining_points l.expired_points
      let l' : PointLot := { l with
        remaining_points   := l.remaining_points - cancel_unused
        expired_points     := l.expired_points - offset_expired
        clawed_back_points := l.clawed_back_points + c
      }
      let dUnused : List DeltaEntry :=
        if cancel_unused > 0 then
          [{ lot_id := l.lot_id, delta := -(Int.ofNat cancel_unused), reason := "CLAWBACK_UNUSED" }]
        else []
      let dExpired : List DeltaEntry :=
        if offset_expired > 0 then
          [{ lot_id := l.lot_id, delta := 0, reason := "CLAWBACK_EXPIRED_OFFSET" }]
        else []
      (l' :: ls, dUnused ++ dExpired, review_shortfall)
    else
      let (ls', ds, shortfall) := applyClawbackToLots ref_tx_id target_lot_id c ls
      (l :: ls', ds, shortfall)

/-- Look up an already-recorded `IdempotencyRecord` by `idempotency_key`. -/
def findIdempotencyRecord (key : String) : List IdempotencyRecord → Option IdempotencyRecord
  | [] => none
  | r :: rs => if r.idempotency_key == key then some r else findIdempotencyRecord key rs

/-- Only the idempotency record changes on rejection; the last posted balance is retained. -/
def rejectStep (s : WalletState) (stepNo : Nat) (idemKey : String) (payloadSig : String) (errCode : String) :
    WalletState × StepResult :=
  let recEntry : IdempotencyRecord := {
    idempotency_key := idemKey
    payload_sig     := payloadSig
    status          := "ERROR"
    error_code      := some errCode
  }
  let s' : WalletState := { s with
    idempotency_records := recEntry :: s.idempotency_records
  }
  let sortedLots := sortLotsById s'.lots
  let res : StepResult := {
    step              := stepNo
    idempotency_key   := idemKey
    status            := "ERROR"
    error_code        := some errCode
    idempotent_replay := false
    wallet_seq        := s'.wallet_seq
    available_balance := s'.available_balance
    review_debt_total := s'.review_debt_total
    lots              := sortedLots
    deltas            := []
  }
  (s', res)

def creditAdjustment (tx_time points : Nat) (lot : PointLot) : PointLot :=
  if tx_time < lot.expires_at then
    { lot with initial_points := lot.initial_points + points
               remaining_points := lot.remaining_points + points }
  else
    { lot with initial_points := lot.initial_points + points
               expired_points := lot.expired_points + points }

def debitAdjustment (tx_time points : Nat) (lot : PointLot) : Except String PointLot :=
  if lot.expires_at ≤ tx_time then .error "LOT_NOT_FOUND"
  else if lot.remaining_points < points then .error "INSUFFICIENT_BALANCE"
  else .ok { lot with remaining_points := lot.remaining_points - points }

def finishLotStep (s : WalletState) (cmd : Command) (lots : List PointLot)
    (deltas : List DeltaEntry) : WalletState × StepResult :=
  let s' := { s with
    wallet_seq := s.wallet_seq + 1
    available_balance := availableBalance lots cmd.txTime
    lots := sortLotsById lots
    idempotency_records := {
      idempotency_key := cmd.idempotencyKey
      payload_sig := cmd.payloadSig
      status := "OK"
      error_code := none
    } :: s.idempotency_records }
  (s', {
    step := cmd.stepNo
    idempotency_key := cmd.idempotencyKey
    status := "OK"
    error_code := none
    idempotent_replay := false
    wallet_seq := s'.wallet_seq
    available_balance := s'.available_balance
    review_debt_total := s'.review_debt_total
    lots := s'.lots
    deltas := deltas
  })

/-- Execute a fresh (non-replayed) command against `WalletState`. -/
def stepFresh (s : WalletState) (cmd : Command) : WalletState × StepResult :=
  let sig := cmd.payloadSig
  match cmd with
  | .Earn stepNo idemKey tx_time tx_id lot_id points expires_at =>
    if points == 0 then
      rejectStep s stepNo idemKey sig "INVALID_POINTS"
    else if s.lots.any (fun l => l.lot_id == lot_id) then
      rejectStep s stepNo idemKey sig "DUPLICATE_LOT_ID"
    else
      let (sweptLots, sweepDeltas) := syncExpireSweep tx_time s.lots
      let isAlreadyExpired := decide (tx_time ≥ expires_at)
      let newLot : PointLot := {
        lot_id             := lot_id
        source_tx_id       := tx_id
        source_is_earn     := true
        earned_at          := tx_time
        expires_at         := expires_at
        initial_points     := points
        remaining_points   := if isAlreadyExpired then 0 else points
        expired_points     := if isAlreadyExpired then points else 0
        clawed_back_points := 0
      }
      let earnDeltas : List DeltaEntry :=
        if isAlreadyExpired then
          [ { lot_id := lot_id, delta := Int.ofNat points, reason := "EARN" },
            { lot_id := lot_id, delta := -(Int.ofNat points), reason := "IMMEDIATE_EXPIRE" } ]
        else
          [ { lot_id := lot_id, delta := Int.ofNat points, reason := "EARN" } ]
      let lots' := sortLotsById (sweptLots ++ [newLot])
      let recEntry : IdempotencyRecord := {
        idempotency_key := idemKey
        payload_sig     := sig
        status          := "OK"
        error_code      := none
      }
      let s' : WalletState := { s with
        wallet_seq          := s.wallet_seq + 1
        available_balance   := availableBalance lots' tx_time
        lots                := lots'
        idempotency_records := recEntry :: s.idempotency_records
      }
      let res : StepResult := {
        step              := stepNo
        idempotency_key   := idemKey
        status            := "OK"
        error_code        := none
        idempotent_replay := false
        wallet_seq        := s'.wallet_seq
        available_balance := s'.available_balance
        review_debt_total := s'.review_debt_total
        lots              := lots'
        deltas            := sweepDeltas ++ earnDeltas
      }
      (s', res)

  | .Redeem stepNo idemKey tx_time tx_id points =>
    let avail := availableBalance s.lots tx_time
    if points == 0 then
      rejectStep s stepNo idemKey sig "INVALID_POINTS"
    else if points > avail then
      rejectStep s stepNo idemKey sig "INSUFFICIENT_BALANCE"
    else
      let (sweptLots, sweepDeltas) := syncExpireSweep tx_time s.lots
      let (allocatedLots, allocs, redeemDeltas, _) := fefoAllocate tx_time points sweptLots
      let lots' := sortLotsById allocatedLots
      let newRedeemRec : RedeemRecord := {
        tx_id           := tx_id
        redeemed_points := points
        returned_points := 0
        allocs          := allocs
      }
      let recEntry : IdempotencyRecord := {
        idempotency_key := idemKey
        payload_sig     := sig
        status          := "OK"
        error_code      := none
      }
      let s' : WalletState := { s with
        wallet_seq          := s.wallet_seq + 1
        available_balance   := availableBalance lots' tx_time
        lots                := lots'
        redeem_records      := newRedeemRec :: s.redeem_records
        idempotency_records := recEntry :: s.idempotency_records
      }
      let res : StepResult := {
        step              := stepNo
        idempotency_key   := idemKey
        status            := "OK"
        error_code        := none
        idempotent_replay := false
        wallet_seq        := s'.wallet_seq
        available_balance := s'.available_balance
        review_debt_total := s'.review_debt_total
        lots              := lots'
        deltas            := sweepDeltas ++ redeemDeltas
      }
      (s', res)

  | .PartialReturn stepNo idemKey tx_time _tx_id ref_tx_id points =>
    if points == 0 then
      rejectStep s stepNo idemKey sig "INVALID_POINTS"
    else
      match findRedeemRecord ref_tx_id s.redeem_records with
      | none =>
        rejectStep s stepNo idemKey sig "REF_TX_NOT_FOUND"
      | some origRec =>
        if origRec.returned_points + points > origRec.redeemed_points then
          rejectStep s stepNo idemKey sig "REFUND_EXCEEDS_SPENT"
        else
          let (sweptLots, sweepDeltas) := syncExpireSweep tx_time s.lots
          let (allocs', restores) := refundFromRedeem points origRec.allocs
          let updatedRec : RedeemRecord := { origRec with
            returned_points := origRec.returned_points + points
            allocs          := allocs'
          }
          let (restoredLots, returnDeltas) := applyRestoreList tx_time sweptLots restores
          let lots' := sortLotsById restoredLots
          let recEntry : IdempotencyRecord := {
            idempotency_key := idemKey
            payload_sig     := sig
            status          := "OK"
            error_code      := none
          }
          let s' : WalletState := { s with
            wallet_seq          := s.wallet_seq + 1
            available_balance   := availableBalance lots' tx_time
            lots                := lots'
            redeem_records      := updateRedeemRecord updatedRec s.redeem_records
            idempotency_records := recEntry :: s.idempotency_records
          }
          let res : StepResult := {
            step              := stepNo
            idempotency_key   := idemKey
            status            := "OK"
            error_code        := none
            idempotent_replay := false
            wallet_seq        := s'.wallet_seq
            available_balance := s'.available_balance
            review_debt_total := s'.review_debt_total
            lots              := lots'
            deltas            := sweepDeltas ++ returnDeltas
          }
          (s', res)

  | .Clawback stepNo idemKey tx_time _tx_id ref_tx_id target_lot_id points =>
    if points == 0 then
      rejectStep s stepNo idemKey sig "INVALID_POINTS"
    else
      match findClawbackLot ref_tx_id target_lot_id s.lots with
      | none =>
        rejectStep s stepNo idemKey sig "LOT_NOT_FOUND"
      | some targetLot =>
        if targetLot.clawed_back_points + points > targetLot.initial_points then
          rejectStep s stepNo idemKey sig "CLAWBACK_EXCEEDS_EARNED"
        else
          let (sweptLots, sweepDeltas) := syncExpireSweep tx_time s.lots
          let (clawedLots, clawDeltas, shortfall) :=
            applyClawbackToLots ref_tx_id target_lot_id points sweptLots
          let lots' := sortLotsById clawedLots
          let recEntry : IdempotencyRecord := {
            idempotency_key := idemKey
            payload_sig     := sig
            status          := "OK"
            error_code      := none
          }
          let s' : WalletState := { s with
            wallet_seq          := s.wallet_seq + 1
            available_balance   := availableBalance lots' tx_time
            review_debt_total   := s.review_debt_total + shortfall
            lots                := lots'
            idempotency_records := recEntry :: s.idempotency_records
          }
          let res : StepResult := {
            step              := stepNo
            idempotency_key   := idemKey
            status            := "OK"
            error_code        := none
            idempotent_replay := false
            wallet_seq        := s'.wallet_seq
            available_balance := s'.available_balance
            review_debt_total := s'.review_debt_total
            lots              := lots'
            deltas            := sweepDeltas ++ clawDeltas
          }
          (s', res)

  | .AdminAdjust stepNo idemKey tx_time tx_id lot_id points expires_at =>
    if points = 0 then
      rejectStep s stepNo idemKey sig "INVALID_POINTS"
    else
      let (sweptLots, sweepDeltas) := syncExpireSweep tx_time s.lots
      let isTarget := fun lot : PointLot => lot.lot_id == lot_id
      let deltas := sweepDeltas ++ [{ lot_id := lot_id, delta := points, reason := "ADMIN_ADJUST" }]
      if points > 0 then
        let lots := if sweptLots.any isTarget then
          sweptLots.map (fun lot => if isTarget lot then creditAdjustment tx_time points.toNat lot else lot)
        else
          sweptLots ++ [creditAdjustment tx_time points.toNat {
            lot_id := lot_id, source_tx_id := tx_id, earned_at := tx_time, expires_at := expires_at,
            initial_points := 0, remaining_points := 0, expired_points := 0
          }]
        finishLotStep s cmd lots deltas
      else
        match sweptLots.find? isTarget with
        | none => rejectStep s stepNo idemKey sig "LOT_NOT_FOUND"
        | some lot =>
          match debitAdjustment tx_time points.natAbs lot with
          | .error err => rejectStep s stepNo idemKey sig err
          | .ok updated =>
            finishLotStep s cmd (sweptLots.map (fun l => if isTarget l then updated else l)) deltas

  | .ExpireSweep _ _ tx_time _ =>
    let (sweptLots, sweepDeltas) := syncExpireSweep tx_time s.lots
    finishLotStep s cmd sweptLots sweepDeltas

/-- Main state transition function `step` with `idempotency_key` replay and conflict detection. -/
def step (s : WalletState) (cmd : Command) : WalletState × StepResult :=
  match findIdempotencyRecord cmd.idempotencyKey s.idempotency_records with
  | some prev =>
    let sortedLots := sortLotsById s.lots
    if prev.payload_sig != "" && prev.payload_sig != cmd.payloadSig then
      let res : StepResult := {
        step              := cmd.stepNo
        idempotency_key   := cmd.idempotencyKey
        status            := "ERROR"
        error_code        := some "IDEMPOTENCY_CONFLICT"
        idempotent_replay := false
        wallet_seq        := s.wallet_seq
        available_balance := s.available_balance
        review_debt_total := s.review_debt_total
        lots              := sortedLots
        deltas            := []
      }
      (s, res)
    else
      let res : StepResult := {
        step              := cmd.stepNo
        idempotency_key   := cmd.idempotencyKey
        status            := prev.status
        error_code        := prev.error_code
        idempotent_replay := true
        wallet_seq        := s.wallet_seq
        available_balance := s.available_balance
        review_debt_total := s.review_debt_total
        lots              := sortedLots
        deltas            := []
      }
      (s, res)
  | none =>
    stepFresh s cmd

/-- Execute a trace of commands sequentially from an initial `WalletState`. -/
def runTrace (init : WalletState) : List Command → WalletState × List StepResult
  | [] => (init, [])
  | c :: cs =>
    let (s1, r1) := step init c
    let (sFinal, rs) := runTrace s1 cs
    (sFinal, r1 :: rs)

end LoyaltySpec
