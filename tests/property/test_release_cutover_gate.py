import contextlib
import csv
import io
import json
import unittest
from unittest.mock import patch

from scripts import verify_oracle_cutover as gate


COUNTS = {"source_members": 2, "source_lots": 4, "source_transactions": 6}
RECONCILIATION = {
    "bucket_discrepancy_count": 0, "wallet_discrepancy_count": 0, "missing_legacy_tx_id_count": 0,
    "unsuppressed_outbox_wallet_count": 0, "total_discrepancies": 0,
    "cutover_gate_decision": "PASS_ZERO_DISCREPANCIES", "unresolved_exception_count": 0,
    "source_member_count": 2, "source_input_gap_count": 0, "lot_discrepancy_count": 0,
    "unexpected_legacy_tx_id_count": 0,
}


def sql_output(inventory=None, reconciliation=None):
    output = io.StringIO()
    writer = csv.writer(output)
    for row in (inventory if inventory is not None else {**COUNTS, "invalid_source_scn_rows": 0},
                reconciliation if reconciliation is not None else RECONCILIATION):
        writer.writerow(list(row))
        writer.writerow(list(row.values()))
    return output.getvalue()


class OracleCutoverGateTests(unittest.TestCase):
    argv = ["--final-scn", "123", "--source-members", "2", "--source-lots", "4", "--source-transactions", "6"]

    def test_receipt_binds_the_candidate_to_the_scn_and_counts(self):
        with patch.object(gate, "clean_revision", return_value="a" * 40), \
                patch.object(gate, "read_cutover_report", return_value=sql_output()) as read, \
                contextlib.redirect_stdout(io.StringIO()) as output:
            gate.main(self.argv)
        read.assert_called_once_with(123)
        receipt = json.loads(output.getvalue())
        self.assertEqual((receipt["source_sha"], receipt["oracle_final_scn"], receipt["source_counts"]),
                         ("a" * 40, 123, COUNTS))
        self.assertEqual(receipt["cutover_gate_decision"], "PASS_ZERO_DISCREPANCIES")

    def test_source_inventory_cannot_be_substituted_by_a_clean_reconciliation(self):
        for changes, reason in (
            ({"source_transactions": 5}, "do not match"),
            ({"source_lots": 5}, "do not match"),
            ({"invalid_source_scn_rows": 1}, "SCN outside"),
        ):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, reason):
                gate.verify_report(sql_output(inventory={**COUNTS, "invalid_source_scn_rows": 0, **changes}), COUNTS)
        with self.assertRaisesRegex(ValueError, "complete source member inventory"):
            gate.verify_report(sql_output(reconciliation={**RECONCILIATION, "source_member_count": 1}), COUNTS)

    def test_sql_discrepancy_stops_the_gate_even_if_the_decision_is_pass(self):
        with patch.object(gate, "clean_revision", return_value="a" * 40), \
                patch.object(gate, "read_cutover_report",
                             return_value=sql_output(reconciliation={**RECONCILIATION,
                                                                    "unexpected_legacy_tx_id_count": 1})), \
                contextlib.redirect_stdout(io.StringIO()) as output, \
                contextlib.redirect_stderr(io.StringIO()) as error, self.assertRaises(SystemExit) as exit_:
            gate.main(self.argv)
        self.assertEqual(exit_.exception.code, 1)
        self.assertIn("unexpected_legacy_tx_id_count", error.getvalue())
        self.assertEqual(output.getvalue(), "")

    def test_an_old_sql_report_without_the_reverse_identity_check_is_rejected(self):
        earlier_report = {key: value for key, value in RECONCILIATION.items()
                          if key != "unexpected_legacy_tx_id_count"}
        with self.assertRaisesRegex(ValueError, "report schema"):
            gate.verify_report(sql_output(reconciliation=earlier_report), COUNTS)
