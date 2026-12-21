#!/usr/bin/env python3
"""Publish only notes that apply to the requested fork tag."""

import subprocess
import sys
from pathlib import Path


def render(tag, parent, commit, previous, upstream_commit, notes):
    heading = f"Based on [upstream {parent}](https://github.com/coder/coder-desktop-macos/releases/tag/{parent})."
    marker = f"<!-- release: {tag} -->"
    if notes.startswith(marker + "\n"):
        changes = notes.removeprefix(marker).strip()
    else:
        base = previous or upstream_commit
        subprocess.run(["git", "merge-base", "--is-ancestor", base, commit], check=True)
        changes = subprocess.check_output(
            ["git", "log", "--first-parent", "--format=- %s (%h)", f"{base}..{commit}"], text=True
        ).strip() or "- Rebuilt the fork against the upstream release."
        changes = "## Changes in this release\n\n" + changes
    if not changes:
        raise ValueError("Release notes must describe this release")
    compare = f"\n\n[Full change history](https://github.com/RicAlexM/coder-desktop-macos/compare/{previous}...{tag})" \
        if previous else ""
    return f"{heading}\n\n{changes}{compare}\n"


if __name__ == "__main__":
    print(render(*sys.argv[1:], Path("FORK-RELEASE-NOTES.md").read_text()), end="")
