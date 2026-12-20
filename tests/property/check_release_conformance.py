#!/usr/bin/env python3
"""Require implementation conformance cases for each kernel-checked release theorem."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from uuid import uuid4

from adjustment_release_conformance import run_release_cases as run_adjustment_release_cases
from auth_release_conformance import run_release_cases as run_auth_release_cases
from campaign_release_conformance import run_release_cases as run_campaign_release_cases
from durable_receipt_release_conformance import run_release_cases as run_durable_receipt_release_cases
from historical_replay_release_conformance import run_release_cases as run_historical_replay_release_cases
from legacy_rule_release_conformance import run_release_cases as run_legacy_rule_release_cases
from migration_release_conformance import run_release_cases as run_migration_release_cases
from outbox_release_conformance import run_release_cases as run_outbox_release_cases
from pii_release_conformance import run_release_cases as run_pii_release_cases
from review_release_conformance import run_release_cases as run_review_release_cases
from tenant_persistence_release_conformance import run_release_cases as run_tenant_persistence_release_cases
from wallet_atomicity_release_conformance import run_release_cases as run_wallet_atomicity_release_cases
from wallet_concurrency_release_conformance import run_release_cases as run_wallet_concurrency_release_cases
from wallet_fixed_width_release_conformance import run_release_cases as run_wallet_fixed_width_release_cases
from wallet_key_release_conformance import run_release_cases as run_wallet_key_release_cases
from run_property_and_mutation_suite import ROOT, boundary_cases
from run_diff_10k import (
    LEAN_ORACLE_BIN, RUST_ORACLE_RELEASE_BIN, find_psql_binary, get_binary_version,
    get_git_commit_sha, get_worktree_dirty, invoke_external_oracle_batch,
)

PROOF_CASES = {
    "LoyaltySpec.lot_conservation_and_nonneg": ("integer", "expiration", "bounded-sweep"),
    "LoyaltySpec.earn_lot_conserved": ("expiration",),
    "LoyaltySpec.fefo_deterministic_and_unexpired": ("fefo-lifo", "bounded-sweep"),
    "LoyaltySpec.fefoAllocate_order_spec": ("fefo-order",),
    "LoyaltySpec.redeem_step_quantity_and_rejection": ("redeem-quantity",),
    "LoyaltySpec.partial_refund_bounded_and_post_exp_neutral": ("fefo-lifo",),
    "LoyaltySpec.restoreLotAtTime_post_exp": ("fixed-width-expired-refund-with-backlog-ordinary",),
    "LoyaltySpec.sweep_expired_refund_remainder": ("fixed-width-expired-refund-with-backlog-ordinary",),
    "LoyaltySpec.refundFromRedeem_lifo": ("fefo-lifo",),
    "LoyaltySpec.clawback_accounting_identity": ("clawback",),
    "LoyaltySpec.computeClawback_spec": ("clawback",),
    "LoyaltySpec.clawback_step_admission": ("clawback-admission",),
    "LoyaltySpec.creditAdjustment_spec": ("adjustment",),
    "LoyaltySpec.debitAdjustment_spec": ("adjustment", "adjustment-expired-debit"),
    "LoyaltySpec.expireSweep_step_spec": ("explicit-sweep",),
    "LoyaltySpec.idempotency": ("idempotency",),
    "LoyaltySpec.AdjustmentDualControl.approval_valid_iff": (
        "adjustment-approval-missing", "adjustment-approval-malformed", "adjustment-approval-duplicate-header",
        "adjustment-approval-invalid-signature", "adjustment-approval-invalid-subject",
        "adjustment-approval-wrong-role", "adjustment-approval-missing-role",
        "adjustment-approval-wrong-audience", "adjustment-approval-wrong-issuer",
        "adjustment-approval-wrong-actor", "adjustment-approval-cross-tenant", "adjustment-approval-no-payload",
        "adjustment-approval-expired", "adjustment-approval-missing-iat", "adjustment-approval-future-iat",
        "adjustment-approval-overlong-lifetime", "adjustment-approval-not-yet-valid",
    ),
    "LoyaltySpec.AdjustmentDualControl.authorization_requires_independent_approval": (
        "adjustment-actor-missing", "adjustment-actor-invalid-signature", "adjustment-actor-invalid-subject",
        "adjustment-actor-wrong-role", "adjustment-actor-wrong-stamp", "adjustment-approval-actor-token-reuse",
        "adjustment-approval-legacy-actor-claim", "adjustment-approval-unsigned-headers",
        "adjustment-approval-same-subject",
    ),
    "LoyaltySpec.AdjustmentDualControl.rejected_adjustment_preserves_state": (
        "adjustment-mismatch-wallet-id", "adjustment-mismatch-tx-id", "adjustment-mismatch-lot-id",
        "adjustment-mismatch-delta-points", "adjustment-mismatch-expires-epoch", "adjustment-mismatch-reason",
    ),
    "LoyaltySpec.AdjustmentDualControl.verified_adjustment_commits_matching_audit": (
        "adjustment-commit-signed-audit", "adjustment-commit-other-tenant",
    ),
    "LoyaltySpec.AdjustmentDualControl.retry_cannot_change_audit": (
        "adjustment-replay-same-approval", "adjustment-replay-without-approval",
        "adjustment-replay-different-actor", "adjustment-replay-different-approver",
    ),
    "LoyaltySpec.BffProduction.production_routing": ("bff-production-routing",),
    "LoyaltySpec.BffProduction.proxy_preserves_upstream_and_fails_closed": ("bff-production-routing",),
    "LoyaltySpec.CampaignBudget.posted_spec": ("campaign-start-boundary", "campaign-end-boundary"),
    "LoyaltySpec.CampaignBudget.sibling_unchanged": ("campaign-start-boundary", "campaign-end-boundary"),
    "LoyaltySpec.CampaignBudget.uncharged_preserves_state": ("campaign-exhausted-rollback", "campaign-exact-retry"),
    "LoyaltySpec.CampaignBudget.fresh_inactive_rejected": ("campaign-start-boundary", "campaign-end-boundary"),
    "LoyaltySpec.CampaignBudget.fresh_exhausted_rejected": ("campaign-exhausted-rollback", "campaign-missing-shard"),
    "LoyaltySpec.CampaignBudget.exact_retry_after_post": ("campaign-exact-retry",),
    "LoyaltySpec.CampaignBudget.trace_shard_conservation": ("campaign-exhausted-rollback", "campaign-exact-retry"),
    "LoyaltySpec.DurableReceipt.other_tenant_key_rejected": ("receipt-tenant-binding",),
    "LoyaltySpec.DurableReceipt.different_tenant_receipts_are_independent": ("receipt-tenant-binding",),
    "LoyaltySpec.DurableReceipt.duplicate_preserves_first_receipt_after_restart": (
        "receipt-duplicate-receiver-restart", "receipt-storage-failure-and-recovery",
    ),
    "LoyaltySpec.DurableReceipt.changed_payload_rejected": ("receipt-duplicate-receiver-restart",),
    "LoyaltySpec.DurableReceipt.storage_failure_is_not_acknowledgment": ("receipt-storage-failure-and-recovery",),
    "LoyaltySpec.DurableReceipt.acknowledgment_requires_matching_receipt": (
        "receipt-tenant-binding", "receipt-duplicate-receiver-restart", "receipt-storage-failure-and-recovery",
    ),
    "LoyaltySpec.MigrationReconciliation.unmatched_identity_detected": (
        "migration-reconciliation-missing-wallet", "migration-reconciliation-extra-wallet",
        "migration-reconciliation-tenant-scope", "migration-reconciliation-program-scope",
        "migration-reconciliation-orphan-lot", "migration-reconciliation-wrong-lot-id",
        "migration-reconciliation-wrong-lot-source",
    ),
    "LoyaltySpec.HistoricalReplay.orderedJournalReplayAtPrefix": (
        "historical-replay-ordered-prefix", "historical-replay-journal-integrity",
    ),
    "LoyaltySpec.HistoricalReplay.committedJournalReplayPreservesReceipts": ("historical-replay-ordered-prefix",),
    "LoyaltySpec.HistoricalReplay.historicalRedemptionAcrossExpiry": ("historical-replay-current-clock",),
    "LoyaltySpec.LegacyRuleTranslation.earn_points_two_stage_bounds": (
        "legacy-rule-base-floor", "legacy-rule-two-stage-truncation", "legacy-rule-zero-bonus",
        "legacy-rule-below-first-credit", "legacy-rule-first-credit", "legacy-rule-wide-number",
    ),
    "LoyaltySpec.LegacyRuleTranslation.earn_points_nonpositive": (
        "legacy-rule-null-amount-and-date", "legacy-rule-zero-amount", "legacy-rule-negative-amount",
    ),
    "LoyaltySpec.LegacyRuleTranslation.earn_points_default_bonus": (
        "legacy-rule-base-floor", "legacy-rule-omitted-bonus",
    ),
    "LoyaltySpec.LegacyRuleTranslation.historical_credit_preserved": ("legacy-rule-historical-credit",),
    "LoyaltySpec.LegacyRuleTranslation.inclusive_expiry_next_month": (
        "legacy-rule-leap-expiry", "legacy-rule-century-leap-expiry", "legacy-rule-exclusive-year-rollover",
        "legacy-rule-conflicting-expiry",
    ),
    "LoyaltySpec.LegacyRuleTranslation.cutoff_is_exclusive": ("legacy-rule-exclusive-year-rollover",),
    "LoyaltySpec.MigrationReconciliation.balance_differences_detected": (
        "migration-reconciliation-bucket-initial", "migration-reconciliation-bucket-remaining",
        "migration-reconciliation-bucket-expired", "migration-reconciliation-wallet-available",
        "migration-reconciliation-wallet-pending",
    ),
    "LoyaltySpec.MigrationReconciliation.balance_differences_unique": (
        "migration-reconciliation-matching", "migration-reconciliation-same-bucket-offset",
    ),
    "LoyaltySpec.MigrationReconciliation.no_unexpected_legacy_tx_ids_iff": (
        "migration-reconciliation-matching", "migration-reconciliation-missing-tx-ids",
        "migration-reconciliation-misbound-tx-ids", "migration-reconciliation-orphan-tx-ids",
        "migration-reconciliation-cross-tenant-tx-ids", "migration-reconciliation-reserved-receipt-tx-only",
        "migration-reconciliation-reserved-receipt-key-only",
    ),
    "LoyaltySpec.MigrationReconciliation.pass_iff_normalized_contract": (
        "migration-reconciliation-matching", "migration-reconciliation-zero-activity",
        "migration-reconciliation-empty-source", "migration-reconciliation-missing-tx-ids",
        "migration-reconciliation-misbound-tx-ids", "migration-reconciliation-outbox-watermark",
        "migration-reconciliation-unresolved-exception", "migration-reconciliation-source-gaps",
        "migration-reconciliation-orphan-tx-ids",
    ),
    "LoyaltySpec.MigrationReconciliation.lot_difference_holds_cutover": (
        "migration-reconciliation-same-bucket-offset", "migration-reconciliation-lot-clawed-back",
        "migration-reconciliation-expiry-scope",
    ),
    "LoyaltySpec.OutboxRelease.expired_lease_retriable": ("outbox-expired-lease-retry",),
    "LoyaltySpec.OutboxRelease.acknowledgment_iff_successful_current_lease": (
        "outbox-expired-lease-retry", "outbox-http-success-only",
    ),
    "LoyaltySpec.OutboxRelease.stale_lease_cannot_ack_reclaim": ("outbox-expired-lease-retry",),
    "LoyaltySpec.OutboxRelease.watermark_suppresses_claim": ("outbox-watermark-retention",),
    "LoyaltySpec.OutboxRelease.retention_preserves_pending_partition": (
        "outbox-watermark-retention", "outbox-retention-missing-wallet",
    ),
    "LoyaltySpec.PiiProjection.ledger_and_relay_have_no_vault_access": ("pii-ledger", "pii-relay"),
    "LoyaltySpec.PiiProjection.masked_projection_ignores_private_fields": (
        "pii-support", "pii-support-changed-private-fields", "pii-privileged-auditor",
    ),
    "LoyaltySpec.ReviewLifecycle.parse_resolution_iff": (
        "review-waived", "review-debt-recorded", "review-recovered", "review-invalid-resolution",
    ),
    "LoyaltySpec.ReviewLifecycle.valid_commit_iff": (
        "review-waived", "review-debt-recorded", "review-recovered", "review-missing-case",
        "review-debt-underflow-rolls-back",
    ),
    "LoyaltySpec.ReviewLifecycle.committed_resolution_audit": (
        "review-waived", "review-debt-recorded", "review-recovered",
    ),
    "LoyaltySpec.ReviewLifecycle.rejected_resolution_preserves_state": (
        "review-invalid-resolution", "review-missing-case", "review-debt-underflow-rolls-back",
    ),
    "LoyaltySpec.ReviewLifecycle.terminal_resolution_is_final": (
        "review-waived-already-resolved", "review-debt-recorded-already-resolved", "review-recovered-already-resolved",
    ),
    "LoyaltySpec.TenantAuthorization.admit_iff_authenticated_role_scope": (
        "auth-absent", "auth-bad-signature", "auth-expired", "auth-not-yet-valid", "auth-wrong-issuer",
        "auth-wrong-audience", "auth-invalid-subject", "auth-invalid-tenant", "auth-tenant-header-mismatch",
        "auth-stamp-wrong-tenant", "auth-shared-other-tenant",
        *(f"auth-{op}-{decision}"
          for op in ("earn", "redeem", "return", "clawback", "adjust", "wallet", "head",
                     "transaction", "list-reviews", "resolve-review")
          for decision in ("allow", "wrong-role")),
    ),
    "LoyaltySpec.TenantAuthorization.authorize_preserves_admission": (
        "auth-adjust-allow", "auth-adjust-wrong-role", "auth-stamp-wrong-tenant-write",
        "auth-tenant-header-mismatch-write", "auth-adjust-approval-absent", "auth-adjust-approval-different-payload",
        "auth-adjust-approval-same-subject",
    ),
    "LoyaltySpec.TenantAuthorization.client_context_cannot_override": (
        "auth-adjust-allow", "auth-resolve-review-allow", "auth-earn-allow", "auth-earn-wrong-role",
        "auth-stamp-write-allow", "auth-stamp-spoof-isolation",
    ),
    "LoyaltySpec.TenantPersistence.visible_iff_effective_tenant": (
        "tenant-persistence-policy-catalog", "tenant-persistence-partition-acls",
        "tenant-persistence-future-partitions", "tenant-persistence-partition-relay-retention",
        "tenant-persistence-tenant-a", "tenant-persistence-tenant-b",
        "tenant-persistence-no-matching-rows", "tenant-persistence-repository",
    ),
    "LoyaltySpec.TenantPersistence.insert_applied_iff_effective_tenant": (
        "tenant-persistence-tenant-a", "tenant-persistence-tenant-b", "tenant-persistence-no-matching-rows",
    ),
    "LoyaltySpec.TenantPersistence.update_applied_iff_both_effective_tenant": (
        "tenant-persistence-tenant-a", "tenant-persistence-tenant-b",
    ),
    "LoyaltySpec.TenantPersistence.update_cannot_reassign_tenant": (
        "tenant-persistence-tenant-a", "tenant-persistence-tenant-b",
    ),
    "LoyaltySpec.TenantPersistence.missing_context_fails_closed": (
        "tenant-persistence-unset", "tenant-persistence-empty",
    ),
    "LoyaltySpec.TenantPersistence.foreign_balance_unchanged": (
        "tenant-persistence-tenant-a", "tenant-persistence-tenant-b", "tenant-persistence-no-matching-rows",
    ),
    "LoyaltySpec.WalletConcurrency.successful_posts_have_distinct_sequences": (
        "wallet-concurrent-earn", "wallet-concurrent-redeem",
    ),
    "LoyaltySpec.WalletConcurrency.concurrent_earn_does_not_lose_credit": ("wallet-concurrent-earn",),
    "LoyaltySpec.WalletConcurrency.serialized_debits_cannot_overconsume": ("wallet-concurrent-double-spend",),
    "LoyaltySpec.WalletFixedWidth.checked_posting_agrees_with_unbounded": (
        "fixed-width-balance-aggregation", "fixed-width-expired-refund-with-backlog",
        "fixed-width-expiry-and-clawback-cap", "fixed-width-signed-command",
    ),
    "LoyaltySpec.WalletFixedWidth.out_of_range_cannot_post": (
        "fixed-width-api-22003", "fixed-width-input-cast", "fixed-width-lot-credit",
        "fixed-width-refund-overflow-rollback", "fixed-width-review-debt", "fixed-width-step-int32",
    ),
    "LoyaltySpec.WalletFixedWidth.checked_delta_sum_exact": (
        "fixed-width-net-exact-sum-cancellation", "fixed-width-net-min-and-preflight",
    ),
    "LoyaltySpec.WalletFixedWidth.checked_wallet_sequence_successor": ("fixed-width-wallet-sequence",),
    "LoyaltySpec.WalletKeyScope.invalid_posting_keys_reject_without_effects": ("wallet-key-required-identifiers",),
    "LoyaltySpec.WalletKeyScope.tenant_key_scope": ("wallet-key-tenant-namespace",),
    "LoyaltySpec.WalletKeyScope.full_payload_identity": ("wallet-key-full-business-payload",),
    "LoyaltySpec.WalletKeyScope.metadata_not_payload": ("wallet-key-full-business-payload",),
    "LoyaltySpec.WalletKeyScope.existing_key_preserves_state": ("wallet-key-full-business-payload",),
    "LoyaltySpec.WalletKeyScope.tenant_transaction_collision": ("wallet-key-tenant-namespace",),
    "LoyaltySpec.WalletKeyScope.tenant_earn_lot_collision": (
        "wallet-key-tenant-namespace", "wallet-key-effective-lot-id",
    ),
    "LoyaltySpec.WalletKeyScope.return_reference_scope": ("wallet-return-wallet-reference",),
    "LoyaltySpec.WalletKeyScope.clawback_reference_binding": ("wallet-clawback-original-earn",),
    "LoyaltySpec.WalletKeyScope.adjustment_reference_scope": ("wallet-adjustment-lot-reference",),
    "LoyaltySpec.WalletPostingAtomicity.pending_post_is_invisible": (
        "wallet-atomicity-earn-commit", "wallet-atomicity-review-commit", "wallet-atomicity-review-rollback",
    ),
    "LoyaltySpec.WalletPostingAtomicity.commit_posts_whole_bundle": (
        "wallet-atomicity-earn-commit", "wallet-atomicity-review-commit",
    ),
    "LoyaltySpec.WalletPostingAtomicity.commit_links_ledger_review_and_outbox": ("wallet-atomicity-review-commit",),
    "LoyaltySpec.WalletPostingAtomicity.rollback_and_outbox_failure_preserve_snapshot": (
        "wallet-atomicity-review-rollback", "wallet-atomicity-outbox-failure",
    ),
    "LoyaltySpec.WalletSnapshot.read_one_revision": ("wallet-committed-snapshot",),
    "LoyaltySpec.WalletSnapshot.read_spendable_balance": ("wallet-committed-snapshot",),
}
COMMAND_REQUIREMENTS = {
    "Earn": ("EARN", ("earn_lot_conserved",)),
    "Redeem": ("REDEEM", ("fefo_deterministic_and_unexpired", "fefoAllocate_order_spec",
                          "redeem_step_quantity_and_rejection")),
    "PartialReturn": ("PARTIAL_RETURN", ("partial_refund_bounded_and_post_exp_neutral", "refundFromRedeem_lifo")),
    "Clawback": ("CLAWBACK", ("clawback_accounting_identity", "computeClawback_spec", "clawback_step_admission")),
    "AdminAdjust": ("ADJUSTMENT", ("creditAdjustment_spec", "debitAdjustment_spec")),
    "ExpireSweep": ("EXPIRE_SWEEP", ("expireSweep_step_spec",)),
}
APPROVED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
POSTING_SQL = ROOT / "db" / "tests" / "release_posting_trace.sql"
OBLIGATIONS = ROOT / "formal" / "release-obligations.json"
BASELINE_OBLIGATION_IDS = frozenset("""
    wallet.lot-bounds wallet.earn-lot wallet.redeem-fefo wallet.redeem-quantity-and-rejection
    wallet.refund-bounds wallet.refund-lifo wallet.clawback-accounting wallet.clawback-reference-and-limit
    wallet.adjust-credit wallet.adjust-debit wallet.explicit-sweep wallet.local-idempotency
    wallet.key-and-reference-scope wallet.fixed-width-arithmetic wallet.concurrent-posting
    wallet.ledger-outbox-atomicity wallet.read-snapshot campaign.budget
    tenant.api-authorization tenant.persistence-isolation tenant.pii-minimization
    adjustment.dual-control review.lifecycle bff.production-routing
    outbox.lease-and-ack outbox.watermark-and-retention outbox.durable-receipt
    recovery.historical-replay migration.legacy-rule-translation migration.reconciliation
