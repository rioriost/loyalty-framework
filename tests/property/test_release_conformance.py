import json
import os
import subprocess
import unittest
from unittest.mock import patch

from check_release_conformance import (
    COMMAND_REQUIREMENTS, OBLIGATIONS, PROOF_CASES, ROOT, TX_KINDS, command_coverage, framework_coverage,
    ledger_transaction_kinds, posting_commands, proof_coverage, verify_command_inventory,
)
from legacy_rule_release_conformance import run_release_cases as run_legacy_rule_release_cases
from run_diff_10k import PostgresSqlEngine


class ReleaseConformanceTests(unittest.TestCase):
    def test_differential_preflight_never_reapplies_migrations(self):
        with patch("run_diff_10k.find_psql_binary", return_value="psql"), \
             patch.object(PostgresSqlEngine, "_run_psql", side_effect=["PostgreSQL 17.12", "170012", "f"]), \
             patch("run_diff_10k.subprocess.run") as command:
            with self.assertRaisesRegex(RuntimeError, "schema is not prepared.*setup_trace_oracle.sql"):
                PostgresSqlEngine("test-fixture")
            command.assert_not_called()

    def test_missing_proof_blocks_coverage(self):
        proofs = {name: [] for name in PROOF_CASES if name != "LoyaltySpec.idempotency"}
        cases = {case for required in PROOF_CASES.values() for case in required}
        with self.assertRaisesRegex(ValueError, "exactly the required release theorems"):
            proof_coverage(proofs, cases)

    def test_missing_or_failed_case_blocks_coverage(self):
        proofs = {name: [] for name in PROOF_CASES}
        passed = {case for required in PROOF_CASES.values() for case in required} - {"bounded-sweep"}
        with self.assertRaisesRegex(ValueError, "Missing implementation coverage.*bounded-sweep"):
            proof_coverage(proofs, passed)

    def test_legacy_rule_coverage_without_oracle_fails_closed(self):
        with patch.dict(os.environ, {"LOYALTY_LEGACY_ORACLE_DSN": "", "LOYALTY_LEGACY_ORACLE_PASSWORD": ""}):
            with self.assertRaisesRegex(ValueError, r"requires SQL\*Plus and an authorized disposable local Oracle"):
                run_legacy_rule_release_cases("test-fixture", ROOT / "formal/.lake/build/bin/loyalty-oracle")

    def test_new_sql_dispatcher_branch_requires_a_proof_mapping(self):
        branches = "".join(f"\nWHEN '{kind}' THEN '{tx_kind}'" for kind, tx_kind in TX_KINDS.items())
        production = posting_commands(
            f"v_kind := CASE p_command->>'kind'{branches}\nWHEN 'NewCommand' THEN 'NEW_COMMAND'\nEND;"
        )
        with self.assertRaisesRegex(ValueError, "production wallet command mapping"):
            verify_command_inventory(list(TX_KINDS), production, list(TX_KINDS.values()))

    def test_rejects_unrecognized_or_duplicate_dispatcher_branches(self):
        for tail in (" ELSE 'EARN'", " WHEN 'Earn' THEN 'EARN'"):
            with self.subTest(tail=tail), self.assertRaisesRegex(ValueError, "Unrecognized or duplicate .* branch"):
                posting_commands(f"v_kind := CASE p_command->>'kind' WHEN 'Earn' THEN 'EARN'{tail} END;")

    def test_lean_constructor_inventory_must_match_production_exactly(self):
        for constructors in ([kind for kind in TX_KINDS if kind != "AdminAdjust"],
                             [*TX_KINDS, "Earn"], [*TX_KINDS, "NewCommand"]):
            with self.subTest(constructors=constructors), self.assertRaisesRegex(
                    ValueError, "Lean wallet command inventory differs from production"):
                verify_command_inventory(constructors, TX_KINDS, list(TX_KINDS.values()))

    def test_ledger_constraint_is_an_independent_denominator(self):
        kind_list = ", ".join(f"'{kind}'::text" for kind in (*TX_KINDS.values(), "NEW_COMMAND"))
        ledger_kinds = ledger_transaction_kinds(f"(tx_kind = ANY (ARRAY[{kind_list}]))")
        with self.assertRaisesRegex(ValueError, "production ledger transaction kinds"):
            verify_command_inventory(list(TX_KINDS), TX_KINDS, ledger_kinds)
        with self.assertRaisesRegex(ValueError, "validated production ledger transaction-kind check"):
            ledger_transaction_kinds(None)

    def test_passing_unrelated_case_does_not_cover_a_missing_success(self):
        axioms = {name: [] for name in PROOF_CASES}
        passed = {case for cases in PROOF_CASES.values() for case in cases}
        successes = {
            kind: {case for proof in names for case in PROOF_CASES[f"LoyaltySpec.{proof}"]}
            for kind, (_, names) in COMMAND_REQUIREMENTS.items()
        }
        successes["ExpireSweep"] = {"expiration"}
        with self.assertRaisesRegex(ValueError, "Missing verified successful ExpireSweep"):
            command_coverage(TX_KINDS, proof_coverage(axioms, passed), successes)

    def test_unproved_formalizable_obligation_remains_in_denominator(self):
        rules = [
            {"id": "wallet.earn", "requirement": "Earn bound",
             "implementation": ["db/migrations/005_pg_trace_oracle.sql"], "proofs": ["earn_bound"]},
            {"id": "campaign.budget", "requirement": "No overspend",
             "implementation": ["db/migrations/006_persistent_ledger.sql"], "proofs": []},
        ]
        evidence = {"earn_bound": {"axioms": [], "implementation_cases": ["earn-bound"]}}
        required = {item["id"] for item in rules}
        report = framework_coverage(rules, evidence, required_ids=required)
        self.assertEqual((report["covered"], report["total"], report["percent"]), (1, 2, 50))
        self.assertEqual(report["uncovered"], ["campaign.budget"])
        with self.assertRaisesRegex(ValueError, "missing checked proof and production conformance"):
            framework_coverage(rules, {}, required_ids=required)

    def test_inventory_cannot_omit_a_checked_rule_or_duplicate_a_rule(self):
        rule = {"id": "wallet.earn", "requirement": "Earn bound",
                "implementation": ["db/migrations/005_pg_trace_oracle.sql"], "proofs": ["earn_bound"]}
        with self.assertRaisesRegex(ValueError, "inventoried Lean proofs"):
            framework_coverage([rule], {"earn_bound": {}, "missing_rule": {}}, required_ids={rule["id"]})
        with self.assertRaisesRegex(ValueError, "duplicate Lean obligation"):
            framework_coverage([rule, rule], {"earn_bound": {}})
        with self.assertRaisesRegex(ValueError, "already counted"):
            framework_coverage([rule, {**rule, "id": "wallet.duplicate-proof"}], {"earn_bound": {}})

    def test_omitting_a_baseline_obligation_cannot_improve_coverage(self):
        rules = json.loads(OBLIGATIONS.read_text())
        omitted = "migration.legacy-rule-translation"
        changed = [item for item in rules if item["id"] != omitted]
        evidence = {proof: {} for item in changed for proof in item["proofs"]}
        with self.assertRaisesRegex(ValueError, r"omits baseline obligations: .*migration\.legacy-rule-translation"):
            framework_coverage(changed, evidence)

    def check_lean_rejection(self, name, declarations, diagnostic):
        formal = ROOT / "formal"
        checker = (formal / "LoyaltySpec" / "ReleaseProofs.lean").read_text()
        proc = subprocess.run(
            ["lake", "env", "lean", "--stdin"], cwd=formal, text=True, capture_output=True, timeout=30,
            input=f"{checker}\n{declarations}\nopen Lean Elab Command in\nrun_cmd do\n"
                  f"  discard <| liftCoreM (LoyaltySpec.ReleaseProofs.checkTheorem `{name})\n",
        )
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn(diagnostic, proc.stdout + proc.stderr)

    def test_kernel_rejects_missing_theorem(self):
        self.check_lean_rejection("missingReleaseTheorem", "", "Missing required release theorem: missingReleaseTheorem")

    def test_kernel_rejects_transitive_custom_axiom(self):
        self.check_lean_rejection(
            "testProof", "axiom testAxiom : False\ntheorem testHelper : False := testAxiom\n"
                         "theorem testProof : False := testHelper",
            "Release theorem testProof depends on unapproved axiom testAxiom",
        )

    def test_kernel_rejects_admitted_theorem(self):
        self.check_lean_rejection(
            "testProof", "theorem testProof : False := by sorry",
            "Release theorem testProof depends on unapproved axiom sorryAx",
        )


if __name__ == "__main__":
    unittest.main()
