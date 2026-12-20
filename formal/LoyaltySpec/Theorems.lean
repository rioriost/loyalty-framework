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
      source_is_earn     := true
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

/-- The specification order for lot pairs, including both tie-breakers. -/
def FefoOrdered (a b : PointLot) : Prop :=
  a.expires_at < b.expires_at ∨
    (a.expires_at = b.expires_at ∧
      (a.earned_at < b.earned_at ∨ (a.earned_at = b.earned_at ∧ a.lot_id ≤ b.lot_id)))

private theorem fefoLe_spec (a b : PointLot) : fefoLe a b = true ↔ FefoOrdered a b := by
  by_cases hExp : a.expires_at = b.expires_at
  · by_cases hEarn : a.earned_at = b.earned_at <;> simp [fefoLe, FefoOrdered, hExp, hEarn]
  · simp [fefoLe, FefoOrdered, hExp]

private theorem charListLt_trans {a b c : List Char} (hab : a < b) (hbc : b < c) : a < c :=
  List.lt_trans Char.lt_trans
    (fun hxy hyz => Char.not_lt.mpr (Char.le_trans (Char.not_lt.mp hyz) (Char.not_lt.mp hxy))) hab hbc

private theorem stringLe_trans {a b c : String} (hab : a ≤ b) (hbc : b ≤ c) : a ≤ c := by
  change ¬ b.data < a.data at hab
  change ¬ c.data < b.data at hbc
  intro hca
  change c.data < a.data at hca
  by_cases h : a.data < b.data
  · exact hbc (charListLt_trans hca h)
  · have he := List.lt_antisymm
      (fun hxy hyx => Char.ext (UInt32.le_antisymm (Char.not_lt.mp hyx) (Char.not_lt.mp hxy))) h hab
    exact hbc (he ▸ hca)

private theorem fefoLe_trans {a b c : PointLot}
    (hab : fefoLe a b = true) (hbc : fefoLe b c = true) : fefoLe a c = true := by
  apply (fefoLe_spec a c).mpr
  rcases (fefoLe_spec a b).mp hab with h | ⟨he, h | ⟨ha, hi⟩⟩ <;>
    rcases (fefoLe_spec b c).mp hbc with k | ⟨ke, k | ⟨ka, ki⟩⟩
  all_goals first
    | exact Or.inl (by omega)
    | exact Or.inr ⟨by omega, Or.inl (by omega)⟩
    | exact Or.inr ⟨by omega, Or.inr ⟨by omega, stringLe_trans hi ki⟩⟩

private theorem fefoLe_flip {a b : PointLot} (h : fefoLe a b ≠ true) : fefoLe b a = true := by
  have hNot := mt (fefoLe_spec a b).mpr h
  apply (fefoLe_spec b a).mpr
  by_cases hExp : a.expires_at = b.expires_at
  · refine Or.inr ⟨hExp.symm, ?_⟩
    by_cases hEarn : a.earned_at = b.earned_at
    · refine Or.inr ⟨hEarn.symm, ?_⟩
      intro hab
      change a.lot_id.data < b.lot_id.data at hab
      exact hNot (Or.inr ⟨hExp, Or.inr ⟨hEarn, fun hba =>
        List.lt_irrefl Char.lt_irrefl _ (charListLt_trans hab hba)⟩⟩)
    · exact Or.inl (by
        have hn : ¬ a.earned_at < b.earned_at := fun hlt => hNot (Or.inr ⟨hExp, Or.inl hlt⟩)
        omega)
  · exact Or.inl (by
      have hn : ¬ a.expires_at < b.expires_at := fun hlt => hNot (Or.inl hlt)
      omega)

private theorem insertBy_perm_cons (le : α → α → Bool) (a : α) (xs : List α) :
    (insertBy le a xs).Perm (a :: xs) := by
  induction xs with
  | nil => exact .refl _
  | cons b bs ih =>
    unfold insertBy
    split
    · exact .refl _
    · exact (ih.cons b).trans (.swap a b bs)

private theorem insertBy_fefo_sorted (a : PointLot) {xs : List PointLot}
    (h : xs.Pairwise (fun b c => fefoLe b c = true)) :
    (insertBy fefoLe a xs).Pairwise (fun b c => fefoLe b c = true) := by
  induction h with
  | nil => simp [insertBy]
  | @cons b bs hHead hTail ih =>
    unfold insertBy
    split
    · rename_i hab
      exact .cons (fun c hc => by
        rcases List.mem_cons.mp hc with rfl | hm
        · exact hab
        · exact fefoLe_trans hab (hHead c hm)) (.cons hHead hTail)
    · rename_i hab
      exact .cons (fun c hc => by
        rcases List.mem_cons.mp ((insertBy_perm_cons fefoLe a bs).mem_iff.mp hc) with rfl | hm
        · exact fefoLe_flip hab
        · exact hHead c hm) ih

