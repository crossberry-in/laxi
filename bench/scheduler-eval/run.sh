#!/bin/sh
# run.sh [options]: builds the pure-Laxi scheduler-eval runner outside the repository (when
# missing or stale) and execs it. Zero Python required.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
bin_dir=${TMPDIR:-/tmp}/scheduler-eval-bin
laxi=${LAXI:-laxi}
laxi_wrap=${LAXI_WRAP:-}
skip_build=0
print_bin_dir=0

prev=
for arg in "$@"; do
    case "$prev" in
        --bin-dir) bin_dir=$arg; prev=; continue ;;
        --laxi) laxi=$arg; prev=; continue ;;
        --laxi-wrap) laxi_wrap=$arg; prev=; continue ;;
    esac
    case "$arg" in
        --bin-dir|--laxi|--laxi-wrap) prev=$arg ;;
        --skip-build) skip_build=1 ;;
        --print-bin-dir) print_bin_dir=1 ;;
    esac
done

# Resolve physical path by walking up to the deepest existing ancestor (defeats symlink bypasses
# through missing intermediate directories).
resolve_phys() {
    p=$1
    case "$p" in /*) ;; *) p=$(pwd -P)/$p ;; esac
    suffix=
    cur=$p
    while [ ! -d "$cur" ]; do
        base=$(basename -- "$cur")
        parent=$(dirname -- "$cur")
        if [ "$parent" = "$cur" ]; then break; fi
        suffix="/$base$suffix"
        cur=$parent
    done
    if [ -d "$cur" ]; then
        base_real=$(CDPATH= cd -- "$cur" && pwd -P)
    else
        base_real=$cur
    fi
    # Fold '.' and '..' segments lexically (then re-resolve when walking back into existing dirs).
    out=$base_real
    case $- in *f*) had_f=1 ;; *) had_f=0; set -f ;; esac
    old_ifs=$IFS
    IFS=/
    for seg in $suffix; do
        case "$seg" in
            ""|".") continue ;;
            "..")
                out=$(dirname -- "$out")
                if [ -d "$out" ]; then out=$(CDPATH= cd -- "$out" && pwd -P); fi
                ;;
            *)
                case "$out" in
                    /) out="/$seg" ;;
                    *) out="$out/$seg" ;;
                esac
                if [ -d "$out" ]; then out=$(CDPATH= cd -- "$out" && pwd -P); fi
                ;;
        esac
    done
    IFS=$old_ifs
    [ "$had_f" -eq 0 ] && set +f
    printf '%s\n' "$out"
}

top=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$here")
top_real=$(resolve_phys "$top")
b_real=$(resolve_phys "$bin_dir")
case "$b_real" in
    "$top_real"|"$top_real"/*) printf 'run.sh: --bin-dir must be outside the repository\n' >&2; exit 2 ;;
esac
bin_dir=$b_real
if [ "$print_bin_dir" -eq 1 ]; then
    printf '%s\n' "$bin_dir"
    exit 0
fi

runner="$bin_dir/se-runner"
stamp="$bin_dir/se-runner.stamp"
laxi_abs=$(command -v "$laxi" 2>/dev/null || printf '%s' "$laxi")
case "$laxi_abs" in /*) ;; *) laxi_abs=$(pwd -P)/$laxi_abs ;; esac
if [ -e "$laxi_abs" ]; then
    laxi_dir=$(resolve_phys "$(dirname -- "$laxi_abs")")
    laxi_real="$laxi_dir/$(basename -- "$laxi_abs")"
else
    laxi_real=$laxi_abs
fi

compute_key() {
    printf 'here=%s\nlaxi=%s\n' "$here" "$laxi_real"
    if [ -f "$laxi_real" ]; then ls -Ln "$laxi_real" 2>/dev/null || :; fi
    for src in "$here"/runner/*.laxi; do
        [ -f "$src" ] || continue
        case "$src" in
            *_tests.laxi) continue ;;
        esac
        printf '%s ' "$(basename -- "$src")"
        cksum < "$src"
    done | LC_ALL=C sort
}
want_key=$(compute_key)

need_build=0
if [ ! -x "$runner" ] || [ ! -f "$stamp" ]; then
    need_build=1
else
    have_key=$(cat "$stamp" 2>/dev/null || :)
    if [ "$have_key" != "$want_key" ]; then
        need_build=1
    fi
fi

if [ "$need_build" -eq 1 ]; then
    if [ "$skip_build" -eq 1 ]; then
        printf 'run.sh: runner not built or stale at %s (--skip-build)\n' "$runner" >&2
        exit 3
    fi
    mkdir -p "$bin_dir"
    stage="$bin_dir/runner-src"
    rm -rf "$stage"
    mkdir -p "$stage"
    cp "$here"/runner/*.laxi "$stage/"
    rm -f "$stage"/*_tests.laxi
    tmp_db=
    db=${LAXI_DB:-}
    if [ -z "$db" ]; then
        tmp_db=$(mktemp -d "${bin_dir}/runner-db.XXXXXX")
        db=$tmp_db
    fi
    if [ -n "${LAXI_STD_STORE:-}" ] && [ "$LAXI_STD_STORE" != "0" ]; then
        LAXI_STD_STORE=$(resolve_phys "$LAXI_STD_STORE")
        export LAXI_STD_STORE
    fi
    rm -f "$runner" "$stamp"
    rc=0
    if [ -n "$laxi_wrap" ]; then
        # shellcheck disable=SC2086
        (cd "$stage" && LAXI_CPU=native LAXI_DB="$db" $laxi_wrap "$laxi_abs" build --release bench.sched_runner.main -o "$runner") || rc=$?
    else
        (cd "$stage" && LAXI_CPU=native LAXI_DB="$db" "$laxi_abs" build --release bench.sched_runner.main -o "$runner") || rc=$?
    fi
    [ -n "$tmp_db" ] && rm -rf "$tmp_db"
    if [ "$rc" -ne 0 ]; then rm -f "$runner" "$stamp"; exit "$rc"; fi
    printf '%s\n' "$want_key" > "$stamp"
fi

exec "$runner" --suite-dir "$here" "$@"