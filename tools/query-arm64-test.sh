#!/bin/sh
# Run with a self-built compiler and a sealed, matching std-store.
set -eu
: "${LAXI_COMPILER:?absolute path to laxi-dev}" "${LAXI_STD_STORE:?sealed std-store}"
test "$(uname -sm)" = "Darwin arm64" || { echo "query-arm64-test: needs Darwin arm64, got $(uname -sm)" >&2; exit 1; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/laxi-fusion.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
"$LAXI_COMPILER" new demo >/dev/null
printf 'Workspace { members: ["demo"] }\n' >workspace.laxi
export LAXI_DEV_BACKEND=arm64 LAXI_DEV_STRICT=1
export LAXI_DEV_STATS="$tmp/stats"
b() { "$LAXI_COMPILER" --db "$tmp/db" "$@"; }
mkdir db
b check
cp db/k2/HEAD before
cp db/k2-cache/HEAD seal
build() {
    rm -f stats
    b build --dev --no-fallback demo.main -o "$tmp/live"
    grep -q "^backend=arm64 mode=$1" stats
    codesign --verify --strict live
    test "$(./live)" = "hello from $2"
}
build cold demo
if (LAXI_DEV_STRICT=0 b build --dev --no-fallback --opt 2 demo.main -o "$tmp/bad") >"$tmp/bad.err" 2>&1; then exit 1; fi
grep -q -- '--no-fallback' "$tmp/bad.err"
test ! -e "$tmp/bad"
test "$LAXI_DEV_STRICT" = 1
sed -i '' 's/hello from demo/hello from edit/g' demo/main.laxi
build 'patch route=query' edit
cp live good
sed -i '' 's/greet() -> str/greet() -> bool/' demo/main.laxi
if b build --dev demo.main -o "$tmp/live"; then exit 1; fi
cmp live good
sed -i '' 's/greet() -> bool/greet() -> str/' demo/main.laxi
LAXI_DEV_JIT=1 b test
grep -q '^runner=jit ' stats.runner
sed -i '' 's/== "hello from edit/== "hello from fail/' demo/main.laxi
if LAXI_DEV_JIT=1 b test; then exit 1; fi
grep -q '^backend=arm64 mode=patch route=query' stats
sed -i '' 's/== "hello from fail/== "hello from edit/' demo/main.laxi
LAXI_DEV_JIT=0 LAXI_DEV_CAPTURE="$tmp/signed" b test
grep -q '^exec' signed
cat >demo/host_tests.laxi <<'LAXI'
namespace demo;
test "host" {
    provide { std.sys.SystemEnv } {
        assert std.sys.Env.var("FUSION_HOST") == .Some("visible")
    }
}
LAXI
FUSION_HOST=visible LAXI_DEV_CAPTURE="$tmp/host" b test -k host
grep -q '^exec' host
if FUSION_HOST=visible LAXI_DEV_JIT=1 b test -k host; then exit 1; fi
# The VM and the cold dispatch builder must agree on the canonical std.Tape.
cat >demo/tape_tests.laxi <<'LAXI'
namespace demo;
test "seeded_tape" (seed: u64, mut t: std.Tape) {
    let _ = seed
    assert t.pick(2u64) < 2u64
}
LAXI
b --json test -k seeded_tape >tape || { cat tape >&2; exit 1; }
jq -e '.route == "query-v2" and .ok and .picked == 1 and .executed == 1 and
    .passed == 1 and .failed == 0 and .refused == 0 and .choices[0].name == "demo.seeded_tape"' tape >/dev/null ||
    { cat tape >&2; exit 1; }
status=0
b --json test -k nonexistent >empty || status=$?
test "$status" = 2
jq -e '.route == "query-v2" and .ok == false and .exit_code == 2 and
    .picked == 0 and .executed == 0 and .refused == 1 and
    .refusals == [{"name":"nonexistent","why":"no matching tests"}]' empty >/dev/null ||
    { cat empty >&2; exit 1; }
cmp before db/k2/HEAD
cmp seal db/k2-cache/HEAD
test ! -e db/k2-cache/image/HEAD
