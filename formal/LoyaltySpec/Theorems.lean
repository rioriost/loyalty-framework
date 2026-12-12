/-
  LoyaltySpec/Theorems.lean
  Machine-checked proofs of the 5 core theorems for the Loyalty Point Ledger
  (Chapter 9 of docs/loyalty-system-design.html & contracts/diff-trace-protocol.json).
-/

import LoyaltySpec.State

namespace LoyaltySpec

/-!
  ## Helper Lemmas for Theorem ①: Lot Conservation & Non-Negativity
-/

/-- Per-lot conservation predicate:
    remaining points are non-negative (`Nat`), bounded by `initial_points`,
    and `remaining_points + expired_points <= initial_points`. -/
def LotConserved (lot : PointLot) : Prop :=
  0 ≤ lot.remaining_points ∧
  lot.remaining_points + lot.expired_points ≤ lot.initial_points ∧
  lot.remaining_points ≤ lot.initial_points

/-- Every newly earned lot (both unexpired and immediately expired when `tx_time >= expires_at`)
    satisfies `LotConserved`. -/
theorem earn_lot_conserved (lot_id tx_id : String) (tx_time expires_at points : Nat) :
    let isAlreadyExpired := decide (tx_time ≥ expires_at)
    LotConserved {
      lot_id             := lot_id
      source_tx_id       := tx_id
      earned_at          := tx_time
      expires_at         := expires_at
      initial_points     := points
      remaining_points   := if isAlreadyExpired then 0 else points
      expired_points     := if isAlreadyExpired then points else 0
      clawed_back_points := 0
    } := by
  unfold LotConserved
  dsimp only
  split <;> omega

/-- Expiring a lot moves `remaining_points` to `expired_points` and preserves `LotConserved`. -/
theorem expire_lot_preserves_conserved (lot : PointLot) (h : LotConserved lot) :
    LotConserved { lot with
      remaining_points := 0
      expired_points   := lot.expired_points + lot.remaining_points
    } := by
  unfold LotConserved at *
  dsimp only
  omega

/-- Consuming `take <= lot.remaining_points` during FEFO redemption preserves `LotConserved`. -/
theorem redeem_lot_preserves_conserved (lot : PointLot) (take : Nat) (h : LotConserved lot) :
    LotConserved { lot with remaining_points := lot.remaining_points - take } := by
  unfold LotConserved at *
  dsimp only
  omega

/-- Clawback reduction preserves `LotConserved`. -/
theorem clawback_lot_preserves_conserved (lot : PointLot) (c : Nat) (h : LotConserved lot) :
    let (u, e, _) := computeClawback c lot.remaining_points lot.expired_points
    LotConserved { lot with
      remaining_points   := lot.remaining_points - u
      expired_points     := lot.expired_points - e
      clawed_back_points := lot.clawed_back_points + c
    } := by
  unfold LotConserved computeClawback at *
  dsimp only
  omega

/-- Inserting a lot into a sorted list preserves `sumUnexpiredRemaining`. -/
theorem sumUnexpiredRemaining_insertBy (tx_time : Nat) (le : PointLot → PointLot → Bool)
    (x : PointLot) (xs : List PointLot) :
    sumUnexpiredRemaining tx_time (insertBy le x xs) =
      lotUnexpiredPoints tx_time x + sumUnexpiredRemaining tx_time xs := by
  induction xs with
  | nil => rfl
  | cons y ys ih =>
    simp only [insertBy]
    split
    · rfl
    · simp only [sumUnexpiredRemaining, ih]
      omega

/-- Sorting a list of lots by any comparator preserves `sumUnexpiredRemaining`. -/
theorem sumUnexpiredRemaining_sortBy (tx_time : Nat) (le : PointLot → PointLot → Bool)
    (xs : List PointLot) :
    sumUnexpiredRemaining tx_time (sortBy le xs) = sumUnexpiredRemaining tx_time xs := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    simp only [sortBy, sumUnexpiredRemaining, sumUnexpiredRemaining_insertBy, ih]

