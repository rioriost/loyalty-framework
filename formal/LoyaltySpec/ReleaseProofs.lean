import Lean.Elab.Command
import Lean.Util.CollectAxioms
import LoyaltySpec.Theorems
import LoyaltySpec.AdjustmentDualControl
import LoyaltySpec.BffProduction
import LoyaltySpec.CampaignBudget
import LoyaltySpec.DurableReceipt
import LoyaltySpec.HistoricalReplay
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

namespace LoyaltySpec.ReleaseProofs

open Lean Elab Command

def checkTheorem (name : Name) : CoreM (Array Name) := do
  unless (← getEnv).find? name |>.any (fun
    | .thmInfo _ => true
    | _ => false) do
    throwError "Missing required release theorem: {name}"
  let axioms ← collectAxioms name
  for axiomName in axioms do
    unless #[``propext, ``Classical.choice, ``Quot.sound].contains axiomName do
      throwError "Release theorem {name} depends on unapproved axiom {axiomName}"
  return axioms

run_cmd do
  let names := [
    ``lot_conservation_and_nonneg,
    ``earn_lot_conserved,
    ``fefo_deterministic_and_unexpired,
    ``fefoAllocate_order_spec,
    ``redeem_step_quantity_and_rejection,
    ``partial_refund_bounded_and_post_exp_neutral,
    ``restoreLotAtTime_post_exp,
    ``sweep_expired_refund_remainder,
    ``refundFromRedeem_lifo,
    ``clawback_accounting_identity,
    ``computeClawback_spec,
    ``clawback_step_admission,
    ``creditAdjustment_spec,
    ``debitAdjustment_spec,
    ``expireSweep_step_spec,
    ``idempotency,
    ``AdjustmentDualControl.approval_valid_iff,
    ``AdjustmentDualControl.authorization_requires_independent_approval,
    ``AdjustmentDualControl.rejected_adjustment_preserves_state,
    ``AdjustmentDualControl.verified_adjustment_commits_matching_audit,
    ``AdjustmentDualControl.retry_cannot_change_audit,
    ``BffProduction.production_routing,
    ``BffProduction.proxy_preserves_upstream_and_fails_closed,
    ``CampaignBudget.posted_spec,
    ``CampaignBudget.sibling_unchanged,
    ``CampaignBudget.uncharged_preserves_state,
    ``CampaignBudget.fresh_inactive_rejected,
    ``CampaignBudget.fresh_exhausted_rejected,
    ``CampaignBudget.exact_retry_after_post,
    ``CampaignBudget.trace_shard_conservation,
    ``DurableReceipt.other_tenant_key_rejected,
    ``DurableReceipt.different_tenant_receipts_are_independent,
    ``DurableReceipt.duplicate_preserves_first_receipt_after_restart,
    ``DurableReceipt.changed_payload_rejected,
    ``DurableReceipt.storage_failure_is_not_acknowledgment,
    ``DurableReceipt.acknowledgment_requires_matching_receipt,
    ``HistoricalReplay.orderedJournalReplayAtPrefix,
    ``HistoricalReplay.committedJournalReplayPreservesReceipts,
    ``HistoricalReplay.historicalRedemptionAcrossExpiry,
    ``LegacyRuleTranslation.earn_points_two_stage_bounds,
    ``LegacyRuleTranslation.earn_points_nonpositive,
    ``LegacyRuleTranslation.earn_points_default_bonus,
    ``LegacyRuleTranslation.historical_credit_preserved,
    ``LegacyRuleTranslation.inclusive_expiry_next_month,
    ``LegacyRuleTranslation.cutoff_is_exclusive,
    ``MigrationReconciliation.unmatched_identity_detected,
    ``MigrationReconciliation.balance_differences_detected,
    ``MigrationReconciliation.balance_differences_unique,
    ``MigrationReconciliation.no_unexpected_legacy_tx_ids_iff,
    ``MigrationReconciliation.pass_iff_normalized_contract,
    ``MigrationReconciliation.lot_difference_holds_cutover,
    ``OutboxRelease.expired_lease_retriable,
    ``OutboxRelease.acknowledgment_iff_successful_current_lease,
    ``OutboxRelease.stale_lease_cannot_ack_reclaim,
    ``OutboxRelease.watermark_suppresses_claim,
    ``OutboxRelease.retention_preserves_pending_partition,
    ``PiiProjection.ledger_and_relay_have_no_vault_access,
    ``PiiProjection.masked_projection_ignores_private_fields,
    ``ReviewLifecycle.parse_resolution_iff,
    ``ReviewLifecycle.valid_commit_iff,
    ``ReviewLifecycle.committed_resolution_audit,
    ``ReviewLifecycle.rejected_resolution_preserves_state,
    ``ReviewLifecycle.terminal_resolution_is_final,
    ``TenantAuthorization.admit_iff_authenticated_role_scope,
    ``TenantAuthorization.authorize_preserves_admission,
    ``TenantAuthorization.client_context_cannot_override,
    ``TenantPersistence.visible_iff_effective_tenant,
    ``TenantPersistence.insert_applied_iff_effective_tenant,
    ``TenantPersistence.update_applied_iff_both_effective_tenant,
    ``TenantPersistence.update_cannot_reassign_tenant,
    ``TenantPersistence.missing_context_fails_closed,
    ``TenantPersistence.foreign_balance_unchanged,
    ``WalletConcurrency.successful_posts_have_distinct_sequences,
    ``WalletConcurrency.concurrent_earn_does_not_lose_credit,
    ``WalletConcurrency.serialized_debits_cannot_overconsume,
    ``WalletFixedWidth.checked_posting_agrees_with_unbounded,
    ``WalletFixedWidth.out_of_range_cannot_post,
    ``WalletFixedWidth.checked_delta_sum_exact,
    ``WalletFixedWidth.checked_wallet_sequence_successor,
    ``WalletKeyScope.invalid_posting_keys_reject_without_effects,
    ``WalletKeyScope.tenant_key_scope,
    ``WalletKeyScope.full_payload_identity,
    ``WalletKeyScope.metadata_not_payload,
    ``WalletKeyScope.existing_key_preserves_state,
    ``WalletKeyScope.tenant_transaction_collision,
    ``WalletKeyScope.tenant_earn_lot_collision,
    ``WalletKeyScope.return_reference_scope,
    ``WalletKeyScope.clawback_reference_binding,
    ``WalletKeyScope.adjustment_reference_scope,
    ``WalletPostingAtomicity.pending_post_is_invisible,
    ``WalletPostingAtomicity.commit_posts_whole_bundle,
    ``WalletPostingAtomicity.commit_links_ledger_review_and_outbox,
    ``WalletPostingAtomicity.rollback_and_outbox_failure_preserve_snapshot,
    ``WalletSnapshot.read_one_revision,
    ``WalletSnapshot.read_spendable_balance
  ]
  let proofs ← names.mapM fun name => do
    let axioms ← liftCoreM (checkTheorem name)
    return (name.toString, toJson (axioms.map Name.toString))
  let .inductInfo commands ← getConstInfo ``Command
    | throwError "Missing inductive wallet command model"
  let kinds := commands.ctors.map fun name => name.getString!
  liftIO <| IO.println (Json.mkObj [
    ("theorems", Json.mkObj proofs), ("commands", toJson kinds)
  ]).compress

end LoyaltySpec.ReleaseProofs
