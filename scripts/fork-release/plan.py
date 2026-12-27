#!/usr/bin/env python3
"""Select an upstream release and the next fork revision."""

import json
import os
import re
import subprocess
from pathlib import Path

UPSTREAM = "coder/coder-desktop-macos"
FORK = "RicAlexM/coder-desktop-macos"
BASELINE = (0, 8, 6)
PARENT = re.compile(r"v(\d+)\.(\d+)\.(\d+)")
REVISION = re.compile(r"(v\d+\.\d+\.\d+)-rev\.([1-9]\d*)")


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def releases(repo):
    pages = json.loads(command("gh", "api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"))
    return [release for page in pages for release in page]


def parent_version(tag):
    match = PARENT.fullmatch(tag)
    return tuple(map(int, match.groups())) if match else None


def previous_fork_tag(fork, tag):
    def version(release_tag):
        match = REVISION.fullmatch(release_tag)
        return (*parent_version(match[1]), int(match[2])) if match else None

    target = version(tag)
    previous = [release["tag_name"] for release in fork
                if not release["draft"] and not release.get("prerelease", False)
                and (candidate := version(release["tag_name"])) and candidate < target]
    return max(previous, key=version, default="")


def choose(upstream, fork, tags, manual):
    parents = sorted({
        release["tag_name"] for release in upstream
        if not release["draft"] and not release["prerelease"]
        and parent_version(release["tag_name"]) is not None
        and parent_version(release["tag_name"]) >= BASELINE
    }, key=parent_version)
    if not parents:
        raise ValueError("No stable upstream release at or after v0.8.6")
    published = {release["tag_name"] for release in fork if not release["draft"]}
    pending = [parent for parent in parents if f"{parent}-rev.1" not in published]
    if pending:
        parent = pending[0]
    elif manual:
        parent = parents[-1]
    else:
        return None
    revisions = [
        int(match[2]) for tag in published
        if (match := REVISION.fullmatch(tag)) and match[1] == parent
    ]
    revision = max(revisions, default=0) + 1
    tag = f"{parent}-rev.{revision}"
    if tag in tags and not any(release["tag_name"] == tag and release["draft"] for release in fork):
        raise ValueError(f"{tag} already exists without a release; review it before publishing")
    return parent, revision, tag


def build_version(parent, revision):
    # The signed v0.8.6-rev.5 preview already used 30005. Skip it for Sparkle upgrades.
    number = 30000 + revision
    if parent == "v0.8.6" and revision >= 5:
        number += 1
    return f"{parent[1:]}.{number}"


def archive_inputs_changed(source, current_commit):
    build_inputs = [
        "Coder-Desktop", "Makefile", "mise.toml", "mise.lock", "scripts/build.sh",
        "scripts/version.sh", "scripts/fork-release/configure.py", "scripts/fork-release/plan.py",
        ":(exclude,glob)Coder-Desktop/Coder-DesktopTests/**",
    ]
    return subprocess.run(["git", "diff", "--quiet", source, current_commit, "--", *build_inputs]).returncode != 0


def recovery_commit(run_id, current_commit):
    """Only reuse this repository's own successful, verified release build."""
    if not re.fullmatch(r"[1-9]\d*", run_id, flags=re.ASCII):
        raise ValueError("Recovery run ID must be numeric")
    run = json.loads(command("gh", "api", f"repos/{FORK}/actions/runs/{run_id}"))
    workflow = json.loads(command("gh", "api", f"repos/{FORK}/actions/workflows/fork-release.yml"))
    if (run["workflow_id"] != workflow["id"] or run["head_branch"] != "main"
            or run["status"] != "completed" or run["event"] not in ("schedule", "workflow_dispatch")):
        raise ValueError("Recovery requires a completed fork release workflow on main")
    source = run["head_sha"]
    if subprocess.run(["git", "merge-base", "--is-ancestor", source, current_commit]).returncode:
        raise ValueError("Recovery commit is not in fork main history")
    # A signing-only repair can also update unit tests, which are compiled in
    # CI but are not part of the archived application. The project definition
    # and all application/build inputs must remain identical.
    if archive_inputs_changed(source, current_commit):
        raise ValueError("Application or build inputs changed; rebuild the release")
    jobs = json.loads(command("gh", "api", f"repos/{FORK}/actions/runs/{run_id}/jobs?per_page=100"))["jobs"]
    successful = {job["name"] for job in jobs if job["conclusion"] == "success"}
    required = {"build"}
    if not required <= successful:
        raise ValueError(f"Recovery run lacks successful build: {sorted(required - successful)}")
    artifacts = json.loads(command("gh", "api", f"repos/{FORK}/actions/runs/{run_id}/artifacts"))["artifacts"]
    if len([item for item in artifacts if item["name"] == "unsigned-fork" and not item["expired"]]) != 1:
        raise ValueError("Recovery run has no unique retained unsigned archive")
    return source