/-- Sorting lots by `lot_id` preserves `availableBalance`. -/
theorem availableBalance_sortLotsById (lots : List PointLot) (tx_time : Nat) :
    availableBalance (sortLotsById lots) tx_time = availableBalance lots tx_time := by
  unfold availableBalance sortLotsById
  exact sumUnexpiredRemaining_sortBy tx_time lotIdLe lots

/-- Sorting lots in FEFO order preserves `availableBalance`. -/
theorem availableBalance_sortLotsFefo (lots : List PointLot) (tx_time : Nat) :
    availableBalance (sortLotsFefo lots) tx_time = availableBalance lots tx_time := by
  unfold availableBalance sortLotsFefo
  exact sumUnexpiredRemaining_sortBy tx_time fefoLe lots

/-- Synchronous expiration sweep only expires lots with `expires_at <= tx_time`,
    so `sumUnexpiredRemaining tx_time` is invariant under `sweepSortedLots`. -/
theorem sweepSortedLots_preserves_unexpired (tx_time budget : Nat) (lots : List PointLot) :
    sumUnexpiredRemaining tx_time (sweepSortedLots tx_time budget lots).1 =
      sumUnexpiredRemaining tx_time lots := by
  induction lots generalizing budget with
  | nil => rfl
  | cons l ls ih =>
    simp only [sweepSortedLots]
    split
    · rename_i hCond
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hCond
      rcases hCond with ⟨⟨_, _⟩, hExp⟩
      have hNotUnexp : isUnexpired tx_time l = false := by
        unfold isUnexpired
        simp [Nat.not_lt.mpr hExp]
      simp only [sumUnexpiredRemaining, lotUnexpiredPoints, isUnexpired] at *
      have hNotLt : ¬(tx_time < l.expires_at) := Nat.not_lt.mpr hExp
      simp [hNotLt, ih (budget - 1)]
    · simp only [sumUnexpiredRemaining, ih budget]

/-- Theorem ① (`lot_conservation_and_nonneg`):
    Lot remaining points are always non-negative (`0 <= lot.remaining_points`),
    conservation (`LotConserved`) holds across earn, expiration sweep, FEFO redemption,
    and clawback transitions, and `availableBalance` equals the sum of unexpired
    `remaining_points` (invariant under canonical lot sorting and sync expiration sweeps). -/
theorem lot_conservation_and_nonneg
    (lot : PointLot) (lots : List PointLot) (tx_time take c : Nat)
    (hLot : LotConserved lot) :
    0 ≤ lot.remaining_points ∧
    lot.remaining_points ≤ lot.initial_points ∧
    LotConserved { lot with
      remaining_points := 0
      expired_points   := lot.expired_points + lot.remaining_points } ∧
    LotConserved { lot with
      remaining_points := lot.remaining_points - take } ∧
    (let (u, e, _) := computeClawback c lot.remaining_points lot.expired_points
     LotConserved { lot with
       remaining_points   := lot.remaining_points - u
       expired_points     := lot.expired_points - e
       clawed_back_points := lot.clawed_back_points + c }) ∧
    availableBalance lots tx_time = sumUnexpiredRemaining tx_time lots ∧
    availableBalance (sortLotsById lots) tx_time = sumUnexpiredRemaining tx_time lots ∧
    availableBalance (syncExpireSweep tx_time lots).1 tx_time = sumUnexpiredRemaining tx_time lots := by
  refine ⟨Nat.zero_le _, hLot.2.2, expire_lot_preserves_conserved lot hLot,
    redeem_lot_preserves_conserved lot take hLot, clawback_lot_preserves_conserved lot c hLot,
    rfl, availableBalance_sortLotsById lots tx_time, ?_⟩
  unfold availableBalance syncExpireSweep
  rw [sweepSortedLots_preserves_unexpired]
  exact sumUnexpiredRemaining_sortBy tx_time fefoLe lots

/-!
  ## Helper Lemmas & Theorem ②: FEFO Determinism & Unexpired Lot Preservation
-/

