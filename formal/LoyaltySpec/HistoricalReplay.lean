import LoyaltySpec.Theorems

/-! Replay concerns the decoded single-wallet journal and a complete, receipt-retaining
    checkpoint. Journal authenticity, SQL durability and physical recovery are separate. -/

namespace LoyaltySpec.HistoricalReplay

/-- The decoded journal consists of the original commands in commit order, including each
    command's business epoch. The checkpoint is the complete state at the prefix boundary. -/
theorem orderedJournalReplayAtPrefix (initial : WalletState) (prior suffix : List Command) :
    runTrace initial (prior ++ suffix) =
      let checkpoint := runTrace initial prior
      let recovered := runTrace checkpoint.1 suffix
      (recovered.1, checkpoint.2 ++ recovered.2) := by
  induction prior generalizing initial with
  | nil => rfl
  | cons c cs ih =>
    simp only [List.cons_append, runTrace]
    have splitTrace := ih (step initial c).1
    change runTrace (step initial c).1 (cs.append suffix) = _ at splitTrace
    rw [splitTrace]

private theorem freshReceiptHead (s : WalletState) (c : Command) :
    ∃ r, (stepFresh s c).1.idempotency_records = r :: s.idempotency_records ∧
      r.idempotency_key = c.idempotencyKey := by
  cases c <;> simp only [stepFresh, Command.idempotencyKey]
  · split
    · exact ⟨_, rfl, rfl⟩
    · split <;> exact ⟨_, rfl, rfl⟩
  · split
    · exact ⟨_, rfl, rfl⟩
    · split <;> exact ⟨_, rfl, rfl⟩
  · split
    · exact ⟨_, rfl, rfl⟩
    · cases findRedeemRecord _ s.redeem_records with
      | none => exact ⟨_, rfl, rfl⟩
      | some =>
        dsimp only
        split <;> exact ⟨_, rfl, rfl⟩
  · split
    · exact ⟨_, rfl, rfl⟩
    · cases findClawbackLot _ _ s.lots with
      | none => exact ⟨_, rfl, rfl⟩
      | some =>
        dsimp only
        split <;> exact ⟨_, rfl, rfl⟩
  · split
    · exact ⟨_, rfl, rfl⟩
    · cases syncExpireSweep _ s.lots
      dsimp only
      split
      · exact ⟨_, rfl, rfl⟩
      · split
        · exact ⟨_, rfl, rfl⟩
        · split <;> exact ⟨_, rfl, rfl⟩
  · cases syncExpireSweep _ s.lots
    exact ⟨_, rfl, rfl⟩

private theorem stepKeepsReceipt (s : WalletState) (c : Command) (key : String)
    (r : IdempotencyRecord) (found : findIdempotencyRecord key s.idempotency_records = some r) :
    findIdempotencyRecord key (step s c).1.idempotency_records = some r := by
  cases h : findIdempotencyRecord c.idempotencyKey s.idempotency_records with
  | some prior => rwa [(idempotency s c).1 prior h |>.1]
  | none =>
    have ne : c.idempotencyKey ≠ key := by
      intro eq
      rw [eq, found] at h
      contradiction
    have fresh : step s c = stepFresh s c := by simp [step, h]
    obtain ⟨head, records, headKey⟩ := freshReceiptHead s c
    simp [fresh, records, findIdempotencyRecord, headKey, ne, found]

private theorem traceKeepsReceipt (s : WalletState) (cs : List Command) (key : String)
    (r : IdempotencyRecord) (found : findIdempotencyRecord key s.idempotency_records = some r) :
    findIdempotencyRecord key (runTrace s cs).1.idempotency_records = some r := by
  induction cs generalizing s with
  | nil => exact found
  | cons c cs ih => exact ih _ (stepKeepsReceipt s c key r found)

/-- A captured committed entry is a successful fresh post, not a rejected attempt or retry. -/
def Committed (s : WalletState) : List Command → Prop
  | [] => True
  | c :: cs =>
    findIdempotencyRecord c.idempotencyKey s.idempotency_records = none ∧
      (step s c).2.status = "OK" ∧ Committed (step s c).1 cs

private def MatchesReceipt (s : WalletState) (c : Command) : Prop :=
  ∃ r, findIdempotencyRecord c.idempotencyKey s.idempotency_records = some r ∧
    r.payload_sig = c.payloadSig

private theorem committedReceipts (s : WalletState) (journal : List Command)
    (accepted : Committed s journal) (c : Command) (entry : c ∈ journal) :
    MatchesReceipt (runTrace s journal).1 c := by
  induction journal generalizing s with
  | nil => simp at entry
  | cons head tail ih =>
    rcases List.mem_cons.mp entry with eq | other
    · subst c
      have fresh : step s head = stepFresh s head := by simp [step, accepted.1]
      obtain ⟨r, found, sig⟩ := stepFresh_records_key s head
      rw [← fresh] at found
      exact ⟨r, traceKeepsReceipt _ tail _ r found, sig⟩
    · exact ih _ accepted.2.2 other

/-- Reissuing a journal entry preserves its original receipt's outcome and emits no deltas.
    The response may still show the wallet snapshot at retry time. -/
