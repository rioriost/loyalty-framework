import csv
import hashlib
import io
import json
import shutil
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

from verify_release_evidence import STAGING_GROUP, verify_bundle, verify_execution_pair
from verify_staging import EVIDENCE_MOUNT_ENV, LEDGER_FIELDS, RECEIPT_FIELDS, artifact, main, reconcile, receipt_key, sql_report


class ReconciliationTest(unittest.TestCase):
    def setUp(self):
        directory = Path(__file__).parent / f".receipt-test-{uuid4().hex}"
        directory.mkdir()
        self.addCleanup(shutil.rmtree, directory)
        self.ledger = directory / "ledger.csv"
        self.receipts = directory / "receipts.csv"
        self.index = directory / "index.sqlite"
        self.digest = "a" * 64
        self.created = "2026-12-19T00:00:00+00:00"
        self.event_ids = [f"tx:bench-stamp-test-live-{i}" for i in range(2)]
        self.write_rows(self.ledger, LEDGER_FIELDS, [
            ("tenant", event, self.created, "2026-12-19T00:00:02+00:00", self.digest)
            for event in self.event_ids
        ])

    @staticmethod
    def write_rows(path, fields, rows):
        with path.open("w", newline="", encoding="utf-8") as file:
            writer = csv.writer(file)
            writer.writerow(fields)
            writer.writerows(rows)

    def receipt(self, idx, time="2026-12-19T00:00:01+00:00", digest=None):
        event = self.event_ids[idx]
        return "tenant", event, time, digest or self.digest, *receipt_key("tenant", event)

    def compare(self, rows):
        self.write_rows(self.receipts, RECEIPT_FIELDS, rows)
        return reconcile(self.ledger, self.receipts, self.index, "tenant", "test", expected=2)

    def test_matches_unordered_rows_at_exact_sixty_second_boundary(self):
        metrics = self.compare([self.receipt(1, "2026-12-19T00:01:00Z"), self.receipt(0)])
        self.assertEqual(metrics["reconciliation_status"], "passed")
        self.assertEqual((metrics["matched_rows"], metrics["max_receipt_seconds"]), (2, 60))

    def test_invalid_receipt_rows_fail(self):
        for rows, reason in [
            ([self.receipt(0), self.receipt(0)], "Duplicate receipt"),
            ([self.receipt(0), self.receipt(1, "2026-12-19T00:00:01")], "Expected a UTC timestamp"),
            ([self.receipt(0), self.receipt(1, digest="b" * 64)], "payload digest mismatch"),
        ]:
            with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, reason):
                self.compare(rows)
            self.assertFalse(self.index.exists())

    def test_missing_late_and_early_receipts_fail_with_counts(self):
        on_time = self.receipt(0)
        for rows, metric in [
            ([on_time], "missing_receipt_rows"),
            ([on_time, self.receipt(1, "2026-12-19T00:01:00.001Z")], "late_receipt_rows"),
            ([on_time, self.receipt(1, "2026-12-18T23:59:59Z")], "early_receipt_rows"),
        ]:
            with self.subTest(metric=metric):
                result = self.compare(rows)
                self.assertEqual(result["reconciliation_status"], "failed")
                self.assertEqual(result[metric], 1)

    def test_duplicate_ledger_event_ids_fail_even_when_row_count_matches(self):
        event = self.event_ids[0]
        row = ("tenant", event, self.created, "2026-12-19T00:00:02+00:00", self.digest)
        self.write_rows(self.ledger, LEDGER_FIELDS, (row, row))
        with self.assertRaisesRegex(ValueError, "Duplicate event ID in ledger"):
            self.compare([self.receipt(0), self.receipt(1)])

    def run_cli(self, mode="verify", scope="smoke"):
        output = io.StringIO()
        with patch.dict("os.environ", {"TENANT_ID": "tenant", "LOAD_RUN_ID": "test"}, clear=True), \
                redirect_stdout(output):
            status = main([mode, "--scope", scope, "--evidence-dir", str(self.index.parent)])
        if mode == "verify":
            self.assertEqual(output.getvalue(), (self.index.parent / "evidence-summary.json").read_text())
        return status, json.loads(output.getvalue())

    def assert_artifact_hashes(self, summary, filenames):
        self.assertEqual(set(summary["artifacts"]), set(filenames))
        for filename, artifact in summary["artifacts"].items():
            contents = (self.index.parent / filename).read_bytes()
            self.assertEqual(artifact, {"bytes": len(contents), "sha256": hashlib.sha256(contents).hexdigest()})

    @staticmethod
    def sql_metrics(observed=1, pending=0, invalid=0, oldest=0, max_delay=2, expected=1):
        return sql_report("OUTBOX_SLO_JSON " + json.dumps({
            "passed": observed == expected and pending == invalid == 0 and oldest <= 60,
            "observed_writes": observed, "pending_writes": pending, "invalid_deliveries": invalid,
            "max_delivery_seconds": max_delay, "oldest_pending_seconds": oldest,
        }), expected)

    def write_smoke_ledger(self, path, ack):
        self.write_rows(path, LEDGER_FIELDS, [("tenant", "tx:bench-smoke-test-0", self.created, ack, self.digest)])

    def write_smoke_receipt(self, path, timestamp):
        event = "tx:bench-smoke-test-0"
        self.write_rows(path, RECEIPT_FIELDS, [("tenant", event, timestamp, self.digest, *receipt_key("tenant", event))])
        return 1

    def test_smoke_verifier_exports_digest_summary_and_allows_offline_comparison(self):
        created = self.created
        ack = "2026-12-19T00:00:02Z"

        def ledger_source(path, tenant, event_prefix, expected):
            self.assertEqual((tenant, event_prefix, expected), ("tenant", "tx:bench-smoke-test-", 1))
            self.write_smoke_ledger(path, ack)
            return self.sql_metrics()

        def table_source(path, tenant, event_prefix, expected):
            self.assertEqual((tenant, event_prefix, expected), ("tenant", "tx:bench-smoke-test-", 1))
            return self.write_smoke_receipt(path, created)

        with patch("verify_staging.collect_ledger", side_effect=ledger_source) as ledger, \
                patch("verify_staging.collect_receipts", side_effect=table_source) as table:
            verify_status, summary = self.run_cli()
            compare_status, comparison = self.run_cli("compare")
            self.assertEqual((ledger.call_count, table.call_count), (1, 1))
        self.assertEqual((verify_status, compare_status), (0, 0))
        self.assertEqual(summary["sql"]["status"], "passed")
        self.assertEqual(comparison["sql"]["status"], "not_run")
        self.assertEqual(summary["matched_rows"], 1)
        self.assertEqual(comparison["artifacts"], summary["artifacts"])
        self.assert_artifact_hashes(summary, ("ledger-outbox.csv", "durable-receipts.csv"))

    def test_failed_sql_still_counts_late_missing_and_orphan_receipts(self):
        def ledger_source(path, *_):
            self.write_rows(path, LEDGER_FIELDS, [
                ("tenant", self.event_ids[0], self.created, "", self.digest),
                ("tenant", self.event_ids[1], self.created, "2026-12-19T00:01:01Z", self.digest),
            ])
            return self.sql_metrics(observed=2, pending=1, invalid=1, max_delay=61, expected=3)

        def table_source(path, *_):
            orphan = "tx:bench-stamp-test-live-2"
            self.write_rows(path, RECEIPT_FIELDS, [
                self.receipt(0, "2026-12-19T00:01:00.001Z"),
                ("tenant", orphan, self.created, self.digest, *receipt_key("tenant", orphan)),
            ])
            return 2

        with patch.dict("verify_staging.WRITES_BY_SCOPE", {"formal": 3}), \
                patch("verify_staging.collect_ledger", side_effect=ledger_source), \
                patch("verify_staging.collect_receipts", side_effect=table_source) as table:
            status, summary = self.run_cli(scope="formal")
            table.assert_called_once()
            compare_status, comparison = self.run_cli("compare", scope="formal")
        self.assertEqual((status, compare_status, summary["status"]), (1, 1, "failed"))
        self.assertEqual(summary["sql"]["status"], "slo_failed")
        self.assertEqual(summary["sql"]["observed_writes"], 2)
        self.assertEqual(summary["sql"]["pending_writes"], 1)
        self.assertEqual(summary["sql"]["invalid_deliveries"], 1)
        self.assertEqual((summary["receipt_rows"], summary["matched_rows"]), (2, 1))
        for metric in ("missing_ledger_rows", "missing_receipt_rows", "ledger_without_receipt_rows",
                       "receipt_without_ledger_rows", "late_receipt_rows", "pending_ack_rows", "late_ack_rows"):
            self.assertEqual(summary[metric], 1, metric)
            self.assertEqual(comparison[metric], 1, metric)
        self.assert_artifact_hashes(summary, ("ledger-outbox.csv", "durable-receipts.csv"))

    def test_on_time_receipt_does_not_override_sql_backlog_failure(self):
        def ledger_source(path, *_):
            self.write_smoke_ledger(path, "2026-12-19T00:00:02Z")
            return self.sql_metrics(oldest=61)

        with patch("verify_staging.collect_ledger", side_effect=ledger_source), \
                patch("verify_staging.collect_receipts", side_effect=lambda path, *_: self.write_smoke_receipt(
                    path, "2026-12-19T00:00:01Z")):
            status, summary = self.run_cli()
        self.assertEqual((status, summary["status"], summary["reconciliation_status"]), (1, "failed", "passed"))
        self.assertEqual(summary["sql"]["oldest_pending_seconds"], 61)

    def test_sql_query_error_skips_receipts_and_hashes_available_export(self):
        def failed_ledger_source(path, *_):
            self.write_rows(path, LEDGER_FIELDS, [])
            raise ValueError("PostgreSQL Outbox query/export failed (psql exit 3)")

        with patch("verify_staging.collect_ledger", side_effect=failed_ledger_source), \
                patch("verify_staging.collect_receipts") as table:
            status, summary = self.run_cli()
            table.assert_not_called()
        self.assertEqual((status, summary["status"], summary["sql"]["status"]), (1, "failed", "error"))
        self.assertEqual(summary["receipt_export_status"], "not_run")
        self.assert_artifact_hashes(summary, ("ledger-outbox.csv",))

    def test_incomplete_receipt_export_retains_sql_and_partial_hash_without_missing_counts(self):
        def ledger_source(path, *_):
            self.write_smoke_ledger(path, "")
            return self.sql_metrics(pending=1, max_delay=-1)

        def table_source(path, *_):
            self.write_rows(path, RECEIPT_FIELDS, [])
            raise ValueError("Receipt export exceeded 40 minutes")

        with patch("verify_staging.collect_ledger", side_effect=ledger_source), \
                patch("verify_staging.collect_receipts", side_effect=table_source):
            status, summary = self.run_cli()
        self.assertEqual((status, summary["receipt_export_status"], summary["reconciliation_status"]),
                         (1, "error", "not_run"))
        self.assertEqual(summary["sql"]["pending_writes"], 1)
        self.assertNotIn("missing_receipt_rows", summary)
        self.assert_artifact_hashes(summary, ("ledger-outbox.csv", "durable-receipts.csv"))

    def test_malformed_or_contradictory_sql_reports_are_execution_errors(self):
        with self.assertRaisesRegex(ValueError, "exactly one"):
            sql_report("", 1)
        with self.assertRaisesRegex(ValueError, "Invalid PostgreSQL"):
            sql_report('OUTBOX_SLO_JSON {"passed":true,"observed_writes":1,"pending_writes":1,'
                       '"invalid_deliveries":0,"max_delivery_seconds":-1,"oldest_pending_seconds":0}', 1)

    def test_required_mount_cannot_fall_back_to_ephemeral_storage(self):
        mount = self.index.parent.resolve()
        settings = {"TENANT_ID": "tenant", "LOAD_RUN_ID": "test"}
        for overrides, args, diagnostic in (
            ({}, [], "explicitly select a local evidence directory"),
            ({"EVIDENCE_DIR": ""}, [], "explicitly select a local evidence directory"),
            ({EVIDENCE_MOUNT_ENV: str(mount)}, [], "must identify a mounted filesystem"),
            ({EVIDENCE_MOUNT_ENV: ""}, [], "must identify a mounted filesystem"),
            ({EVIDENCE_MOUNT_ENV: str(mount), "EVIDENCE_DIR": str(mount)}, [],
             "Do not override the staging evidence mount"),
            ({EVIDENCE_MOUNT_ENV: str(mount)}, ["--evidence-dir", str(mount)],
             "Do not override the staging evidence mount"),
        ):
            with self.subTest(overrides=overrides, args=args), \
                    patch.dict("os.environ", {**settings, **overrides}, clear=True), \
                    patch("verify_staging.collect_ledger") as ledger, redirect_stderr(io.StringIO()) as errors:
                self.assertEqual(main(["verify", "--scope", "smoke", *args]), 1)
                self.assertIn(diagnostic, errors.getvalue())
                ledger.assert_not_called()

    def test_mounted_exports_use_fresh_directories_and_keep_sqlite_on_local_disk(self):
        root = self.index.parent.resolve() / "evidence-share"
        root.mkdir()
        settings = {"TENANT_ID": "tenant", "LOAD_RUN_ID": "test", EVIDENCE_MOUNT_ENV: str(root)}

        def ledger_source(path, *_):
            self.write_smoke_ledger(path, self.created)
            return self.sql_metrics(max_delay=0)

        directories = []
        with patch.dict("os.environ", settings, clear=True), patch.object(Path, "is_mount", lambda path: path == root), \
                patch("verify_staging.collect_ledger", side_effect=ledger_source), \
                patch("verify_staging.collect_receipts", side_effect=lambda path, *_: self.write_smoke_receipt(
                    path, self.created)), patch("verify_staging.reconcile", wraps=reconcile) as repeated:
            for _ in range(2):
                with redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(main(["verify", "--scope", "smoke"]), 0)
                report = json.loads(output.getvalue())
                directory = root / report["evidence_directory"]
                directories.append(directory)
                self.assertTrue(directory.name.startswith("smoke-test-"))
                self.assertEqual(json.loads((directory / "evidence-summary.json").read_text()), report)
                self.assertEqual({path.name for path in directory.iterdir()},
                                 {"ledger-outbox.csv", "durable-receipts.csv", "evidence-summary.json"})
                index = repeated.call_args.args[2]
                self.assertFalse(index.is_relative_to(root))
                self.assertFalse(index.parent.exists())
        self.assertNotEqual(*directories)

    def test_failed_mounted_summary_publish_does_not_report_a_pass(self):
        root = self.index.parent.resolve()
        settings = {"TENANT_ID": "tenant", "LOAD_RUN_ID": "test", EVIDENCE_MOUNT_ENV: str(root)}

        def ledger_source(path, *_):
            self.write_smoke_ledger(path, self.created)
            return self.sql_metrics(max_delay=0)

        with patch.dict("os.environ", settings, clear=True), patch.object(Path, "is_mount", lambda path: path == root), \
                patch("verify_staging.collect_ledger", side_effect=ledger_source), \
                patch("verify_staging.collect_receipts", side_effect=lambda path, *_: self.write_smoke_receipt(
                    path, self.created)), patch.object(Path, "rename", side_effect=OSError("publish failed")), \
                redirect_stdout(io.StringIO()) as output, redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(main(["verify", "--scope", "smoke"]), 1)
        self.assertEqual(output.getvalue(), "")
        self.assertIn("publish failed", errors.getvalue())
        directory, = root.glob("smoke-test-*")
        self.assertTrue((directory / "ledger-outbox.csv").is_file())
        self.assertTrue((directory / "durable-receipts.csv").is_file())
        self.assertFalse((directory / "evidence-summary.json").exists())

    def formal_bundle(self):
        directory = self.index.parent
        ledger, receipt = directory / "ledger-outbox.csv", directory / "durable-receipts.csv"
        self.ledger.rename(ledger)
        self.write_rows(receipt, RECEIPT_FIELDS, [self.receipt(1), self.receipt(0)])
        gate = json.loads(Path(__file__).with_name("formal_load.json").read_text())
        gate.update(write_rate_per_second=1, duration_seconds=2)
        load = {
            "tenant_id": "tenant", "run_id": "test", "fixture_id": "fixture", "schema": 2, "stage": "formal",
            "status": "passed", "fixture_mode": "external", "k6_exit_code": 0, "write_rate_per_second": 1,
            "duration_seconds": 2, "expected_commits": 2, "observed_commits": 2, "dropped_iterations": 0,
            "workload_complete": True, "k6_test_duration_ms": 2010, "unexpected_error_rate": 0,
            "operations": {
                op: {"samples": 1, "errors": 0, "error_rate": 0, "p95_ms": limits["p(95)"], "p99_ms": limits["p(99)"]}
                for op, limits in gate["latency_ms"].items()
            },
            "thresholds": {
                "loyalty_committed_writes": {"count==2": True}, "dropped_iterations": {"count==0": True},
                "loyalty_unexpected_error_rate": {"rate<0.0005": True},
                **{f"loyalty_{op}_duration_ms": {f"{stat}<={limit}": True for stat, limit in limits.items()}
                   for op, limits in gate["latency_ms"].items()},
            },
        }
        observed = reconcile(ledger, receipt, self.index, "tenant", "test", expected=2)
        outbox = {"tenant_id": "tenant", "run_id": "test", "schema": 2, "scope": "formal", "stage": "verify",
                  "status": "passed", "expected_rows": 2, "receipt_export_status": "complete", "errors": {},
                  "evidence_directory": "formal-test-a1b2c3d4",
                  "sql": self.sql_metrics(observed=2, expected=2),
                  "artifacts": {path.name: artifact(path) for path in (ledger, receipt)}, **observed}
        (directory / "formal-load.json").write_text(json.dumps(load))
        self.write_verifier_output(outbox)
        return gate, load, outbox

    def write_verifier_output(self, record):
        for name in ("evidence-summary.json", "verify-output.json"):
            (self.index.parent / name).write_text(json.dumps(record))

    def test_formal_bundle_rejects_unmatched_identity_and_failed_report(self):
        gate, load, outbox = self.formal_bundle()
        directory = self.index.parent
        self.assertEqual(verify_bundle(directory, "tenant", "test", "fixture", gate)["matched_rows"], 2)
        for changes in ({"tenant_id": "other"}, {"run_id": "other"}, {"fixture_id": "other"},
                        {"k6_exit_code": 1}, {"dropped_iterations": 1}):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "Formal load evidence"):
                (directory / "formal-load.json").write_text(json.dumps({**load, **changes}))
                verify_bundle(directory, "tenant", "test", "fixture", gate)
        (directory / "formal-load.json").write_text(json.dumps(load))
        for changes, reason in (({"stage": "compare"}, "Original Outbox verification"),
                                ({"sql": {**outbox["sql"], "oldest_pending_seconds": 61}}, "oldest_pending_seconds")):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, reason):
                self.write_verifier_output({**outbox, **changes})
                verify_bundle(directory, "tenant", "test", "fixture", gate)

    def test_formal_bundle_revalidates_metrics_and_receipts_not_just_status_or_hash(self):
        gate, load, outbox = self.formal_bundle()
        directory = self.index.parent
        load_path = directory / "formal-load.json"
        earn = load["operations"]["earn"]
        load_path.write_text(json.dumps({**load, "operations": {**load["operations"], "earn": {**earn, "p99_ms": 151}}}))
        with self.assertRaisesRegex(ValueError, "p99_ms"):
            verify_bundle(directory, "tenant", "test", "fixture", gate)
        load_path.write_text(json.dumps(load))
        receipt = directory / "durable-receipts.csv"
        self.write_rows(receipt, RECEIPT_FIELDS, [self.receipt(1, "2026-12-19T00:01:00.001Z"), self.receipt(0)])
        with self.assertRaisesRegex(ValueError, "Retained Outbox exports"):
            verify_bundle(directory, "tenant", "test", "fixture", gate)
        outbox["artifacts"][receipt.name] = artifact(receipt)
        self.write_verifier_output(outbox)
        with self.assertRaisesRegex(ValueError, "Independent Outbox reconciliation failed"):
            verify_bundle(directory, "tenant", "test", "fixture", gate)

    def test_formal_bundle_requires_summary_from_the_matching_mount_run(self):
        gate, _, outbox = self.formal_bundle()
        directory = self.index.parent
        (directory / "verify-output.json").write_text(json.dumps({
            **outbox, "evidence_directory": "formal-test-otherjob",
        }))
        with self.assertRaisesRegex(ValueError, "differs from the verifier execution output"):
            verify_bundle(directory, "tenant", "test", "fixture", gate)
        self.write_verifier_output({**outbox, "evidence_directory": "formal-other-2"})
        with self.assertRaisesRegex(ValueError, "lacks the mounted evidence directory"):
            verify_bundle(directory, "tenant", "test", "fixture", gate)


