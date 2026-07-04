#!/usr/bin/env bash
#
# mayhem/build.sh — build requests Atheris fuzz harnesses (PyInstaller onefile ELFs) + test oracle.
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem.
#
# AIR-GAPPED CONTRACT (SPEC §6.2 item 9 / §6.5): the PATCH tier re-runs THIS script OFFLINE.
set -euo pipefail

[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC MAYHEM_JOBS COVERAGE_FLAGS

SRC="${SRC:-/mayhem}"
cd "$SRC"

PY_PREFIX=/opt/toolchains/python
WHEELHOUSE="$PY_PREFIX/wheelhouse"
VENV="$PY_PREFIX/venv"
PY="$(command -v python3)"

graft_dwarf() {
  local bin="$1"
  # shellcheck disable=SC2086
  $CC -c $DEBUG_FLAGS "$SRC/mayhem/asan_defaults.c" -o /tmp/dwarf_anchor.o
  for sect in .debug_info .debug_abbrev .debug_line .debug_str; do
    if objcopy --dump-section "${sect}=/tmp/dwarf_sect.bin" /tmp/dwarf_anchor.o 2>/dev/null; then
      objcopy --add-section "${sect}=/tmp/dwarf_sect.bin" \
        --set-section-flags "${sect}=alloc,merge,debug" "$bin" /tmp/bin_grafted
      mv /tmp/bin_grafted "$bin"
    fi
  done
}

pip_install() {
  local attempt rc
  for attempt in 1 2 3 4 5; do
    "$@" && return 0
    rc=$?
    echo "build.sh: pip install attempt ${attempt} failed (rc=${rc}); retrying" >&2
    sleep 1
  done
  return "${rc:-1}"
}

# ── 1) Wheelhouse (online first pass; offline re-run) ───────────────────────────────────
mkdir -p "$WHEELHOUSE"
if ls "$WHEELHOUSE"/atheris-*.whl >/dev/null 2>&1 && ls "$WHEELHOUSE"/pyinstaller-*.whl >/dev/null 2>&1; then
  echo ">> wheelhouse already populated — reusing (air-gapped re-run path)"
else
  echo ">> populating wheelhouse (online) at $WHEELHOUSE"
  "$PY" -m pip download --dest "$WHEELHOUSE" \
    atheris pyinstaller pytest requests-mock setuptools wheel pip \
    pytest-httpbin httpbin trustme werkzeug PySocks
  "$PY" -m pip download --dest "$WHEELHOUSE" --prefer-binary ".[socks]"
fi

# ── 2) Test oracle: clean venv (no sanitizers) ──────────────────────────────────────────
if [ -x "$VENV/bin/python3" ] && "$VENV/bin/python3" -c "import requests, pytest" 2>/dev/null; then
  echo ">> test venv already ready — skipping"
else
  echo ">> installing requests + pytest for test oracle (clean)"
  python3 -m venv --copies "$VENV"
  pip_install "$VENV/bin/pip" install --upgrade pip setuptools wheel
  (
    unset CFLAGS CXXFLAGS LDFLAGS
    pip_install "$VENV/bin/pip" install --no-index --find-links="$WHEELHOUSE" \
      ".[socks]" pytest pytest-httpbin httpbin trustme 2>/dev/null \
      || pip_install "$VENV/bin/pip" install ".[socks]" pytest pytest-httpbin httpbin trustme
  )
fi

# ── 3) Fuzz build: atheris + PyInstaller onefile ELFs ───────────────────────────────────
build_pyinstaller_fuzz() {
  local harness="$1"
  local outname="$2"
  local extra_hidden=("${@:3}")

  if [ -x "/mayhem/${outname}" ] && [ -x /mayhem/fuzz-venv/bin/python3 ] \
      && /mayhem/fuzz-venv/bin/python3 -c "import atheris" 2>/dev/null; then
    echo ">> /mayhem/${outname} already built — skipping"
    return 0
  fi

  echo ">> building /mayhem/${outname} PyInstaller ELF from ${harness}"
  if [ ! -x /mayhem/fuzz-venv/bin/python3 ]; then
    python3 -m venv /mayhem/fuzz-venv
    pip_install /mayhem/fuzz-venv/bin/pip install --upgrade pip setuptools wheel
  fi

  export CFLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS" CXXFLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS" LDFLAGS="$SANITIZER_FLAGS"
  pip_install /mayhem/fuzz-venv/bin/pip install --no-index --find-links="$WHEELHOUSE" \
    atheris pyinstaller requests-mock 2>/dev/null \
    || pip_install /mayhem/fuzz-venv/bin/pip install atheris pyinstaller requests-mock
  pip_install /mayhem/fuzz-venv/bin/pip install --no-index --find-links="$WHEELHOUSE" . 2>/dev/null \
    || pip_install /mayhem/fuzz-venv/bin/pip install .

  # shellcheck disable=SC2086
  $CC -shared -fPIC $DEBUG_FLAGS -o /mayhem/asan_defaults.so "$SRC/mayhem/asan_defaults.c"

  local hidden_args=()
  for h in "${extra_hidden[@]}"; do hidden_args+=(--hidden-import "$h"); done

  /mayhem/fuzz-venv/bin/pyinstaller \
    --distpath /tmp/pyinst-out \
    --workpath /tmp/pyinst-work \
    --specpath /tmp/pyinst-spec \
    --onefile \
    --name "$outname" \
    --paths "$SRC/mayhem" \
    --collect-all requests \
    --collect-all requests_mock \
    "${hidden_args[@]}" \
    --add-binary /mayhem/asan_defaults.so:. \
    "$SRC/mayhem/${harness}"

  install -m 0755 "/tmp/pyinst-out/${outname}" "/mayhem/${outname}"
  graft_dwarf "/mayhem/${outname}"
}

build_pyinstaller_fuzz fuzz_server.py fuzz_server.pkg
build_pyinstaller_fuzz fuzz_requests.py fuzz_requests requests_mock

echo ">> build.sh complete"
ls -la /mayhem/fuzz_server.pkg /mayhem/fuzz_requests
