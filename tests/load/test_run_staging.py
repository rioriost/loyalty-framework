import base64
import hashlib
import io
import json
import time
import unittest
from contextlib import redirect_stdout
from subprocess import PIPE, CompletedProcess
from unittest.mock import patch

from run_staging import bearer, canonical_json, replay_check, replay_manifest, run_http

HOST = "loyalty-api.internal.test-env.japaneast.azurecontainerapps.io"


def jwt(now, *, lifetime=1800, roles=("loyalty.read", "loyalty.write")):
    parts = [{"alg": "HS256"}, {"sub": "synthetic-runner", "tenant_id": "tenant", "iat": now,
                               "exp": now + lifetime, "roles": roles}]
    return ".".join(base64.urlsafe_b64encode(canonical_json(part)).decode().rstrip("=") for part in parts) + ".mock"


def k6_summary(*, dropped=0, balance_errors=1, earn_p99=150, samples=135000):
    # v2.4.0 legacy handleSummary fields, including observed zero-count threshold counters.
    def metric(kind, values, thresholds, contains="default"):
        return {"type": kind, "contains": contains, "values": values,
                "thresholds": {expression: {"ok": ok} for expression, ok in thresholds.items()}}

    rate = balance_errors / (3 * samples)
    summary = {"run_id": "test", "fixture_id": "fixture", "fixture_mode": "external",
               "write_rate_per_second": 300, "duration_seconds": 900, "k6_test_duration_ms": 901234.56,
               "checks": [], "metrics": {
                   "loyalty_committed_writes": metric("counter", {"count": 2 * samples}, {"count==270000": samples == 135000}),
                   "dropped_iterations": metric("counter", {"count": dropped}, {"count==0": dropped == 0}),
                   "loyalty_unexpected_error_rate": metric(
                       "rate", {"rate": rate, "passes": balance_errors, "fails": 3 * samples - balance_errors},
                       {"rate<0.0005": rate < 0.0005}),
               }}
    for operation, label, p95, p99, limit99, errors in (
        ("earn", "formal earn committed", 80, earn_p99, 150, 0),
        ("redeem", "formal redeem committed", 120, 220, 220, 0),
        ("balance", "balance loaded from real API", 25, 50, 50, balance_errors),
    ):
        summary["metrics"][f"loyalty_{operation}_duration_ms"] = metric(
            "trend", {"p(95)": p95, "p(99)": p99, "count": samples},
            {f"p(95)<={p95}": True, f"p(99)<={limit99}": p99 <= limit99}, "time")
        summary["checks"].append({"name": label, "passes": samples - errors, "fails": errors})
    return summary


