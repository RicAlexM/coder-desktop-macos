#!/usr/bin/env python3
"""Trace the application compiler invocations from an untraced Xcode build."""

import argparse
import re
import shlex
import subprocess
import time
from pathlib import Path

TARGETS = {
    ("Coder-Desktop", "Coder Desktop"),
    ("Coder-Desktop", "Coder-DesktopHelper"),
    ("Coder-Desktop", "CoderSDK"),
    ("Coder-Desktop", "VPN"),
    ("Coder-Desktop", "VPNLib"),
    ("Proto", "VPNProto"),
    ("Proto", "MutagenProto"),
}
SOURCE_ROOTS = (
    "Coder-Desktop/Coder-Desktop",
    "Coder-Desktop/Coder-DesktopHelper",
    "Coder-Desktop/CoderSDK",
    "Coder-Desktop/VPN",
    "Coder-Desktop/VPNLib",
    "Coder-Desktop/Proto/Sources",
)


def validated_command(line, target, cwd, swiftc, commands):
    if target in commands:
        raise SystemExit(f"Unexpected duplicate compiler command for {target}")
    command = shlex.split(line.removeprefix("    builtin-SwiftDriver -- "))
    if cwd is None or Path(command[0]).resolve() != swiftc or "-c" not in command:
        raise SystemExit(f"Invalid Swift compiler command for {target}")
    return cwd, command


def compiler_commands(log: Path) -> dict[tuple[str, str], tuple[Path, list[str]]]:
    commands = {}
    target = None
    cwd = None
    swiftc = Path(subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()).resolve()
    for line in log.read_text().splitlines():
        if line.startswith("SwiftDriver "):
            match = re.search(r"\(in target '([^']+)' from project '([^']+)'\)$", line)
            target = (match[2], match[1]) if match else None
            cwd = None
        elif line.startswith("    cd ") and target in TARGETS:
            cwd = Path(shlex.split(line.strip())[1])
        elif line.startswith("    builtin-SwiftDriver -- ") and target in TARGETS:
            commands[target] = validated_command(line, target, cwd, swiftc, commands)
            target = None
    if missing := TARGETS - commands.keys():
        raise SystemExit(f"Missing compiler commands: {sorted(missing)}")
    return commands


def verify_inputs(commands: dict[tuple[str, str], tuple[Path, list[str]]], repo: Path) -> int:
    tracked = subprocess.check_output(
        ["git", "ls-files", "-z", "--", *SOURCE_ROOTS], cwd=repo
    ).decode().split("\0")
    expected = {(repo / path).resolve() for path in tracked if path.endswith(".swift")}
    actual = set()
    for cwd, command in commands.values():
        if not cwd.resolve().is_relative_to(repo):
            raise SystemExit("A compiler working directory is outside the checkout")
        file_lists = [Path(arg[1:]) for arg in command if arg.endswith(".SwiftFileList") and arg.startswith("@")]
        if len(file_lists) != 1:
            raise SystemExit("Missing or ambiguous compiler source file list")
        actual.update(Path(path).resolve() for path in shlex.split(file_lists[0].read_text()))
    if missing := expected - actual:
        raise SystemExit(f"First-party files missing from compiler commands: {sorted(map(str, missing))}")
    return len(expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("repo", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    repo = args.repo.resolve()
    commands = compiler_commands(args.log)
    count = verify_inputs(commands, repo)
    print(f"Verified {count} tracked Swift inputs across {len(commands)} build targets.", flush=True)
    if args.check:
        return
    for (_, target), (cwd, command) in commands.items():
        # Keep Xcode's compiler options and prebuilt-module paths. Removing
        # incremental scheduling forces the compiler to visit every source.
        command = [
            "-j2" if re.fullmatch(r"-j\d+", arg) else arg
            for arg in command
            if arg != "-incremental"
        ]
        # Each frontend batch imports the SDK and dependency modules again.
        # Keep every primary file in a single batch to avoid repeating that
        # work during CodeQL extraction, without changing compilation mode.
        if "-enable-batch-mode" in command:
            if "-driver-batch-count" in command:
                index = command.index("-driver-batch-count")
                command[index + 1] = "1"
            else:
                command.extend(["-driver-batch-count", "1"])
        print(f"Tracing complete compilation of {target}", flush=True)
        started = time.monotonic()
        subprocess.run(command, cwd=cwd, check=True)
        print(f"Finished tracing {target} in {time.monotonic() - started:.1f} seconds.", flush=True)


if __name__ == "__main__":
    main()
