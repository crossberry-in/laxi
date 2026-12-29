#!/bin/sh
# Checks each fixture here on its own against the std the given `laxi` mounts (outside a Laxi
# checkout, the sealed `std-store` beside it or `$LAXI_STD_STORE`): every one must be refused,
# with the kind its first line ends on.
#
#   sh pkg/watch/refusals/check.sh [path/to/laxi]
set -u
unset CDPATH LAXI_DB
laxi=${1:-laxi}
script_dir=$(dirname -- "$0") || exit 1
here=$(cd -- "$script_dir" && pwd -P) || exit 1
repo=$(cd -- "$here/../../.." && pwd -P) || exit 1
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../../../tools/refusal-verdict.sh
. "$repo/tools/refusal-verdict.sh"
refusal_resolve_laxi "$laxi" || exit 1
laxi=$rv_laxi
tmp=$(mktemp -d) || exit 1
[ -n "$tmp" ] || exit 1
cleanup() {
    [ -n "${tmp:-}" ] || return 0
    rm -rf -- "$tmp"
}
trap 'cleanup' EXIT
trap 'cleanup; trap - EXIT; exit 130' INT
trap 'cleanup; trap - EXIT; exit 143' TERM
fail=0
checked=0
for f in "$here"/*.laxi; do
    if [ -L "$f" ]; then
        name=$(basename -- "$f" .laxi) || exit 1
        printf 'FAIL %s: fixture must not be a symlink\n' "$name"
        fail=1
        continue
    fi
    [ -f "$f" ] || continue
    name=$(basename -- "$f" .laxi) || exit 1
    checked=$((checked + 1))
    kind=$(sed -n '1s/.*: \([a-z0-9_][a-z0-9_]*\)\.$/\1/p' "$f")
    if [ -z "$kind" ]; then
        printf 'FAIL %s: first line names no refusal kind\n' "$name"
        fail=1
        continue
    fi
    pkg="$tmp/$name"
    mkdir -p -- "$pkg" || exit 1
    printf 'Package {\n    name: "watch"\n}\n' > "$pkg/package.laxi" || exit 1
    cp -- "$f" "$pkg/$name.laxi" || exit 1
    rc=0
    out=$(cd -- "$pkg" && "$laxi" --color never check 2>&1) || rc=$?
    if ! refusal_check_verdict "$name" "$rc" "$out" "$kind"; then
        fail=1
    fi
done
if [ "$checked" -eq 0 ]; then
    printf 'FAIL: no refusal fixtures found\n' >&2
    fail=1
fi
exit $fail
