import contextlib
from copy import deepcopy
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch

from scripts import verify_release_source as gate
from scripts.verify_release_source import REPO, WORKFLOW, verify_evidence, verify_job, verify_run


CLASSIC_PROTECTION = {
    "required_status_checks": {"strict": True, "checks": [{"context": "Lean release gate", "app_id": 15368}]},
    "required_pull_request_reviews": {
        "required_approving_review_count": 1, "dismiss_stale_reviews": True,
        "bypass_pull_request_allowances": {"apps": [], "teams": [], "users": []},
    },
    "enforce_admins": {"enabled": True},
    "allow_force_pushes": {"enabled": False},
    "allow_deletions": {"enabled": False},
}


class ReleaseSourceGateTests(unittest.TestCase):
    sha = "a" * 40
    tip = "b" * 40
    main_branch = {"name": "main", "protected": True, "commit": {"sha": tip}}
    main_comparison = {"status": "ahead", "base_commit": {"sha": sha}, "merge_base_commit": {"sha": sha}}
    hosted_run = {
        "path": WORKFLOW, "head_repository": {"full_name": REPO}, "head_sha": sha,
        "event": "push", "head_branch": "main", "status": "completed",
        "conclusion": "success", "run_attempt": 2,
    }
    jobs = {"total_count": 1, "jobs": [
        {"name": "Lean release gate", "run_attempt": 2, "status": "completed", "conclusion": "success"},
    ]}
    evidence = {
        "status": "PASS", "commit_sha": sha, "worktree_dirty": False,
        "framework_coverage": {"total": 31, "covered": 31, "percent": 100, "uncovered": []},
        "command_coverage": {"total": 6, "covered": 6, "percent": 100},
    }

    def test_accepts_exact_successful_main_push_and_manual_candidate(self):
        self.assertEqual(verify_run(self.hosted_run, self.sha), 2)
        manual = {**self.hosted_run, "event": "workflow_dispatch"}
        self.assertEqual(verify_run(manual, self.sha), 2)
        verify_evidence(self.evidence, self.sha)

    def test_rejects_unrelated_or_ineligible_workflow(self):
        for changes in (
            {"head_sha": "b" * 40}, {"event": "pull_request"}, {"head_branch": "release"},
            {"event": "workflow_dispatch", "head_branch": "release"},
            {"event": "workflow_dispatch", "head_repository": {"full_name": "fork/loyalty-framework"}},
            {"status": "in_progress", "conclusion": None}, {"path": ".github/workflows/other.yml"},
        ):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                verify_run({**self.hosted_run, **changes}, self.sha)

    def test_requires_the_gate_in_the_current_attempt(self):
        gate = {"name": "Lean release gate", "run_attempt": 2, "status": "completed", "conclusion": "success"}
        verify_job({"total_count": 1, "jobs": [gate]}, 2)
        for jobs in ([], [{**gate, "run_attempt": 1}], [{**gate, "conclusion": "skipped"}], [gate, gate]):
            with self.subTest(jobs=jobs), self.assertRaisesRegex(ValueError, "gate did not pass"):
                verify_job({"total_count": len(jobs), "jobs": jobs}, 2)

    def test_live_main_protection_must_require_up_to_date_actions_and_review_without_bypass(self):
        with patch.object(gate, "api", return_value=CLASSIC_PROTECTION) as api, \
                patch.object(gate, "clean_revision") as revision, contextlib.redirect_stdout(io.StringIO()) as output:
            gate.main(["--check-main-protection"])
            self.assertTrue(json.loads(output.getvalue())["enforce_admins"]["enabled"])
            api.assert_called_once_with("branches/main/protection")
            revision.assert_not_called()
        for setting, change in (
            ("required_status_checks", {"strict": False}),
            ("required_status_checks", {"checks": [{"context": "Lean release gate", "app_id": None}]}),
            ("required_status_checks", {"checks": [{"context": "Other check", "app_id": 15368}]}),
            ("required_pull_request_reviews", {"dismiss_stale_reviews": False}),
            ("required_pull_request_reviews", {"bypass_pull_request_allowances": {"apps": [{"id": 1}]}}),
            ("enforce_admins", {"enabled": False}),
            ("allow_force_pushes", {"enabled": True}),
            ("allow_deletions", {"enabled": True}),
        ):
            with self.subTest(setting=setting, change=change), self.assertRaises(ValueError):
                protection = deepcopy(CLASSIC_PROTECTION)
                protection[setting].update(change)
                gate.verify_main_protection(protection)

    def test_accepts_explicit_review_counts_at_policy_boundaries(self):
        for approvals, dismiss_stale in ((0, False), (0, True), (6, True)):
            with self.subTest(approvals=approvals, dismiss_stale=dismiss_stale):
                protection = deepcopy(CLASSIC_PROTECTION)
                protection["required_pull_request_reviews"].update(
                    required_approving_review_count=approvals, dismiss_stale_reviews=dismiss_stale,
                )
                normalized = gate.verify_main_protection(protection)
                self.assertEqual(normalized["required_pull_request_reviews"], {
                    "required_approving_review_count": approvals,
                    "dismiss_stale_reviews": dismiss_stale,
                    "bypass_pull_request_allowances": {},
                })
                receipt = {
                    "github_run_id": 42, "github_run_attempt": 2, "conformance": self.evidence,
                    "main_branch_protection": normalized,
                    "main_branch_lineage": {"tip_sha": self.tip, "merge_base_sha": self.sha},
                }
                self.assertEqual(gate.verify_source_receipt(receipt, self.sha), (42, 2))

    def test_rejects_missing_or_invalid_pull_request_policy(self):
        protection = dict(CLASSIC_PROTECTION)
        del protection["required_pull_request_reviews"]
        with self.assertRaises(ValueError):
            gate.verify_main_protection(protection)
        zero_reviews = {"required_approving_review_count": 0, "dismiss_stale_reviews": False}
        for reviews in (
            None, [], {"dismiss_stale_reviews": False}, {"required_approving_review_count": 0},
            *({**zero_reviews, "required_approving_review_count": count} for count in (None, False, "0", 0.0, -1, 7)),
            {**zero_reviews, "dismiss_stale_reviews": None},
            {**zero_reviews, "dismiss_stale_reviews": 0},
            {**zero_reviews, "bypass_pull_request_allowances": {"users": [{"id": 1}]}},
        ):
            with self.subTest(reviews=reviews), self.assertRaises(ValueError):
                gate.verify_main_protection({**protection, "required_pull_request_reviews": reviews})

    def test_protected_main_tip_does_not_require_a_comparison(self):
        branch = {**self.main_branch, "commit": {"sha": self.sha}}
        with patch.object(gate, "api", return_value=branch) as api:
            self.assertEqual(gate.read_main_lineage(self.sha), {"tip_sha": self.sha, "merge_base_sha": self.sha})
        api.assert_called_once_with("branches/main")

    def test_rejects_invalid_protected_main_metadata_before_comparing(self):
        for changes in (
            {"name": "release"}, {"protected": False}, {"protected": 1},
            {"commit": None}, {"commit": {"sha": self.tip.upper()}}, {"commit": {"sha": "b" * 39}},
        ):
            with self.subTest(changes=changes), patch.object(
                gate, "api", return_value={**self.main_branch, **changes},
            ) as api:
                with self.assertRaises(ValueError):
                    gate.read_main_lineage(self.sha)
                api.assert_called_once_with("branches/main")

    def test_rejects_comparisons_that_do_not_prove_main_ancestry(self):
        for changes in (
            {"status": "behind"}, {"base_commit": {"sha": self.tip}}, {"merge_base_commit": {"sha": self.tip}},
        ):
            with self.subTest(changes=changes), patch.object(
                gate, "api", side_effect=[self.main_branch, {**self.main_comparison, **changes}],
            ), self.assertRaises(ValueError):
                gate.read_main_lineage(self.sha)

    def test_requires_valid_main_lineage_in_retained_receipt(self):
        receipt = {
            "github_run_id": 42, "github_run_attempt": 2, "conformance": self.evidence,
            "main_branch_protection": CLASSIC_PROTECTION,
        }
        for lineage_fields in (
            {},
            {"main_branch_lineage": None},
            {"main_branch_lineage": {"tip_sha": self.tip.upper(), "merge_base_sha": self.sha}},
            {"main_branch_lineage": {"tip_sha": self.tip, "merge_base_sha": self.tip}},
        ):
            with self.subTest(lineage_fields=lineage_fields), self.assertRaises(ValueError):
                gate.verify_source_receipt({**receipt, **lineage_fields}, self.sha)

    def test_protection_change_during_verification_prevents_source_evidence(self):
        fail = subprocess.CalledProcessError(1, ["gh"], stderr="Branch not protected (HTTP 404)")
        changed = deepcopy(CLASSIC_PROTECTION)
        changed["required_pull_request_reviews"]["required_approving_review_count"] = 2
        zero = deepcopy(CLASSIC_PROTECTION)
        zero["required_pull_request_reviews"]["required_approving_review_count"] = 0
        zero_no_dismissal = deepcopy(zero)
        zero_no_dismissal["required_pull_request_reviews"]["dismiss_stale_reviews"] = False

        def download(*args):
            (Path(args[-1]) / "lean-release-conformance.json").write_text(json.dumps(self.evidence))

        for initial, final, reason in (
            (CLASSIC_PROTECTION, fail, "Cannot read classic main branch protection"),
            (CLASSIC_PROTECTION, changed, "Main branch protection changed"),
            (zero, zero_no_dismissal, "Main branch protection changed"),
        ):
            with self.subTest(final=final), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "retained.json"
                responses = [initial, self.hosted_run, self.jobs, self.hosted_run,
                             self.main_branch, self.main_comparison, final]
                with patch.object(gate, "clean_revision", return_value=self.sha), \
                        patch.object(gate, "api", side_effect=responses), \
                        patch.object(gate, "command", side_effect=download), \
                        contextlib.redirect_stdout(io.StringIO()) as stdout, \
                        contextlib.redirect_stderr(io.StringIO()) as stderr, self.assertRaises(SystemExit) as rejected:
                    gate.main(["--run-id", "42", "--evidence-out", str(out)])
                self.assertEqual(rejected.exception.code, 1)
                self.assertIn(reason, stderr.getvalue())
                self.assertEqual(stdout.getvalue(), "")
                self.assertFalse(out.exists())

    def test_main_lineage_failure_prevents_source_evidence(self):
        diverged = {**self.main_comparison, "status": "diverged", "merge_base_commit": {"sha": "c" * 40}}
        unavailable = subprocess.CalledProcessError(1, ["gh"], stderr="Not Found (HTTP 404)")

        def download(*args):
            (Path(args[-1]) / "lean-release-conformance.json").write_text(json.dumps(self.evidence))

        for compare_result, reason in ((diverged, "not in protected main history"),
                                       (unavailable, "Not Found (HTTP 404)")):
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "retained.json"
                responses = [CLASSIC_PROTECTION, self.hosted_run, self.jobs, self.hosted_run,
                             self.main_branch, compare_result]
                with patch.object(gate, "clean_revision", return_value=self.sha), \
                        patch.object(gate, "api", side_effect=responses) as api, \
                        patch.object(gate, "command", side_effect=download), \
                        contextlib.redirect_stdout(io.StringIO()) as stdout, \
                        contextlib.redirect_stderr(io.StringIO()) as stderr, self.assertRaises(SystemExit) as rejected:
                    gate.main(["--run-id", "42", "--evidence-out", str(out)])
                api.assert_called_with(f"compare/{self.sha}...{self.tip}?per_page=1")
                self.assertEqual(rejected.exception.code, 1)
                self.assertIn(reason, stderr.getvalue())
                self.assertEqual(stdout.getvalue(), "")
                self.assertFalse(out.exists())

    def test_downloads_only_current_attempt_evidence(self):
        def download(*args):
            self.assertEqual(args[:-1], ("gh", "run", "download", "42", "--repo", f"github.com/{REPO}",
                                          "--name", "lean-release-conformance-attempt-2", "--dir"))
            if not artifact_available:
                raise subprocess.CalledProcessError(1, args, stderr="no matching artifacts")
            (Path(args[-1]) / "lean-release-conformance.json").write_text(json.dumps(self.evidence))

        for artifact_available in (False, True):
            with self.subTest(artifact_available=artifact_available), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "retained.json"
                argv = ["--run-id", "42", "--evidence-out", str(out)]
                responses = [CLASSIC_PROTECTION, self.hosted_run, self.jobs, self.hosted_run,
                             self.main_branch, self.main_comparison, CLASSIC_PROTECTION]
                with patch.object(gate, "clean_revision", return_value=self.sha), \
                        patch.object(gate, "api", side_effect=responses) as api, \
                        patch.object(gate, "command", side_effect=download), \
                        contextlib.redirect_stdout(io.StringIO()) as stdout, contextlib.redirect_stderr(io.StringIO()):
                    if artifact_available:
                        gate.main(argv)
                        self.assertEqual(stdout.getvalue().strip(), self.sha)
                        receipt = json.loads(out.read_text())
                        self.assertEqual(gate.verify_source_receipt(receipt, self.sha), (42, 2))
                        self.assertEqual(receipt["main_branch_lineage"],
                                         {"tip_sha": self.tip, "merge_base_sha": self.sha})
                        self.assertEqual(api.call_args_list, [
                            call("branches/main/protection"), call("actions/runs/42"),
                            call("actions/runs/42/attempts/2/jobs?per_page=100"), call("actions/runs/42"),
                            call("branches/main"), call(f"compare/{self.sha}...{self.tip}?per_page=1"),
                            call("branches/main/protection"),
                        ])
                    else:
                        with self.assertRaises(SystemExit) as rejected:
                            gate.main(argv)
                        self.assertEqual(rejected.exception.code, 1)
                        self.assertFalse(out.exists())
                        self.assertEqual(stdout.getvalue(), "")

    def test_rejects_stale_dirty_or_incomplete_artifact(self):
        for changes in (
            {"commit_sha": "b" * 40}, {"worktree_dirty": True},
            {"framework_coverage": {"total": 29, "covered": 29, "percent": 100, "uncovered": []}},
            {"framework_coverage": {"total": 31, "covered": 30, "percent": 97, "uncovered": ["missing"]}},
            {"framework_coverage": {"total": 31, "covered": 31, "percent": 100}},
            {"command_coverage": {"total": 6, "covered": 5, "percent": 83}},
        ):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                verify_evidence({**self.evidence, **changes}, self.sha)


if __name__ == "__main__":
    unittest.main()
