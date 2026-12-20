import Lean

namespace LoyaltySpec.MigrationReconciliation

open Lean (Json FromJson ToJson fromJson? toJson)

abbrev WalletKey := String × String × String -- tenant, program, wallet
abbrev BucketKey := String × Option String × String × Int -- none program for an orphan lot
abbrev LotKey := String × Option String × String × String × String -- tenant, program, wallet, lot, source tx

structure BucketBalance where
  initial : Nat
  remaining : Nat
  expired : Nat
  deriving DecidableEq

def BucketBalance.add (x y : BucketBalance) : BucketBalance :=
  ⟨x.initial + y.initial, x.remaining + y.remaining, x.expired + y.expired⟩

structure LotBalance where
  expires_epoch : Int
  points : BucketBalance
  clawed_back : Nat
  deriving DecidableEq

structure LegacyWallet where
  tenant_id : String
  program_id : String
  kaiin_no : String
  total_point_zan : Int
  hold_point_zan : Int
  deriving FromJson

structure TargetWallet where
  tenant_id : String
  program_id : String
  wallet_id : String
  available_balance : Int
  pending_balance : Int
  wallet_seq : Nat
  outbox_watermark_seq : Nat
  deriving FromJson

structure LegacyLot where
  tenant_id : String
  program_id : String
  kaiin_no : String
  yukokigen_ym : String
  source_denpyo_no : String
  expires_epoch : Int
  fuyo_point_su : Nat
  zan_point_su : Nat
  sikko_point_su : Nat
  torikesi_point_su : Nat
  deriving FromJson

structure TargetLot where
  tenant_id : String
  wallet_id : String
  lot_id : String
  source_tx_id : String
  expires_epoch : Int
  initial_points : Nat
  remaining_points : Nat
  expired_points : Nat
  clawed_back_points : Nat
  deriving FromJson

structure History where
  tenant_id : String
  program_id : String
  kaiin_no : String
  denpyo_no : String
  torihiki_kbn : String
  target_lot_key : Option String
  moto_denpyo_no : Option String
  deriving FromJson

structure TxLookup where
  tenant_id : String
  tx_id : String
  wallet_id : String
  deriving DecidableEq, FromJson

structure IdempotencyEntry where
  tenant_id : String
  idempotency_key : String
  tx_id : String
  wallet_id : String
  deriving DecidableEq, FromJson

structure Snapshot where
  legacy_wallets : List LegacyWallet
  target_wallets : List TargetWallet
  legacy_lots : List LegacyLot
  target_lots : List TargetLot
  legacy_history : List History
  tx_lookup : List TxLookup
  idempotency_index : List IdempotencyEntry
  unresolved_exceptions : Nat
  deriving FromJson

def migratedWalletId (memberId : String) : String := "w_ora_" ++ memberId

private def legacyTxIdPrefix : String := "ora_tx_"
private def legacyIdempotencyKeyPrefix : String := "ora_idem_"

def LegacyWallet.key (w : LegacyWallet) : WalletKey :=
  (w.tenant_id, w.program_id, migratedWalletId w.kaiin_no)

def TargetWallet.key (w : TargetWallet) : WalletKey :=
  (w.tenant_id, w.program_id, w.wallet_id)

def LegacyLot.walletKey (l : LegacyLot) : WalletKey :=
  (l.tenant_id, l.program_id, migratedWalletId l.kaiin_no)

def LegacyLot.lotId (l : LegacyLot) : String :=
  "ora_lot_" ++ l.kaiin_no ++ "_" ++ l.yukokigen_ym ++ "_" ++ l.source_denpyo_no

def History.walletKey (h : History) : WalletKey :=
  (h.tenant_id, h.program_id, migratedWalletId h.kaiin_no)

def History.txLookup (h : History) : TxLookup :=
  ⟨h.tenant_id, legacyTxIdPrefix ++ h.denpyo_no, migratedWalletId h.kaiin_no⟩

def History.idempotencyEntry (h : History) : IdempotencyEntry :=
  ⟨h.tenant_id, legacyIdempotencyKeyPrefix ++ h.denpyo_no, h.txLookup.tx_id, h.txLookup.wallet_id⟩

def TxLookup.hasLegacyNamespace (r : TxLookup) : Bool :=
  r.tx_id.startsWith legacyTxIdPrefix

def IdempotencyEntry.hasLegacyNamespace (r : IdempotencyEntry) : Bool :=
  r.idempotency_key.startsWith legacyIdempotencyKeyPrefix || r.tx_id.startsWith legacyTxIdPrefix

