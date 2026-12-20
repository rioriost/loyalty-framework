# Oracle cutover reconciliation

Keep Oracle and HorizonDB application writes frozen and stop the target Outbox
relay during the final import and reconciliation. Confirm the approved snapshot SCN,
freeze time, tenant/program scope, and legacy business ID mapping with the
source owner before loading the extract. Retain the extract manifest and
control totals in the restricted evidence store, not in Git.

Obtain these three row counts from the authoritative Oracle export at the
final SCN: member master (`T_KAIIN_MST`), expiration lot rows (`T_POINT_ZAN_YM`),
and transaction history (`T_POINT_HIST`). Use the same scope as the full
PostgreSQL staging import. Do not derive expected counts from the PostgreSQL
copy. A matching count cannot identify a substitution with the same row
count; compare the original extract identity and business control totals
separately.

From the root of the clean release candidate, use an approved libpq service
for the frozen target (`sslmode=verify-full`). Use a read-only audit login
authorized to see the complete staging and migrated scope without row
filtering; do not reuse runtime identities or broaden their grants. Keep
credentials outside the repository, command arguments, and evidence:

```bash
oracle_reconciliation="$(
  PGSERVICE="$APPROVED_CUTOVER_DB_SERVICE" \
    python3 -m scripts.verify_oracle_cutover \
      --final-scn "$FINAL_SCN" \
      --source-members "$ORACLE_MEMBER_ROWS" \
      --source-lots "$ORACLE_LOT_ROWS" \
      --source-transactions "$ORACLE_HISTORY_ROWS"
)" || exit 1
(set -C; printf '%s\n' "$oracle_reconciliation" > "$EVIDENCE_DIR/oracle-cutover-reconciliation.json") || exit 1
```

The command reads both reports in one read-only snapshot. It refuses a
filtered view, missing source rows, member/history row SCNs outside the
approved range, or any SQL discrepancy. The frozen target reserves `ora_tx_`
and `ora_idem_` for migrated transaction IDs and keys; unmatched collisions
hold cutover. Native posting does not enforce these prefixes. Success binds
the counts and decision to the candidate SHA and the supplied final SCN. That
SCN is an independently approved input, not proof of the extraction SCN.
Any nonzero exit holds cutover; do not substitute direct `psql` exit status for
the report's decision.

Before switching traffic, retain separate evidence that retrying a migrated
business ID does not post or notify again and that a return against a migrated
redemption uses the correct lot and emits only the new event. Use an isolated
copy for posting probes, not the frozen target used by the reconciliation.
Rehearse the rollback boundary: a routing-only reversal is permissible only
if no HorizonDB writes were accepted or notifications sent after cutover.
Otherwise keep both sides fenced until the approved reverse procedure
reconciles the journal, balances, new transactions, and receipts. The
reconciliation receipt alone authorizes neither cutover nor rollback.
