#!/usr/bin/env bash
# Builds the Shots and Impact test suites with code coverage, runs them and reports function / line coverage
# of Sources/Shots and Sources/Impact.
# Usage: scripts/coverage.sh [--check]   (--check: fail unless every function is covered)
#        make coverage
# Output (build/coverage/):
#   export.json    llvm-cov export of both suites, input for tools/crap/crap.py
#   report.txt     per-file coverage table
#   uncovered.txt  functions and closures never called
# Exits non-zero when the tests fail, but only after all report files are written.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "${script_dir}/.." && pwd)"
cd "$project_dir"

source "${script_dir}/config.sh"

check=false
[[ "${1:-}" == "--check" ]] && check=true

out="build/coverage"
rm -rf "$out"
mkdir -p "$out"

sdk_path="$(xcrun --show-sdk-path)"

# App sources without their @main entry points (same selection as scripts/test-*.sh).
collect_sources() {
    local file
    while IFS= read -r file; do
        grep -q "@main" "$file" 2>/dev/null || printf '%s\n' "$file"
    done < <(find "$1" -type f -name "*.swift" | sort)
}

shots_sources=()
while IFS= read -r file; do shots_sources+=("$file"); done < <(collect_sources Sources/Shots)
impact_sources=()
while IFS= read -r file; do impact_sources+=("$file"); done < <(collect_sources Sources/Impact)

shots_tests=(
    "Tests/AppTests/AppTests.swift"
    "Tests/AppTests/StressTests.swift"
    "Tests/AppTests/TestMain.swift"
)
while IFS= read -r file; do shots_tests+=("$file"); done < <(find Tests/Shots -type f -name "*.swift" | sort)
impact_tests=(
    "Tests/AppTests/EditorTests.swift"
    "Tests/EditorTestMain.swift"
)
while IFS= read -r file; do impact_tests+=("$file"); done < <(find Tests/Impact -type f -name "*.swift" | sort)

# -Onone: optimised builds inline and merge code, which makes per-function coverage unreliable.
compile() {
    local bin="$1"
    shift
    swiftc -sdk "$sdk_path" \
        -target "$(uname -m)-apple-macos${MIN_MACOS_VERSION}" \
        -Onone \
        -profile-generate -profile-coverage-mapping \
        "$@" \
        -o "$out/$bin"
}

printf '%s\n' "==> Compiling the Shots test suite with coverage instrumentation..."
compile ShotsTests "${shots_sources[@]}" "${shots_tests[@]}"
printf '%s\n' "==> Compiling the Impact test suite with coverage instrumentation..."
compile ImpactTests "${impact_sources[@]}" "${impact_tests[@]}"

status=0
printf '%s\n' "==> Running the Shots test suite..."
LLVM_PROFILE_FILE="$out/shots-%p.profraw" "$out/ShotsTests" >"$out/shots-tests.log" 2>&1 || status=$?
tail -n 3 "$out/shots-tests.log"
printf '%s\n' "==> Running the Impact test suite..."
LLVM_PROFILE_FILE="$out/impact-%p.profraw" "$out/ImpactTests" >"$out/impact-tests.log" 2>&1 || status=$?
tail -n 3 "$out/impact-tests.log"

xcrun llvm-profdata merge -sparse "$out"/*.profraw -o "$out/tests.profdata"

ignore='Tests/|/usr/|\.build/'
cov_args=("$out/ShotsTests" -object "$out/ImpactTests" -instr-profile "$out/tests.profdata" -ignore-filename-regex="$ignore")
all_sources=("${shots_sources[@]}" "${impact_sources[@]}")
xcrun llvm-cov report "${cov_args[@]}" "${all_sources[@]}" >"$out/report.txt"
xcrun llvm-cov export "${cov_args[@]}" -format=text -skip-expansions "${all_sources[@]}" >"$out/export.json"

# Every function with an execution count of 0, demangled, with its file and line.
python3 - "$out/export.json" "$project_dir" >"$out/uncovered.txt" <<'PY'
import json, sys, subprocess
data = json.load(open(sys.argv[1]))
root = sys.argv[2] + "/"
rows = []
for f in data["data"][0]["functions"]:
    if f["count"] == 0 and f["filenames"]:
        path = f["filenames"][0].replace(root, "")
        if path.startswith("Sources/"):
            rows.append((path, f["regions"][0][0], f["name"]))
names = subprocess.run(["xcrun", "swift-demangle", "--simplified", "--compact"], input="\n".join(r[2] for r in rows),
                       capture_output=True, text=True).stdout.splitlines() if rows else []
# Implicit closures (right-hand side of ??, && and ||) are branch coverage, not hand-written functions.
implicit = open(sys.argv[1].replace("export.json", "uncovered-implicit.txt"), "w")
for (path, line, _), name in sorted(zip(rows, names)):
    text = f"{path}:{line}  {name}"
    print(text, file=implicit if "implicit closure" in name else sys.stdout)
PY

printf '\n'
grep -E "^TOTAL" "$out/report.txt" || true
uncovered=$(grep -c . "$out/uncovered.txt" || true)
implicit=$(grep -c . "$out/uncovered-implicit.txt" || true)
printf '%s\n' "Functions and closures never called: ${uncovered}  (list: ${out}/uncovered.txt)"
printf '%s\n' "Short-circuit branches (??, &&, ||) never taken: ${implicit}  (informational: ${out}/uncovered-implicit.txt)"

if [[ "$status" -ne 0 ]]; then
    printf '%s\n' "Error: tests failed (status ${status}); logs: ${out}/shots-tests.log, ${out}/impact-tests.log" >&2
    exit "$status"
fi
if $check && [[ "$uncovered" -ne 0 ]]; then
    printf '%s\n' "Error: ${uncovered} function(s) are not covered by tests." >&2
    exit 1
fi