def Snapshot.migratedWallets (s : Snapshot) : List TargetWallet :=
  s.target_wallets.filter (fun w => w.wallet_id.startsWith "w_ora_")

def Snapshot.migratedLots (s : Snapshot) : List TargetLot :=
  s.target_lots.filter (fun l => l.wallet_id.startsWith "w_ora_")

def Snapshot.targetProgram (s : Snapshot) (l : TargetLot) : Option String :=
  (s.target_wallets.find? fun w =>
    decide (w.tenant_id = l.tenant_id ∧ w.wallet_id = l.wallet_id)).map (·.program_id)

def LegacyLot.points (l : LegacyLot) : BucketBalance :=
  ⟨l.fuyo_point_su, l.zan_point_su, l.sikko_point_su⟩

def TargetLot.points (l : TargetLot) : BucketBalance :=
  ⟨l.initial_points, l.remaining_points, l.expired_points⟩

def Snapshot.legacyLotRows (s : Snapshot) : List (LotKey × LotBalance) :=
  s.legacy_lots.map fun l =>
    ((l.tenant_id, some l.program_id, migratedWalletId l.kaiin_no,
      l.lotId, legacyTxIdPrefix ++ l.source_denpyo_no),
      ⟨l.expires_epoch, l.points, l.torikesi_point_su⟩)

def Snapshot.targetLotRows (s : Snapshot) : List (LotKey × LotBalance) :=
  s.migratedLots.map fun l =>
    ((l.tenant_id, s.targetProgram l, l.wallet_id, l.lot_id, l.source_tx_id),
      ⟨l.expires_epoch, l.points, l.clawed_back_points⟩)

def Snapshot.legacyBucketRows (s : Snapshot) : List (BucketKey × BucketBalance) :=
  s.legacy_lots.map fun l =>
    ((l.tenant_id, some l.program_id, migratedWalletId l.kaiin_no, l.expires_epoch), l.points)

def Snapshot.targetBucketRows (s : Snapshot) : List (BucketKey × BucketBalance) :=
  s.migratedLots.map fun l =>
    ((l.tenant_id, s.targetProgram l, l.wallet_id, l.expires_epoch), l.points)

def Snapshot.legacyWalletRows (s : Snapshot) : List (WalletKey × (Int × Int)) :=
  s.legacy_wallets.map fun w => (w.key, w.total_point_zan, w.hold_point_zan)

def Snapshot.targetWalletRows (s : Snapshot) : List (WalletKey × (Int × Int)) :=
  s.migratedWallets.map fun w => (w.key, w.available_balance, w.pending_balance)

def sumBuckets : BucketBalance → List BucketBalance → BucketBalance :=
  List.foldl BucketBalance.add

def firstBalance (balance : β) (_ : List β) : β := balance

private def uniqueKeys [DecidableEq κ] : List κ → List κ
  | [] => []
  | k :: ks =>
    let rest := uniqueKeys ks
    if k ∈ rest then rest else k :: rest

private theorem mem_uniqueKeys [DecidableEq κ] (key : κ) (keys : List κ) :
    key ∈ uniqueKeys keys ↔ key ∈ keys := by
  induction keys generalizing key with
  | nil => rfl
  | cons k ks ih =>
    simp only [uniqueKeys]
    split
    · rename_i hk
      rw [ih key, List.mem_cons]
      exact ⟨Or.inr, fun h => h.elim (fun he => he ▸ ((ih k).mp hk)) id⟩
    · simp [ih]

private theorem uniqueKeys_nodup [DecidableEq κ] (keys : List κ) :
    (uniqueKeys keys).Nodup := by
  induction keys with
  | nil => simp [uniqueKeys]
  | cons k ks ih =>
    simp only [uniqueKeys]
    split
    · exact ih
    · rename_i absent
      exact List.nodup_cons.mpr ⟨absent, ih⟩

/-- A missing key is not a zero balance. The combiner sees only rows of that key. -/
def balanceAt [DecidableEq κ] (combine : β → List β → γ)
    (rows : List (κ × β)) (key : κ) : Option γ :=
  match (rows.filter (fun row => decide (row.1 = key))).map Prod.snd with
  | [] => none
  | first :: rest => some (combine first rest)

