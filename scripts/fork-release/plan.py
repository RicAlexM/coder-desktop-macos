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
    parent = pending[0] if pending else (parents[-1] if manual else None)
    if parent is None:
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


def main():
    fork = releases(FORK)
    tags = set(command("git", "tag", "--list").splitlines())
    selected = choose(releases(UPSTREAM), fork, tags, os.environ["RELEASE_MODE"] == "revision")
    if selected is None:
        print("All upstream releases are covered.")
        return
    parent, revision, tag = selected
    commit = command("git", "rev-parse", "HEAD")
    subprocess.run([
        "git", "fetch", "--no-tags", f"https://github.com/{UPSTREAM}.git",
        f"refs/tags/{parent}:refs/upstream-release/{parent}",
    ], check=True)
    upstream_commit = command("git", "rev-parse", f"refs/upstream-release/{parent}^{{commit}}")
    if subprocess.run(["git", "merge-base", "--is-ancestor", upstream_commit, commit]).returncode:
        print(f"Waiting for upstream sync to incorporate {parent}.")
        return
    if parent in tags and command("git", "rev-parse", f"{parent}^{{commit}}") != upstream_commit:
        raise ValueError(f"Fork's upstream tag {parent} differs from upstream")
    draft = next((release for release in fork if release["tag_name"] == tag and release["draft"]), None)
    if draft and draft["target_commitish"] != commit:
        raise ValueError(f"Draft {tag} targets a different commit; resolve the draft manually")
    if tag in tags and command("git", "rev-parse", f"{tag}^{{commit}}") != commit:
        raise ValueError(f"Existing tag {tag} targets a different commit")
    # Keep the internal build number above previous development builds.
    outputs = {
        "release": "true", "tag": tag, "parent": parent, "commit": commit,
        "version": tag[1:], "build": f"{parent[1:]}.{10000 + revision}",
        "latest": str(parent == max(
            [parent, *(m[1] for t in {r["tag_name"] for r in fork if not r["draft"]}
                       if (m := REVISION.fullmatch(t)))], key=parent_version
        )).lower(),
    }
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        for key, value in outputs.items():
            print(f"{key}={value}", file=output)
    print(f"Planned {tag} from {commit}, based on {parent}.")


if __name__ == "__main__":
    main()