def ReceiptResult (s : WalletState) (c : Command) (res : StepResult) : Prop :=
  ∃ r, findIdempotencyRecord c.idempotencyKey s.idempotency_records = some r ∧
    r.payload_sig = c.payloadSig ∧ res.idempotent_replay = true ∧ res.deltas = [] ∧
    res.status = r.status ∧ res.error_code = r.error_code

inductive ReceiptResults (s : WalletState) : List Command → List StepResult → Prop
  | nil : ReceiptResults s [] []
  | cons {c cs r rs} : ReceiptResult s c r → ReceiptResults s cs rs →
      ReceiptResults s (c :: cs) (r :: rs)

private theorem replayReceipts (s : WalletState) (journal : List Command)
    (present : ∀ c ∈ journal, MatchesReceipt s c) :
    (runTrace s journal).1 = s ∧ ReceiptResults s journal (runTrace s journal).2 := by
  induction journal with
  | nil => exact ⟨rfl, .nil⟩
  | cons c cs ih =>
    obtain ⟨r, found, sig⟩ := present c (by simp)
    rcases step_recorded_idempotent s c r found sig with ⟨state, replay, noDelta, status, error⟩
    obtain ⟨final, results⟩ := ih (fun entry h => present entry (List.mem_cons_of_mem _ h))
    change (step s c).1 = s at state
    simp only [runTrace, state]
    exact ⟨final, .cons ⟨r, found, sig, replay, noDelta, status, error⟩ results⟩

private theorem committedPrefix (s : WalletState) (prior suffix : List Command)
    (accepted : Committed s (prior ++ suffix)) : Committed s prior := by
  induction prior generalizing s with
  | nil => trivial
  | cons c cs ih =>
    exact ⟨accepted.1, accepted.2.1, ih _ accepted.2.2⟩

/-- The production replay pattern reissues the entire ordered journal against its checkpoint.
    Prefix entries use their existing receipts; the missing suffix produces the same ordered
    results as uninterrupted posting. Reissuing the recovered journal is then also a no-op. -/
theorem committedJournalReplayPreservesReceipts (initial : WalletState) (prior suffix : List Command)
    (journalCommitted : Committed initial (prior ++ suffix)) :
    let checkpoint := (runTrace initial prior).1
    let original := runTrace initial (prior ++ suffix)
    let recovered := runTrace checkpoint (prior ++ suffix)
    let retried := runTrace recovered.1 (prior ++ suffix)
    recovered.1 = original.1 ∧
      (∃ retryPrefix, ReceiptResults checkpoint prior retryPrefix ∧
        recovered.2 = retryPrefix ++ (runTrace checkpoint suffix).2) ∧
      retried.1 = recovered.1 ∧
      ReceiptResults recovered.1 (prior ++ suffix) retried.2 := by
  dsimp only
  have ⟨same, prefixResults⟩ := replayReceipts _ prior
    (committedReceipts _ _ (committedPrefix _ _ _ journalCommitted))
  rw [orderedJournalReplayAtPrefix (runTrace initial prior).1 prior suffix]
  dsimp only
  rw [same]
  have equalFinal : (runTrace (runTrace initial prior).1 suffix).1 =
      (runTrace initial (prior ++ suffix)).1 := by rw [orderedJournalReplayAtPrefix]
  refine ⟨equalFinal, ⟨_, prefixResults, rfl⟩, ?_⟩
  rw [equalFinal]
  exact replayReceipts _ _ (committedReceipts _ _ journalCommitted)

private theorem expiredBalanceZero (lots : List PointLot) (clock : Nat)
    (expired : ∀ l ∈ lots, l.expires_at ≤ clock) : availableBalance lots clock = 0 := by
  induction lots with
  | nil => rfl
  | cons l ls ih =>
    have overdue := expired l (by simp)
    have rest := ih (fun lot h => expired lot (List.mem_cons_of_mem _ h))
    simp [availableBalance, sumUnexpiredRemaining, lotUnexpiredPoints, isUnexpired,
      Nat.not_lt.mpr overdue, show sumUnexpiredRemaining clock ls = 0 from rest]

/-- On the same restored state a fresh positive redeem with sufficient historical funds
    succeeds at its recorded epoch but fails once every lot has reached its expiry. -/
theorem historicalRedemptionAcrossExpiry (s : WalletState) (stepNo recorded clock points : Nat)
    (key txId : String) (fresh : findIdempotencyRecord key s.idempotency_records = none)
    (positive : 0 < points) (funded : points ≤ availableBalance s.lots recorded)
    (expired : ∀ l ∈ s.lots, l.expires_at ≤ clock) :
    (step s (.Redeem stepNo key recorded txId points)).2.status = "OK" ∧
      (step s (.Redeem stepNo key clock txId points)).2.error_code = some "INSUFFICIENT_BALANCE" := by
  have unfunded : availableBalance s.lots clock < points := by
    rwa [expiredBalanceZero _ _ expired]
  simp only [step, Command.idempotencyKey, fresh]
  exact ⟨((redeem_step_quantity_and_rejection s stepNo recorded points key txId positive).1 funded).1,
    ((redeem_step_quantity_and_rejection s stepNo clock points key txId positive).2 unfunded).1⟩

end LoyaltySpec.HistoricalReplay