private theorem balanceAt_eq_none_iff [DecidableEq κ] (combine : β → List β → γ)
    (rows : List (κ × β)) (key : κ) :
    balanceAt combine rows key = none ↔ key ∉ rows.map Prod.fst := by
  have none_iff_empty : balanceAt combine rows key = none ↔
      (rows.filter (fun row => decide (row.1 = key))).map Prod.snd = [] := by
    unfold balanceAt
    split <;> rename_i h <;> simp only [h, Option.some_ne_none, List.cons_ne_nil]
  rw [none_iff_empty, List.map_eq_nil_iff, List.filter_eq_nil_iff]
  constructor
  · intro h present
    obtain ⟨row, hr, hk⟩ := List.mem_map.mp present
    exact h row hr (by simp [hk])
  · intro h row hr hk
    exact h (List.mem_map.mpr ⟨row, hr, of_decide_eq_true hk⟩)

def balanceDifferences [DecidableEq κ] [DecidableEq γ] (combine : β → List β → γ)
    (legacy target : List (κ × β)) : List κ :=
  (uniqueKeys (legacy.map Prod.fst ++ target.map Prod.fst)).filter fun key =>
    decide (balanceAt combine legacy key ≠ balanceAt combine target key)

/-- A mismatch at any comparable key is reported, including when either side is absent. -/
theorem balance_differences_detected [DecidableEq κ] [DecidableEq γ]
    (combine : β → List β → γ) (legacy target : List (κ × β)) (key : κ) :
    key ∈ balanceDifferences combine legacy target ↔
      balanceAt combine legacy key ≠ balanceAt combine target key := by
  simp only [balanceDifferences, List.mem_filter, mem_uniqueKeys, List.mem_append,
    decide_eq_true_eq]
  refine ⟨And.right, fun h => ⟨?_, h⟩⟩
  by_cases hn : key ∈ legacy.map Prod.fst ∨ key ∈ target.map Prod.fst
  · exact hn
  · exact (h (((balanceAt_eq_none_iff combine legacy key).mpr (fun hl => hn (Or.inl hl))).trans
      ((balanceAt_eq_none_iff combine target key).mpr (fun ht => hn (Or.inr ht))).symm)).elim

theorem unmatched_identity_detected [DecidableEq κ] [DecidableEq γ]
    (combine : β → List β → γ) (legacy target : List (κ × β)) (key : κ)
    (unmatched : (key ∈ legacy.map Prod.fst ∧ key ∉ target.map Prod.fst) ∨
      (key ∈ target.map Prod.fst ∧ key ∉ legacy.map Prod.fst)) :
    key ∈ balanceDifferences combine legacy target := by
  apply (balance_differences_detected combine legacy target key).mpr
  intro eq
  rcases unmatched with ⟨present, absent⟩ | ⟨present, absent⟩
  · exact (balanceAt_eq_none_iff combine legacy key).mp
      (eq.trans ((balanceAt_eq_none_iff combine target key).mpr absent)) present
  · exact (balanceAt_eq_none_iff combine target key).mp
      (eq.symm.trans ((balanceAt_eq_none_iff combine legacy key).mpr absent)) present

theorem balance_differences_unique [DecidableEq κ] [DecidableEq γ]
    (combine : β → List β → γ) (legacy target : List (κ × β)) :
    (balanceDifferences combine legacy target).Nodup := by
  exact (uniqueKeys_nodup _).filter _

private theorem no_balance_differences [DecidableEq κ] [DecidableEq γ]
    (combine : β → List β → γ) (legacy target : List (κ × β)) :
    (balanceDifferences combine legacy target).length = 0 ↔
      ∀ key, balanceAt combine legacy key = balanceAt combine target key := by
  constructor
  · intro h key
    by_cases hn : balanceAt combine legacy key = balanceAt combine target key
    · exact hn
    · have hm := (balance_differences_detected combine legacy target key).mpr hn
      simp [List.length_eq_zero.mp h] at hm
  · intro h
    cases he : balanceDifferences combine legacy target with
    | nil => rfl
    | cons key rest =>
      have hm : key ∈ balanceDifferences combine legacy target := by simp [he]
      exact ((balance_differences_detected combine legacy target key).mp hm (h key)).elim

def Snapshot.preservesTransaction (s : Snapshot) (h : History) : Prop :=
  (∃ r ∈ s.tx_lookup, r = h.txLookup) ∧
  (∃ r ∈ s.idempotency_index, r = h.idempotencyEntry)