/-- The executable FEFO sort preserves every input lot and orders the result by all three keys. -/
theorem sortLotsFefo_spec (lots : List PointLot) :
    (sortLotsFefo lots).Perm lots ∧ (sortLotsFefo lots).Pairwise FefoOrdered := by
  have h : (sortLotsFefo lots).Perm lots ∧
      (sortLotsFefo lots).Pairwise (fun a b => fefoLe a b = true) := by
    induction lots with
    | nil => exact ⟨.nil, .nil⟩
    | cons a as ih =>
      exact ⟨(insertBy_perm_cons fefoLe a (sortLotsFefo as)).trans (ih.1.cons a),
        insertBy_fefo_sorted a ih.2⟩
  exact ⟨h.1, h.2.imp (fun hab => (fefoLe_spec _ _).mp hab)⟩

private theorem fefoAllocateOnSorted_sublist (tx_time need : Nat) (lots : List PointLot) :
    ((fefoAllocateOnSorted tx_time need lots).2.1.map RedeemAlloc.lot_id).Sublist
      (lots.map PointLot.lot_id) := by
  induction lots generalizing need with
  | nil => exact .slnil
  | cons l ls ih =>
    simp only [fefoAllocateOnSorted, List.map_cons]
    split
    · exact .cons₂ _ (ih (need - min need l.remaining_points))
    · exact .cons _ (ih need)

/-- Allocations are emitted in the three-key FEFO order of a permutation of the input lots. -/
theorem fefoAllocate_order_spec (tx_time need : Nat) (lots : List PointLot) :
    let sorted := sortLotsFefo lots
    sorted.Perm lots ∧ sorted.Pairwise FefoOrdered ∧
      ((fefoAllocate tx_time need lots).2.1.map RedeemAlloc.lot_id).Sublist
        (sorted.map PointLot.lot_id) :=
  ⟨(sortLotsFefo_spec lots).1, (sortLotsFefo_spec lots).2,
    fefoAllocateOnSorted_sublist tx_time need (sortLotsFefo lots)⟩

private theorem fefoAllocateOnSorted_quantity (tx_time need : Nat) (lots : List PointLot) :
    ((fefoAllocateOnSorted tx_time need lots).2.1.map RedeemAlloc.allocated_points).sum =
      min need (sumUnexpiredRemaining tx_time lots) := by
  induction lots generalizing need with
  | nil => simp [fefoAllocateOnSorted, sumUnexpiredRemaining]
  | cons l ls ih =>
    simp only [fefoAllocateOnSorted, sumUnexpiredRemaining]
    split
    · rename_i h
      simp only [Bool.and_eq_true] at h
      have hLive : isUnexpired tx_time l = true := h.1.2
      simp only [List.map_cons, List.sum_cons, ih, lotUnexpiredPoints, hLive, if_true]
      omega
    · rename_i h
      rw [ih]
      by_cases hLive : isUnexpired tx_time l = true
      · by_cases hZero : need = 0
        · simp [hZero]
        · by_cases hEmpty : l.remaining_points = 0
          · simp [lotUnexpiredPoints, hLive, hEmpty]
          · exfalso
            apply h
            simp [hLive, Nat.pos_of_ne_zero hZero, Nat.pos_of_ne_zero hEmpty]
      · simp [lotUnexpiredPoints, hLive]

