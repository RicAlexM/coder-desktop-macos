#!/usr/bin/env python3
"""Require each validation workflow to pass for the exact release commit."""

import json
import os
import re
import time

from plan import FORK, command

WORKFLOWS = {
    "ci.yml": {"test", "fmt", "lint"},
    "codeql-fork.yml": {"Analyze (swift)", "Analyze (actions)", "Analyze (go)"},
    "sonarqube.yml": {"analysis"},
    "additional-security.yml": {
        "Trivy filesystem scan", "Gitleaks secret history scan",
        "OSV dependency scan / osv-scan", "Semgrep community source scan",
    },
    "fork-credentials.yml": {"validate"},
}


def latest_run(workflow, commit):
    response = json.loads(command(
        "gh", "api",
        f"repos/{FORK}/actions/workflows/{workflow}/runs?head_sha={commit}&branch=main&per_page=100",
    ))
    return max(response["workflow_runs"], key=lambda run: run["id"], default=None)


def check_run(workflow, run):
    if run["status"] != "completed":
        return False
    if run["conclusion"] != "success":
        raise ValueError(f"{workflow} did not pass: {run['html_url']}")
    jobs = paged(f"actions/runs/{run['id']}/jobs", "jobs")
    successful = {job["name"] for job in jobs if job["conclusion"] == "success"}
    missing = WORKFLOWS[workflow] - successful
    blocked = missing | {job["name"] for job in jobs if job["conclusion"] != "success"}
    if blocked:
        raise ValueError(f"{workflow} did not pass every required job: {sorted(blocked)}")
    print(f"{workflow} passed: {run['html_url']}", flush=True)
    return True


def paged(endpoint, field):
    separator = "&" if "?" in endpoint else "?"
    pages = json.loads(command(
        "gh", "api", "--paginate", "--slurp", f"repos/{FORK}/{endpoint}{separator}per_page=100",
    ))
    if not pages:
        raise ValueError(f"No response for {endpoint}")
    return [item for page in pages for item in page[field]]


def check_commit(commit):
    # Exclude only the release orchestrator. Its own publish job is still
    # running, and scheduled no-op releases have skipped jobs on the same SHA.
    releases = paged(f"actions/workflows/fork-release.yml/runs?head_sha={commit}", "workflow_runs")
    release_suites = {run["check_suite_id"] for run in releases}
    checks = paged(f"commits/{commit}/check-runs?filter=latest", "check_runs")
    latest = {}
    for check in sorted(checks, key=lambda item: item["id"]):
        if check["check_suite"]["id"] not in release_suites:
            latest[check["app"]["id"], check["name"]] = check
    if not latest:
        raise ValueError(f"No checks reported on {commit}")
    blocked = [check["name"] for check in latest.values()
               if check["status"] != "completed" or check["conclusion"] != "success"]
    statuses = paged(f"commits/{commit}/status", "statuses")
    blocked.extend(status["context"] for status in statuses if status["state"] != "success")
    if blocked:
        raise ValueError(f"Checks are not green on {commit}: {sorted(blocked)}")


def dispatch_missing(workflow, commit):
    main = json.loads(command("gh", "api", f"repos/{FORK}/git/ref/heads/main"))["object"]["sha"]
    if main != commit:
        raise ValueError(f"{workflow} has no run for the archived release commit")
    command("gh", "workflow", "run", workflow, "--repo", FORK, "--ref", "main")
    print(f"Started {workflow} for {commit}", flush=True)


def workflow_passed(workflow, commit, dispatched):
    run = latest_run(workflow, commit)
    if run is not None:
        return check_run(workflow, run)
    if dispatched is None:
        raise ValueError(f"{workflow} is missing on {commit}")
    if workflow not in dispatched:
        dispatch_missing(workflow, commit)
        dispatched.add(workflow)
    return False


def validate(commit, *, final=False):
    if not re.fullmatch(r"[a-f0-9]{40}", commit):
        raise ValueError("Invalid release commit")
    dispatched = None if final else set()
    deadline = time.monotonic() + 3600
    while True:
        pending = {
            workflow for workflow in sorted(WORKFLOWS)
            if not workflow_passed(workflow, commit, dispatched)
        }
        if not pending:
            check_commit(commit)
            return
        if final:
            raise ValueError(f"Pending release checks on {commit}: {sorted(pending)}")
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Validation is still pending: {sorted(pending)}")
        time.sleep(20)


def main():
    for sha in dict.fromkeys((os.environ["RELEASE_COMMIT"], os.environ["ARCHIVE_COMMIT"])):
        validate(sha, final=os.environ.get("FINAL_CHECK") == "true")


if __name__ == "__main__":
    main()