def Snapshot.transactionFound (s : Snapshot) (h : History) : Bool :=
  (s.tx_lookup.any fun r => decide (r = h.txLookup)) &&
  (s.idempotency_index.any fun r => decide (r = h.idempotencyEntry))

private theorem transactionFound_iff (s : Snapshot) (h : History) :
    s.transactionFound h = true ↔ s.preservesTransaction h := by
  simp [Snapshot.transactionFound, Snapshot.preservesTransaction]

def Snapshot.unexpectedLegacyTxIdCount (s : Snapshot) : Nat :=
  (s.tx_lookup.filter fun r => r.hasLegacyNamespace &&
    !(s.legacy_history.any fun h => decide (r = h.txLookup))).length +
  (s.idempotency_index.filter fun r => r.hasLegacyNamespace &&
    !(s.legacy_history.any fun h => decide (r = h.idempotencyEntry))).length

def Snapshot.lotHasHistory (s : Snapshot) (l : LegacyLot) : Bool :=
  s.legacy_history.any fun h => decide (h.walletKey = l.walletKey ∧ h.denpyo_no = l.source_denpyo_no)

def Snapshot.historyHasInputs (s : Snapshot) (h : History) : Bool :=
  (s.legacy_wallets.any fun w => decide (w.key = h.walletKey)) &&
  (if h.torihiki_kbn = "20" then
    s.legacy_lots.any fun l => decide (l.walletKey = h.walletKey ∧ h.target_lot_key = some l.lotId)
  else if h.torihiki_kbn = "31" then
    s.legacy_history.any fun original => decide (original.walletKey = h.walletKey ∧
      h.moto_denpyo_no = some original.denpyo_no ∧ original.torihiki_kbn = "20")
  else true)

structure Checks where
  lot_discrepancy_count : Nat
  bucket_discrepancy_count : Nat
  wallet_discrepancy_count : Nat
  missing_legacy_tx_id_count : Nat
  unexpected_legacy_tx_id_count : Nat
  unsuppressed_outbox_wallet_count : Nat
  unresolved_exception_count : Nat
  source_member_count : Nat
  source_input_gap_count : Nat
  deriving ToJson

def Checks.total (c : Checks) : Nat :=
  c.lot_discrepancy_count + c.bucket_discrepancy_count + c.wallet_discrepancy_count + c.missing_legacy_tx_id_count +
    c.unexpected_legacy_tx_id_count + c.unsuppressed_outbox_wallet_count + c.unresolved_exception_count +
    c.source_input_gap_count +
    if c.source_member_count = 0 then 1 else 0

def Checks.cutoverDecision (c : Checks) : String :=
  if c.total = 0 then "PASS_ZERO_DISCREPANCIES" else "FAIL_HOLD_CUTOVER"

def reconcile (s : Snapshot) : Checks :=
  ⟨(balanceDifferences firstBalance s.legacyLotRows s.targetLotRows).length,
   (balanceDifferences sumBuckets s.legacyBucketRows s.targetBucketRows).length,
   (balanceDifferences firstBalance s.legacyWalletRows s.targetWalletRows).length,
   (s.legacy_history.filter fun h => !s.transactionFound h).length,
   s.unexpectedLegacyTxIdCount,
   (s.migratedWallets.filter fun w => decide (w.outbox_watermark_seq ≠ w.wallet_seq)).length,
   s.unresolved_exceptions,
   s.legacy_wallets.length,
   (s.legacy_lots.filter fun l => !s.lotHasHistory l).length +
     (s.legacy_history.filter fun h => !s.historyHasInputs h).length⟩

private theorem count_no_failures {rows : List α} {ok : α → Bool} :
    (rows.filter fun r => !ok r).length = 0 ↔ ∀ r ∈ rows, ok r = true := by
  simp

private theorem count_no_inequality {rows : List α} {a b : α → Nat} :
    (rows.filter fun r => decide (a r ≠ b r)).length = 0 ↔ ∀ r ∈ rows, a r = b r := by
  simp

private theorem count_no_unexpected {rows : List α} {inScope backed : α → Bool} :
    (rows.filter fun r => inScope r && !backed r).length = 0 ↔
      ∀ r ∈ rows, inScope r = true → backed r = true := by
  simp

/-- A frozen snapshot has no unexpected legacy IDs exactly when each in-scope
    target row matches a source slip on all binding fields. -/
