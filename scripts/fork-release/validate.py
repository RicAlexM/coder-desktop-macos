#!/usr/bin/env python3
"""Require each validation workflow to pass for the exact release commit."""

import json
import os
import re
import time

from plan import FORK, command

WORKFLOWS = {
    "ci.yml": {"test", "fmt", "lint"},
    "codeql-fork.yml": {"Analyze (swift)", "Analyze (actions)"},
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
    jobs = json.loads(command("gh", "api", f"repos/{FORK}/actions/runs/{run['id']}/jobs?per_page=100"))["jobs"]
    successful = {job["name"] for job in jobs if job["conclusion"] == "success"}
    missing = WORKFLOWS[workflow] - successful
    if missing:
        raise ValueError(f"{workflow} did not pass every required job: {sorted(missing)}")
    print(f"{workflow} passed: {run['html_url']}", flush=True)
    return True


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
    if workflow not in dispatched:
        dispatch_missing(workflow, commit)
        dispatched.add(workflow)
    return False


def validate(commit):
    if not re.fullmatch(r"[a-f0-9]{40}", commit):
        raise ValueError("Invalid release commit")
    pending = set(WORKFLOWS)
    dispatched = set()
    deadline = time.monotonic() + 3600
    while pending:
        pending = {
            workflow for workflow in sorted(pending)
            if not workflow_passed(workflow, commit, dispatched)
        }
        if not pending:
            return
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Validation is still pending: {sorted(pending)}")
        time.sleep(20)


if __name__ == "__main__":
    validate(os.environ["RELEASE_COMMIT"])
