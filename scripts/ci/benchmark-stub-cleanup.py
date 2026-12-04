#!/usr/bin/env python3
"""Measure real workspace invalidation inside the canonical source builder."""

import json
import os
from pathlib import Path
import subprocess
import time


def messages(path):
    result = []
    for line in path.read_text().splitlines():
        try:
            result.append(json.loads(line))
        except json.JSONDecodeError:
            pass
    return result


def snapshot():
    result = {}
    for directory, _, filenames in os.walk("target"):
        for filename in filenames:
            path = Path(directory, filename)
            if path.is_symlink():
                continue
            stat = path.stat()
            result[str(path.resolve())] = (stat.st_size, stat.st_mtime_ns)
    return result


def artifact_receipts(events, workspace):
    result = {}
    for event in events:
        if event.get("reason") != "compiler-artifact":
            continue
        if event["package_id"] in workspace:
            continue
        for filename in event["filenames"]:
            path = Path(filename)
            if path.is_file():
                stat = path.stat()
                result[str(path.resolve())] = (stat.st_size, stat.st_mtime_ns)
    return result


def build_counts(events, workspace):
    counts = {"workspace": {"fresh": 0, "compiled": 0}, "external": {"fresh": 0, "compiled": 0}}
    compiled = []
    for event in events:
        if event.get("reason") != "compiler-artifact":
            continue
        group = "workspace" if event["package_id"] in workspace else "external"
        counts[group]["fresh" if event["fresh"] else "compiled"] += 1
        if not event["fresh"]:
            compiled.append({"package": event["package_id"], "target": event["target"]["name"], "group": group})
    return counts, compiled


config = json.loads(Path("/opt/cache-benchmark/config.json").read_text())
output = Path("/app/benchmark-results")
output.mkdir(exist_ok=True)
metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--offline", "--locked", "--no-deps", "--format-version", "1",
]))
workspace = set(metadata["workspace_members"])
packages = [package for package in metadata["packages"] if package["id"] in workspace]
selected = [
    package["name"] for package in packages
    if package["name"] == "zeroclaw"
    or package["name"].startswith("zeroclaw-")
    or package["name"] in {"zerocode", "xtask", "fill-translations"}
]
package_names = selected if config["strategy"] == "clean-selected" else [package["name"] for package in packages]
clean_command = ["cargo", "clean", "--release"]
if os.environ.get("RUST_TARGET"):
    clean_command += ["--target", os.environ["RUST_TARGET"]]
for name in sorted(package_names):
    clean_command += ["-p", name]
if config["strategy"] == "rm":
    clean_command = ["bash", "/opt/cache-benchmark/cleanup.sh"]

result = {
    **config,
    "rust": subprocess.check_output(["rustc", "--version"], text=True).strip(),
    "cargo": subprocess.check_output(["cargo", "--version"], text=True).strip(),
    "target": os.environ.get("RUST_TARGET", "native"),
    "features": os.environ.get("ZEROCLAW_CARGO_FLAGS", ""),
    "cleanup_command": clean_command,
    "workspace_packages": sorted(package["name"] for package in packages),
    "passes": [],
}
prefetch = Path("/app/cache-prefetch.jsonl")
events = messages(prefetch)
(output / "prefetch.jsonl").write_text(prefetch.read_text())
result["prefetch_artifacts"], _ = build_counts(events, workspace)

for phase in ["stub-to-real", "warm-real-rebuild"]:
    before = snapshot()
    external = artifact_receipts(events, workspace)
    start = time.monotonic()
    print(f"BENCH_CLEAN {phase}: {clean_command}", flush=True)
    subprocess.run(clean_command, check=True)
    cleanup_seconds = time.monotonic() - start
    after = snapshot()
    removed = {path: stat for path, stat in before.items() if path not in after}
    lost_external = {path: stat for path, stat in external.items() if after.get(path) != stat}
    (output / f"{phase}-removed-files.json").write_text(json.dumps(removed, indent=2))
    (output / f"{phase}-lost-external.json").write_text(json.dumps(lost_external, indent=2))

    start = time.monotonic()
    print(f"BENCH_BUILD {phase}", flush=True)
    with (output / f"{phase}-build.jsonl").open("w") as log:
        completed = subprocess.run(["bash", "/opt/cache-benchmark/build.sh"], stdout=log)
    build_seconds = time.monotonic() - start
    events = messages(output / f"{phase}-build.jsonl")
    counts, compiled = build_counts(events, workspace)
    (output / f"{phase}-compiled.json").write_text(json.dumps(compiled, indent=2))
    after_build = snapshot()
    changed_external = {path: stat for path, stat in external.items() if after_build.get(path) != stat}
    row = {
        "phase": phase,
        "cleanup_seconds": round(cleanup_seconds, 3),
        "build_seconds": round(build_seconds, 3),
        "build_exit": completed.returncode,
        "cache_before_files": len(before),
        "cache_before_bytes": sum(stat[0] for stat in before.values()),
        "removed_files": len(removed),
        "removed_bytes": sum(stat[0] for stat in removed.values()),
        "external_artifact_files_before": len(external),
        "external_artifact_bytes_before": sum(stat[0] for stat in external.values()),
        "external_artifact_files_lost_by_cleanup": len(lost_external),
        "external_artifact_bytes_lost_by_cleanup": sum(stat[0] for stat in lost_external.values()),
        "external_artifact_files_changed_after_build": len(changed_external),
        "artifacts": counts,
    }
    result["passes"].append(row)
    (output / "result.json").write_text(json.dumps(result, indent=2))
    print("BENCH_RESULT " + json.dumps(row), flush=True)
    if completed.returncode:
        for event in events:
            if event.get("reason") == "compiler-message":
                print(event["message"].get("rendered", ""), flush=True)
        raise SystemExit(completed.returncode)
    profile = Path("target") / (os.environ["RUST_TARGET"] if os.environ.get("RUST_TARGET") else "") / "release"
    for binary in ["zeroclaw", "zerocode"]:
        assert (profile / binary).stat().st_size >= 1_000_000, f"Stub binary: {binary}"

print("BENCH_COMPLETE " + json.dumps(result), flush=True)