theorem no_unexpected_legacy_tx_ids_iff (s : Snapshot) :
    s.unexpectedLegacyTxIdCount = 0 ↔
      (∀ r ∈ s.tx_lookup, r.hasLegacyNamespace = true → ∃ h ∈ s.legacy_history, r = h.txLookup) ∧
      (∀ r ∈ s.idempotency_index, r.hasLegacyNamespace = true →
        ∃ h ∈ s.legacy_history, r = h.idempotencyEntry) := by
  simp only [Snapshot.unexpectedLegacyTxIdCount, Nat.add_eq_zero_iff, count_no_unexpected,
    List.any_eq_true, decide_eq_true_eq]

/-- SQL correspondence assumes a common visible snapshot, staging/ledger constraints (in
    particular non-null keys/balances and uniqueness of comparable lot, wallet and index keys),
    exact text identity, normalized expiry epochs as returned by PostgreSQL and no BIGINT
    cast/count overflow. The model compares physical lots separately from aggregate expiry
    buckets and wallet totals. Migration prefixes define scope for the frozen gate, not
    native-write admission. It does not prove final-SCN completeness, history replay, or
    live cutover safety. -/
theorem pass_iff_normalized_contract (s : Snapshot) :
    (reconcile s).cutoverDecision = "PASS_ZERO_DISCREPANCIES" ↔
      (∀ k, balanceAt firstBalance s.legacyLotRows k = balanceAt firstBalance s.targetLotRows k) ∧
      (∀ k, balanceAt sumBuckets s.legacyBucketRows k = balanceAt sumBuckets s.targetBucketRows k) ∧
      (∀ k, balanceAt firstBalance s.legacyWalletRows k = balanceAt firstBalance s.targetWalletRows k) ∧
      (∀ h ∈ s.legacy_history, s.preservesTransaction h) ∧
      (∀ r ∈ s.tx_lookup, r.hasLegacyNamespace = true → ∃ h ∈ s.legacy_history, r = h.txLookup) ∧
      (∀ r ∈ s.idempotency_index, r.hasLegacyNamespace = true →
        ∃ h ∈ s.legacy_history, r = h.idempotencyEntry) ∧
      (∀ w ∈ s.migratedWallets, w.outbox_watermark_seq = w.wallet_seq) ∧
      s.unresolved_exceptions = 0 ∧
      ((∀ l ∈ s.legacy_lots, s.lotHasHistory l = true) ∧
       (∀ h ∈ s.legacy_history, s.historyHasInputs h = true)) ∧
      s.legacy_wallets ≠ [] := by
  have decision (c : Checks) :
      c.cutoverDecision = "PASS_ZERO_DISCREPANCIES" ↔ c.total = 0 := by
    by_cases h : c.total = 0 <;> simp [Checks.cutoverDecision, h]
  have add_zero_iff (a b : Nat) : a + b = 0 ↔ a = 0 ∧ b = 0 := by omega
  have member_check (rows : List LegacyWallet) :
      (if rows.length = 0 then 1 else 0 : Nat) = 0 ↔ rows ≠ [] := by
    by_cases h : rows = [] <;> simp [h]
  simp only [decision, Checks.total, reconcile, add_zero_iff, no_balance_differences,
    count_no_failures, transactionFound_iff, no_unexpected_legacy_tx_ids_iff, count_no_inequality,
    member_check, and_assoc]

/-- Per-lot drift holds cutover even if it cancels within every aggregate bucket. -/
theorem lot_difference_holds_cutover (s : Snapshot) (key : LotKey)
    (drift : balanceAt firstBalance s.legacyLotRows key ≠ balanceAt firstBalance s.targetLotRows key) :
    (reconcile s).cutoverDecision = "FAIL_HOLD_CUTOVER" := by
  by_cases h : (reconcile s).total = 0
  · have passed : (reconcile s).cutoverDecision = "PASS_ZERO_DISCREPANCIES" := by
      simp [Checks.cutoverDecision, h]
    exact (drift (((pass_iff_normalized_contract s).mp passed).1 key)).elim
  · simp [Checks.cutoverDecision, h]

structure ReleaseCase where
  id : String
  snapshot : Snapshot
  deriving FromJson

def runReleaseModel (input : Json) : Except String Json := do
  let cases : Array ReleaseCase ← fromJson? input
  return .arr (cases.map fun c =>
    let checks := reconcile c.snapshot
    Json.mkObj [("id", toJson c.id), ("checks", toJson checks),
      ("total_discrepancies", toJson checks.total), ("cutover_gate_decision", toJson checks.cutoverDecision)])

end LoyaltySpec.MigrationReconciliation