def choose_replacement(upstream, fork, tag):
    match = REVISION.fullmatch(tag)
    if not match or match[2] != "1":
        raise ValueError("Only an explicitly selected revision 1 can be replaced")
    parent = match[1]
    eligible = any(release["tag_name"] == parent and not release["draft"] and not release["prerelease"]
                   for release in upstream)
    existing = any(release["tag_name"] == tag and not release["draft"] for release in fork)
    if not eligible or not existing:
        raise ValueError("Replacement requires a published revision and its stable upstream release")
    return parent, 1, tag


def verify_release_target(fork, tags, tag, commit, replacement):
    draft = next((release for release in fork if release["tag_name"] == tag and release["draft"]), None)
    if draft and draft["target_commitish"] != commit:
        raise ValueError(f"Draft {tag} targets a different commit; resolve the draft manually")
    if not replacement and tag in tags and command("git", "rev-parse", f"{tag}^{{commit}}") != commit:
        raise ValueError(f"Existing tag {tag} targets a different commit")


def main():
    fork = releases(FORK)
    tags = set(command("git", "tag", "--list").splitlines())
    upstream = releases(UPSTREAM)
    replacement = os.environ.get("REPLACEMENT_TAG", "")
    if replacement:
        selected = choose_replacement(upstream, fork, replacement)
    else:
        selected = choose(upstream, fork, tags, os.environ["RELEASE_MODE"] == "revision")
    if selected is None:
        print("All upstream releases are covered.")
        return
    parent, revision, tag = selected
    commit = command("git", "rev-parse", "HEAD")
    archive_commit = commit
    recovery_run = os.environ.get("RECOVERY_RUN_ID", "")
    if recovery_run:
        archive_commit = recovery_commit(recovery_run, commit)
    subprocess.run([
        "git", "fetch", "--no-tags", f"https://github.com/{UPSTREAM}.git",
        f"refs/tags/{parent}:refs/upstream-release/{parent}",
    ], check=True)
    upstream_commit = command("git", "rev-parse", f"refs/upstream-release/{parent}^{{commit}}")
    if subprocess.run(["git", "merge-base", "--is-ancestor", upstream_commit, archive_commit]).returncode:
        print(f"Waiting for upstream sync to incorporate {parent}.")
        return
    if parent in tags and command("git", "rev-parse", f"{parent}^{{commit}}") != upstream_commit:
        raise ValueError(f"Fork's upstream tag {parent} differs from upstream")
    verify_release_target(fork, tags, tag, commit, replacement)
    published_parents = [parent]
    for release in fork:
        match = REVISION.fullmatch(release["tag_name"])
        if match and not release["draft"]:
            published_parents.append(match[1])
    latest_parent = max(published_parents, key=parent_version)
    # Keep the internal build number above prior development and revision-1 installers.
    outputs = {
        "release": "true", "tag": tag, "parent": parent, "commit": commit,
        "archive_commit": archive_commit,
        "previous": previous_fork_tag(fork, tag), "upstream_commit": upstream_commit,
        "recovery_run": recovery_run, "replacement": str(bool(replacement)).lower(),
        "version": tag[1:], "build": build_version(parent, revision),
        "latest": str(parent == latest_parent).lower(),
    }
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        for key, value in outputs.items():
            print(f"{key}={value}", file=output)
    print(f"Planned {tag} from {commit}, based on {parent}.")


if __name__ == "__main__":
    main()
