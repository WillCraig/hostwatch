#!/usr/bin/env bash
# Runs the tests with coverage, prints an llvm-cov report, and enforces a line-coverage gate on HostwatchCore.
# Live system adapters (Sources/HostwatchCore/System) are excluded: they wrap the real OS and are covered by
# loopback and smoke tests only. Override the gate with COVERAGE_MIN.
set -euo pipefail
cd "$(dirname "$0")/.."
MIN="${COVERAGE_MIN:-90}"

swift test --enable-code-coverage -Xswiftc -warnings-as-errors

JSON="$(swift test --show-codecov-path)"
mkdir -p coverage

# Human-readable report straight from llvm-cov.
PROFDATA="$(dirname "$JSON")/default.profdata"
BUNDLE="$(find .build -name 'hostwatchPackageTests.xctest' -prune -print -quit 2>/dev/null || true)"
if [[ -n "$BUNDLE" && -f "$PROFDATA" ]]; then
  BIN="$BUNDLE/Contents/MacOS/hostwatchPackageTests"
  xcrun llvm-cov report "$BIN" -instr-profile="$PROFDATA" \
    -ignore-filename-regex='(\.build|Tests|Sources/hostwatch|Sources/HostwatchBar|Sources/HostwatchCore/System)/' \
    | tee coverage/llvm-cov-report.txt
fi

python3 - "$JSON" "$MIN" <<'PY'
import json, sys
path, minimum = sys.argv[1], float(sys.argv[2])
data = json.load(open(path))["data"][0]
covered = total = 0
rows = []
for f in data["files"]:
    name = f["filename"]
    if "/Sources/HostwatchCore/" not in name or "/Sources/HostwatchCore/System/" in name:
        continue
    lines = f["summary"]["lines"]
    covered += lines["covered"]
    total += lines["count"]
    rows.append((lines["percent"], name.split("/Sources/HostwatchCore/")[1]))
pct = 100.0 * covered / total if total else 0.0
for p, n in sorted(rows)[:8]:
    print(f"  lowest: {p:6.1f}%  {n}")
summary = f"HostwatchCore line coverage (excluding live adapters): {pct:.2f}% ({covered}/{total} lines), gate {minimum:.0f}%"
print(summary)
open("coverage/summary.txt", "w").write(summary + "\n")
if pct < minimum:
    print("coverage gate FAILED", file=sys.stderr)
    sys.exit(1)
PY
