#!/usr/bin/env bash
#
# mayhem/test.sh — RUN requests' pytest suite and emit CTRF.
# build.sh already installed the project + pytest into /opt/toolchains/python/venv.
set -uo pipefail

[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
SRC="${SRC:-/mayhem}"
cd "$SRC"

emit_ctrf() {
    local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
    local tests=$(( passed + failed + skipped + pending + other ))
    cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
    printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
        "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
    [ "$failed" -eq 0 ]
}

VENV="${REQUESTS_VENV:-/opt/toolchains/python/venv}"
PY="$VENV/bin/python"
if [ ! -x "$PY" ]; then
    echo "test.sh: venv python missing at $PY — build.sh must run first" >&2
    emit_ctrf "pytest" 0 1 0
    exit 1
fi

JUNIT="$(mktemp /tmp/requests-junit.XXXXXX.xml)"
set +e
"$PY" -m pytest tests/ \
  -p no:cacheprovider \
  -q --no-header \
  --junit-xml="$JUNIT"
set -e

read -r P F S < <("$PY" - "$JUNIT" <<'PY'
import sys, xml.etree.ElementTree as ET
path = sys.argv[1]
try:
    root = ET.parse(path).getroot()
except Exception:
    print("0 1 0"); sys.exit(0)
suites = root.findall("testsuite") or ([root] if root.tag == "testsuite" else [])
tests = errors = failures = skipped = 0
for s in suites:
    tests   += int(s.get("tests", 0))
    errors  += int(s.get("errors", 0))
    failures+= int(s.get("failures", 0))
    skipped += int(s.get("skipped", 0))
failed = errors + failures
passed = tests - failed - skipped
if passed < 0:
    passed = 0
print(f"{passed} {failed} {skipped}")
PY
)
rm -f "$JUNIT"

emit_ctrf "pytest" "${P:-0}" "${F:-1}" "${S:-0}"
