#!/bin/sh
# tools/build-bdev.sh <laxi-bin> <src-dir> <db-dir> <out-bin> [repo-root]
# Stage the minimal 4-member bdev workspace from a checkout and build laxi-dev
# with <laxi-bin> (--dev). Shared by .github/actions/build-bdev and
# tools/release-tarball-lib.sh so the bdev member list is stated once.
set -eu

if [ $# -lt 4 ] || [ $# -gt 5 ]; then
    printf 'usage: %s <laxi-bin> <src-dir> <db-dir> <out-bin> [repo-root]\n' "$0" >&2
    exit 2
fi

laxi=$1
src=$2
db=$3
out=$4
root=${5:-$(CDPATH='' cd "$(dirname "$0")/.." && pwd)}

rm -rf -- "$src" "$db" "$out"
mkdir -p "$src/pkg" "$src/apps"
cp -R "$root/std" "$src/std"
cp -R "$root/pkg/binfmt" "$root/pkg/tar" "$src/pkg/"
cp -R "$root/apps/bdev" "$src/apps/bdev"
printf 'Workspace { members: ["std", "pkg/binfmt", "pkg/tar", "apps/bdev"] }\n' > "$src/workspace.laxi"
(
    cd "$src"
    env -u LAXI_CPU -u LAXI_NO_RELR -u LAXI_NATIVE_TARGET LAXI_STD_STORE=0 \
        "$laxi" --db "$db" build --dev bdev.main -o "$out"
)
chmod 0755 "$out"
