#!/usr/bin/env python3
"""Reuse the Xcode-generated protocol bindings during the Swift CodeQL build."""

import argparse
import json
import shutil
from pathlib import Path


def validated_bindings(source: Path, generator: Path, target: str):
    config_path = source / "grpc-swift-proto-generator-config.json"
    config = json.loads(config_path.read_text())["generate"]
    protos = sorted(source.glob("*.proto"))
    if not protos or not config["messages"]:
        raise SystemExit(f"Missing protocol inputs for {target}")

    expected = {f"{proto.stem}.pb.swift" for proto in protos}
    if config["clients"] or config["servers"]:
        expected.update(f"{proto.stem}.grpc.swift" for proto in protos)
    generated = generator / target / "GRPCProtobufGenerator"
    outputs = {file.name: file for file in generated.glob("*.swift")}
    if set(outputs) != expected or any(
        not file.is_file() or file.stat().st_size == 0 for file in outputs.values()
    ):
        raise SystemExit(f"Generated protocol outputs for {target} are missing or incomplete")
    return config_path, protos, outputs


def prepare(project: Path, derived_data: Path, check_only: bool) -> None:
    package = project / "Proto"
    manifest_path = package / "Package.swift"
    manifest = manifest_path.read_text()
    generator = derived_data / (
        "Build/Intermediates.noindex/BuildToolPluginIntermediates/proto.output"
    )
    bindings = []

    for target in ("VPNProto", "MutagenProto"):
        source = package / "Sources" / target
        config_path, protos, outputs = validated_bindings(source, generator, target)
        print(f"Verified {len(outputs)} generated Swift bindings for {target}", flush=True)
        bindings.append((source, outputs))

        # Only alter the build-tool plug-ins in the temporary CI checkout.
        marker = f'.target(\n            name: "{target}",'
        start = manifest.index(marker) + len(marker)
        plugin = "plugins: [generator]"
        end = manifest.index(plugin, start)
        if ".target(" in manifest[start:end]:
            raise SystemExit(f"Cannot find the generation plug-in for {target}")
        excluded = json.dumps([proto.name for proto in protos] + [config_path.name])
        manifest = manifest[:end] + f"exclude: {excluded}" + manifest[end + len(plugin):]

    if check_only:
        return

    for source, outputs in bindings:
        destination = source / "GeneratedCodeQL"
        destination.mkdir(exist_ok=False)
        for name, file in outputs.items():
            shutil.copy2(file, destination / name)

    manifest_path.write_text(manifest)
    print("Protocol bindings are ready; the traced build will not invoke protoc.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path, help="Path to the Coder-Desktop source directory")
    parser.add_argument("derived_data", type=Path, help="Xcode DerivedData containing generated bindings")
    parser.add_argument("--check", action="store_true", help="Check the cached outputs without editing sources")
    args = parser.parse_args()
    prepare(args.project, args.derived_data, args.check)