class ReleaseExecutionEvidenceTest(unittest.TestCase):
    subscription = "00000000-1111-2222-3333-444444444444"
    image = f"crstgloyalty.azurecr.io/loyalty-verify@sha256:{'a' * 64}"

    def execution(self, container, start, end):
        name = f"loyalty-{container}-execution"
        job = f"loyalty-{container}"
        env = {"TENANT_ID": "tenant", "LOAD_RUN_ID": "test"}
        if container == "load":
            env["LOAD_FIXTURE_ID"] = "fixture"
        return {
            "name": name,
            "id": (f"/subscriptions/{self.subscription}/resourceGroups/{STAGING_GROUP}"
                   f"/providers/Microsoft.App/jobs/{job}/executions/{name}"),
            "properties": {
                "status": "Succeeded", "startTime": start, "endTime": end,
                "template": {
                    "containers": [{"name": container, "image": self.image,
                                    "args": ["formal" if container == "load" else "verify"],
                                    "env": [{"name": key, "value": value, "secretRef": None}
                                            for key, value in env.items()]}],
                    "initContainers": None,
                },
            },
        }

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.load = self.execution("load", "2026-12-19T00:00:00Z", "2026-12-19T00:15:30Z")
        self.verify = self.execution("verify", "2026-12-19T00:16:00+00:00", "2026-12-19T00:19:50+00:00")

    def check_pair(self, load, verify):
        for filename, record in (("load-execution", load), ("verify-execution", verify)):
            (self.directory / f"{filename}.json").write_text(json.dumps(record))
        return verify_execution_pair(self.directory, self.subscription, self.image, "tenant", "test", "fixture")

    def test_accepts_successful_ordered_executions_of_the_scanned_image(self):
        self.assertEqual(self.check_pair(self.load, self.verify), {
            "load_execution_id": self.load["id"], "verify_execution_id": self.verify["id"],
        })

    def test_refuses_stale_retargeted_failed_or_out_of_order_job(self):
        properties = self.verify["properties"]
        template = properties["template"]
        container = template["containers"][0]
        for changes, reason in (
            ({"status": "Failed"}, "loyalty-verify execution"),
            ({"endTime": "2026-12-19T00:19:50"}, "timestamp with a timezone"),
            ({"startTime": "2026-12-19T00:15:00Z"}, "before the formal load"),
            ({"template": {**template, "containers": [{**container, "image": self.image[:-1] + "b"}]}},
             "execution container"),
            ({"template": {**template, "containers": [{**container, "args": ["verify-smoke"]}]}},
             "execution container"),
            ({"template": {**template, "containers": [{**container, "command": ["/bin/sh"]}]}},
             "unexpected execution entrypoint"),
            ({"template": {**template, "containers": [{**container, "env": [*container["env"],
                {"name": "LOAD_RUN_ID", "value": "other"}]}]}}, "expected LOAD_RUN_ID"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, reason):
                self.check_pair(self.load, {**self.verify, "properties": {**properties, **changes}})
        with self.assertRaisesRegex(ValueError, "approved staging job"):
            self.check_pair(self.load, {**self.verify, "id": self.verify["id"].replace(STAGING_GROUP, "rg-other")})
        self.load["properties"]["template"]["containers"][0]["env"][-1]["value"] = "other"
        with self.assertRaisesRegex(ValueError, "expected LOAD_FIXTURE_ID"):
            self.check_pair(self.load, self.verify)


if __name__ == "__main__":
    unittest.main()
