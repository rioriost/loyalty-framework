from contextlib import redirect_stdout
import csv
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from run_local_pitr import historical_commands
from run_staging import canonical_json, replay_manifest
from verify_recovery_evidence import main, verify_bundle
from verify_staging import RECEIPT_FIELDS, receipt_key


SHA = "a" * 40
TENANT = "recovery-tenant"
RUN = "case1"
WALLET = f"bench-replay-{RUN}"
SCOPE = "/subscriptions/11111111-2222-4333-8444-555555555555/resourceGroups/staging/providers/Microsoft.HorizonDb"
SOURCE = f"{SCOPE}/clusters/source"
RESTORED = f"{SCOPE}/clusters/restored"
BASE = datetime(2026, 9, 1, tzinfo=timezone.utc)


def stamp(offset):
    return (BASE + timedelta(seconds=offset)).isoformat()


def write(path, value):
    data = canonical_json(value) + b"\n"
    path.write_bytes(data)
    return sha256(data).hexdigest()


def ledger_snapshot(commands, captured_at, ack_at):
    count = len(commands)
    balance = 100 if count == 1 else 75
    earn = commands[0]
    lot_id = earn["lot_id"]
    ledger = {table: [] for table in ("ledger_tx", "lot_entry", "idempotency_index",
                                     "command_result", "tx_lookup", "outbox")}
    ledger["wallet"] = [{"wallet_id": WALLET, "wallet_seq": count, "available_balance": balance,
                         "pending_balance": 0, "review_debt_total": 0}]
    ledger["point_lot"] = [{"lot_id": lot_id, "source_tx_id": earn["tx_id"], "initial_points": 100,
                             "remaining_points": balance, "earned_epoch": earn["tx_time"],
                             "expires_epoch": earn["expires_at"], "expired_points": 0, "clawed_back_points": 0}]
    delivery = []
    for seq, cmd in enumerate(commands, start=1):
        kind, points, reason = (
            ("EARN", 100, "EARN"), ("REDEEM", -40, "REDEEM_FEFO"), ("PARTIAL_RETURN", 15, "RETURN_RESTORE")
        )[seq - 1]
        tx = cmd["tx_id"]
        lookup = {"tx_id": tx, "wallet_id": WALLET, "tx_kind": kind, "net_points": points}
        deltas = [{"lot_id": lot_id, "delta": points, "reason": reason}]
        ledger["ledger_tx"].append({**lookup, "wallet_seq": seq, "tx_epoch": cmd["tx_time"],
                                    "ref_tx_id": cmd["ref_tx_id"], "deltas": deltas,
                                    "idempotency_key": cmd["idempotency_key"]})
        ledger["tx_lookup"].append(lookup)
        ledger["lot_entry"].append({"tx_id": tx, "lot_id": lot_id, "delta_points": points, "reason": reason,
                                    "returnable_remaining": 25 if seq == 2 else 0})
        receipt = {"tx_id": tx, "idempotency_key": cmd["idempotency_key"], "status_code": 200}
        ledger["command_result"].append({**receipt, "response_json": {"status": "OK"}})
        ledger["idempotency_index"].append({**receipt, "request_payload": {
            "wallet_id": WALLET, "command": {k: v for k, v in cmd.items() if k not in ("step", "tx_time")},
        }})
        event = {"event_id": f"tx:{tx}", "tenant_id": TENANT, "wallet_id": WALLET, "wallet_seq": seq,
                 "event_type": kind, "payload": {"tx_id": tx, "wallet_id": WALLET, "wallet_seq": seq,
                                                 "net_points": points, "deltas": deltas}}
        ledger["outbox"].append(event)
        delivery.append({"event_id": event["event_id"], "published_at": ack_at,
                         "payload_sha256": sha256(canonical_json(event)).hexdigest()})
    return {"schema": 1, "tenant_id": TENANT, "wallet_id": WALLET, "captured_at": captured_at,
            "ledger": ledger, "outbox_delivery": delivery}


class VerifyRecoveryEvidenceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        expires = int(BASE.timestamp()) + 285
        self.commands = historical_commands(replay_manifest(TENANT, RUN, expires), expires)
        for cmd, epoch in zip(self.commands, (1, 270, 275), strict=True):
            cmd["tx_time"] = int(BASE.timestamp()) + epoch
            cmd["campaign_id"] = None
        self.journal = {
            "schema": 2, "tenant_id": TENANT, "wallet_id": WALLET,
            "entries": [{"wallet_seq": seq, "accepted_at": stamp(at), "command": cmd}
                        for seq, (at, cmd) in enumerate(zip((2, 271, 276), self.commands, strict=True), start=1)],
        }
        self.digest = write(self.directory / "historical-journal.json", self.journal)
        self.drill = {"schema": 1, "source_sha": SHA, "tenant_id": TENANT, "run_id": RUN,
                      "environment": "azure-horizondb-staging", "source_cluster_id": SOURCE,
                      "restored_cluster_id": RESTORED, "fault_at": stamp(300), "restore_point_at": stamp(5),
                      "restore_started_at": stamp(310), "restore_completed_at": stamp(400),
                      "service_ready_at": stamp(450)}
        write(self.directory / "drill.json", self.drill)
        self.source = ledger_snapshot(self.commands, stamp(305), stamp(280))
        self.target = ledger_snapshot(self.commands[:1], stamp(405), None)
        self.recovered = ledger_snapshot(self.commands, stamp(420), stamp(415))
        for name, value in (("source", self.source), ("restore-target", self.target), ("recovered", self.recovered)):
            write(self.directory / f"{name}.json", value)
        self.rows = []
        for delivery in self.source["outbox_delivery"]:
            partition, row = receipt_key(TENANT, delivery["event_id"])
            self.rows.append({"tenant_id": TENANT, "event_id": delivery["event_id"],
                              "payload_sha256": delivery["payload_sha256"], "partition_key": partition,
                              "row_key": row, "received_at": stamp(279)})
        self.receipts("before", self.rows)
        self.receipts("after", self.rows)

    def receipts(self, suffix, rows):
        with (self.directory / f"receipts-{suffix}.csv").open("w", newline="", encoding="utf-8") as stream:
            writer = csv.DictWriter(stream, fieldnames=RECEIPT_FIELDS)
            writer.writeheader()
            writer.writerows(rows)

    def verify(self, rpo=24, rto=150, digest=None, **options):
        return verify_bundle(self.directory, SHA, TENANT, RUN, SOURCE, RESTORED,
                             digest or self.digest, rpo, rto, **options)

    def omit_readiness(self):
        del self.drill["service_ready_at"]
        write(self.directory / "drill.json", self.drill)

    def keep_pre_replay_evidence(self):
        self.omit_readiness()
        for name in ("recovered.json", "receipts-after.csv"):
            (self.directory / name).unlink()

    def assert_intermediate_verdict(self, report, status):
        self.assertEqual(report["status"], status)
        self.assertNotIn("rpo_seconds", report)
        self.assertNotIn("rto_seconds", report)

    def test_accepts_historical_recovery_at_the_approved_limits(self):
        self.receipts("after", reversed(self.rows))
        report = self.verify()
        self.assertEqual(report["status"], "passed")
        self.assertEqual((report["rpo_seconds"], report["rto_seconds"], report["restore_gap_seconds"]), (24, 150, 295))
        self.assertEqual((report["recovered_commits"], report["missing_commits"], report["matched_receipts"]), (3, 0, 3))
        for budgets in ((23, 150), (24, 149)):
            with self.subTest(budgets=budgets), self.assertRaisesRegex(ValueError, "exceeded approved budgets"):
                self.verify(*budgets)

    def test_pre_replay_accepts_only_pre_replay_evidence(self):
        self.keep_pre_replay_evidence()
        self.assert_intermediate_verdict(self.verify(phase="pre-replay"), "pre_replay_verified")

    def test_pre_replay_rejects_a_prefix_that_differs_from_the_frozen_source(self):
        self.keep_pre_replay_evidence()
        self.target["ledger"]["command_result"][0]["response_json"] = {"status": "changed"}
        write(self.directory / "restore-target.json", self.target)
        with self.assertRaisesRegex(ValueError, "frozen source prefix"):
            self.verify(phase="pre-replay")

    def test_pre_restart_accepts_replayed_evidence_without_readiness(self):
        self.omit_readiness()
        self.assert_intermediate_verdict(self.verify(phase="pre-restart"), "pre_restart_verified")

    def test_pre_restart_rejects_changed_durable_receipts(self):
        self.omit_readiness()
        self.receipts("after", [{**self.rows[0], "received_at": stamp(278)}, *self.rows[1:]])
        with self.assertRaisesRegex(ValueError, "receipts changed"):
            self.verify(phase="pre-restart")

    def test_intermediate_phases_enforce_the_observed_budget_lower_bounds(self):
        self.omit_readiness()
        for phase, status, elapsed in (("pre-replay", "pre_replay_verified", 105),
                                       ("pre-restart", "pre_restart_verified", 120)):
            with self.subTest(phase=phase, rpo=24, rto=elapsed):
                self.assert_intermediate_verdict(self.verify(rpo=24, rto=elapsed, phase=phase), status)
            for rpo, rto in ((24, elapsed - 1), (23, elapsed)):
                with self.subTest(phase=phase, rpo=rpo, rto=rto), self.assertRaisesRegex(
                    ValueError, "already exceeded approved budgets"
                ):
                    self.verify(rpo=rpo, rto=rto, phase=phase)

    def test_complete_is_default_and_rejects_missing_readiness(self):
        self.omit_readiness()
        with self.assertRaisesRegex(ValueError, "service_ready_at"):
            self.verify()

    def test_cli_accepts_explicit_pre_replay_phase(self):
        self.keep_pre_replay_evidence()
        args = ["--evidence-dir", str(self.directory), "--tenant-id", TENANT, "--run-id", RUN,
                "--source-cluster-id", SOURCE, "--restored-cluster-id", RESTORED,
                "--journal-sha256", self.digest, "--max-rpo-seconds", "24", "--max-rto-seconds", "150",
                "--phase", "pre-replay"]
        output = io.StringIO()
        with patch("scripts.verify_release_source.clean_revision", return_value=SHA), redirect_stdout(output):
            self.assertEqual(main(args), 0)
        self.assert_intermediate_verdict(json.loads(output.getvalue()), "pre_replay_verified")

    def test_rejects_missing_suffix_or_changed_receipt_even_if_other_evidence_matches(self):
        write(self.directory / "recovered.json", ledger_snapshot(self.commands[:1], stamp(420), stamp(415)))
        with self.assertRaisesRegex(ValueError, "wallet"):
            self.verify()
        write(self.directory / "recovered.json", self.recovered)
        self.receipts("after", [{**self.rows[0], "received_at": stamp(278)}, *self.rows[1:]])
        with self.assertRaisesRegex(ValueError, "receipts changed"):
            self.verify()

    def test_rejects_altered_journal_bytes_or_disordered_commits(self):
        entries = self.journal["entries"]
        entries[1], entries[2] = entries[2], entries[1]
        changed = write(self.directory / "historical-journal.json", self.journal)
        with self.assertRaisesRegex(ValueError, "independently retained SHA-256"):
            self.verify()
        with self.assertRaisesRegex(ValueError, "Historical commit order"):
            self.verify(digest=changed)

    def test_rejects_wrong_restore_point_or_an_already_acknowledged_prefix(self):
        write(self.directory / "drill.json", {**self.drill, "restore_point_at": stamp(272)})
        with self.assertRaisesRegex(ValueError, "restore point"):
            self.verify()
        write(self.directory / "drill.json", self.drill)
        self.target["outbox_delivery"][0]["published_at"] = stamp(4)
        write(self.directory / "restore-target.json", self.target)
        with self.assertRaisesRegex(ValueError, "before its delivery acknowledgment"):
            self.verify()

    def test_rejects_pre_restore_acknowledgment_in_the_final_snapshot(self):
        self.recovered["outbox_delivery"][0]["published_at"] = self.source["outbox_delivery"][0]["published_at"]
        write(self.directory / "recovered.json", self.recovered)
        with self.assertRaisesRegex(ValueError, "acknowledgment after replay"):
            self.verify()

    def test_rejects_receipts_outside_original_acceptance_to_acknowledgment_window(self):
        for received in (275, 281):
            with self.subTest(received=received):
                rows = [*self.rows[:-1], {**self.rows[-1], "received_at": stamp(received)}]
                self.receipts("before", rows)
                self.receipts("after", rows)
                with self.assertRaisesRegex(ValueError, "mismatched original receipt"):
                    self.verify()

    def test_rejects_original_acknowledgment_at_the_fault_boundary(self):
        self.source["outbox_delivery"][-1]["published_at"] = self.drill["fault_at"]
        write(self.directory / "source.json", self.source)
        with self.assertRaisesRegex(ValueError, "precede the fault"):
            self.verify()
