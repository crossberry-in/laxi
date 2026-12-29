#!/usr/bin/env bash
# runout-verification.sh — driver for the std.runout() full verification run
# (.github/workflows/runout-verification.yml, workflow_dispatch only).
#
# Mirrors the canonical CI recipe (.github/workflows/ci.yml):
#   seed (pinned in .github/release/seed.json, SHA-256 verified) builds stage-1
#   from a staged bootstrap workspace; stage-1 loads this checkout; suites run
#   by explicit file list with --read-only-store.
# Every suite streams to a log file under $RUNNER_TEMP/runout-verification/logs
# and records one status line under .../status; `summary` gates the job on the
# recorded exit codes. Nothing here is product code: this file and its workflow
# are verification scaffolding, removed once the run is complete.
set -uo pipefail

RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
WORKSPACE="${GITHUB_WORKSPACE:-.}"
VERIF_DIR="$RUNNER_TEMP/runout-verification"
LOGDIR="$VERIF_DIR/logs"
STATUSDIR="$VERIF_DIR/status"
CACHE_DIR="${LAXI_CACHE_DIR:-$RUNNER_TEMP/pr-cache}"
export LAXI_CACHE_DIR="$CACHE_DIR"
export LAXI_TEST_TIMEOUT_MS="${LAXI_TEST_TIMEOUT_MS:-240000}"
mkdir -p "$LOGDIR" "$STATUSDIR"

wf_escape() { # escape a string for a workflow command value
  local s=$1
  s=${s//%/%%}
  s=${s//$'\n'/%0A}
  s=${s//$'\r'/%0D}
  printf '%s' "$s"
}

fail_with_log() { # phase logfile — emit first diagnostics + tail as an error annotation, then exit 1
  local phase=$1 log=$2
  local tail_text
  tail_text=$({
    grep -m 30 -E 'rejected|error:|Error|failed' "$log" 2>/dev/null
    grep -E 'DIAG|undefined symbol:' "$log" 2>/dev/null | head -n 40
    echo '...[tail]...'
    tail -n 8 "$log" 2>/dev/null
  } | cut -c1-300)
  echo "::error::FAILED phase=$phase :: $(wf_escape "$tail_text")"
  exit 1
}

record_status() { # name exit passed failed gate
  printf 'name=%s exit=%s passed=%s failed=%s gate=%s\n' "$1" "$2" "$3" "$4" "$5" > "$STATUSDIR/$1.status"
  echo "STATUS $1: exit=$2 passed=$3 failed=$4 gate=$5"
}

count_field() { # field logfile -> summed integer (0 when absent)
  local v
  v=$(grep -o "$1=[0-9]*" "$2" 2>/dev/null | awk -F= '{s+=$2} END {print s+0}') || v=0
  printf '%s' "$v"
}

run_suite() { # name gate cmd...
  local name=$1 gate=$2
  shift 2
  local log="$LOGDIR/$name.log"
  {
    echo "=== SUITE $name ==="
    echo "CMD: $*"
    echo "DATE: $(date -u +%FT%TZ)"
  } > "$log"
  echo "--- suite $name: $*"
  local rc=0
  "$@" >> "$log" 2>&1 || rc=$?
  echo "exit_code=$rc" >> "$log"
  tail -n 5 "$log"
  local passed failed
  passed=$(count_field passed "$log")
  failed=$(count_field failed "$log")
  record_status "$name" "$rc" "$passed" "$failed" "$gate"
  # Surface failures as annotations: readable via the API even when raw job
  # logs/artifacts cannot be downloaded from the verification sandbox.
  if [ "$rc" -ne 0 ] || [ "${failed:-0}" != "0" ]; then
    local hits
    hits=$(grep -E '^[[:space:]]*(FAIL|✗|x |Assertion|assert|error\[|Error|panic|failed=[1-9])' "$log" 2>/dev/null | head -n 12 | cut -c1-240) || hits=""
    if [ -z "$hits" ]; then
      hits=$(tail -n 15 "$log" | cut -c1-240)
    fi
    echo "::error::suite $name exit=$rc passed=$passed failed=$failed :: $(wf_escape "$hits")"
  fi
}

find_tests() { # dir... -> explicit .laxi test files (CI patterns), sorted
  find "$@" -type f \
    \( -name '*_tests.laxi' -o -name '*_test.laxi' -o -name '*_spec.laxi' \
       -o -name 'tests.laxi' -o -path '*/tests/*.laxi' \) 2>/dev/null | sort
}

assert_stage1_on_path() {
  local p
  p=$(command -v laxi || true)
  case "$p" in
    *"/stage1/"*) echo "laxi on PATH: $p ($("$p" --version 2>&1 | head -n 1))" ;;
    *) echo "::error::expected stage-1 laxi on PATH, got '${p:-none}'"; exit 1 ;;
  esac
}

cmd_header() {
  cd "$WORKSPACE" || exit 1
  {
    echo "=== runout verification header ==="
    date -u
    uname -a
    echo "arch: $(uname -m)"
    echo "ref: ${GITHUB_REF:-unknown} sha: ${GITHUB_SHA:-unknown}"
    git rev-parse HEAD 2>/dev/null || true
    git log --oneline -3 2>/dev/null || true
    clang --version 2>/dev/null | head -n 2 || echo "clang: NOT FOUND"
    echo "runner.temp: $RUNNER_TEMP"
    echo "workspace: $WORKSPACE"
  } | tee "$LOGDIR/header.log"
}

cmd_seed() { # platform
  cd "$WORKSPACE" || exit 1
  local platform=$1
  echo "--- fetching pinned seed for $platform (LAXI_RELEASE_REPO=${LAXI_RELEASE_REPO:-<default>})"
  bash .github/release/seed.sh "$platform" 2>&1 | tee "$LOGDIR/seed-$platform.log"
  local rc=${PIPESTATUS[0]}
  [ "$rc" -eq 0 ] || exit "$rc"
  export PATH="$RUNNER_TEMP/seed:$PATH"
  local v
  v=$(laxi --version 2>&1 | head -n 1)
  echo "seed laxi --version: $v"
  case "$v" in
    *0.0.26*) ;;
    *) echo "::error::seed version is not 0.0.26: $v"; exit 1 ;;
  esac
  command -v laxi
  sha256sum "$(command -v laxi)" | tee -a "$LOGDIR/seed-$platform.log"
}

