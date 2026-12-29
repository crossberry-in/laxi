#!/usr/bin/env bash
# Builds the standalone EasyRacer client binary from a Laxi repository checkout.
# Usage: ./build.sh [output-path]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${1:-"$here/easyracer"}
case "$out" in
    /*) ;;
    *) out="$(pwd)/$out" ;;
esac
laxi=${LAXI:-laxi}
case "$laxi" in
    /*) ;;
    */*) laxi="$(pwd)/$laxi" ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$repo/std" "$work/std"
cp -R "$repo/pkg" "$work/pkg"
mkdir -p "$work/examples/easyracer"
cp "$here/package.laxi" "$work/examples/easyracer/"
cp -R "$here/src" "$work/examples/easyracer/src"
printf 'Workspace { members: ["std", "pkg/**", "examples/easyracer"] }\n' > "$work/workspace.laxi"
(cd "$work" && LAXI_STD_STORE=0 "$laxi" load --stage-only . && LAXI_STD_STORE=0 "$laxi" --read-only-store build --release easyracer.main -o "$out")
