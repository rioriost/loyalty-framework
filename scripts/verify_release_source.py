#!/usr/bin/env python3
"""Verify and retain the hosted Lean gate evidence for the source at HEAD."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REPO = "rioriost/loyalty-framework"
WORKFLOW = ".github/workflows/ci.yml"
ARTIFACT = "lean-release-conformance"
CHECK = "Lean release gate"
GITHUB_ACTIONS_APP_ID = 15368
MAIN_PROTECTION = "branches/main/protection"
COMMIT_SHA = re.compile(r"[0-9a-f]{40}")


def command(*args):
    return subprocess.run(
        args, cwd=ROOT, check=True, capture_output=True, text=True, timeout=90,
    ).stdout.strip()


def api(path):
    response = json.loads(command("gh", "api", "--hostname", "github.com", f"repos/{REPO}/{path}"))
    if not isinstance(response, dict):
        raise ValueError("GitHub did not return a JSON object")
    return response


def clean_revision():
    sha = command("git", "rev-parse", "HEAD")
    if not COMMIT_SHA.fullmatch(sha) or command("git", "status", "--porcelain"):
        raise ValueError("A clean checkout of the release candidate is required")
    return sha


def verify_main_protection(protection):
    checks = protection.get("required_status_checks") if isinstance(protection, dict) else None
    if (not isinstance(checks, dict) or checks.get("strict") is not True
            or not isinstance(checks.get("checks"), list)
            or not any(isinstance(check, dict) and check.get("context") == CHECK
                       and type(check.get("app_id")) is int and check["app_id"] == GITHUB_ACTIONS_APP_ID
                       for check in checks["checks"])):
        raise ValueError(f"main must require the up-to-date {CHECK} check from GitHub Actions")
    reviews = protection.get("required_pull_request_reviews")
    if not isinstance(reviews, dict):
        raise ValueError("main must require a pull request before merging")
    approvals = reviews.get("required_approving_review_count")
    if type(approvals) is not int or not 0 <= approvals <= 6:
        raise ValueError("main must explicitly set the required PR approval count to an integer from 0 to 6")
    dismiss_stale = reviews.get("dismiss_stale_reviews")
    if type(dismiss_stale) is not bool or (approvals > 0 and not dismiss_stale):
        raise ValueError("main must report stale approval dismissal and enable it when approvals are required")
    bypass = reviews.get("bypass_pull_request_allowances", {})
    if (not isinstance(bypass, dict) or bypass.keys() - {"apps", "teams", "users"}
            or any(actors != [] for actors in bypass.values())):
        raise ValueError("main must not grant PR bypass allowances")
    settings = {"enforce_admins": True, "allow_force_pushes": False, "allow_deletions": False}
    for key, enabled in settings.items():
        setting = protection.get(key)
        if not isinstance(setting, dict) or setting.get("enabled") is not enabled:
            raise ValueError(f"main branch protection must set {key} to {str(enabled).lower()}")
    return {
        "required_status_checks": {"strict": True, "checks": [{"context": CHECK, "app_id": GITHUB_ACTIONS_APP_ID}]},
        "required_pull_request_reviews": {
            "required_approving_review_count": approvals,
            "dismiss_stale_reviews": dismiss_stale,
            "bypass_pull_request_allowances": {},
        },
        **{key: {"enabled": enabled} for key, enabled in settings.items()},
    }


def read_main_protection():
    try:
        protection = api(MAIN_PROTECTION)
    except subprocess.CalledProcessError as error:
        raise ValueError(f"Cannot read classic main branch protection: {error.stderr.strip()}") from error
    return verify_main_protection(protection)


def commit_sha(commit):
    sha = commit.get("sha") if isinstance(commit, dict) else None
    return sha if isinstance(sha, str) and COMMIT_SHA.fullmatch(sha) else None


def read_main_lineage(sha):
    branch = api("branches/main")
    tip = commit_sha(branch.get("commit"))
    if branch.get("name") != "main" or branch.get("protected") is not True or tip is None:
        raise ValueError("GitHub did not identify the protected main tip")
    if tip != sha:
        history = api(f"compare/{sha}...{tip}?per_page=1")
        if (history.get("status") != "ahead" or commit_sha(history.get("base_commit")) != sha
                or commit_sha(history.get("merge_base_commit")) != sha):
            raise ValueError("Candidate SHA is not in protected main history")
    return {"tip_sha": tip, "merge_base_sha": sha}


def verify_run(run, sha):
    repository = run.get("head_repository")
    if (run.get("path") != WORKFLOW or not isinstance(repository, dict) or
            repository.get("full_name") != REPO):
        raise ValueError("Run must use the canonical repository's release CI workflow")
    if run.get("head_sha") != sha:
        raise ValueError(f"Run SHA does not match candidate {sha}")
    if run.get("head_branch") != "main" or run.get("event") not in ("push", "workflow_dispatch"):
        raise ValueError("Run must be a push or workflow_dispatch on main, not a PR or other ref")
    if (run.get("status"), run.get("conclusion")) != ("completed", "success"):
        raise ValueError("CI workflow did not complete successfully")
    attempt = run.get("run_attempt")
    if type(attempt) is not int or attempt < 1:
        raise ValueError("GitHub did not identify the CI run attempt")
    return attempt


def verify_job(response, attempt):
    jobs = response.get("jobs")
    if (not isinstance(jobs, list) or response.get("total_count") != len(jobs) or
            not all(isinstance(job, dict) for job in jobs)):
        raise ValueError("GitHub did not return every job for the CI run attempt")
    gates = [job for job in jobs if job.get("name") == CHECK]
    if len(gates) != 1 or (
        gates[0].get("run_attempt"), gates[0].get("status"), gates[0].get("conclusion")
    ) != (attempt, "completed", "success"):
        raise ValueError("Lean release gate did not pass in the selected CI attempt")


def verify_evidence(evidence, sha):
    if (not isinstance(evidence, dict) or evidence.get("status") != "PASS" or evidence.get("commit_sha") != sha or
            evidence.get("worktree_dirty") is not False):
        raise ValueError("Lean evidence is not a passing result for the clean candidate SHA")
    for name, minimum in (("framework_coverage", 30), ("command_coverage", 6)):
        coverage = evidence.get(name)
        if not isinstance(coverage, dict):
            raise ValueError(f"Lean evidence lacks {name}")
        total = coverage.get("total")
        if (type(total) is not int or total < minimum or coverage.get("covered") != total or
                coverage.get("percent") != 100 or
                (name == "framework_coverage" and coverage.get("uncovered") != [])):
            raise ValueError(f"Lean evidence lacks full {name}")


def verify_source_receipt(source, sha):
    if not isinstance(source, dict):
        raise ValueError("Expected retained source gate evidence")
    verify_evidence(source.get("conformance"), sha)
    run_id, attempt = source.get("github_run_id"), source.get("github_run_attempt")
    if any(type(value) is not int or value < 1 for value in (run_id, attempt)):
        raise ValueError("Source gate evidence lacks a valid GitHub run and attempt")
    if "main_branch_protection" not in source:
        raise ValueError("Source gate evidence lacks main branch protection; rerun the source gate")
    verify_main_protection(source["main_branch_protection"])
    lineage = source.get("main_branch_lineage")
    tip = lineage.get("tip_sha") if isinstance(lineage, dict) else None
    if not isinstance(tip, str) or not COMMIT_SHA.fullmatch(tip) or lineage.get("merge_base_sha") != sha:
        raise ValueError("Source gate evidence lacks valid main branch lineage; rerun the source gate")
    return run_id, attempt


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--run-id", type=int)
    mode.add_argument("--check-main-protection", action="store_true", help="read-only check of main's release rules")
    parser.add_argument("--evidence-out", type=Path)
    args = parser.parse_args(argv)
    if args.check_main_protection and args.evidence_out is not None:
        parser.error("--check-main-protection does not issue release evidence")
    if args.run_id is not None and (args.run_id < 1 or args.evidence_out is None):
        parser.error("A positive --run-id requires --evidence-out")
    try:
        protection = read_main_protection()
        if args.check_main_protection:
            print(json.dumps(protection, indent=2))
            return
        run_path = f"actions/runs/{args.run_id}"
        sha = clean_revision()
        attempt = verify_run(api(run_path), sha)
        verify_job(api(f"{run_path}/attempts/{attempt}/jobs?per_page=100"), attempt)
        with tempfile.TemporaryDirectory(prefix="loyalty-source-gate-") as tmp:
            command("gh", "run", "download", str(args.run_id), "--repo", f"github.com/{REPO}",
                    "--name", f"{ARTIFACT}-attempt-{attempt}", "--dir", tmp)
            evidence = json.loads((Path(tmp) / f"{ARTIFACT}.json").read_text(encoding="utf-8"))
        verify_evidence(evidence, sha)
        if verify_run(api(run_path), sha) != attempt:
            raise ValueError("GitHub run attempt changed during source verification")
        lineage = read_main_lineage(sha)
        if read_main_protection() != protection:
            raise ValueError("Main branch protection changed during source verification")
        if clean_revision() != sha:
            raise ValueError("Local revision changed during source verification")
        with args.evidence_out.open("x", encoding="utf-8") as out:
            json.dump({"github_run_id": args.run_id, "github_run_attempt": attempt,
                       "main_branch_protection": protection, "main_branch_lineage": lineage,
                       "conformance": evidence}, out, indent=2)
            out.write("\n")
        print(sha)
    except subprocess.CalledProcessError as error:
        parser.exit(1, f"Source gate failed: {error.cmd[0]}: {error.stderr.strip()}\n")
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"Source gate failed: {error}\n")


if __name__ == "__main__":
    main()