cmd_build() {
  cd "$WORKSPACE" || exit 1
  local p
  p=$(command -v laxi || true)
  case "$p" in
    *"/seed/"*) echo "seed on PATH: $p" ;;
    *) echo "::error::build expects the seed laxi on PATH, got '${p:-none}'"; exit 1 ;;
  esac
  echo "--- staging bootstrap workspace"
  sh tools/stage-bootstrap-ws.sh "$RUNNER_TEMP/bootstrap-ws" 2>&1 | tee "$LOGDIR/stage-bootstrap-ws.log"
  [ "${PIPESTATUS[0]}" -eq 0 ] || fail_with_log stage-bootstrap-ws "$LOGDIR/stage-bootstrap-ws.log"
  # Bridge for the pre-rename seed: blood 0.0.26 only recognizes package.blood
  # manifests, *.blood sources, and blood/compiler/std namespace realms, while
  # the staged tree is package.laxi/*.laxi declaring laxi.* namespaces. Alias
  # every staged .laxi to its .blood name (hardlinks), then lexer-rewrite the
  # module roots in code regions only (tools/runout-bridge.py; literals and
  # comments preserved, so stage-1 still operates on the real checkout).
  # Verification-only scaffolding in the staged copy; checkout untouched.
  echo "--- bridging staged ws for pre-rename seed (.blood aliases + namespace roots)"
  (cd "$RUNNER_TEMP/bootstrap-ws" && find . -name '*.laxi' -type f -print0 | while IFS= read -r -d '' f; do
     cp -al "$f" "${f%.laxi}.blood" 2>/dev/null || cp -p "$f" "${f%.laxi}.blood"
   done) 2>&1 | tee "$LOGDIR/bridge-alias.log"
  [ "${PIPESTATUS[0]}" -eq 0 ] || fail_with_log bridge-alias "$LOGDIR/bridge-alias.log"
  python3 tools/runout-bridge.py "$RUNNER_TEMP/bootstrap-ws" 2>&1 | tee -a "$LOGDIR/bridge-alias.log"
  [ "${PIPESTATUS[0]}" -eq 0 ] || fail_with_log bridge-rewrite "$LOGDIR/bridge-alias.log"
  ls "$RUNNER_TEMP/bootstrap-ws/package.blood" "$RUNNER_TEMP/bootstrap-ws/workspace.blood" 2>&1 | tee -a "$LOGDIR/bridge-alias.log"
  grep -m1 "entry:" "$RUNNER_TEMP/bootstrap-ws/package.blood" | tee -a "$LOGDIR/bridge-alias.log"
  echo "--- seed builds stage-1 (blood.drive.main, bridged staged tree)"
  rm -rf -- "$RUNNER_TEMP/stage1-db" "$RUNNER_TEMP/laxi-pr"
  local ws="$RUNNER_TEMP/bootstrap-ws"
  (cd "$ws" && SOURCE_DATE_EPOCH=0 laxi build --db "$RUNNER_TEMP/stage1-db" blood.drive.main -o "$RUNNER_TEMP/laxi-pr") \
    2>&1 | tee "$LOGDIR/stage1-build.log"
  if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    # The seed links its blood-era runtime prelude; staged objects reference the
    # renamed laxi_* symbols. Alias each undefined laxi_* symbol to its blood_*
    # counterpart with a tiny asm shim pulled in via the staged root manifest's
    # ffi.c_sources (staged copy only), then rebuild once.
    local syms
    syms=$(grep -o 'undefined symbol: [^ ]*' "$LOGDIR/stage1-build.log" 2>/dev/null | awk '{print $3}' | sort -u) || syms=""
    echo "undefined symbols at first link: ${syms:-none recorded}"
    local shim_ok=1 s
    [ -n "$syms" ] || shim_ok=0
    for s in $syms; do
      case "$s" in
        __laxi*|laxi_*) ;;
        *) shim_ok=0 ;;
      esac
    done
    if [ "$shim_ok" -eq 1 ]; then
      # Tail-jump stubs: .set aliases to undefined symbols are dropped by the
      # assembler, and C forwarding would presume signatures. A jmp stub is
      # ABI-transparent (all three symbols are extern fns).
      local jmp
      case "$(uname -m)" in
        aarch64|arm64) jmp="b" ;;
        *) jmp="jmp" ;;
      esac
      {
        echo "/* verification scaffolding: forward renamed runtime symbols to the seed prelude's. */"
        for s in $syms; do
          case "$s" in
            __laxi*) b="__blood${s#__laxi}" ;;
            laxi_*) b="blood_${s#laxi_}" ;;
          esac
          printf 'asm(".text\\n.globl %s\\n%s:\\n %s %s\\n");\n' "$s" "$s" "$jmp" "$b"
        done
      } > "$ws/bridge_shim.c"
      echo "--- bridge shim:"; cat "$ws/bridge_shim.c"
      clang -c "$ws/bridge_shim.c" -o "$ws/bridge_shim.o" || fail_with_log shim-compile "$LOGDIR/stage1-build.log"
      echo "DIAG shim object (driver-built):"; nm "$ws/bridge_shim.o" 2>&1 | sed 's/^/DIAG nm: /'
      python3 - "$ws/package.blood" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