""".split())
TX_KINDS = {kind: tx_kind for kind, (tx_kind, _) in COMMAND_REQUIREMENTS.items()}
WALLET_FIELDS = ("wallet_seq", "available_balance", "review_debt_total")
DISPATCH = re.compile(r"\bv_kind\s*:=\s*CASE\s+p_command\s*->>\s*'kind'(.*?)\bEND\s*;", re.S)
COMMAND_BRANCH = re.compile(r"\s+WHEN\s+'([A-Za-z][A-Za-z0-9]*)'\s+THEN\s+'([A-Z_]+)'")
LEDGER_KIND_CHECK = re.compile(r"\(tx_kind = ANY \(ARRAY\[(.+)\]\)\)")
LEDGER_KIND_VALUE = re.compile(r"'([A-Z_]+)'::text")
POSTING_INVENTORY_SQL = """
SELECT jsonb_build_object(
    'dispatcher', pg_get_functiondef('loyalty.post_wallet_command(text,text,jsonb)'::regprocedure),
    'ledger_kind_check', (
        SELECT pg_get_expr(conbin, conrelid)
          FROM pg_constraint
         WHERE conrelid = 'loyalty.ledger_tx'::regclass
           AND conname = 'ledger_tx_tx_kind_check'
           AND contype = 'c' AND convalidated AND NOT connoinherit
    )
)
"""


def posting_commands(definition):
    dispatchers = DISPATCH.findall(definition)
    if len(dispatchers) != 1 or not dispatchers[0].strip():
        raise ValueError("Expected one production wallet command dispatcher")
    dispatch = dispatchers[0]
    branches = COMMAND_BRANCH.findall(dispatch)
    if COMMAND_BRANCH.sub("", dispatch).strip() or len(dict(branches)) != len(branches):
        raise ValueError("Unrecognized or duplicate production wallet command branch")
    return dict(branches)


def ledger_transaction_kinds(expression):
    match = LEDGER_KIND_CHECK.fullmatch(expression) if isinstance(expression, str) else None
    values = [LEDGER_KIND_VALUE.fullmatch(part.strip()) for part in match[1].split(",")] if match else []
    if not values or not all(values):
        raise ValueError("Expected a validated production ledger transaction-kind check")
    return [value[1] for value in values]


def verify_command_inventory(lean_commands, production, ledger_kinds):
    require_equal("production wallet command mapping", production, TX_KINDS)
    require_equal("production ledger transaction kinds", sorted(ledger_kinds), sorted(production.values()))
    if (not isinstance(lean_commands, list) or any(type(kind) is not str for kind in lean_commands)
            or sorted(lean_commands) != sorted(production)):
        raise ValueError(f"Lean wallet command inventory differs from production: {lean_commands!r}")


def command_coverage(production, coverage, successes):
    requirements = {}
    for kind, tx_kind in production.items():
        proofs = {}
        for name in COMMAND_REQUIREMENTS[kind][1]:
            theorem = f"LoyaltySpec.{name}"
            cases = sorted(set(coverage[theorem]["implementation_cases"]) & successes.get(kind, set()))
            if not cases:
                raise ValueError(f"Missing verified successful {kind} in an implementation case for {theorem}")
            proofs[theorem] = cases
        requirements[kind] = {"transaction_kind": tx_kind, "proof_cases": proofs}
    return {
        "scope": "production wallet posting command kinds",
        "covered": len(requirements),
        "total": len(production),
        "percent": 100 * len(requirements) / len(production),
        "commands": requirements,
    }


def proof_coverage(proofs, passed):
    if not isinstance(proofs, dict) or proofs.keys() != PROOF_CASES.keys():
        raise ValueError("Lean proof evidence must name exactly the required release theorems")
    result = {}
    for theorem, cases in PROOF_CASES.items():
        axioms = proofs[theorem]
        if not isinstance(axioms, list) or any(axiom not in APPROVED_AXIOMS for axiom in axioms):
            raise ValueError(f"Unapproved proof evidence for {theorem}: {axioms!r}")
        if not cases or not passed.issuperset(cases):
            raise ValueError(f"Missing implementation coverage for {theorem}: required cases {cases!r}")
        result[theorem] = {"axioms": sorted(axioms), "implementation_cases": list(cases)}
    return result


def framework_coverage(obligations, checked_proofs, *, required_ids=BASELINE_OBLIGATION_IDS):
    if not isinstance(obligations, list) or not obligations:
        raise ValueError("Expected a nonempty Lean obligation inventory")
    rules, mapped = {}, set()
    for item in obligations:
        if not isinstance(item, dict) or item.keys() != {"id", "requirement", "implementation", "proofs"}:
            raise ValueError(f"Invalid Lean obligation: {item!r}")
        rule, requirement, implementation, proofs = (
            item["id"], item["requirement"], item["implementation"], item["proofs"]
        )
        if (not isinstance(rule, str) or not re.fullmatch(r"[a-z]+[.][a-z]+(-[a-z]+)*", rule) or rule in rules
                or not isinstance(requirement, str) or not requirement.strip()
                or not isinstance(implementation, list) or not implementation
                or any(not isinstance(path, str) or not (ROOT / path).is_file() for path in implementation)
                or not isinstance(proofs, list) or any(not isinstance(name, str) for name in proofs)
                or len(proofs) != len(set(proofs))):
            raise ValueError(f"Invalid or duplicate Lean obligation: {item!r}")
        if not set(proofs).issubset(checked_proofs):
            missing_proofs = sorted(set(proofs) - checked_proofs.keys())
            raise ValueError(f"{rule}: missing checked proof and production conformance for {missing_proofs}")
        if mapped.intersection(proofs):
            raise ValueError(f"{rule}: proof already counted by another obligation")
        mapped.update(proofs)
        rules[rule] = {"requirement": requirement, "implementation": implementation, "proofs": proofs,
                       "status": "COVERED" if proofs else "UNCOVERED"}
    missing_baseline = required_ids - rules.keys()
    if missing_baseline:
        raise ValueError(f"Lean obligation inventory omits baseline obligations: {sorted(missing_baseline)}")
    require_equal("inventoried Lean proofs", mapped, set(checked_proofs))
    missing = [rule for rule, result in rules.items() if result["status"] == "UNCOVERED"]
    covered = len(rules) - len(missing)
    return {
        "scope": "Lean-formalizable framework obligations with production conformance",
        "covered": covered, "total": len(rules), "percent": 100 * covered / len(rules),
        "uncovered": missing, "obligations": rules,
    }


def require_equal(label, actual, expected):
    if actual != expected:
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


def post_trace(psql, dsn, trace):
    tenant = f"tenant-release-{uuid4().hex}"
    proc = subprocess.run(
        [psql, "-XqAt", "-v", "ON_ERROR_STOP=1", "-v", f"tenant={tenant}",
         "-v", f"wallet={trace['wallet_id']}", "-v", f"commands={json.dumps(trace['commands'])}",
         "-f", str(POSTING_SQL), "--dbname", dsn],
        capture_output=True, text=True, timeout=30,
    )
    if proc.returncode != 0:
        raise ValueError(f"{trace['wallet_id']}: production SQL posting failed:\n{proc.stderr.strip()}")
    steps, snapshot = (json.loads(line) for line in proc.stdout.splitlines())
    return tenant, steps, snapshot


def verify_posting(trace, expected_steps, tenant, actual_steps, snapshot):
    wallet = trace["wallet_id"]
    if snapshot["server_version_num"] // 10000 != 17:
        raise ValueError(f"{wallet}: release conformance requires real PostgreSQL 17")
    require_equal(f"{wallet} posting role", snapshot["role"], "loyalty_app_role")
    require_equal(f"{wallet} posting result count", len(actual_steps), len(expected_steps))
    ledger, lot_entries, outbox, reviews, earn_lots, clawed_back = [], [], [], [], {}, {}
    debt = 0
    for cmd, expected, actual in zip(trace["commands"], expected_steps, actual_steps, strict=True):
        tx = cmd["tx_id"]
        label = f"{wallet} posting step {cmd['step']}"
        if expected["error_code"] == "IDEMPOTENCY_CONFLICT":
            require_equal(label, actual, {"sqlstate": "L0001", "message": "IDEMPOTENCY_CONFLICT"})
        elif cmd["kind"] == "AdminAdjust" and cmd["points"] < 0 and expected["error_code"] == "LOT_NOT_FOUND":
            require_equal(label, actual, {"sqlstate": "L0007", "message": "LOT_NOT_FOUND"})
        elif expected["status"] == "OK" and not expected["idempotent_replay"]:
            seq = expected["wallet_seq"]
            deltas = expected["deltas"]
            net = sum(delta["delta"] for delta in deltas)
            kind = TX_KINDS[cmd["kind"]]
            shortfall = expected["review_debt_total"] - debt
            record = {
                "tenant_id": tenant, "tx_id": tx, "wallet_id": wallet, "wallet_seq": seq, "tx_kind": kind,
                "net_points": net, "ref_tx_id": cmd.get("ref_tx_id"), "idempotency_key": cmd["idempotency_key"],
                "tx_time": cmd["tx_time"], "actor_id": cmd.get("actor_id"), "approver_id": cmd.get("approver_id"),
                "deltas": deltas, "review_shortfall": shortfall,
            }
            require_equal(label, actual, {**expected, "transaction": record})
            ledger.append(record)
            lot_entries.extend({"tx_id": tx, **delta} for delta in deltas)
            outbox.append({
                "event_id": f"tx:{tx}", "wallet_seq": seq, "event_type": kind,
                "payload_json": {key: record[key] for key in ("tx_id", "wallet_id", "wallet_seq", "net_points", "deltas")},
            })
            if kind == "EARN":
                earn_lots[tx] = cmd.get("lot_id") or f"lot-{tx}"
            if kind == "CLAWBACK":
                lot = cmd.get("target_lot_id") or earn_lots[cmd["ref_tx_id"]]
                clawed_back[lot] = clawed_back.get(lot, 0) + cmd["points"]
            if shortfall > 0:
                reviews.append({"source_tx_id": tx, "shortfall_points": shortfall})
            debt = expected["review_debt_total"]
        else:
            require_equal(label, actual, expected)

    final = expected_steps[-1]
    require_equal(f"{wallet} persisted wallet", snapshot["wallet"], {field: final[field] for field in WALLET_FIELDS})
    require_equal(f"{wallet} persisted lots", snapshot["lots"], [
        {**lot, "clawed_back_points": clawed_back.get(lot["lot_id"], 0)} for lot in final["lots"]
    ])
    require_equal(f"{wallet} persisted ledger", snapshot["ledger"], ledger)
    require_equal(f"{wallet} persisted lot entries", snapshot["lot_entries"], sorted(
        lot_entries, key=lambda row: (row["tx_id"], row["lot_id"], row["delta"], row["reason"])
    ))
    require_equal(f"{wallet} persisted outbox", snapshot["outbox"], outbox)
    require_equal(f"{wallet} persisted review cases", snapshot["reviews"], sorted(reviews, key=lambda row: row["source_tx_id"]))


def verify_case(trace, predicate, lean, rust, posting):
    case_id = trace["wallet_id"]
    for name, output in (("Lean", lean), ("Rust", rust)):
        for field in ("protocol_version", "seed", "wallet_id"):
            require_equal(f"{case_id} {name} {field}", output[field], trace[field])
        require_equal(f"{case_id} {name} step count", len(output["steps"]), len(trace["commands"]))
    for i, (expected, actual) in enumerate(zip(lean["steps"], rust["steps"], strict=True), 1):
        require_equal(f"{case_id} Rust step {i}", actual, expected)
    if not predicate(lean["steps"]):
        raise ValueError(f"{case_id}: boundary contract predicate failed")
    verify_posting(trace, lean["steps"], *posting)


def run_bff_release_cases(_pg_dsn, lean_binary):
    subprocess.run(["node", str(ROOT / "web/e2e/release_bff_conformance.mjs"), str(lean_binary)],
                   cwd=ROOT, check=True, timeout=30)
    return {"bff-production-routing"}


def run_wallet_snapshot_release_cases(pg_dsn, lean_binary):
    result = subprocess.run(
        ["cargo", "test", "--locked", "-p", "loyalty-api", "--test", "release_wallet_snapshot",
         "--", "--ignored"],
        cwd=ROOT, env={**os.environ, "RELEASE_WALLET_PG_DSN": pg_dsn,
                       "RELEASE_WALLET_LEAN_BINARY": str(lean_binary)},
        text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600,
    )
    if (result.returncode or "test production_read_uses_one_committed_wallet_revision ... ok"
            not in result.stdout.splitlines()):
        raise ValueError(f"Wallet snapshot test did not execute successfully:\n{result.stdout}")
    return {"wallet-committed-snapshot"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-dsn", default=os.environ.get("TEST_DATABASE_URL") or os.environ.get("PG_DSN"))
    parser.add_argument("--proofs", type=Path, required=True)
    parser.add_argument("--evidence-out", type=Path, required=True)
    parser.add_argument("--expected-sha", help="Release candidate SHA; also require a clean checkout")
    parser.add_argument("--report-only", action="store_true",
                        help="Allow incomplete framework coverage for local progress checks, never for release")
    args = parser.parse_args()
    sha, dirty = get_git_commit_sha(), get_worktree_dirty()
    if args.expected_sha is not None and (sha != args.expected_sha or dirty is not False):
        parser.error(f"Expected clean checkout at {args.expected_sha}, got {sha} (dirty={dirty})")
    psql = find_psql_binary()
    if not psql or not args.pg_dsn:
        parser.error("psql and a migrated, disposable PostgreSQL 17 database are required")

    proof_evidence = json.loads(args.proofs.read_text())
    if not isinstance(proof_evidence, dict) or proof_evidence.keys() != {"theorems", "commands"}:
        raise ValueError("Invalid Lean proof evidence: expected theorems and command inventory")
    catalog = json.loads(subprocess.run(
        [psql, "-XqAt", "-v", "ON_ERROR_STOP=1", "--dbname", args.pg_dsn, "-c", POSTING_INVENTORY_SQL],
        capture_output=True, text=True, check=True, timeout=30,
    ).stdout)
    production = posting_commands(catalog["dispatcher"])
    verify_command_inventory(proof_evidence["commands"], production, ledger_transaction_kinds(catalog["ledger_kind_check"]))
    proofs = proof_evidence["theorems"]
    cases = boundary_cases()
    traces = [trace for trace, _ in cases]
    case_ids = {trace["wallet_id"] for trace in traces}
    require_equal("unique conformance case count", len(case_ids), len(cases))
    binaries = {"lean": LEAN_ORACLE_BIN, "rust_release": RUST_ORACLE_RELEASE_BIN}
    engines = {
        name: {"version": get_binary_version(path), "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
        for name, path in binaries.items()
    }
    lean = invoke_external_oracle_batch(LEAN_ORACLE_BIN, traces)
    rust = invoke_external_oracle_batch(RUST_ORACLE_RELEASE_BIN, traces)
    passed = set()
    successes = {}
    for (trace, predicate), lean_out, rust_out in zip(cases, lean, rust, strict=True):
        posting = post_trace(psql, args.pg_dsn, trace)
        verify_case(trace, predicate, lean_out, rust_out, posting)
        engines["postgres_server_version_num"] = posting[2]["server_version_num"]
        case_id = trace["wallet_id"]
        passed.add(case_id)
        for cmd, step in zip(trace["commands"], lean_out["steps"], strict=True):
            if step["status"] == "OK" and not step["idempotent_replay"]:
                successes.setdefault(cmd["kind"], set()).add(case_id)
        print(f"{trace['wallet_id']}: Lean, Rust release core and PostgreSQL production posting match", flush=True)

    for verify in (run_bff_release_cases, run_campaign_release_cases, run_wallet_snapshot_release_cases,
                   run_wallet_atomicity_release_cases, run_wallet_concurrency_release_cases,
                   run_wallet_fixed_width_release_cases, run_wallet_key_release_cases,
                   run_auth_release_cases, run_tenant_persistence_release_cases, run_pii_release_cases,
                   run_adjustment_release_cases, run_review_release_cases, run_outbox_release_cases,
                   run_durable_receipt_release_cases,
                   run_migration_release_cases, run_historical_replay_release_cases, run_legacy_rule_release_cases):
        subsystem_cases = verify(args.pg_dsn, LEAN_ORACLE_BIN)
        if not subsystem_cases or passed.intersection(subsystem_cases):
            raise ValueError(f"Missing or duplicate implementation cases from {verify.__module__}.{verify.__name__}")
        passed.update(subsystem_cases)
        print(f"{', '.join(sorted(subsystem_cases))}: Lean and production implementation match", flush=True)
    coverage = proof_coverage(proofs, passed)
    commands = command_coverage(production, coverage, successes)
    framework = framework_coverage(json.loads(OBLIGATIONS.read_text()), coverage)
    incomplete = framework["uncovered"]
    if args.expected_sha is not None:
        require_equal("commit SHA after conformance", get_git_commit_sha(), sha)
        require_equal("worktree dirty after conformance", get_worktree_dirty(), False)
    args.evidence_out.write_text(json.dumps({
        "status": "INCOMPLETE" if incomplete else "PASS",
        "commit_sha": sha, "worktree_dirty": dirty, "engines": engines,
        "postgres_entry_point": "loyalty.post_wallet_command", "postgres_role": "loyalty_app_role",
        "proofs": coverage, "implementation_cases": sorted(passed),
        "command_coverage": commands,
        "framework_coverage": framework,
    }, indent=2) + "\n")
    print(f"PASS: {len(coverage)} release proofs, {len(passed)} conformance cases, "
          f"{commands['covered']}/{commands['total']} production posting command kinds ({commands['percent']:g}%)")
    if incomplete:
        print(f"INCOMPLETE: Lean framework coverage is {framework['covered']}/{framework['total']} "
              f"({framework['percent']:.1f}%); uncovered: {', '.join(incomplete)}", file=sys.stderr)
        return 0 if args.report_only else 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Release conformance failed: {exc}")