/-- A fresh positive redemption allocates its exact affordable quantity, or rejects without ledger effects. -/
theorem redeem_step_quantity_and_rejection (s : WalletState) (stepNo tx_time points : Nat)
    (key tx_id : String) (hPositive : 0 < points) :
    let (next, output) := stepFresh s (.Redeem stepNo key tx_time tx_id points)
    (points ≤ availableBalance s.lots tx_time →
      output.status = "OK" ∧ ∃ rec, next.redeem_records = rec :: s.redeem_records ∧
        (rec.allocs.map RedeemAlloc.allocated_points).sum = points) ∧
    (availableBalance s.lots tx_time < points →
      output.error_code = some "INSUFFICIENT_BALANCE" ∧ output.deltas = [] ∧
        next = { s with idempotency_records := next.idempotency_records }) := by
  dsimp only
  have hNonzero : points ≠ 0 := Nat.ne_of_gt hPositive
  constructor
  · intro hFunds
    have hAvail : sumUnexpiredRemaining tx_time (sortLotsFefo (syncExpireSweep tx_time s.lots).1) =
        availableBalance s.lots tx_time := by
      unfold sortLotsFefo
      rw [sumUnexpiredRemaining_sortBy]
      unfold syncExpireSweep
      rw [sweepSortedLots_preserves_unexpired]
      exact sumUnexpiredRemaining_sortBy tx_time fefoLe s.lots
    have hAlloc : ((fefoAllocate tx_time points (syncExpireSweep tx_time s.lots).1).2.1.map
        RedeemAlloc.allocated_points).sum = points := by
      unfold fefoAllocate
      rw [fefoAllocateOnSorted_quantity, hAvail, Nat.min_eq_left hFunds]
    simp only [stepFresh, beq_iff_eq, if_neg hNonzero, gt_iff_lt, if_neg (Nat.not_lt.mpr hFunds)]
    cases hSweep : syncExpireSweep tx_time s.lots with
    | mk swept sweepDeltas =>
      rw [hSweep] at hAlloc
      rcases hRedeem : fefoAllocate tx_time points swept with ⟨lots, allocs, deltas, rem⟩
      rw [hRedeem] at hAlloc
      exact ⟨True.intro, _, rfl, hAlloc⟩
  · intro hFunds
    simp [stepFresh, hNonzero, hFunds, rejectStep]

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

private theorem lifoRefundAllocs_zero (allocs : List RedeemAlloc) :
    (lifoRefundAllocs 0 allocs).2 = [] := by
  induction allocs with
  | nil => rfl
  | cons a as ih => simp [lifoRefundAllocs, refundSingleAlloc, ih]

/-- The newest allocation supplies as much as possible before any points are restored to older lots. -/
theorem refundFromRedeem_lifo (points : Nat) (older : List RedeemAlloc) (newest : RedeemAlloc) :
    let capacity := newest.allocated_points - newest.returned_points
    let give := min points capacity
    let first := if give > 0 then [(newest.lot_id, give)] else []
    (refundFromRedeem points (older ++ [newest])).2 =
      first ++ (refundFromRedeem (points - capacity) older).2 ∧
    (points ≤ capacity → (refundFromRedeem points (older ++ [newest])).2 = first) := by
  dsimp only
  have hRem : points - min points (newest.allocated_points - newest.returned_points) =
      points - (newest.allocated_points - newest.returned_points) := by omega
  have hOrder : (refundFromRedeem points (older ++ [newest])).2 =
      (if 0 < min points (newest.allocated_points - newest.returned_points)
        then [(newest.lot_id, min points (newest.allocated_points - newest.returned_points))] else [])
      ++ (refundFromRedeem (points - (newest.allocated_points - newest.returned_points)) older).2 := by
    simp only [refundFromRedeem, List.reverse_append, List.reverse_cons, List.reverse_nil,
      List.nil_append, List.singleton_append, lifoRefundAllocs, refundSingleAlloc, hRem]
    split <;> simp_all
  refine ⟨hOrder, fun h => ?_⟩
  rw [hOrder, Nat.sub_eq_zero_of_le h]
  simp [refundFromRedeem, lifoRefundAllocs_zero]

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

/-- Only the refunded points enter the expired bucket, even if the lot has not yet been swept. -/
private theorem restoreLotAtTime_expired_state (tx_time x : Nat) (lot : PointLot)
    (hExp : lot.expires_at ≤ tx_time) :
    (restoreLotAtTime tx_time x lot).1 = { lot with expired_points := lot.expired_points + x } := by
  by_cases hx : x = 0 <;>
    simp [restoreLotAtTime, isUnexpired, Nat.not_lt.mpr hExp, hx]