class RunnerTest(unittest.TestCase):
    def setUp(self):
        self.token = jwt(int(time.time()))
        self.env = {"TENANT_ID": "tenant", "LOAD_RUN_ID": "test", "LEDGER_BASE_URL": f"https://{HOST}",
                    "LEDGER_BEARER_TOKEN": self.token}

    def test_rejects_bad_token_scope_short_expiry_and_public_origin_before_connecting(self):
        now = int(time.time())
        for env in (
            {**self.env, "LEDGER_BASE_URL": "https://loyalty-api.example.com"},
            {**self.env, "LEDGER_BASE_URL": f"https://user@{HOST}"},
            {**self.env, "LEDGER_BASE_URL": f"http://{HOST}"},
            {**self.env, "LEDGER_BEARER_TOKEN": jwt(now, lifetime=1200), "LOAD_FIXTURE_ID": "fixture"},
            {**self.env, "LEDGER_BEARER_TOKEN": jwt(now, roles=("loyalty.read", "loyalty.adjust"))},
            {**self.env, "PG_VERIFY_DSN": "dummy-read-only-credential"},
        ):
            with self.subTest(keys=env.keys()), patch("run_staging.subprocess.run") as child:
                with self.assertRaises(ValueError) as error:
                    run_http("formal", env)
                self.assertNotIn(env["LEDGER_BEARER_TOKEN"], str(error.exception))
                child.assert_not_called()
        with self.assertRaises(ValueError):
            bearer({"jwt": jwt(now, lifetime=1801)}, "jwt", "tenant", {"loyalty.read", "loyalty.write"}, 30)

    def test_formal_child_has_fixed_external_gate_and_no_inherited_k6_overrides_or_bearer_argv(self):
        env = {**self.env, "LOAD_FIXTURE_ID": "fixture", "LOAD_WRITE_RATE": "1", "LOAD_DURATION_SECONDS": "2",
               "K6_NO_THRESHOLDS": "1", "K6_HTTP_DEBUG": "full", "HTTPS_PROXY": "http://example.com"}
        output = io.StringIO()
        with redirect_stdout(output), patch("run_staging.subprocess.run", return_value=CompletedProcess([], 99)) as child:
            self.assertEqual(run_http("formal", env), 99)
        argv, child_env = child.call_args.args[0], child.call_args.kwargs["env"]
        self.assertNotIn(self.token, " ".join(argv) + output.getvalue())
        self.assertEqual(child_env["LEDGER_BEARER_TOKEN"], self.token)
        self.assertEqual(child_env["LOAD_EXTERNAL_FIXTURE"], "1")
        self.assertEqual(child_env["LOAD_FORMAL_EVIDENCE"], "1")
        self.assertEqual(child_env["LOAD_FIXTURE_ID"], "fixture")
        self.assertFalse({"LOAD_WRITE_RATE", "LOAD_DURATION_SECONDS", "K6_NO_THRESHOLDS", "K6_HTTP_DEBUG",
                          "HTTPS_PROXY"} & child_env.keys())
        self.assertIn("--new-machine-readable-summary=false", argv)
        self.assertIn("--summary-trend-stats=count,p(95),p(99)", argv)
        self.assertIn("--no-usage-report", argv)
        self.assertEqual(child.call_args.kwargs["stdout"], PIPE)
        self.assertEqual(json.loads(output.getvalue())["status"], "failed")

    def formal_result(self, summary, *, code=0, copies=1):
        # A native execution preamble is not part of the summary protocol.
        stdout = b"execution: local\n"
        if summary is not None:
            stdout += (b"LOYALTY_FORMAL_K6_SUMMARY " + canonical_json(summary) + b"\n") * copies
        env = {**self.env, "LOAD_FIXTURE_ID": "fixture"}
        result = CompletedProcess([], code, stdout)
        with patch("run_staging.subprocess.run", return_value=result), redirect_stdout(io.StringIO()) as output:
            status = run_http("formal", env)
        self.assertNotIn(self.token, output.getvalue())
        return status, json.loads(output.getvalue())

    def test_formal_evidence_keeps_measured_values_and_native_thresholds_at_boundary(self):
        code, evidence = self.formal_result(k6_summary())
        self.assertEqual((code, evidence["status"]), (0, "passed"))
        self.assertEqual((evidence["schema"], evidence["tenant_id"]), (2, self.env["TENANT_ID"]))
        self.assertEqual((evidence["run_id"], evidence["fixture_id"]), ("test", "fixture"))
        self.assertEqual((evidence["write_rate_per_second"], evidence["duration_seconds"]), (300, 900))
        self.assertEqual((evidence["expected_commits"], evidence["observed_commits"], evidence["dropped_iterations"]),
                         (270000, 270000, 0))
        self.assertEqual(evidence["unexpected_error_rate"], 1 / 405000)
        self.assertEqual(evidence["operations"]["balance"],
                         {"samples": 135000, "p95_ms": 25, "p99_ms": 50, "errors": 1, "error_rate": 1 / 135000})
        self.assertEqual(evidence["thresholds"]["loyalty_redeem_duration_ms"], {"p(95)<=120": True, "p(99)<=220": True})

    def test_formal_cannot_pass_without_complete_samples_even_with_native_success(self):
        for summary, workload_complete in (
            (k6_summary(earn_p99=151), True),
            (k6_summary(balance_errors=203), True),
            (k6_summary(dropped=1, samples=134999), False),
            ({**k6_summary(), "k6_test_duration_ms": 899999}, False),
        ):
            with self.subTest(summary=summary):
                code, evidence = self.formal_result(summary)
                self.assertEqual((code, evidence["status"], evidence["workload_complete"]),
                                 (1, "failed", workload_complete))
        code, evidence = self.formal_result(k6_summary(earn_p99=151), code=99)
        self.assertEqual((code, evidence["status"], evidence["k6_exit_code"]), (99, "failed", 99))
        self.assertFalse(evidence["thresholds"]["loyalty_earn_duration_ms"]["p(99)<=150"])
        self.assertEqual(self.formal_result(k6_summary(), code=-9)[0], 1)

    def test_formal_rejects_missing_untrusted_and_inconsistent_k6_summaries(self):
        def metric_change(name, values):
            summary = k6_summary()
            summary["metrics"][name].update(values)
            return summary

        earn = "loyalty_earn_duration_ms"
        for summary, copies in (
            (None, 1),
            (k6_summary(), 2),
            ({**k6_summary(), "fixture_mode": "local"}, 1),
            ({**k6_summary(), "fixture_id": "other"}, 1),
            ({**k6_summary(), "run_id": "other"}, 1),
            (metric_change(earn, {"values": {"p(95)": 0, "p(99)": 0, "count": 0}}), 1),
            (metric_change(earn, {"values": {"p(95)": 10, "count": 135000}}), 1),
            (metric_change(earn, {"values": {"p(95)": 10, "p(99)": float("nan"), "count": 135000}}), 1),
            (metric_change(earn, {"thresholds": {"p(95)<=80": {"ok": True}, "p(99)<=151": {"ok": True}}}), 1),
            (metric_change(earn, {"values": {"p(95)": 80, "p(99)": 151, "count": 135000}}), 1),
            (metric_change("loyalty_unexpected_error_rate", {"values": {"rate": 0, "passes": 0, "fails": 0}}), 1),
        ):
            with self.subTest(summary=summary, copies=copies):
                code, evidence = self.formal_result(summary, copies=copies)
                self.assertEqual((code, evidence["status"]), (1, "failed"))
                self.assertIn("summary_error", evidence)
                self.assertNotIn("observed_commits", evidence)

    def test_hot_does_not_capture_or_require_formal_evidence(self):
        env = {**self.env, "LOAD_FORMAL_EVIDENCE": "1", "LOAD_FIXTURE_ID": "fixture"}
        with patch("run_staging.subprocess.run", return_value=CompletedProcess([], 0)) as child, \
                redirect_stdout(io.StringIO()) as output:
            self.assertEqual(run_http("hot", env), 0)
        self.assertTrue(child.call_args.args[0][-1].endswith("k6_hot_wallet_20x.js"))
        self.assertNotIn("stdout", child.call_args.kwargs)
        self.assertNotIn("LOAD_FORMAL_EVIDENCE", child.call_args.kwargs["env"])
        self.assertEqual(json.loads(output.getvalue()), {"stage": "hot", "run_id": "test", "k6_exit_code": 0})

    def test_smoke_requires_negative_role_checks_before_any_earn(self):
        bff = HOST.replace("loyalty-api", "loyalty-web")
        receiver = HOST.replace("loyalty-api", "loyalty-receiver")
        env = {**self.env, "BFF_BASE_URL": f"https://{bff}", "RECEIVER_BASE_URL": f"https://{receiver}"}
        replies = [(200, {"X-BFF-Engine": "rust-api-proxy"}, b""),
                   (200, {}, b'{"backend":"postgresql"}'), (200, {}, b""), (401, {}, b""),
                   (401, {}, b""), (403, {}, b""), (400, {}, b"")]
        with patch("run_staging.request", side_effect=replies) as request:
            with self.assertRaisesRegex(ValueError, "cannot adjust"):
                run_http("smoke", env)
            self.assertNotIn("/v1/earns", [call.args[2] for call in request.call_args_list])
            self.assertTrue(all(call.kwargs.get("token") is None for call in request.call_args_list
                                if call.args[0] == receiver))

    def test_replay_preserves_idempotency_keys_and_checks_wallet_after_an_existing_prefix(self):
        manifest = replay_manifest("tenant", "test", int(time.time()) + 3600)
        digest = hashlib.sha256(canonical_json(manifest)).hexdigest()
        wallet = manifest["wallet_id"]
        stored = {manifest["commands"][0]["idempotency_key"]: manifest["commands"][0]["body"]}
        expected = [("/v1/earns", 100), ("/v1/redemptions", 60), ("/v1/returns", 75)]

        def api(_host, method, path, *, token=None, key=None, body=None):
            self.assertEqual(token, self.token)
            if method == "GET":
                self.assertEqual(path, f"/v1/wallets/{wallet}")
                result = {"wallet": {"wallet_id": wallet, "wallet_seq": len(stored),
                                     "available_balance": expected[len(stored) - 1][1], "tenant_id": "tenant"},
                          "recent_transactions": [{"tx_id": tx_id} for tx_id in stored]}
            else:
                already_stored = key in stored
                self.assertEqual(key, body["tx_id"])
                self.assertEqual(path, next(command["path"] for command in manifest["commands"]
                                            if command["idempotency_key"] == key))
                self.assertEqual(stored.setdefault(key, body), body)
                result = {"wallet_id": wallet, "wallet_seq": len(stored),
                          "available_balance": expected[len(stored) - 1][1],
                          "idempotent_replay": already_stored}
            return 200, {}, canonical_json(result)

        with patch("run_staging.request", side_effect=api), redirect_stdout(io.StringIO()) as output:
            replay_check(HOST, self.token, manifest, digest)
            replay_check(HOST, self.token, manifest, digest)
        first, second = map(json.loads, output.getvalue().splitlines())
        self.assertEqual((first["new_writes"], first["previously_committed"], first["idempotent_retries"]), (2, 1, 3))
        self.assertEqual((second["new_writes"], second["previously_committed"]), (0, 3))
        self.assertEqual(second["manifest_sha256"], digest)


if __name__ == "__main__":
    unittest.main()