/-- `fefoAllocateOnSorted` never allocates from any lot with `expires_at <= tx_time`:
    every `RedeemAlloc` produced has `tx_time < alloc.expires_at` (`¬(alloc.expires_at <= tx_time)`). -/
theorem fefoAllocateOnSorted_allocs_unexpired (tx_time need : Nat) (lots : List PointLot) :
    ∀ alloc ∈ (fefoAllocateOnSorted tx_time need lots).2.1,
      tx_time < alloc.expires_at ∧ ¬(alloc.expires_at ≤ tx_time) ∧ 0 < alloc.allocated_points := by
  induction lots generalizing need with
  | nil =>
    intro alloc hMem
    simp [fefoAllocateOnSorted] at hMem
  | cons l ls ih =>
    intro alloc hMem
    simp only [fefoAllocateOnSorted] at hMem
    split at hMem
    · rename_i hCond
      simp only [Bool.and_eq_true, decide_eq_true_eq, isUnexpired] at hCond
      rcases hCond with ⟨⟨hNeed, hUnexp⟩, hRem⟩
      simp only [List.mem_cons] at hMem
      rcases hMem with rfl | hTail
      · refine ⟨hUnexp, Nat.not_le.mpr hUnexp, ?_⟩
        dsimp only
        omega
      · exact ih (need - min need l.remaining_points) alloc hTail
    · exact ih need alloc hMem

/-- `fefoAllocateOnSorted` leaves every expired lot (`expires_at <= tx_time`) completely unchanged. -/
theorem fefoAllocateOnSorted_expired_lots_unchanged (tx_time need : Nat) (lots : List PointLot) :
    (fefoAllocateOnSorted tx_time need lots).1.filter (fun l => decide (l.expires_at ≤ tx_time)) =
      lots.filter (fun l => decide (l.expires_at ≤ tx_time)) := by
  induction lots generalizing need with
  | nil => rfl
  | cons l ls ih =>
    simp only [fefoAllocateOnSorted]
    split
    · rename_i hCond
      simp only [Bool.and_eq_true, decide_eq_true_eq, isUnexpired] at hCond
      rcases hCond with ⟨⟨_, hUnexp⟩, _⟩
      have hNotExp : decide (l.expires_at ≤ tx_time) = false :=
        decide_eq_false (Nat.not_le.mpr hUnexp)
      simp only [List.filter, hNotExp, ih (need - min need l.remaining_points)]
    · simp only [List.filter]
      split <;> simp [ih need]

/-- Theorem ② (`fefo_deterministic_and_unexpired`):
    FEFO allocation is deterministic (uniquely determined by `(tx_time, need, lots)`)
    and never consumes from any lot with `expires_at <= tx_time`. -/
theorem fefo_deterministic_and_unexpired (tx_time need : Nat) (lots1 lots2 : List PointLot) :
    (lots1 = lots2 → fefoAllocate tx_time need lots1 = fefoAllocate tx_time need lots2) ∧
    (∀ alloc ∈ (fefoAllocate tx_time need lots1).2.1,
      tx_time < alloc.expires_at ∧ ¬(alloc.expires_at ≤ tx_time) ∧ 0 < alloc.allocated_points) ∧
    ((fefoAllocate tx_time need lots1).1.filter (fun l => decide (l.expires_at ≤ tx_time)) =
      (sortLotsFefo lots1).filter (fun l => decide (l.expires_at ≤ tx_time))) := by
  refine ⟨fun hEq => hEq ▸ rfl, ?_, ?_⟩
  · unfold fefoAllocate
    exact fefoAllocateOnSorted_allocs_unexpired tx_time need (sortLotsFefo lots1)
  · unfold fefoAllocate
    exact fefoAllocateOnSorted_expired_lots_unchanged tx_time need (sortLotsFefo lots1)

/-!
  ## Helper Lemmas & Theorem ③: Partial Refund Boundedness & Post-Expiration Neutrality
-/

