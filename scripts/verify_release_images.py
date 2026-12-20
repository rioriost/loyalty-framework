"""Scan the six published staging images by digest and retain the release evidence."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from .verify_release_source import ROOT, clean_revision, verify_source_receipt

PLATFORM = "linux/amd64"
REVISION_LABEL = "org.opencontainers.image.revision"
IMAGES = {
    "api": ("STAGING_API_DIGEST", "ubuntu", ()),
    "web": ("STAGING_WEB_DIGEST", "ubuntu", ()),
    "relay": ("STAGING_RELAY_DIGEST", "ubuntu", ()),
    "receiver": ("STAGING_RECEIVER_DIGEST", "alpine", ("python-pkg",)),
    "bootstrap": ("STAGING_BOOTSTRAP_DIGEST", "alpine", ()),
    "verify": ("STAGING_VERIFIER_DIGEST", "alpine", ("python-pkg", "gobinary")),
}
SEVERITIES = ("UNKNOWN", "LOW", "MEDIUM", "HIGH", "CRITICAL")
ACR_SERVER = r"[a-z0-9]{5,50}\.azurecr\.io"
DIGEST = r"[0-9a-f]{64}"


def image_plan(registry, env):
    if not re.fullmatch(ACR_SERVER, registry):
        raise ValueError("Expected the approved ACR login server without a scheme or path")
    plan = {}
    for name, (setting, family, languages) in IMAGES.items():
        digest = env.get(setting, "")
        if not re.fullmatch(DIGEST, digest):
            raise ValueError(f"{setting} must contain the published SHA-256 digest without sha256:")
        plan[name] = f"{registry}/loyalty-{name}@sha256:{digest}", family, languages
    return plan


def verify_report(report, image, sha, family, languages):
    if (not isinstance(report, dict) or report.get("SchemaVersion") != 2
            or report.get("ArtifactType") != "container_image" or report.get("ArtifactName") != image):
        raise ValueError(f"{image}: expected a Trivy image report for this exact digest")
    metadata = report.get("Metadata")
    if not isinstance(metadata, dict) or metadata.get("RepoDigests") != [image]:
        raise ValueError(f"{image}: scanner did not confirm the registry manifest digest")
    config = metadata.get("ImageConfig")
    if not isinstance(config, dict) or (config.get("os"), config.get("architecture")) != ("linux", "amd64"):
        raise ValueError(f"{image}: scanner did not inspect {PLATFORM}")
    runtime = config.get("config")
    labels = runtime.get("Labels") if isinstance(runtime, dict) else None
    if not isinstance(labels, dict) or labels.get(REVISION_LABEL) != sha:
        raise ValueError(f"{image}: OCI revision label does not match the verified source")
    os_info = metadata.get("OS")
    if not isinstance(os_info, dict) or os_info.get("Family") != family or os_info.get("EOSL", False) is not False:
        raise ValueError(f"{image}: expected a supported {family} runtime")

    counts = dict.fromkeys(SEVERITIES, 0)
    os_packages = 0
    language_packages = {}
    results = report.get("Results")
    if not isinstance(results, list):
        raise ValueError(f"{image}: missing package scan results")
    for result in results:
        if not isinstance(result, dict) or not isinstance(result.get("Type"), str):
            raise ValueError(f"{image}: malformed package scan result")
        result_type = result["Type"]
        packages = result.get("Packages", [])
        if not isinstance(packages, list):
            raise ValueError(f"{image}: malformed package inventory")
        if (result.get("Class"), result_type) == ("os-pkgs", family):
            os_packages += len(packages)
        elif result.get("Class") == "lang-pkgs":
            language_packages[result_type] = language_packages.get(result_type, 0) + len(packages)
        vulnerabilities = result.get("Vulnerabilities", [])
        if not isinstance(vulnerabilities, list):
            raise ValueError(f"{image}: malformed vulnerability list")
        for vulnerability in vulnerabilities:
            severity = vulnerability.get("Severity") if isinstance(vulnerability, dict) else None
            if severity not in SEVERITIES:
                raise ValueError(f"{image}: invalid vulnerability severity")
            counts[severity] += 1
    if not os_packages or any(not language_packages.get(language) for language in languages):
        raise ValueError(f"{image}: missing expected OS or application package inventory")
    return {"vulnerability_counts": counts, "os_packages": os_packages, "language_packages": language_packages}


def scan_image(image, output):
    # User overrides can disable scanners, refresh, TLS checks or entire classes of findings.
    env = {key: value for key, value in os.environ.items() if not key.upper().startswith("TRIVY_")}
    subprocess.run([
        "trivy", "--config=", "image", "--image-src", "remote", "--platform", PLATFORM,
        "--scanners", "vuln", "--pkg-types", "os,library", "--list-all-pkgs", "--ignorefile=",
        "--offline-scan", "--disable-telemetry", "--skip-version-check", "--exit-on-eol", "2", "--timeout", "15m",
        "--format", "json", "--output", str(output), image,
    ], env=env, check=True, timeout=960)


def _read_hashed_json(path):
    data = path.read_bytes()
    return json.loads(data), hashlib.sha256(data).hexdigest()


def _receipt_header(source_evidence, sha):
    if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("Expected the clean candidate SHA")
    source, source_hash = _read_hashed_json(source_evidence)
    run_id, attempt = verify_source_receipt(source, sha)
    return {
        "schema": 1, "status": "passed", "source_sha": sha, "platform": PLATFORM,
        "github_run_id": run_id, "github_run_attempt": attempt, "source_gate_sha256": source_hash,
    }


def _blocking_findings(name, stats):
    counts = stats["vulnerability_counts"]
    if counts["HIGH"] or counts["CRITICAL"]:
        return f"{name} (High={counts['HIGH']}, Critical={counts['CRITICAL']})"
    return None


def _matches_receipt_fields(receipt, expected):
    # Python otherwise treats JSON booleans and floats as equal to some integer counts.
    return isinstance(receipt, dict) and all(
        type(receipt.get(key)) is type(value) and receipt[key] == value
        and (not isinstance(value, dict) or _matches_receipt_fields(receipt[key], value))
        for key, value in expected.items()
    )


def verify_retained_images(directory: Path, source_evidence: Path, sha: str) -> dict[str, str]:
    """Check the retained image gate against its source evidence and original Trivy reports."""
    header = _receipt_header(source_evidence, sha)
    receipt = json.loads((directory / "image-gate.json").read_bytes())
    if not _matches_receipt_fields(receipt, header):
        raise ValueError("Image gate receipt does not match the verified source evidence and platform")
    images = receipt.get("images")
    if not isinstance(images, dict) or images.keys() != IMAGES.keys():
        raise ValueError("Image gate receipt must include exactly the six release image roles")

    refs = {}
    registry = None
    for name, (_, family, languages) in IMAGES.items():
        entry = images[name]
        image = entry.get("image") if isinstance(entry, dict) else None
        match = re.fullmatch(rf"({ACR_SERVER})/loyalty-{name}@sha256:{DIGEST}", image) if isinstance(image, str) else None
        if not match or (registry is not None and match[1] != registry):
            raise ValueError(f"{name}: expected a canonical digest reference at the same ACR login server")
        registry = match[1]

        path = directory / f"{name}.trivy.json"
        if entry.get("report") != path.name:
            raise ValueError(f"{name}: expected retained report {path.name}")
        report, report_hash = _read_hashed_json(path)
        if entry.get("report_sha256") != report_hash:
            raise ValueError(f"{name}: retained report SHA-256 does not match the receipt")
        stats = verify_report(report, image, sha, family, languages)
        if finding := _blocking_findings(name, stats):
            raise ValueError(f"Unresolved image findings: {finding}")
        if not _matches_receipt_fields(entry, stats):
            raise ValueError(f"{name}: retained report statistics do not match the receipt")
        refs[name] = image
    return refs


def verify_images(registry, source_evidence, output):
    if output.resolve().is_relative_to(ROOT):
        raise ValueError("Keep image evidence outside the checkout")
    sha = clean_revision()
    header = _receipt_header(source_evidence, sha)
    plan = image_plan(registry, os.environ)
    output.mkdir(mode=0o700)
    reports, blocked = {}, []
    for name, (image, family, languages) in plan.items():
        path = output / f"{name}.trivy.json"
        scan_image(image, path)
        report, report_hash = _read_hashed_json(path)
        stats = verify_report(report, image, sha, family, languages)
        reports[name] = {"image": image, "report": path.name, "report_sha256": report_hash, **stats}
        if finding := _blocking_findings(name, stats):
            blocked.append(finding)
    if blocked:
        raise ValueError(f"Unresolved image findings: {', '.join(blocked)}")
    if clean_revision() != sha:
        raise ValueError("Local revision changed during verification")
    with (output / "image-gate.json").open("x", encoding="utf-8") as out:
        json.dump({**header, "images": reports}, out, indent=2)
        out.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--registry", required=True, help="approved ACR login server")
    parser.add_argument("--source-evidence", type=Path, required=True, help="retained source-gate.json")
    parser.add_argument("--evidence-dir", type=Path, required=True, help="new private directory outside the checkout")
    args = parser.parse_args()
    try:
        verify_images(args.registry, args.source_evidence, args.evidence_dir)
    except subprocess.CalledProcessError as error:
        detail = f": {error.stderr.strip()}" if error.stderr else ""
        parser.exit(1, f"Image gate failed: {error.cmd[0]} exited {error.returncode}{detail}\n")
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"Image gate failed: {error}\n")
    print(args.evidence_dir / "image-gate.json")


if __name__ == "__main__":
    main()