/-- An expired lot retains any pending remainder, which still contributes zero to availability. -/
theorem restoreLotAtTime_post_exp (tx_time x : Nat) (lot : PointLot)
    (hExp : lot.expires_at ≤ tx_time) :
    let (lot', _) := restoreLotAtTime tx_time x lot
    lot'.remaining_points = lot.remaining_points ∧
    lot'.expired_points = lot.expired_points + x ∧
    lotUnexpiredPoints tx_time lot' = lotUnexpiredPoints tx_time lot := by
  dsimp only
  rw [restoreLotAtTime_expired_state tx_time x lot hExp]
  simp [lotUnexpiredPoints, isUnexpired, Nat.not_lt.mpr hExp]

/-- Once an expired refund target is reached with sweep budget remaining, its entire pending
    remainder moves to the expired bucket, and the sweep emits exactly that amount as a debit. -/
theorem sweep_expired_refund_remainder (refundTime sweepTime x budget : Nat)
    (lot : PointLot) (tail : List PointLot)
    (hExp : lot.expires_at ≤ refundTime) (hTime : refundTime ≤ sweepTime)
    (hBudget : 0 < budget) (hPending : 0 < lot.remaining_points) :
    sweepSortedLots sweepTime budget ((restoreLotAtTime refundTime x lot).1 :: tail) =
      let (lots, deltas) := sweepSortedLots sweepTime (budget - 1) tail
      ({ lot with remaining_points := 0,
                  expired_points := lot.expired_points + x + lot.remaining_points } :: lots,
       ⟨lot.lot_id, -(Int.ofNat lot.remaining_points), "EXPIRE_SWEEP"⟩ :: deltas) := by
  rw [restoreLotAtTime_expired_state refundTime x lot hExp]
  simp [sweepSortedLots, hBudget, hPending, Nat.le_trans hExp hTime]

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
    (hLotExp : lot.expires_at ≤ tx_time)
    (hLotsExp : ∀ l ∈ lots, l.lot_id = lot.lot_id → l.expires_at ≤ tx_time) :
    (∀ a' ∈ (lifoRefundAllocs remReq allocs).1, a'.returned_points ≤ a'.allocated_points) ∧
    (restoreLotAtTime tx_time x lot).1.remaining_points = lot.remaining_points ∧
    (restoreLotAtTime tx_time x lot).1.expired_points = lot.expired_points + x ∧
    lotUnexpiredPoints tx_time (restoreLotAtTime tx_time x lot).1 = lotUnexpiredPoints tx_time lot ∧
    availableBalance (applyRestoreToLots tx_time lot.lot_id x lots).1 tx_time =
      availableBalance lots tx_time := by
  have hPost := restoreLotAtTime_post_exp tx_time x lot hLotExp
  exact ⟨lifoRefundAllocs_bounded remReq allocs hAllocs,
    hPost.1, hPost.2.1, hPost.2.2,
    applyRestoreToLots_post_exp_neutral tx_time lot.lot_id x lots hLotsExp⟩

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

private theorem findClawbackLot_original {ref target : String} {lots : List PointLot}
    {lot : PointLot} (hFound : findClawbackLot ref target lots = some lot) :
    lot ∈ lots ∧ lot.source_is_earn = true ∧ lot.source_tx_id = ref ∧
      (target = "" ∨ lot.lot_id = target) := by
  induction lots with
  | nil => simp [findClawbackLot] at hFound
  | cons head tail ih =>
    by_cases hMatch : matchesClawbackTarget ref target head = true
    · simp only [findClawbackLot, hMatch, if_true, Option.some.injEq] at hFound
      subst lot
      simp only [matchesClawbackTarget, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at hMatch
      exact ⟨List.mem_cons_self head tail, hMatch.1.1, hMatch.1.2, hMatch.2⟩
    · simp only [findClawbackLot, if_neg hMatch] at hFound
      rcases ih hFound with ⟨hMem, hOriginal⟩
      exact ⟨List.mem_cons_of_mem _ hMem, hOriginal⟩

/-- A fresh clawback can post only against the original Earn and within the cumulative lot cap. -/
theorem clawback_step_admission (s : WalletState) (stepNo tx_time points : Nat)
    (key tx_id ref target : String) :
    let (next, output) := stepFresh s (.Clawback stepNo key tx_time tx_id ref target points)
    (output.status = "OK" →
      0 < points ∧ ∃ lot ∈ s.lots,
        lot.source_is_earn = true ∧ lot.source_tx_id = ref ∧
        (target = "" ∨ lot.lot_id = target) ∧ lot.clawed_back_points + points ≤ lot.initial_points) ∧
    (output.status = "ERROR" →
      output.deltas = [] ∧ next = { s with idempotency_records := next.idempotency_records }) := by
  dsimp only
  by_cases hPoints : points = 0
  · simp [stepFresh, hPoints, rejectStep]
  · cases hFound : findClawbackLot ref target s.lots with
    | none => simp [stepFresh, hPoints, hFound, rejectStep]
    | some lot =>
      by_cases hCap : lot.clawed_back_points + points > lot.initial_points
      · simp [stepFresh, hPoints, hFound, hCap, rejectStep]
      · have hEligible := findClawbackLot_original hFound
        simp only [stepFresh, beq_iff_eq, if_neg hPoints, hFound, if_neg hCap]
        cases syncExpireSweep tx_time s.lots with
        | mk swept sweepDeltas =>
          rcases applyClawbackToLots ref target points swept with ⟨lots, deltas, debt⟩
          refine ⟨fun _ => ⟨Nat.pos_of_ne_zero hPoints, lot, hEligible.1, hEligible.2.1, hEligible.2.2.1,
            hEligible.2.2.2, Nat.le_of_not_lt hCap⟩, ?_⟩
          simp

/-- An adjustment credit adds exactly its points to the lot, but not to spendable points after expiry. -/
theorem creditAdjustment_spec (tx_time points : Nat) (lot : PointLot) (h : LotConserved lot) :
    let credited := creditAdjustment tx_time points lot
    LotConserved credited ∧
    credited.initial_points = lot.initial_points + points ∧
    credited.remaining_points + credited.expired_points =
      lot.remaining_points + lot.expired_points + points ∧
    lotUnexpiredPoints tx_time credited =
      lotUnexpiredPoints tx_time lot + (if tx_time < lot.expires_at then points else 0) := by
  dsimp only
  unfold creditAdjustment
  unfold LotConserved at h
  split <;> rename_i hExpiry <;>
    simp [LotConserved, lotUnexpiredPoints, isUnexpired, hExpiry] <;> omega

/-- A successful adjustment debit spends exactly the requested amount from a live lot. -/
theorem debitAdjustment_spec (tx_time points : Nat) (lot : PointLot) (h : LotConserved lot) :
    match debitAdjustment tx_time points lot with
    | .error code =>
      (code = "LOT_NOT_FOUND" ∧ lot.expires_at ≤ tx_time) ∨
      (code = "INSUFFICIENT_BALANCE" ∧ lot.remaining_points < points)
    | .ok debited =>
      tx_time < lot.expires_at ∧ LotConserved debited ∧
      debited.remaining_points + points = lot.remaining_points ∧
      debited.initial_points = lot.initial_points ∧ debited.expired_points = lot.expired_points := by
  by_cases hExpiry : lot.expires_at ≤ tx_time
  · simp [debitAdjustment, hExpiry]
  · by_cases hFunds : lot.remaining_points < points
    · simp [debitAdjustment, hExpiry, hFunds]
    · simp only [debitAdjustment, if_neg hExpiry, if_neg hFunds]
      have hBound : points ≤ lot.remaining_points := Nat.le_of_not_lt hFunds
      exact ⟨Nat.lt_of_not_le hExpiry, redeem_lot_preserves_conserved lot points h,
        Nat.sub_add_cancel hBound, by trivial, by trivial⟩

theorem sweepSortedLots_budget (tx_time budget : Nat) (lots : List PointLot) :
    (sweepSortedLots tx_time budget lots).2.length ≤ budget := by
  induction lots generalizing budget with
  | nil => exact Nat.zero_le budget
  | cons lot rest ih =>
    simp only [sweepSortedLots]
    split
    · rename_i h
      simp only [Bool.and_eq_true, decide_eq_true_eq, gt_iff_lt] at h
      simp only [List.length_cons]
      have := ih (budget - 1)
      omega
    · exact ih budget

/-- The explicit sweep posts one step without spending unexpired points or exceeding the sweep bound. -/
theorem expireSweep_step_spec (s : WalletState) (stepNo tx_time : Nat) (key tx_id : String) :
    let (next, output) := stepFresh s (.ExpireSweep stepNo key tx_time tx_id)
    next.wallet_seq = s.wallet_seq + 1 ∧
    output.available_balance = availableBalance s.lots tx_time ∧
    output.deltas.length ≤ maxSyncExpireLots := by
  have hBalance : availableBalance (syncExpireSweep tx_time s.lots).1 tx_time =
      availableBalance s.lots tx_time := by
    unfold availableBalance syncExpireSweep
    rw [sweepSortedLots_preserves_unexpired]
    exact sumUnexpiredRemaining_sortBy tx_time fefoLe s.lots
  have hBudget : (syncExpireSweep tx_time s.lots).2.length ≤ maxSyncExpireLots :=
    sweepSortedLots_budget tx_time maxSyncExpireLots (sortLotsFefo s.lots)
  simp only [stepFresh, finishLotStep, Command.txTime]
  cases h : syncExpireSweep tx_time s.lots with
  | mk lots deltas =>
    rw [h] at hBalance hBudget
    exact ⟨True.intro, hBalance, hBudget⟩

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
  · -- AdminAdjust
    split
    · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
    · cases syncExpireSweep _ s.lots
      dsimp only
      split
      · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
      · split
        · exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
        · split <;> exact ⟨_, findIdempotencyRecord_cons_self _ _, rfl⟩
  · -- ExpireSweep
    cases syncExpireSweep _ s.lots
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