/-- Refunding a single allocation never restores more than originally allocated. -/
theorem refundSingleAlloc_bounded (remReq : Nat) (a : RedeemAlloc)
    (hBound : a.returned_points ≤ a.allocated_points) :
    let (a', give) := refundSingleAlloc remReq a
    a'.returned_points ≤ a'.allocated_points ∧
    give ≤ a.allocated_points - a.returned_points ∧
    give ≤ remReq := by
  unfold refundSingleAlloc
  dsimp only
  omega

/-- LIFO refund across a list of allocations preserves `returned_points <= allocated_points`
    for every allocation entry. -/
theorem lifoRefundAllocs_bounded (remReq : Nat) (allocs : List RedeemAlloc)
    (hAll : ∀ a ∈ allocs, a.returned_points ≤ a.allocated_points) :
    ∀ a' ∈ (lifoRefundAllocs remReq allocs).1, a'.returned_points ≤ a'.allocated_points := by
  induction allocs generalizing remReq with
  | nil =>
    intro a' hMem
    simp [lifoRefundAllocs] at hMem
  | cons a as ih =>
    intro a' hMem
    simp only [lifoRefundAllocs, List.mem_cons] at hMem
    rcases hMem with rfl | hTail
    · have ha := hAll a (List.mem_cons_self a as)
      exact (refundSingleAlloc_bounded remReq a ha).1
    · have hTailAll : ∀ x ∈ as, x.returned_points ≤ x.allocated_points :=
        fun x hx => hAll x (List.mem_cons_of_mem a hx)
      exact ih (remReq - (refundSingleAlloc remReq a).2) hTailAll a' hTail

/-- Restoring `x` points to an already-expired lot (`lot.expires_at <= tx_time`)
    leaves its unexpired point contribution at `tx_time` invariant (`0`),
    sets `remaining_points = 0`, and increases `expired_points` by `x`. -/
theorem restoreLotAtTime_post_exp (tx_time x : Nat) (lot : PointLot)
    (hExp : lot.expires_at ≤ tx_time) (hRemZero : lot.remaining_points = 0) :
    let (lot', _) := restoreLotAtTime tx_time x lot
    lot'.remaining_points = 0 ∧
    lot'.expired_points = lot.expired_points + x ∧
    lotUnexpiredPoints tx_time lot' = lotUnexpiredPoints tx_time lot := by
  have hNotUnexp : isUnexpired tx_time lot = false := by
    unfold isUnexpired
    exact decide_eq_false (Nat.not_lt.mpr hExp)
  dsimp only [restoreLotAtTime]
  split
  · rename_i hx
    have hxEq : x = 0 := beq_iff_eq.mp hx
    subst hxEq
    simp [hRemZero]
  · simp [hNotUnexp, lotUnexpiredPoints, isUnexpired, Nat.not_lt.mpr hExp]

/-- Applying a post-expiration restoration to a lot in `lots` where `expires_at <= tx_time`
    leaves `availableBalance` at `tx_time` invariant. -/
theorem applyRestoreToLots_post_exp_neutral (tx_time : Nat) (target_lot_id : String) (x : Nat)
    (lots : List PointLot)
    (hExp : ∀ l ∈ lots, l.lot_id = target_lot_id → l.expires_at ≤ tx_time) :
    availableBalance (applyRestoreToLots tx_time target_lot_id x lots).1 tx_time =
      availableBalance lots tx_time := by
  unfold availableBalance
  induction lots with
  | nil => rfl
  | cons l ls ih =>
    simp only [applyRestoreToLots]
    split
    · rename_i hId
      have hIdEq : l.lot_id = target_lot_id := beq_iff_eq.mp hId
      have hlExp : l.expires_at ≤ tx_time := hExp l (List.mem_cons_self l ls) hIdEq
      have hNotUnexp : isUnexpired tx_time l = false := by
        unfold isUnexpired
        exact decide_eq_false (Nat.not_lt.mpr hlExp)
      simp only [restoreLotAtTime, hNotUnexp, Bool.false_eq_true, ↓reduceIte]
      split
      · rfl
      · simp only [sumUnexpiredRemaining, lotUnexpiredPoints, isUnexpired,
          decide_eq_false (Nat.not_lt.mpr hlExp)]
        rfl
    · simp only [sumUnexpiredRemaining]
      have hTail : ∀ l' ∈ ls, l'.lot_id = target_lot_id → l'.expires_at ≤ tx_time :=
        fun l' hl' => hExp l' (List.mem_cons_of_mem l hl')
      rw [ih hTail]

/-- Theorem ③ (`partial_refund_bounded_and_post_exp_neutral`):
    Partial refund never restores more than originally allocated (`returned_points <= allocated_points`),
    and for any lot with `tx_time >= expires_at` (`lot.expires_at <= tx_time`),
    post-expiration restoration + immediate expiration leaves `availableBalance` at `tx_time` invariant. -/
theorem partial_refund_bounded_and_post_exp_neutral
    (tx_time remReq x : Nat) (allocs : List RedeemAlloc) (lot : PointLot) (lots : List PointLot)
    (hAllocs : ∀ a ∈ allocs, a.returned_points ≤ a.allocated_points)
    (hLotExp : lot.expires_at ≤ tx_time) (hLotRem : lot.remaining_points = 0)
    (hLotsExp : ∀ l ∈ lots, l.lot_id = lot.lot_id → l.expires_at ≤ tx_time) :
    (∀ a' ∈ (lifoRefundAllocs remReq allocs).1, a'.returned_points ≤ a'.allocated_points) ∧
    (restoreLotAtTime tx_time x lot).1.remaining_points = 0 ∧
    (restoreLotAtTime tx_time x lot).1.expired_points = lot.expired_points + x ∧
    lotUnexpiredPoints tx_time (restoreLotAtTime tx_time x lot).1 = lotUnexpiredPoints tx_time lot ∧
    availableBalance (applyRestoreToLots tx_time lot.lot_id x lots).1 tx_time =
      availableBalance lots tx_time := by
  have hPost := restoreLotAtTime_post_exp tx_time x lot hLotExp hLotRem
  exact ⟨lifoRefundAllocs_bounded remReq allocs hAllocs,
    hPost.1, hPost.2.1, hPost.2.2,
    applyRestoreToLots_post_exp_balance_invariant⟩
where
  applyRestoreToLots_post_exp_balance_invariant :
      availableBalance (applyRestoreToLots tx_time lot.lot_id x lots).1 tx_time =
        availableBalance lots tx_time :=
    applyRestoreToLots_post_exp_neutral tx_time lot.lot_id x lots hLotsExp

/-!
  ## Theorem ④: Clawback Accounting Identity
-/

/-- Theorem ④ (`clawback_accounting_identity`):
    For any target clawback amount `c` and lot state `(rem, exp)`,
    `let u := min c rem; let e := min (c - u) exp; let s := c - u - e; u + e + s = c ∧ u ≤ rem ∧ e ≤ exp`. -/
theorem clawback_accounting_identity (c rem exp : Nat) :
    let u := min c rem
    let e := min (c - u) exp
    let s := c - u - e
    u + e + s = c ∧ u ≤ rem ∧ e ≤ exp := by
  dsimp only
  omega

/-- Corollary connecting `computeClawback` in `State.lean` to `clawback_accounting_identity`. -/
theorem computeClawback_spec (c rem exp : Nat) :
    let (u, e, s) := computeClawback c rem exp
    u + e + s = c ∧ u ≤ rem ∧ e ≤ exp := by
  unfold computeClawback
  exact clawback_accounting_identity c rem exp

/-!
  ## Helper Lemmas & Theorem ⑤: Idempotency
-/

theorem findIdempotencyRecord_cons_self (r : IdempotencyRecord) (rs : List IdempotencyRecord) :
    findIdempotencyRecord r.idempotency_key (r :: rs) = some r := by
  simp [findIdempotencyRecord]

/-- Every execution of `stepFresh s cmd` records `cmd.idempotencyKey` with `cmd.payloadSig`
    at the head of `idempotency_records`, so looking up `cmd.idempotencyKey` immediately succeeds. -/
theorem stepFresh_records_key (s : WalletState) (cmd : Command) :
    ∃ recEntry,
      findIdempotencyRecord cmd.idempotencyKey (stepFresh s cmd).1.idempotency_records =
        some recEntry ∧
      recEntry.payload_sig = cmd.payloadSig := by
  cases cmd <;> simp only [stepFresh, Command.idempotencyKey]
  · -- Earn
    split
    · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
    · split
      · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
      · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
  · -- Redeem
    split
    · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
    · split
      · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
      · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
  · -- PartialReturn
    split
    · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
    · cases findRedeemRecord _ s.redeem_records with
      | none => exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
      | some origRec =>
        dsimp only
        split
        · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
        · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
  · -- Clawback
    split
    · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
    · cases findClawbackLot _ _ s.lots with
      | none => exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
      | some targetLot =>
        dsimp only
        split
        · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
        · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
  · -- ExpireSweep
    exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩

/-- Direct replay lemma: if `cmd.idempotencyKey` is already recorded in `s.idempotency_records`
    with matching `payload_sig`, `step s cmd` returns `s' = s`, `idempotent_replay = true`,
    and `deltas = []`. -/
theorem step_recorded_idempotent (s : WalletState) (cmd : Command) (prev : IdempotencyRecord)
    (hRec : findIdempotencyRecord cmd.idempotencyKey s.idempotency_records = some prev)
    (hSig : prev.payload_sig = cmd.payloadSig) :
    let (s', res) := step s cmd
    s' = s ∧
    res.idempotent_replay = true ∧
    res.deltas = [] ∧
    res.status = prev.status ∧
    res.error_code = prev.error_code := by
  unfold step
  rw [hRec]
  dsimp only
  rw [hSig]
  simp

/-- Conflict rejection lemma: if `cmd.idempotencyKey` is already recorded in `s.idempotency_records`
    regardless of payload match, `step s cmd` preserves wallet state (`s' = s`) and emits `deltas = []`. -/
theorem step_recorded_preserves_state (s : WalletState) (cmd : Command) (prev : IdempotencyRecord)
    (hRec : findIdempotencyRecord cmd.idempotencyKey s.idempotency_records = some prev) :
    (step s cmd).1 = s ∧ (step s cmd).2.deltas = [] := by
  unfold step
  rw [hRec]
  dsimp only
  split <;> exact ⟨rfl, rfl⟩

/-- Theorem ⑤ (`idempotency`):
    Executing `step` with an already-recorded `idempotency_key` preserves wallet state (`s' = s`)
    with `deltas = []`; when `payload_sig` matches `cmd.payloadSig` (including immediately
    re-running any fresh command `cmd`), `idempotent_replay = true`. -/
theorem idempotency (s : WalletState) (cmd : Command) :
    (∀ prev, findIdempotencyRecord cmd.idempotencyKey s.idempotency_records = some prev →
      (step s cmd).1 = s ∧ (step s cmd).2.deltas = [] ∧
      (prev.payload_sig = cmd.payloadSig → (step s cmd).2.idempotent_replay = true)) ∧
    (findIdempotencyRecord cmd.idempotencyKey s.idempotency_records = none →
      let (s', _) := step s cmd
      let (s'', res2) := step s' cmd
      s'' = s' ∧ res2.idempotent_replay = true ∧ res2.deltas = []) := by
  constructor
  · intro prev hRec
    have hPres := step_recorded_preserves_state s cmd prev hRec
    refine ⟨hPres.1, hPres.2, fun hSig => ?_⟩
    exact (step_recorded_idempotent s cmd prev hRec hSig).2.1
  · intro hNone
    dsimp only
    unfold step
    rw [hNone]
    dsimp only
    rcases stepFresh_records_key s cmd with ⟨recEntry, hRec, hSig⟩
    rw [hRec]
    dsimp only
    rw [hSig]
    simp

end LoyaltySpec