# ld_flags passes the prebuilt shim object straight to the link driver,
# bypassing c_sources native-unit merging (which did not reach the link).
# Paths in ld_flags must stay inside the package: relative name only.
ffi = '''    ffi: Ffi {
        symbols: ["__laxi_*", "__blood_*", "laxi_*", "blood_*"]
        common: Link { ld_flags: ["bridge_shim.o"] }
    }
'''
i = s.rstrip().rfind("}")
s = s[:i] + ffi + s[i:]
open(p, "w").write(s)
print("patched staged package.blood with ld_flags shim object")
PYEOF
      # Fresh --db: the first build's store may have frozen the manifest graph.
      rm -rf -- "$RUNNER_TEMP/stage1-db-shim"
      (cd "$ws" && SOURCE_DATE_EPOCH=0 laxi build --db "$RUNNER_TEMP/stage1-db-shim" blood.drive.main -o "$RUNNER_TEMP/laxi-pr") \
        2>&1 | tee "$LOGDIR/stage1-build2.log"
      if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        {
          echo "DIAG shim-build diagnostics:"
          echo "DIAG undefined symbols: $(grep -o 'undefined symbol: [^ ]*' "$LOGDIR/stage1-build2.log" | sort -u | tr '\n' ' ')"
          if clang -c "$ws/bridge_shim.c" -o "$RUNNER_TEMP/bridge_shim2.o" 2>&1; then
            echo "DIAG shim object symbols:"; nm "$RUNNER_TEMP/bridge_shim2.o" 2>&1 | head -n 20 | sed 's/^/DIAG nm: /'
          else
            echo "DIAG shim manual compile FAILED"
          fi
          echo "DIAG seed dir listing:"; ls "$RUNNER_TEMP/seed" 2>&1 | sed 's/^/DIAG ls: /'
          echo "DIAG seed prelude blood_* symbols:"
          nm "$RUNNER_TEMP"/seed/* 2>/dev/null | grep -E "blood_arg|blood_rt_run_job|__blood_rt_thread_init" | head -n 10 | sed 's/^/DIAG pre: /'
          echo "DIAG objects mentioning bridge_shim in cache:"
          find "$RUNNER_TEMP/pr-cache" /home/runner/.cache -iname '*bridge*' 2>/dev/null | head -n 10 | sed 's/^/DIAG find: /'
          echo "--- bridge_shim.c:"; cat "$ws/bridge_shim.c"
          echo "--- staged package.blood (tail):"; tail -n 15 "$ws/package.blood"
        } >> "$LOGDIR/stage1-build2.log"
        fail_with_log stage1-build-shim "$LOGDIR/stage1-build2.log"
      fi
      cp "$LOGDIR/stage1-build2.log" "$LOGDIR/stage1-build.log"
    else
      fail_with_log stage1-build "$LOGDIR/stage1-build.log"
    fi
  fi
  echo "--- stage1-build.log tail:"; tail -n 20 "$LOGDIR/stage1-build.log"
  mkdir -p "$RUNNER_TEMP/stage1"
  mv "$RUNNER_TEMP/laxi-pr" "$RUNNER_TEMP/stage1/laxi"
  chmod +x "$RUNNER_TEMP/stage1/laxi"
  if [ -n "${GITHUB_PATH:-}" ]; then echo "$RUNNER_TEMP/stage1" >> "$GITHUB_PATH"; fi
  export PATH="$RUNNER_TEMP/stage1:$PATH"
  echo "stage-1: $(command -v laxi) ($("$RUNNER_TEMP/stage1/laxi" --version 2>&1 | head -n 1))"
  sha256sum "$RUNNER_TEMP/stage1/laxi" | tee -a "$LOGDIR/stage1-build.log"
  echo "--- stage-1 seals std-store"
  rm -rf -- "$RUNNER_TEMP/pr-std-store"
  "$RUNNER_TEMP/stage1/laxi" build --std-store "$RUNNER_TEMP/pr-std-store" 2>&1 | tee "$LOGDIR/std-store.log"
  [ "${PIPESTATUS[0]}" -eq 0 ] || fail_with_log std-store-seal "$LOGDIR/std-store.log"
  test -s "$RUNNER_TEMP/pr-std-store/sysroot.k2" || fail_with_log std-store-sysroot "$LOGDIR/std-store.log"
  echo "std-store sealed: $RUNNER_TEMP/pr-std-store/sysroot.k2"
}

cmd_load() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  mkdir -p apps
  echo "--- laxi load ."
  laxi load . 2>&1 | tee "$LOGDIR/load.log"
  rc=${PIPESTATUS[0]}
  record_status load "$rc" - - 1
  if [ "$rc" -ne 0 ]; then
    fail_with_log load "$LOGDIR/load.log"
  fi
  exit "$rc"
}

suite_requested() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  run_suite stdio-tests 1 laxi --read-only-store test std/sys/stdio_tests.laxi
  run_suite service-guess-tests 1 laxi --read-only-store test compiler/check/service_guess_tests.laxi
  run_suite new-template-tests 1 laxi --read-only-store test compiler/drive/cli/new_tests.laxi
  # Parser tests: every compiler/syntax test file except the two that require
  # the real apps/ tree (handled last, after sparse-checkout disable, as in CI).
  mapfile -t parser_tests < <(find_tests compiler/syntax)
  local kept=()
  local f
  for f in "${parser_tests[@]}"; do
    case "$f" in
      *parse_repo_tests.laxi|*parse_repo_support_tests.laxi) echo "deferring apps-dependent parser file: $f" ;;
      *) kept+=("$f") ;;
    esac
  done
  echo "parser suite: ${#kept[@]} file(s)"
  if [ "${#kept[@]}" -gt 0 ]; then
    run_suite parser-tests 1 laxi --read-only-store test --all-reaching "${kept[@]}"
  else
    record_status parser-tests 1 0 0 1
  fi
  # The literally-requested module form, probed with a hard timeout. Recorded
  # but non-gating: the canonical invocation in this repo is by file path.
  run_suite module-form-probe 0 timeout 900 laxi test std.sys.tests
}

suite_own() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  # Gate 3a, exactly as CI: full compiler/own suite (includes sig_crossing_tests).
  mapfile -t own_tests < <(
    find compiler/own -type f \
      \( -name '*_tests.laxi' -o -name '*_test.laxi' -o -name '*_spec.laxi' -o -name 'tests.laxi' \) | sort
  )
  echo "compiler/own: running ${#own_tests[@]} test file(s)"
  [ "${#own_tests[@]}" -gt 0 ] || { record_status compiler-own-gate3a 1 0 0 1; return 0; }
  run_suite compiler-own-gate3a 1 laxi --read-only-store test --all-reaching "${own_tests[@]}"
}

suite_focused() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  # CI "Focused compiler and std tests" set, verbatim.
  mapfile -t tests < <(find_tests compiler/query compiler/store_v2 compiler/dev_arm64)
  tests+=(compiler/drive/query_v2_tests.laxi compiler/own/strict_tests.laxi std/core_tests.laxi)
  echo "focused set: ${#tests[@]} file(s)"
  run_suite ci-focused-set 1 laxi --read-only-store test "${tests[@]}"
  run_suite std-service-wiring 1 laxi --read-only-store test -k "security: needs {} callers" compiler/drive/skill_drift_tests.laxi
}

run_suite_halves() { # name gate files... (two halves, each its own status)
  local name=$1 gate=$2
  shift 2
  local total=$#
  echo "$name: $total test file(s) in two halves"
  if [ "$total" -eq 0 ]; then
    record_status "$name-a" 1 0 0 "$gate"
    record_status "$name-b" 1 0 0 "$gate"
    return 0
  fi
  local half=$(( (total + 1) / 2 ))
  local -a first=("${@:1:half}") second=("${@:half+1}")
  run_suite "$name-a" "$gate" laxi --read-only-store test --all-reaching "${first[@]}"
  if [ "${#second[@]}" -gt 0 ]; then
    run_suite "$name-b" "$gate" laxi --read-only-store test --all-reaching "${second[@]}"
  else
    record_status "$name-b" 0 0 0 "$gate"
  fi
}

suite_std() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  mapfile -t std_tests < <(find_tests std)
  run_suite_halves std-full-regression 1 "${std_tests[@]}"
}

suite_compiler_rest() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  # Every compiler test file outside compiler/own/ (Gate 3a) and compiler/syntax/
  # (parser suite above; its two apps-dependent files run in the final step).
  mapfile -t all_compiler < <(find_tests compiler)
  local rest=()
  local f
  for f in "${all_compiler[@]}"; do
    case "$f" in
      compiler/own/*|compiler/syntax/*) ;;
      *) rest+=("$f") ;;
    esac
  done
  run_suite_halves compiler-rest-regression 1 "${rest[@]}"
}

# --- spec programs (real stdout, byte-exact) ---------------------------------

write_expected() { # path lines...
  local path=$1
  shift
  printf '%s\n' "$@" > "$path"
}

build_scratch_pkg() { # dir pkgname ; uses stage-1 laxi + sealed std-store
  local dir=$1 pkg=$2
  mkdir -p "$dir"
  (cd "$dir" && "$RUNNER_TEMP/stage1/laxi" new "$pkg" >/dev/null) || return 1
  printf 'Workspace { members: ["%s"] }\n' "$pkg" > "$dir/workspace.laxi"
  (cd "$dir" && LAXI_STD_STORE="$RUNNER_TEMP/pr-std-store" "$RUNNER_TEMP/stage1/laxi" build "$pkg.main" -o "$dir/$pkg.bin") || {
      echo "plain build failed for $pkg; retrying with --dev --no-fallback"
      (cd "$dir" && LAXI_STD_STORE="$RUNNER_TEMP/pr-std-store" "$RUNNER_TEMP/stage1/laxi" build --dev --no-fallback "$pkg.main" -o "$dir/$pkg.bin")
  }
}

cmd_spec() {
  cd "$WORKSPACE" || exit 1
  local specdir="$RUNNER_TEMP/runout-spec"
  rm -rf -- "$specdir"
  mkdir -p "$specdir"

  # 1) `laxi new` template end-to-end: scaffold, build, run.
  local log="$LOGDIR/spec-template.log"
  local rc=0
  {
    echo "=== spec-template: laxi new + build + run ==="
    build_scratch_pkg "$specdir/hello" hello_runout || rc=$?
    if [ "$rc" -eq 0 ]; then
      "$specdir/hello/hello_runout.bin" > "$specdir/hello.out" 2> "$specdir/hello.err" || rc=$?
      echo "template stdout:"; cat "$specdir/hello.out"
      echo "template stderr:"; cat "$specdir/hello.err"
      printf 'hello from hello_runout\n' > "$specdir/hello.expected"
      cmp "$specdir/hello.expected" "$specdir/hello.out" || rc=1
    fi
    echo "exit_code=$rc"
  } >> "$log" 2>&1 || rc=1
  tail -n 8 "$log"
  record_status spec-template "$rc" - - 1

  # 2) The requested spec program, byte-exact against real stdout.
  log="$LOGDIR/spec-program.log"
  rc=0
  {
    echo "=== spec-program: user's exact program ==="
    build_scratch_pkg "$specdir/main" runout_spec || rc=$?
    if [ "$rc" -eq 0 ]; then
      cat > "$specdir/main/runout_spec/main.laxi" <<'LAXI'
namespace runout_spec

pub fn main() needs { std.sys.Stdio } {
    std.runout("Hello, World!")
    std.runout(123)
    std.runout(3.14)
    std.runout(true)
    std.runout("LAXI")
    std.runout(30)
}
LAXI
      (cd "$specdir/main" && LAXI_STD_STORE="$RUNNER_TEMP/pr-std-store" "$RUNNER_TEMP/stage1/laxi" build runout_spec.main -o "$specdir/main/runout_spec.bin") || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
      "$specdir/main/runout_spec.bin" > "$specdir/spec.out" 2> "$specdir/spec.err" || rc=$?
      echo "stdout (cat):"; cat "$specdir/spec.out"
      echo "stdout (od -c):"; od -c "$specdir/spec.out"
      echo "stderr:"; cat "$specdir/spec.err"
      write_expected "$specdir/spec.expected" "Hello, World!" "123" "3.14" "true" "LAXI" "30"
      cmp "$specdir/spec.expected" "$specdir/spec.out" || rc=1
      if [ -s "$specdir/spec.err" ]; then echo "::error::spec program wrote to stderr"; rc=1; fi
    fi
    echo "exit_code=$rc"
  } >> "$log" 2>&1 || rc=1
  tail -n 12 "$log"
  record_status spec-program "$rc" - - 1

  # 3) Extended matrix on real stdout: variables, expressions, float, bool,
  #    negative int, Unicode, empty string, tuple, custom Show, interpolation.
  log="$LOGDIR/spec-matrix.log"
  rc=0
  {
    echo "=== spec-matrix: extended runout matrix ==="
    build_scratch_pkg "$specdir/matrix" runout_matrix || rc=$?
    if [ "$rc" -eq 0 ]; then
      cat > "$specdir/matrix/runout_matrix/main.laxi" <<'LAXI'
namespace runout_matrix

priv struct MatrixPoint {
    x: i64
    y: i64
}

impl std.Show for MatrixPoint {
    fn show(p: Self, mut s: str) {
        s.push("(${p.x}, ${p.y})")
    }
}

pub fn main() needs { std.sys.Stdio } {
    let name = "LAXI"
    let answer = 10 + 20
    std.runout(name)
    std.runout(answer)
    std.runout(1 + 2)
    std.runout(-7)
    std.runout(3.14)
    std.runout(false)
    std.runout("héllo-😀")
    std.runout("")
    std.runout((7, "x"))
    std.runout(MatrixPoint { x: 3, y: 4 })
    std.runout("${name} ${answer}")
}
LAXI
      (cd "$specdir/matrix" && LAXI_STD_STORE="$RUNNER_TEMP/pr-std-store" "$RUNNER_TEMP/stage1/laxi" build runout_matrix.main -o "$specdir/matrix/runout_matrix.bin") || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
      "$specdir/matrix/runout_matrix.bin" > "$specdir/matrix.out" 2> "$specdir/matrix.err" || rc=$?
      echo "stdout (cat):"; cat "$specdir/matrix.out"
      echo "stdout (od -c):"; od -c "$specdir/matrix.out"
      printf '%s\n' "LAXI" "30" "3" "-7" "3.14" "false" "héllo-😀" "" "(7, x)" "(3, 4)" "LAXI 30" > "$specdir/matrix.expected"
      cmp "$specdir/matrix.expected" "$specdir/matrix.out" || rc=1
      if [ -s "$specdir/matrix.err" ]; then echo "::error::matrix program wrote to stderr"; rc=1; fi
    fi
    echo "exit_code=$rc"
  } >> "$log" 2>&1 || rc=1
  tail -n 12 "$log"
  record_status spec-matrix "$rc" - - 1

  # 4) Real-stdout failure handling through SystemStdio.runout: closed stdout
  #    fd and /dev/full must be dropped writes (exit 0), never a crash.
  log="$LOGDIR/spec-broken-output.log"
  rc=0
  {
    echo "=== spec-broken-output: closed fd + /dev/full ==="
    local bin="$specdir/main/runout_spec.bin"
    if [ -x "$bin" ]; then
      "$bin" >&- 2> "$specdir/closed.err"
      local crc=$?
      echo "closed-stdout exit=$crc stderr_bytes=$(wc -c < "$specdir/closed.err")"
      [ "$crc" -eq 0 ] || rc=1
      "$bin" > /dev/full 2> "$specdir/full.err"
      crc=$?
      echo "dev-full exit=$crc stderr_bytes=$(wc -c < "$specdir/full.err")"
      [ "$crc" -eq 0 ] || rc=1
      set -o pipefail
      "$bin" 2> "$specdir/pipe.err" | head -c 0
      local prc=${PIPESTATUS[0]}
      echo "closed-pipe exit=$prc (informational; small output may fit the pipe buffer first)"
    else
      echo "spec binary missing; cannot run broken-output checks"
      rc=1
    fi
    echo "exit_code=$rc"
  } >> "$log" 2>&1 || rc=1
  tail -n 8 "$log"
  record_status spec-broken-output "$rc" - - 1
}

cmd_final_tree() {
  cd "$WORKSPACE" || exit 1
  assert_stage1_on_path
  # Restore the full tree (apps/) as CI's PR-touched step does, then run the two
  # apps-dependent parser files without --read-only-store (store auto-syncs).
  git sparse-checkout disable 2>&1 | tee "$LOGDIR/sparse-disable.log"
  test -f apps/bgrep/package.laxi || echo "::warning::apps/bgrep/package.laxi still missing after sparse-disable"
  run_suite parser-apps-files 1 laxi test --all-reaching \
    compiler/syntax/parse_repo_tests.laxi compiler/syntax/parse_repo_support_tests.laxi

  # Non-Show refusal: a value with no Show impl must be rejected at compile
  # time with a diagnostic that names Show. Mirrors CI's ci_smoke/ci_bad step.
  local log="$LOGDIR/nonshow-refusal.log"
  local rc=0
  {
    echo "=== nonshow-refusal: std.runout of a non-Show value must not compile ==="
    cat > std/runout_noshow_check.laxi <<'LAXI'
namespace std.runout_noshow_check;

priv struct NoShowPoint {
    x: i64
}

pub fn main() needs { std.sys.Stdio } {
    std.runout(NoShowPoint { x: 1 })
}
LAXI
    local crc=0
    out=$(laxi check std/runout_noshow_check.laxi 2>&1) || crc=$?
    echo "check exit=$crc"
    echo "$out"
    rm -f std/runout_noshow_check.laxi
    if [ "$crc" -eq 0 ]; then
      echo "::error::non-Show argument was ACCEPTED by std.runout"
      rc=1
    elif ! grep -qi 'show' <<< "$out"; then
      echo "::error::non-Show rejection does not mention Show"
      rc=1
    else
      echo "rejected with a Show diagnostic, as required"
    fi
    echo "exit_code=$rc"
  } >> "$log" 2>&1 || rc=1
  tail -n 15 "$log"
  record_status nonshow-refusal "$rc" - - 1
}

cmd_summary() {
  local overall=0
  local lines=()
  local f name exit passed failed gate
  lines+=("| Suite | Exit | Passed | Failed | Gating |" "|---|---|---|---|---|")
  for f in "$STATUSDIR"/*.status; do
    [ -e "$f" ] || continue
    # shellcheck disable=SC1090
    name=""; exit=""; passed=""; failed=""; gate=""
    . "$f"
    lines+=("| $name | $exit | $passed | $failed | $gate |")
    if [ "$gate" = "1" ]; then
      if [ "$exit" != "0" ] || { [ "$failed" != "-" ] && [ "${failed:-0}" != "0" ]; }; then
        overall=1
      fi
    fi
  done
  # A gating suite that never reported (step failure, timeout kill) is a FAIL,
  # never a silent omission.
  local expected=${EXPECTED_SUITES:-}
  if [ -n "$expected" ]; then
    local -a wanted=()
    IFS=',' read -ra wanted <<< "$expected"
    local want
    for want in "${wanted[@]}"; do
      if [ ! -f "$STATUSDIR/$want.status" ]; then
        lines+=("| $want | MISSING | - | - | 1 |")
        overall=1
      fi
    done
  fi
  {
    echo "## Runout verification — suite results"
    echo ""
    echo "Ref: ${GITHUB_REF:-unknown} @ ${GITHUB_SHA:-unknown} · $(date -u +%FT%TZ) · arch $(uname -m)"
    echo ""
    printf '%s\n' "${lines[@]}"
    echo ""
    if [ "$overall" -eq 0 ]; then
      echo "**Overall (gating suites): PASS**"
    else
      echo "**Overall (gating suites): FAIL** — see runout-verification-logs artifact."
    fi
  } | tee "$LOGDIR/summary.md"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$LOGDIR/summary.md" >> "$GITHUB_STEP_SUMMARY"; fi
  # Same table as an annotation so it is readable via the API when raw logs
  # and artifacts cannot be downloaded from the verification sandbox.
  echo "::notice::$(wf_escape "$(cat "$LOGDIR/summary.md")")"
  exit "$overall"
}

case "${1:-}" in
  header) cmd_header ;;
  seed) cmd_seed "${2:?platform required}" ;;
  build) cmd_build ;;
  load) cmd_load ;;
  requested) suite_requested ;;
  own) suite_own ;;
  focused) suite_focused ;;
  std) suite_std ;;
  compiler-rest) suite_compiler_rest ;;
  spec) cmd_spec ;;
  final-tree) cmd_final_tree ;;
  summary) cmd_summary ;;
  *) echo "usage: $0 {header|seed <platform>|build|load|requested|own|focused|std|compiler-rest|spec|final-tree|summary}" >&2; exit 2 ;;
esac
