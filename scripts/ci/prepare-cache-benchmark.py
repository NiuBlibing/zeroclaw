#!/usr/bin/env python3
"""Generate fork-only instrumentation from the actual source Dockerfiles."""

import json
from pathlib import Path
import re
import shutil
import sys


layout, strategy = sys.argv[1:]
assert layout in {"native", "explicit"}
assert strategy in {"rm", "clean-selected", "clean-workspace"}
source = Path("Dockerfile.debian" if layout == "native" else "Dockerfile")
dockerfile = source.read_text()
output = Path("bench-generated")
output.mkdir(exist_ok=True)

# Preserve the exact legacy cleanup and actual cargo build invocation. Never
# reconstruct their package globs, feature list, profile, or target by hand.
pattern = re.compile(
    r"(?P<cleanup>rm -rf target/.*?)(?: && \\\n)"
    r"(?P<build>    if \[ -n \"\$ZEROCLAW_CARGO_FLAGS\" \]; then \\\n.*?    fi) && \\\n",
    re.DOTALL,
)
matches = list(pattern.finditer(dockerfile))
assert len(matches) == 1, f"Expected exactly one real-source cleanup in {source}"
match = matches[0]
cleanup = match["cleanup"].replace("\\\n", " ")
build = match["build"].replace("\\\n", "\n")
assert build.count("cargo build --release --locked") == 2
build = build.replace(
    "cargo build --release --locked",
    "cargo build --release --locked --message-format=json-render-diagnostics",
)
(output / "cleanup.sh").write_text("set -eu\n" + cleanup + "\n")
(output / "build.sh").write_text("set -eu\n" + build + "\n")
(output / "config.json").write_text(
    json.dumps({"layout": layout, "strategy": strategy, "dockerfile": str(source)})
)
shutil.copyfile("scripts/ci/benchmark-stub-cleanup.py", output / "benchmark.py")

# Capture prefetch artifact receipts, without changing its flags or graph.
prefix = dockerfile[: match.start()]
prefetch_start = prefix.index("# 1. Copy manifests")
prefetch_end = prefix.index("RUN rm -rf src benches crates xtask tools/fill-translations")
prefetch = prefix[prefetch_start:prefetch_end]
prefetch, count = re.subn(
    r"(cargo build --release --locked[^;\n]*)(; \\\n)",
    r"\1 --message-format=json-render-diagnostics > /app/cache-prefetch.jsonl\2",
    prefetch,
)
assert count == 2, f"Expected two prefetch build branches in {source}, got {count}"
prefix = prefix[:prefetch_start] + prefetch + prefix[prefetch_end:]
dockerfile = (
    prefix
    + "python3 /opt/cache-benchmark/benchmark.py && \\\n"
    + dockerfile[match.end():]
)

# Instrument only the source builder, leaving the frontend build untouched.
builder = dockerfile.index(" AS builder\n")
workdir = dockerfile.index("WORKDIR /app\n", builder) + len("WORKDIR /app\n")
dockerfile = (
    dockerfile[:workdir]
    + "RUN command -v python3 || (apt-get update && apt-get install -y --no-install-recommends python3)\n"
    + dockerfile[workdir:]
)
real_run = dockerfile.rfind("RUN --mount=", 0, dockerfile.index("python3 /opt/cache-benchmark/benchmark.py"))
dockerfile = (
    dockerfile[:real_run]
    + "COPY bench-generated/ /opt/cache-benchmark/\n"
    + dockerfile[real_run:]
)
dockerfile += (
    "\nFROM scratch AS benchmark-results\n"
    "COPY --from=builder /app/benchmark-results/ /\n"
)
(output / "Dockerfile").write_text(dockerfile)
print(f"Benchmark: {source}, {strategy}; exact cleanup follows:\n{cleanup}")
