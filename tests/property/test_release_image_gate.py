import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from scripts import verify_release_images as gate
from test_release_source_gate import CLASSIC_PROTECTION


class ReleaseImageGateTests(unittest.TestCase):
    sha = "a" * 40
    registry = "crstgloyalty.azurecr.io"
    env = {
        setting: f"{index:064x}"
        for index, (setting, _, _) in enumerate(gate.IMAGES.values(), start=1)
    }

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        workspace = Path(scratch.name)
        root = patch.object(gate, "ROOT", workspace / "checkout")
        root.start()
        self.addCleanup(root.stop)
        self.output = workspace / "scan"
        self.receipt = self.output / "image-gate.json"
        self.source = workspace / "source-gate.json"
        self.plan = gate.image_plan(self.registry, self.env)
        self.source.write_text(json.dumps({
            "github_run_id": 42, "github_run_attempt": 2,
            "main_branch_protection": CLASSIC_PROTECTION,
            "main_branch_lineage": {"tip_sha": "b" * 40, "merge_base_sha": self.sha},
            "conformance": {
                "status": "PASS", "commit_sha": self.sha, "worktree_dirty": False,
                "framework_coverage": {"total": 30, "covered": 30, "percent": 100, "uncovered": []},
                "command_coverage": {"total": 6, "covered": 6, "percent": 100},
            },
        }))

    def report(self, image, family, languages):
        return {
            "SchemaVersion": 2, "ArtifactType": "container_image", "ArtifactName": image,
            "Metadata": {
                "RepoDigests": [image], "OS": {"Family": family, "Name": "supported"},
                "ImageConfig": {"os": "linux", "architecture": "amd64",
                                "config": {"Labels": {gate.REVISION_LABEL: self.sha}}},
            },
            "Results": [
                {"Class": "os-pkgs", "Type": family, "Packages": [{"Name": "openssl"}]},
                *({"Class": "lang-pkgs", "Type": language, "Packages": [{"Name": "component"}]}
                  for language in languages),
            ],
        }

    def scan_clean_report(self, image, path):
        reference, family, languages = self.plan[path.name.split(".")[0]]
        self.assertEqual(image, reference)
        path.write_text(json.dumps(self.report(image, family, languages)))

    def retain_images(self):
        with patch.dict(gate.os.environ, self.env, clear=True), patch.object(gate, "clean_revision", return_value=self.sha), \
                patch.object(gate, "scan_image", side_effect=self.scan_clean_report):
            gate.verify_images(self.registry, self.source, self.output)
        return json.loads(self.receipt.read_bytes())

    def test_accepts_all_six_published_digests_and_hashes_the_retained_reports(self):
        with patch.dict(gate.os.environ, self.env, clear=True), patch.object(gate, "clean_revision", return_value=self.sha), \
                patch.object(gate, "scan_image", side_effect=self.scan_clean_report) as scanner:
            gate.verify_images(self.registry, self.source, self.output)
            self.assertEqual(scanner.call_count, 6)
            with self.assertRaises(FileExistsError):
                gate.verify_images(self.registry, self.source, self.output)
        receipt = json.loads(self.receipt.read_bytes())
        self.assertEqual((receipt["source_sha"], receipt["github_run_attempt"]), (self.sha, 2))
        self.assertEqual(receipt["source_gate_sha256"], hashlib.sha256(self.source.read_bytes()).hexdigest())
        self.assertEqual(set(receipt["images"]), {"api", "web", "relay", "receiver", "bootstrap", "verify"})
        for name, entry in receipt["images"].items():
            self.assertEqual(entry["image"], self.plan[name][0])
            self.assertEqual(entry["report_sha256"],
                             hashlib.sha256((self.output / entry["report"]).read_bytes()).hexdigest())
        with patch.object(gate, "clean_revision") as revision, patch.object(gate, "scan_image") as scan:
            self.assertEqual(gate.verify_retained_images(self.output, self.source, self.sha),
                             {name: plan[0] for name, plan in self.plan.items()})
            revision.assert_not_called()
            scan.assert_not_called()

    def test_retained_gate_rejects_changed_report_even_if_the_receipt_claims_no_findings(self):
        receipt = self.retain_images()
        path = self.output / "verify.trivy.json"
        report = json.loads(path.read_bytes())
        for severity in ("HIGH", "CRITICAL"):
            with self.subTest(severity=severity):
                report["Results"][0]["Vulnerabilities"] = [{"VulnerabilityID": "TEST-1", "Severity": severity}]
                path.write_text(json.dumps(report))
                with self.assertRaisesRegex(ValueError, "retained report SHA-256"):
                    gate.verify_retained_images(self.output, self.source, self.sha)
                receipt["images"]["verify"]["report_sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
                self.receipt.write_text(json.dumps(receipt))
                with self.assertRaisesRegex(ValueError, "Unresolved image findings: verify"):
                    gate.verify_retained_images(self.output, self.source, self.sha)

    def test_retained_gate_revalidates_report_metadata(self):
        receipt = self.retain_images()
        path = self.output / "api.trivy.json"
        report = json.loads(path.read_bytes())
        report["Metadata"]["ImageConfig"]["config"]["Labels"][gate.REVISION_LABEL] = "b" * 40
        path.write_text(json.dumps(report))
        receipt["images"]["api"]["report_sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        self.receipt.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, "revision label"):
            gate.verify_retained_images(self.output, self.source, self.sha)

    def test_retained_gate_rechecks_source_receipt_and_hash(self):
        receipt = self.retain_images()
        source_bytes = self.source.read_bytes()
        self.source.write_bytes(source_bytes + b"\n")
        with self.assertRaisesRegex(ValueError, "verified source evidence"):
            gate.verify_retained_images(self.output, self.source, self.sha)
        self.source.write_bytes(source_bytes)
        receipt["github_run_attempt"] = 3
        self.receipt.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, "verified source evidence"):
            gate.verify_retained_images(self.output, self.source, self.sha)

        for edit, reason in (
            (lambda source: source.update(github_run_id=0), "GitHub run and attempt"),
            (lambda source: source["conformance"]["framework_coverage"].update(covered=29), "full framework_coverage"),
            (lambda source: source.pop("main_branch_protection"), "lacks main branch protection"),
            (lambda source: source["main_branch_protection"]["required_status_checks"].update(strict=False),
             "must require the up-to-date"),
            (lambda source: source.pop("main_branch_lineage"), "main branch lineage"),
            (lambda source: source["main_branch_lineage"].update(merge_base_sha="b" * 40), "main branch lineage"),
        ):
            with self.subTest(reason=reason):
                source = json.loads(source_bytes)
                edit(source)
                self.source.write_text(json.dumps(source))
                receipt.update(github_run_id=source["github_run_id"], github_run_attempt=source["github_run_attempt"],
                               source_gate_sha256=hashlib.sha256(self.source.read_bytes()).hexdigest())
                self.receipt.write_text(json.dumps(receipt))
                with self.assertRaisesRegex(ValueError, reason):
                    gate.verify_retained_images(self.output, self.source, self.sha)

    def test_retained_gate_rejects_inconsistent_receipt_images(self):
        self.retain_images()
        receipt_bytes = self.receipt.read_bytes()
        for edit, reason in (
            (lambda images: images.pop("verify"), "six release image roles"),
            (lambda images: images["api"].update(image=self.plan["web"][0]), "canonical digest reference"),
            (lambda images: images["verify"].update(image=self.plan["verify"][0].replace(
                self.registry, "anotherregistry.azurecr.io")), "same ACR login server"),
            (lambda images: images["verify"].update(report="api.trivy.json"), "expected retained report"),
            (lambda images: images["verify"]["vulnerability_counts"].update(LOW=1), "report statistics"),
        ):
            with self.subTest(reason=reason):
                receipt = json.loads(receipt_bytes)
                edit(receipt["images"])
                self.receipt.write_text(json.dumps(receipt))
                with self.assertRaisesRegex(ValueError, reason):
                    gate.verify_retained_images(self.output, self.source, self.sha)

    def test_retained_gate_requires_every_original_report(self):
        self.retain_images()
        (self.output / "verify.trivy.json").unlink()
        with self.assertRaises(FileNotFoundError):
            gate.verify_retained_images(self.output, self.source, self.sha)

    def test_refuses_missing_digest_and_mismatched_source_before_scanning(self):
        for env, sha, reason in (
            ({**self.env, "STAGING_BOOTSTRAP_DIGEST": "latest"}, self.sha, "STAGING_BOOTSTRAP_DIGEST"),
            ({key: value for key, value in self.env.items() if key != "STAGING_VERIFIER_DIGEST"},
             self.sha, "STAGING_VERIFIER_DIGEST"),
            (self.env, "b" * 40, "clean candidate SHA"),
        ):
            with self.subTest(reason=reason), patch.dict(gate.os.environ, env, clear=True), \
                    patch.object(gate, "clean_revision", return_value=sha), patch.object(gate, "scan_image") as scan:
                with self.assertRaisesRegex(ValueError, reason):
                    gate.verify_images(self.registry, self.source, self.output)
                scan.assert_not_called()
                self.assertFalse(self.output.exists())

    def test_refuses_wrong_digest_platform_revision_or_incomplete_inventory(self):
        image, family, languages = gate.image_plan(self.registry, self.env)["verify"]
        for edit, reason in (
            (lambda report: report.update(ArtifactName="loyalty-verify:latest"), "exact digest"),
            (lambda report: report["Metadata"].update(RepoDigests=[]), "manifest digest"),
            (lambda report: report["Metadata"]["ImageConfig"].update(architecture="arm64"), "linux/amd64"),
            (lambda report: report["Metadata"]["ImageConfig"]["config"]["Labels"].clear(), "revision label"),
            (lambda report: report["Metadata"]["OS"].update(EOSL=True), "supported alpine"),
            (lambda report: report["Results"].pop(0), "package inventory"),
            (lambda report: report["Results"].pop(), "package inventory"),
        ):
            with self.subTest(reason=reason):
                report = self.report(image, family, languages)
                edit(report)
                with self.assertRaisesRegex(ValueError, reason):
                    gate.verify_report(report, image, self.sha, family, languages)

    def test_retains_findings_without_a_pass_receipt(self):
        plan = gate.image_plan(self.registry, self.env)

        def scan(image, path):
            name = path.name.split(".")[0]
            _, family, languages = plan[name]
            report = self.report(image, family, languages)
            if name in ("receiver", "verify"):
                report["Results"][1]["Vulnerabilities"] = [
                    {"VulnerabilityID": "TEST-1", "Severity": "HIGH" if name == "receiver" else "CRITICAL"}
                ]
            path.write_text(json.dumps(report))

        with patch.dict(gate.os.environ, self.env, clear=True), patch.object(gate, "clean_revision", return_value=self.sha), \
                patch.object(gate, "scan_image", side_effect=scan), \
                self.assertRaisesRegex(ValueError, r"receiver \(High=1, Critical=0\), verify \(High=0, Critical=1\)"):
            gate.verify_images(self.registry, self.source, self.output)
        self.assertEqual(len(list(self.output.glob("*.trivy.json"))), 6)
        self.assertFalse((self.output / "image-gate.json").exists())
