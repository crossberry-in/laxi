#!/bin/sh
# tools/build-linux-compiler-release.sh — build, package and gate a Linux Laxi compiler
# release archive (linux-x86_64 or cross-compiled linux-arm64) from this checkout.
#
#   tools/build-linux-compiler-release.sh [--target linux-x86_64|linux-arm64] <seed-laxi-bin> <almalinux8-sysroot> <out-dir>
#
# Runs on a Linux x86_64 host that can execute the pinned seed (or host-built) compiler. The new compiler is
# linked against <almalinux8-sysroot> through a generated LAXI_CC wrapper plus
# tools/linux-glibc228-compat.c (--wrap for the glibc 2.29+ addchdir_np spawn action so static
# musl keeps calling it directly, dlsym(RTLD_DEFAULT) on a newer runtime and ENOSYS on 2.28,
# -ldl -lpthread; getdents64 uses syscall in std and addclosefrom_np uses dlsym in dev/worker),
# so its ELF requires no GLIBC symbol version newer than 2.27. Steps:
#   - validate the AlmaLinux 8 glibc 2.28 sysroot and probe the wrapper's link path;
#   - stage the compiler bootstrap closure via tools/stage-bootstrap-ws.sh
#     (tools/bootstrap-members.txt) and build laxi.drive.main directly with the seed in Release (no --dev):
#     LLVM -O3, x86-64-v3 (linux-x86_64) or generic (linux-arm64), no DT_RELR, LAXI_OBJ_CACHE=0, LAXI_JOBS (2), plus optional ThinLTO (and PGO on linux-x86_64);
#   - build the sealed std-store with the new compiler (laxi build --std-store);
#   - build Release bdev.main (laxi-dev) with the new compiler in a minimal workspace and separate
#     store using the same AlmaLinux 8 sysroot wrapper, and strip it;
#   - package the flat layout laxi + laxi-dev + std-store/ (0755 dirs, 0444/0555 files) + share/ (0755 dirs, 0644 files) +
#     LICENSE + README.md + THIRD-PARTY-NOTICES.md + UNICODE-LICENSE.txt into laxi-<version>-<target>.tar.gz (sorted members, 0/0 owners,
#     pax timestamps, gzip -n);
#   - gate the archive with laxi-dev release-check --strict --max-glibc 2.27 (plus --aarch64-sysroot on linux-arm64), the single
#     source for the numeric GLIBC ceiling, DT_RELR/GLIBC_ABI_DT_RELR rejection and fail-closed
#     dynamic-ELF version checks on both laxi and laxi-dev;
#   - write SHA256SUMS.txt and smoke-run the extracted laxi and laxi-dev.
#
# Environment:
#   LAXI_CLANG        clang to use (default: clang); needs ld.bfd for native non-LTO (or ld.lld for ThinLTO or linux-arm64 cross builds).
#   LAXI_RELEASE_LTO  'off' (default) or 'thin' (links via ld.lld; emits x86-64-v3 note on native linux-x86_64 only).
#   LAXI_RELEASE_PGO  '0' (default) or '1' (instrument, train on staged check/show/map/lint/emit-ir/test/lsp, rebuild;
#                      needs llvm-profdata and clang's libclang_rt.profile runtime; unsupported on linux-arm64 cross builds).
#   LAXI_RELEASE_PROFDATA  optional pre-recorded merged .profdata file to reuse when LAXI_RELEASE_PGO=1,
#                      skipping instrumented training.
#   LAXI_RELEASE_PROFDATA_OUT  optional output path where the merged .profdata is copied before cleanup
#                      when LAXI_RELEASE_PGO=1.
#   LAXI_JOBS         compiler jobs (default: 2; keeps peak RAM under ~8 GiB).
#   LAXI_KEEP_WORK    1 keeps the work directory and prints its path.
#   LAXI_PREV_SIGS_DIR  previous API signature directory passed to stage-compiler-share.sh as --prev-dir.
#   LAXI_REQUIRE_UPGRADE  '0' (default) or '1'; passes --require-upgrade to stage-compiler-share.sh.
#   LAXI_META_OUT     directory for UPGRADE.md, api-diff.txt and api-sigs.tar.gz (optional; omitted when empty).
#   LAXI_AARCH64_RUN_SYSROOT  aarch64 glibc 2.29+ sysroot for qemu-aarch64 during linux-arm64
#                      std-store sealing (default: /usr/aarch64-linux-gnu from libc6-arm64-cross;
#                      needs addchdir_np for llvm-ar cwd and must not shadow host /bin/sh or clang).
#   LAXI_HOST_LAXI   optional same-version host x86_64 laxi binary used to cross-compile
#                      laxi-dev natively for linux-arm64 instead of running under qemu-aarch64.
#   LAXI_HOST_BDEV    optional host x86_64 laxi-dev binary passed to stage-compiler-share.sh
#                      for linux-arm64 instead of running the aarch64 laxi-dev under qemu-aarch64.
#   SOURCE_DATE_EPOCH  mtime of every file: canonical decimal integer in 0..8589934591
#                      (ustar mtime limit enforced by stage-compiler-share.sh; default: 0).
#
# Zero Python. POSIX sh.
set -eu
LC_ALL=C
TZ=UTC
export LC_ALL TZ
umask 022

usage() {
    awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

work=
keep=${LAXI_KEEP_WORK:-0}
die() {
    printf 'build-linux-compiler-release: %s\n' "$*" >&2
    keep=1
    exit 2
}

phase() {
    printf '  [%s] %-10s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" "$2"
}

cleanup() {
    status=$?
    if [ -n "$work" ] && [ -d "$work" ]; then
        chmod -R u+rwX "$work" 2>/dev/null || :
        if [ "$keep" = 1 ]; then
            printf 'build-linux-compiler-release: work directory kept at %s\n' "$work" >&2
        else
            rm -rf "$work"
        fi
    fi
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

target=linux-x86_64
while [ $# -gt 0 ]; do
    case $1 in
        -h | --help)
            usage
            exit 0
            ;;
        --target)
            [ $# -ge 2 ] || die "--target requires a value (linux-x86_64 or linux-arm64)"
            target=$2
            shift 2
            ;;
        --target=*)
            target=${1#--target=}
            shift
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            break
            ;;
    esac
done
[ $# -eq 3 ] || {
    usage >&2
    exit 2
}
case $target in
    linux-x86_64)
        cross=0
        target_triple=x86_64-unknown-linux-gnu
        gcc_triple=x86_64-redhat-linux
        laxi_cpu=x86-64-v3
        ;;
    linux-arm64)
        cross=1
        target_triple=aarch64-unknown-linux-gnu
        gcc_triple=aarch64-redhat-linux
        laxi_cpu=generic
        ;;
    *)
        die "unsupported --target '$target' (expected linux-x86_64 or linux-arm64)"
        ;;
esac

seed=$1
sysroot=$2
out=$3
max_glibc=2.27

release_lto=${LAXI_RELEASE_LTO:-off}
case $release_lto in
    off | thin) ;;
    *) die "LAXI_RELEASE_LTO must be 'off' or 'thin': '$release_lto'" ;;
esac
release_pgo=${LAXI_RELEASE_PGO:-0}
case $release_pgo in
    0 | 1) ;;
    *) die "LAXI_RELEASE_PGO must be '0' or '1': '$release_pgo'" ;;
esac
if [ "$cross" = 1 ] && [ "$release_pgo" = 1 ]; then
    die "LAXI_RELEASE_PGO=1 is not supported when cross-compiling $target"
fi
require_upgrade=${LAXI_REQUIRE_UPGRADE:-0}
case $require_upgrade in
    0 | 1) ;;
    *) die "LAXI_REQUIRE_UPGRADE must be '0' or '1': '$require_upgrade'" ;;
esac
epoch=${SOURCE_DATE_EPOCH:-0}
case $epoch in
    0) ;;
    '' | 0* | *[!0-9]*) die "SOURCE_DATE_EPOCH must be a canonical non-negative integer (no leading zeros): '$epoch'" ;;
esac
# Cap at 8589934591 (2^33 - 1, ustar's 11-octal-digit mtime limit), matching stage-compiler-share.sh.
if [ "${#epoch}" -gt 10 ] || ! awk -v e="$epoch" 'BEGIN { exit (e + 0 <= 8589934591) ? 0 : 1 }'; then
    die "SOURCE_DATE_EPOCH must be at most 8589934591 (ustar mtime limit): '$epoch'"
fi
nl='
'
cr=$(printf '\r')

strip_trailing_slash() {
    _sts=$1
    case $_sts in
        *"$nl"* | *"$cr"*) die "path contains a newline or carriage return" ;;
    esac
    while :; do
        case $_sts in
            /) break ;;
            */) _sts=${_sts%/} ;;
            *) break ;;
        esac
    done
    printf '%s\n' "$_sts"
}

assert_no_symlink_components() {
    _ansc=$1
    _ansc_abs=0
    case $_ansc in
        /*) _ansc_abs=1; _ansc_rest=${_ansc#/} ;;
        *) _ansc_rest=$_ansc ;;
    esac
    _ansc_prefix=
    while :; do
        case $_ansc_rest in
            */*) ;;
            *) break ;;
        esac
        _ansc_comp=${_ansc_rest%%/*}
        _ansc_rest=${_ansc_rest#*/}
        [ -n "$_ansc_comp" ] || continue
        if [ "$_ansc_abs" = 1 ]; then
            _ansc_prefix="$_ansc_prefix/$_ansc_comp"
        elif [ -z "$_ansc_prefix" ]; then
            _ansc_prefix=$_ansc_comp
        else
            _ansc_prefix="$_ansc_prefix/$_ansc_comp"
        fi
        if [ -L "$_ansc_prefix" ]; then
            die "refusing symlinked path component: $_ansc_prefix (for $_ansc)"
        fi
    done
}

prev_sigs_dir=${LAXI_PREV_SIGS_DIR:-}
if [ -n "$prev_sigs_dir" ]; then
    prev_sigs_dir=$(strip_trailing_slash "$prev_sigs_dir")
    assert_no_symlink_components "$prev_sigs_dir"
    if [ -L "$prev_sigs_dir" ]; then
        die "LAXI_PREV_SIGS_DIR must not be a symlink: '$prev_sigs_dir'"
    fi
    if [ ! -d "$prev_sigs_dir" ]; then
        die "LAXI_PREV_SIGS_DIR must be an existing directory: '$prev_sigs_dir'"
    fi
    case $prev_sigs_dir in
        /*) prev_sigs_dir=$(CDPATH='' cd -P -- "$prev_sigs_dir" && pwd -P) ;;
        *) prev_sigs_dir=$(CDPATH='' cd -P -- "./$prev_sigs_dir" && pwd -P) ;;
    esac || die "cannot resolve LAXI_PREV_SIGS_DIR: '$LAXI_PREV_SIGS_DIR'"
fi
meta_out=${LAXI_META_OUT:-}
if [ -n "$meta_out" ]; then
    meta_out=$(strip_trailing_slash "$meta_out")
    assert_no_symlink_components "$meta_out"
    if [ -L "$meta_out" ]; then
        die "LAXI_META_OUT must not be a symlink: '$meta_out'"
    fi
    mkdir -p -- "$meta_out" || die "cannot create $meta_out"
    case $meta_out in
        /*) meta_out=$(CDPATH='' cd -P -- "$meta_out" && pwd -P) ;;
        *) meta_out=$(CDPATH='' cd -P -- "./$meta_out" && pwd -P) ;;
    esac || die "cannot resolve LAXI_META_OUT: '$LAXI_META_OUT'"
fi
profdata_in=${LAXI_RELEASE_PROFDATA:-}
if [ -n "$profdata_in" ]; then
    [ "$release_pgo" = 1 ] || die "LAXI_RELEASE_PROFDATA requires LAXI_RELEASE_PGO=1"
    case $profdata_in in
        */) die "LAXI_RELEASE_PROFDATA must be a file path, not a directory: '$profdata_in'" ;;
    esac
    profdata_in=$(strip_trailing_slash "$profdata_in")
    assert_no_symlink_components "$profdata_in"
    [ ! -L "$profdata_in" ] || die "LAXI_RELEASE_PROFDATA must not be a symlink: '$profdata_in'"
    [ -f "$profdata_in" ] && [ -s "$profdata_in" ] || die "LAXI_RELEASE_PROFDATA must be a non-empty regular file: '$profdata_in'"
    _pdir=$(dirname -- "$profdata_in")
    _pbase=$(basename -- "$profdata_in")
    case $_pdir in
        /*) _pdir=$(CDPATH='' cd -P -- "$_pdir" && pwd -P) ;;
        *) _pdir=$(CDPATH='' cd -P -- "./$_pdir" && pwd -P) ;;
    esac || die "cannot resolve LAXI_RELEASE_PROFDATA: '$LAXI_RELEASE_PROFDATA'"
    if [ "$_pdir" = / ]; then profdata_in=/$_pbase; else profdata_in=$_pdir/$_pbase; fi
fi
profdata_out=${LAXI_RELEASE_PROFDATA_OUT:-}
if [ -n "$profdata_out" ]; then
    [ "$release_pgo" = 1 ] || die "LAXI_RELEASE_PROFDATA_OUT requires LAXI_RELEASE_PGO=1"
    case $profdata_out in
        */) die "LAXI_RELEASE_PROFDATA_OUT must be a file path, not a directory: '$profdata_out'" ;;
    esac
    case "/$profdata_out/" in
        */../*) die "LAXI_RELEASE_PROFDATA_OUT must not contain '..': '$LAXI_RELEASE_PROFDATA_OUT'" ;;
    esac
    profdata_out=$(strip_trailing_slash "$profdata_out")
    assert_no_symlink_components "$profdata_out"
    _odir=$(dirname -- "$profdata_out")
    _obase=$(basename -- "$profdata_out")
    case $_obase in
        . | ..) die "LAXI_RELEASE_PROFDATA_OUT must be a file path, not a directory: '$LAXI_RELEASE_PROFDATA_OUT'" ;;
    esac
    mkdir -p -- "$_odir" || die "cannot create output directory for LAXI_RELEASE_PROFDATA_OUT: '$_odir'"
    case $_odir in
        /*) _odir=$(CDPATH='' cd -P -- "$_odir" && pwd -P) ;;
        *) _odir=$(CDPATH='' cd -P -- "./$_odir" && pwd -P) ;;
    esac || die "cannot resolve LAXI_RELEASE_PROFDATA_OUT: '$LAXI_RELEASE_PROFDATA_OUT'"
    if [ "$_odir" = / ]; then profdata_out=/$_obase; else profdata_out=$_odir/$_obase; fi
    [ ! -L "$profdata_out" ] || die "LAXI_RELEASE_PROFDATA_OUT must not be a symlink: '$profdata_out'"
    [ ! -e "$profdata_out" ] || [ -f "$profdata_out" ] || die "LAXI_RELEASE_PROFDATA_OUT must be a regular file path: '$profdata_out'"
fi

root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd) || die "cannot locate the repository root"
version_file=$root/compiler/ir/version.laxi
for f in compiler/ir/version.laxi apps/bdev/package.laxi pkg/binfmt/package.laxi pkg/tar/package.laxi tools/smoke-linux-compiler-release.sh tools/linux-glibc228-compat.c; do
    [ -f "$root/$f" ] || die "missing $f"
done
for f in tools/bootstrap-members.txt tools/stage-bootstrap-ws.sh tools/stage-compiler-share.sh; do
    [ -f "$root/$f" ] || die "missing $f"
done

version_part() { # MAJOR|MINOR|PATCH
    awk -v part="$1" '
        $1 == "pub" && $2 == "const" && $3 == "LAXI_VERSION_" part ":" {
            v = $6
            sub(/u16$/, "", v)
            print v
            found++
        }
        END { exit found == 1 ? 0 : 1 }
    ' "$version_file"
}
major=$(version_part MAJOR) || die "compiler/ir/version.laxi must declare one LAXI_VERSION_MAJOR"
minor=$(version_part MINOR) || die "compiler/ir/version.laxi must declare one LAXI_VERSION_MINOR"
patch=$(version_part PATCH) || die "compiler/ir/version.laxi must declare one LAXI_VERSION_PATCH"
for part in "$major" "$minor" "$patch"; do
    case $part in
        '' | *[!0-9]*) die "compiler version part is not decimal digits: '$part'" ;;
    esac
done
version="$major.$minor.$patch"

case $seed in
    */*) ;;
    *) seed=$(command -v "$seed" 2>/dev/null) || die "no laxi seed compiler named '$seed' on PATH" ;;
esac
[ -x "$seed" ] || die "the seed compiler is not executable: $seed"
case $seed in
    /*) ;;
    *) seed=$(CDPATH='' cd "$(dirname "$seed")" && pwd)/$(basename "$seed") || die "cannot resolve seed path" ;;
esac
seed_version=$("$seed" --version 2>&1 | head -n 1) ||
    die "the seed compiler cannot run on this host"
case $seed_version in
    'laxi '*) ;;
    *) die "the seed compiler --version did not start with 'laxi ': $seed_version" ;;
esac

[ -d "$sysroot" ] || die "no such AlmaLinux 8 sysroot directory: $sysroot"
sysroot=$(CDPATH='' cd "$sysroot" && pwd) || die "cannot enter sysroot: $sysroot"
[ -f "$sysroot/usr/lib64/libc.so" ] || die "sysroot is missing usr/lib64/libc.so linker script"
[ -f "$sysroot/usr/lib64/libc.so.6" ] || die "sysroot is missing usr/lib64/libc.so.6"
libc_target=$(readlink "$sysroot/usr/lib64/libc.so.6" 2>/dev/null || true)
case $libc_target in
    libc-2.28.so) ;;
    *) die "sysroot libc.so.6 points at '${libc_target:-a regular file}', not libc-2.28.so" ;;
esac
[ -f "$sysroot/usr/lib64/crt1.o" ] || die "sysroot is missing usr/lib64/crt1.o"
gcc_dir=
for d in "$sysroot"/usr/lib/gcc/"$gcc_triple"/*; do
    if [ -d "$d" ] && [ -f "$d/crtbegin.o" ]; then gcc_dir=$d; fi
done
[ -n "$gcc_dir" ] || die "sysroot has no GCC toolchain directory with crtbegin.o (expected usr/lib/gcc/$gcc_triple/8)"

clang_cmd=${LAXI_CLANG:-clang}
clang=$(command -v "$clang_cmd" 2>/dev/null) || die "clang not found: $clang_cmd (set LAXI_CLANG)"
case $clang in
    /*) ;;
    *) clang=$(CDPATH='' cd "$(dirname "$clang")" && pwd)/$(basename "$clang") ;;
esac
[ -x "$clang" ] || die "clang is not executable: $clang"
clang_version=$("$clang" --version 2>/dev/null | head -n 1) || die "cannot run $clang --version"
clang_major=$(printf '%s\n' "$clang_version" | sed -n 's/.*clang version \([0-9][0-9]*\).*/\1/p' | head -n 1)
[ -n "$clang_major" ] || die "cannot read the clang major version from: $clang_version"
[ "$clang_major" -ge 16 ] || die "Laxi needs Clang 16+, found: $clang_version"

need() {
    command -v "$1" >/dev/null 2>&1 || die "missing $1; $2"
}
need tar "install tar"
need gzip "install gzip"
need readelf "install binutils"
need objdump "install binutils"
if [ "$cross" = 1 ]; then
    strip_cmd=
    for c in "llvm-strip-$clang_major" llvm-strip aarch64-linux-gnu-strip; do
        if command -v "$c" >/dev/null 2>&1; then
            strip_cmd=$(command -v "$c")
            break
        fi
    done
    [ -n "$strip_cmd" ] || die "missing llvm-strip or aarch64-linux-gnu-strip; install llvm or binutils-aarch64-linux-gnu"
    qemu_arm=
    for c in qemu-aarch64 qemu-aarch64-static; do
        if command -v "$c" >/dev/null 2>&1; then
            qemu_arm=$(command -v "$c")
            break
        fi
    done
    [ -n "$qemu_arm" ] || die "missing qemu-aarch64; install qemu-user"
    run_sysroot=${LAXI_AARCH64_RUN_SYSROOT:-/usr/aarch64-linux-gnu}
    [ -e "$run_sysroot/lib/ld-linux-aarch64.so.1" ] && [ -e "$run_sysroot/lib/libc.so.6" ] ||
        die "missing aarch64 runtime sysroot at $run_sysroot; install libc6-arm64-cross or set LAXI_AARCH64_RUN_SYSROOT"
    run_sysroot=$(CDPATH='' cd "$run_sysroot" && pwd) || die "cannot enter LAXI_AARCH64_RUN_SYSROOT: $run_sysroot"
    host_laxi=${LAXI_HOST_LAXI:-}
    if [ -n "$host_laxi" ]; then
        [ -f "$host_laxi" ] && [ ! -L "$host_laxi" ] && [ -x "$host_laxi" ] || die "LAXI_HOST_LAXI is not an executable regular file: $host_laxi"
        case $host_laxi in
            /*) ;;
            *) host_laxi=$(CDPATH='' cd "$(dirname "$host_laxi")" && pwd)/$(basename "$host_laxi") || die "cannot resolve LAXI_HOST_LAXI" ;;
        esac
        hb_raw=$("$host_laxi" --version 2>&1) || die "LAXI_HOST_LAXI --version failed"
        hb_ver=$(printf '%s\n' "$hb_raw" | head -n 1)
        case $hb_ver in
            "laxi $version "* | "laxi $version") ;;
            *) die "LAXI_HOST_LAXI printed '$hb_ver', expected laxi $version ..." ;;
        esac
    fi
    host_bdev=${LAXI_HOST_BDEV:-}
    if [ -n "$host_bdev" ]; then
        [ -f "$host_bdev" ] && [ ! -L "$host_bdev" ] && [ -x "$host_bdev" ] || die "LAXI_HOST_BDEV is not an executable regular file: $host_bdev"
        case $host_bdev in
            /*) ;;
            *) host_bdev=$(CDPATH='' cd "$(dirname "$host_bdev")" && pwd)/$(basename "$host_bdev") || die "cannot resolve LAXI_HOST_BDEV" ;;
        esac
        hd_raw=$("$host_bdev" --version 2>&1) || die "LAXI_HOST_BDEV --version failed"
        hd_ver=$(printf '%s\n' "$hd_raw" | head -n 1)
        case $hd_ver in
            'bdev '* | 'laxi-dev '*) ;;
            *) die "LAXI_HOST_BDEV printed '$hd_ver', expected bdev ... or laxi-dev ..." ;;
        esac
    fi
else
    need strip "install binutils"
    strip_cmd=strip
    qemu_arm=
    run_sysroot=
    host_laxi=
    host_bdev=
fi
need strings "install binutils"
need file "install file"
use_lld=0
lld=
if [ "$release_lto" = thin ] || [ "$cross" = 1 ]; then
    use_lld=1
    if command -v "ld.lld-$clang_major" >/dev/null 2>&1; then
        lld=$(command -v "ld.lld-$clang_major")
    elif command -v ld.lld >/dev/null 2>&1; then
        lld=$(command -v ld.lld)
    else
        need ld.lld "install lld"
    fi
    case $lld in
        /*) ;;
        *) lld=$(CDPATH='' cd "$(dirname "$lld")" && pwd)/$(basename "$lld") ;;
    esac
    [ -x "$lld" ] || die "ld.lld is not executable: $lld"
    lld_version=$("$lld" --version 2>/dev/null | head -n 1 || true)
else
    need ld.bfd "install GNU binutils"
fi
llvm_profdata=
if [ "$release_pgo" = 1 ]; then
    if command -v "llvm-profdata-$clang_major" >/dev/null 2>&1; then
        llvm_profdata=$(command -v "llvm-profdata-$clang_major")
    elif command -v llvm-profdata >/dev/null 2>&1; then
        llvm_profdata=$(command -v llvm-profdata)
    else
        need llvm-profdata "install llvm"
    fi
    case $llvm_profdata in
        /*) ;;
        *) llvm_profdata=$(CDPATH='' cd "$(dirname "$llvm_profdata")" && pwd)/$(basename "$llvm_profdata") ;;
    esac
    [ -x "$llvm_profdata" ] || die "llvm-profdata is not executable: $llvm_profdata"
    profdata_version=$("$llvm_profdata" --version 2>/dev/null | head -n 1 || true)
fi
need readlink "install coreutils"
need mktemp "install coreutils"
if [ "$release_pgo" = 1 ] && [ -z "$profdata_in" ]; then
    need timeout "install coreutils"
fi
if command -v sha256sum >/dev/null 2>&1; then
    sha256=sha256sum
elif command -v shasum >/dev/null 2>&1; then
    sha256='shasum -a 256'
else
    die "missing sha256sum or shasum; install coreutils"
fi
sha256_file() {
    # shellcheck disable=SC2086
    $sha256 "$1" | awk '{ print $1 }'
}

jobs=${LAXI_JOBS:-2}
case $jobs in
    '' | *[!0-9]*) die "LAXI_JOBS must be a positive integer: '$jobs'" ;;
esac
[ "$jobs" -ge 1 ] || die "LAXI_JOBS must be a positive integer: '$jobs'"

mkdir -p "$out" || die "cannot create output directory: $out"
out=$(CDPATH='' cd "$out" && pwd) || die "cannot enter output directory: $out"
tmpbase=${TMPDIR:-/tmp}
tmpbase=$(strip_trailing_slash "$tmpbase")
[ -d "$tmpbase" ] || die "TMPDIR is not a directory: $tmpbase"
case $tmpbase in
    /*) tmpbase=$(CDPATH='' cd -P -- "$tmpbase" && pwd -P) ;;
    *) tmpbase=$(CDPATH='' cd -P -- "./$tmpbase" && pwd -P) ;;
esac || die "cannot resolve TMPDIR: '$tmpbase'"
# A fixed name: the folder's path is part of every object's cache key, and link-time optimization follows the names.
if [ "$tmpbase" = / ]; then work_target=/laxi-compiler-release; else work_target=$tmpbase/laxi-compiler-release; fi
mkdir -m 0700 -- "$work_target" || die "cannot create $work_target (another build, or a kept work directory from LAXI_KEEP_WORK=1 or a prior failure?)"
work=$work_target
mkdir -p "$work/bin" "$work/cc" "$work/logs" "$work/logs/cc-flags" "$work/home" "$work/tmp" || die "cannot populate work directory"

# Stage only the compiler bootstrap closure so unrelated pkg/* or apps/* changes cannot break
# the pinned seed build. laxi-dev and release docs are copied from $root below.
phase stage 'stage bootstrap workspace and compiler wrapper'
sh "$root/tools/stage-bootstrap-ws.sh" "$work/src" "$root" || die "cannot stage bootstrap workspace"

compat_src=$root/tools/linux-glibc228-compat.c
compat_obj=$work/cc/linux-glibc228-compat.o
if ! "$clang" --target="$target_triple" --sysroot="$sysroot" --gcc-toolchain="$sysroot/usr" \
    -O2 -fPIC -fvisibility=hidden -fno-stack-protector -std=gnu11 -Wall -Wextra -c "$compat_src" -o "$compat_obj" \
    > "$work/logs/compat-build.log" 2>&1; then
    cat "$work/logs/compat-build.log" >&2
    die "cannot compile tools/linux-glibc228-compat.c against the sysroot"
fi

isa_obj=
isa_lds=
if [ "$use_lld" = 1 ] && [ "$cross" = 0 ]; then
    # ld.lld ignores -z x86-64-v3 and drops GNU_PROPERTY_X86_ISA_1_NEEDED from input
    # .note.gnu.property sections. Place the note in a custom input section and map it into the
    # output .note.gnu.property via INSERT AFTER so ld.lld emits both PT_GNU_PROPERTY and PT_NOTE.
    isa_src=$work/cc/isa-x86-64-v3.S
    isa_obj=$work/cc/isa-x86-64-v3.o
    isa_lds=$work/cc/isa-x86-64-v3.lds
    cat > "$isa_src" <<'ISA_ASM' || die "cannot write x86-64-v3 property note assembly"
.section .note.laxi.isa,"a",@note
.p2align 3
.long 4          /* n_namesz: "GNU\0" */
.long 16         /* n_descsz: one 8-byte-padded GNU property */
.long 5          /* NT_GNU_PROPERTY_TYPE_0 */
.asciz "GNU"
.long 0xc0008002 /* GNU_PROPERTY_X86_ISA_1_NEEDED */
.long 4          /* pr_datasz */
.long 0x4        /* GNU_PROPERTY_X86_ISA_1_V3 */
.long 0          /* 8-byte alignment padding */
.section .note.GNU-stack,"",@progbits
ISA_ASM
    if ! "$clang" --target=x86_64-unknown-linux-gnu -c "$isa_src" -o "$isa_obj" \
        > "$work/logs/isa-note-build.log" 2>&1; then
        cat "$work/logs/isa-note-build.log" >&2
        die "cannot assemble x86-64-v3 GNU property note"
    fi
    cat > "$isa_lds" <<'ISA_LDS' || die "cannot write x86-64-v3 property note linker script"
SECTIONS {
  .note.gnu.property : ALIGN(8) { KEEP(*(.note.laxi.isa)) }
} INSERT AFTER .note.ABI-tag;
ISA_LDS
fi

export LAXI_RELEASE_CLANG=$clang LAXI_RELEASE_SYSROOT=$sysroot LAXI_RELEASE_COMPAT=$compat_obj
export LAXI_RELEASE_USE_LLD="$use_lld" LAXI_RELEASE_LLD="$lld"
export LAXI_RELEASE_ISA_OBJ="$isa_obj" LAXI_RELEASE_ISA_LDS="$isa_lds"
export LAXI_RELEASE_FLAG_DIR="$work/logs/cc-flags"
if [ "$cross" = 1 ]; then
    export LAXI_RELEASE_TARGET="$target_triple"
else
    export LAXI_RELEASE_TARGET=""
fi
# link_cc_is_clang matches the driver basename; name the wrapper 'clang' when LTO, PGO or the
# linux-arm64 cross build needs it, so none of those is silently dropped.
if [ "$release_lto" = thin ] || [ "$release_pgo" = 1 ] || [ "$cross" = 1 ]; then
    wrapper=$work/cc/clang
else
    wrapper=$work/cc/b2cc
fi
cat > "$wrapper" <<'WRAPPER' || die "cannot write compiler wrapper"
#!/bin/sh
# generated by tools/build-linux-compiler-release.sh
set -eu
real=$LAXI_RELEASE_CLANG
sysroot=$LAXI_RELEASE_SYSROOT
compat=$LAXI_RELEASE_COMPAT
probe_v=0
probe_only=1
skip_next=0
for a in "$@"; do
  if [ "$skip_next" = 1 ]; then
    skip_next=0
    continue
  fi
  case $a in
    --version|-dumpmachine|-print-*|-###) exec "$real" "$@" ;;
    -v) probe_v=1 ;;
    --target=*) ;;
    --target|-target) skip_next=1 ;;
    *) probe_only=0 ;;
  esac
done
# Forward standalone `-v` (with optional target) for Clang default-config probes without appending
# link objects; verbose compiles and links still take the sysroot branches below.
if [ "$probe_v" = 1 ] && [ "$probe_only" = 1 ]; then
  exec "$real" "$@"
fi
if [ -n "${LAXI_RELEASE_FLAG_DIR:-}" ]; then
  for a in "$@"; do
    case $a in
      -flto=thin) [ -e "$LAXI_RELEASE_FLAG_DIR/lto-thin" ] || : > "$LAXI_RELEASE_FLAG_DIR/lto-thin" ;;
      -fprofile-generate*) [ -e "$LAXI_RELEASE_FLAG_DIR/pgo-gen" ] || : > "$LAXI_RELEASE_FLAG_DIR/pgo-gen" ;;
      -fprofile-use=*) [ -e "$LAXI_RELEASE_FLAG_DIR/pgo-use" ] || : > "$LAXI_RELEASE_FLAG_DIR/pgo-use" ;;
    esac
  done
fi
compile=0
shared=0
for a in "$@"; do
  case $a in
    -c|-S|-M|-MM|-E) compile=1 ;;
    -shared) shared=1 ;;
  esac
done
if [ -n "${LAXI_RELEASE_TARGET:-}" ]; then
  has_target=0
  for a in "$@"; do
    case $a in
      --target|--target=*|-target) has_target=1; break ;;
    esac
  done
  if [ "$has_target" = 0 ]; then
    set -- --target="$LAXI_RELEASE_TARGET" "$@"
  fi
fi
if [ "$compile" = 1 ]; then
  exec "$real" --sysroot="$sysroot" --gcc-toolchain="$sysroot/usr" "$@"
fi
# Emit a deterministic NT_GNU_BUILD_ID on executables (overriding -Wl,--build-id=none) so
# compiler image identity survives patchelf and strip without breaking B2 == B3 determinism.
if [ "$shared" = 0 ]; then
  set -- "$@" -Wl,--build-id=sha1
fi
if [ "${LAXI_RELEASE_USE_LLD:-0}" = 1 ]; then
  n=$#; i=0
  while [ $i -lt $n ]; do
    a=$1; shift
    case $a in
      -fuse-ld=*|--ld-path=*) ;;
      *) set -- "$@" "$a" ;;
    esac
    i=$((i+1))
  done
  # Shared libraries have no .note.ABI-tag for the executable ISA linker script.
  if [ "$shared" = 0 ] && [ -n "${LAXI_RELEASE_ISA_OBJ:-}" ]; then
    exec "$real" --sysroot="$sysroot" --gcc-toolchain="$sysroot/usr" \
      --ld-path="$LAXI_RELEASE_LLD" \
      -Wl,--wrap=posix_spawn_file_actions_addchdir_np \
      "$@" "$compat" "$LAXI_RELEASE_ISA_OBJ" -Wl,-T,"$LAXI_RELEASE_ISA_LDS" \
      -Wl,-z,nopack-relative-relocs -ldl -lpthread
  fi
  exec "$real" --sysroot="$sysroot" --gcc-toolchain="$sysroot/usr" \
    --ld-path="$LAXI_RELEASE_LLD" \
    -Wl,--wrap=posix_spawn_file_actions_addchdir_np \
    "$@" "$compat" \
    -Wl,-z,nopack-relative-relocs -ldl -lpthread
fi
n=$#; i=0
while [ $i -lt $n ]; do
  a=$1; shift
  case $a in
    -fuse-ld=*|--ld-path=*|-Wl,--icf=safe|-Wl,--no-dependent-libraries|-Wl,--undefined-version) ;;
    *) set -- "$@" "$a" ;;
  esac
  i=$((i+1))
done
exec "$real" --sysroot="$sysroot" --gcc-toolchain="$sysroot/usr" -fuse-ld=bfd \
  -Wl,-z,x86-64-v3 \
  -Wl,--wrap=posix_spawn_file_actions_addchdir_np \
  "$@" -Wl,-z,nopack-relative-relocs "$compat" -ldl -lpthread
WRAPPER
chmod 0755 "$wrapper"

unset LAXI_QUERY_V2 B2_QUERY_V2 LAXI_DB LAXI_LTO LAXI_NO_LTO LAXI_RELEASE_CC LAXI_CPU B2_CPU B2_NO_RELR LAXI_STD_STORE B2_STD_STORE LAXI_OBJ_CACHE B2_CC LAXI_CC LAXI_DEV_CC LAXI_JOBS B2_JOBS 2>/dev/null || true
unset LAXI_PGO_GENERATE LAXI_PGO_USE LAXI_DIRECT_LD LAXI_NO_RELR LLVM_PROFILE_FILE 2>/dev/null || true
unset B2_LTO B2_NO_LTO B2_PGO_GENERATE B2_PGO_USE B2_RELEASE_CC B2_DIRECT_LD 2>/dev/null || true
unset LAXI_HOST_LAXI LAXI_HOST_BDEV LAXI_AARCH64_RUN_SYSROOT 2>/dev/null || true
unset LAXI_VERIFY LAXI_STD_SNAPSHOT LAXI_LLVM_BIN LAXI_LIBLLVM LAXI_LLVM_DLL XDG_CACHE_HOME XDG_STATE_HOME 2>/dev/null || true
export HOME="$work/home" TMPDIR="$work/tmp"
export LAXI_CALLS=off LAXI_STD_STORE=0 LAXI_OBJ_CACHE=0
export LAXI_CC="$wrapper" LAXI_JOBS="$jobs"
# Disable direct ld.lld dispatch so a wrapper named 'clang' is never bypassed on non-LTO links (e.g. laxi-dev).
export LAXI_CPU="$laxi_cpu" LAXI_NO_RELR=1 LAXI_DIRECT_LD=0

run_target() {
    if [ "$cross" = 1 ]; then
        "$qemu_arm" -L "$run_sysroot" "$@"
    else
        "$@"
    fi
}

run_target_clean() {
    if [ "$cross" = 1 ]; then
        env -i PATH=/usr/bin:/bin HOME="$work/home" TMPDIR="$work/tmp" "$qemu_arm" -L "$run_sysroot" "$@"
    else
        env -i PATH=/usr/bin:/bin HOME="$work/home" TMPDIR="$work/tmp" "$@"
    fi
}

printf 'build-linux-compiler-release: laxi %s %s\n' "$version" "$target"
printf '  seed       %s (%s, sha256 %s)\n' "$seed" "$seed_version" "$(sha256_file "$seed")"
printf '  clang      %s (%s)\n' "$clang" "$clang_version"
if [ "$use_lld" = 1 ]; then
    printf '  linker     %s (%s)\n' "$lld" "${lld_version:-lld}"
else
    printf '  linker     ld.bfd\n'
fi
printf '  lto        %s\n' "$release_lto"
printf '  pgo        %s\n' "$release_pgo"
if [ "$release_pgo" = 1 ]; then
    printf '  profdata   %s (%s)\n' "$llvm_profdata" "${profdata_version:-llvm-profdata}"
fi
printf '  sysroot    %s (glibc 2.28, gcc %s)\n' "$sysroot" "${gcc_dir#"$sysroot"/}"
if [ "$cross" = 1 ]; then
    printf '  runtime    %s (%s)\n' "$run_sysroot" "$qemu_arm"
    printf '  strip      %s\n' "$strip_cmd"
fi
printf '  jobs       %s\n' "$jobs"

phase probe "wrapper (lto=$release_lto, pgo=$release_pgo) + sysroot link"
printf '%s\n' '#include <stdio.h>' 'int main(void) { return 0; }' > "$work/tmp/probe.c"
: > "$work/logs/preflight.log"
if ! "$wrapper" -v >> "$work/logs/preflight.log" 2>&1 || \
   ! "$wrapper" -v --target="$target_triple" >> "$work/logs/preflight.log" 2>&1; then
    tail -n 20 "$work/logs/preflight.log" >&2
    die "wrapper -v default-config probe failed (log: $work/logs/preflight.log)"
fi
probe_lto_flag=
if [ "$release_lto" = thin ]; then
    probe_lto_flag=-flto=thin
fi
if [ "$release_pgo" = 1 ]; then
    mkdir -p "$work/tmp/probe-profraw"
    # shellcheck disable=SC2086
    if ! "$wrapper" --target=x86_64-unknown-linux-gnu -O2 $probe_lto_flag \
        -fprofile-generate="$work/tmp/probe-profraw" \
        "$work/tmp/probe.c" -o "$work/tmp/probe-gen" >> "$work/logs/preflight.log" 2>&1; then
        tail -n 20 "$work/logs/preflight.log" >&2
        die "sysroot PGO-generate probe link failed; ensure libclang-rt-${clang_major}-dev (or libclang-rt-dev) is installed (log: $work/logs/preflight.log)"
    fi
    LLVM_PROFILE_FILE="$work/tmp/probe-profraw/probe-%p-%m.profraw" "$work/tmp/probe-gen" >/dev/null 2>&1 ||
        die "the sysroot PGO-generate probe binary does not run"
    probe_raw=$(find "$work/tmp/probe-profraw" -maxdepth 1 -type f -name '*.profraw' -size +0c | wc -l | tr -d ' ')
    [ "$probe_raw" -ge 1 ] || die "sysroot PGO probe wrote no .profraw file"
    if ! "$llvm_profdata" merge -o "$work/tmp/probe.profdata" "$work/tmp/probe-profraw"/*.profraw >> "$work/logs/preflight.log" 2>&1; then
        tail -n 20 "$work/logs/preflight.log" >&2
        die "sysroot PGO probe llvm-profdata merge failed (log: $work/logs/preflight.log)"
    fi
    # shellcheck disable=SC2086
    if ! "$wrapper" --target=x86_64-unknown-linux-gnu -O2 $probe_lto_flag \
        -fprofile-use="$work/tmp/probe.profdata" \
        -Wno-profile-instr-out-of-date -Wno-profile-instr-unprofiled -Wno-backend-plugin \
        "$work/tmp/probe.c" -o "$work/tmp/probe" >> "$work/logs/preflight.log" 2>&1; then
        tail -n 20 "$work/logs/preflight.log" >&2
        die "sysroot PGO-use probe link failed (log: $work/logs/preflight.log)"
    fi
    if [ -n "$profdata_in" ]; then
        # shellcheck disable=SC2086
        if ! "$wrapper" --target=x86_64-unknown-linux-gnu -O2 $probe_lto_flag \
            -fprofile-use="$profdata_in" \
            -Wno-profile-instr-out-of-date -Wno-profile-instr-unprofiled -Wno-backend-plugin \
            "$work/tmp/probe.c" -o "$work/tmp/probe-in" >> "$work/logs/preflight.log" 2>&1; then
            tail -n 20 "$work/logs/preflight.log" >&2
            die "LAXI_RELEASE_PROFDATA is not a valid indexed LLVM profile for this clang (log: $work/logs/preflight.log)"
        fi
    fi
else
    # shellcheck disable=SC2086
    if ! "$wrapper" --target="$target_triple" $probe_lto_flag \
        "$work/tmp/probe.c" -o "$work/tmp/probe" >> "$work/logs/preflight.log" 2>&1; then
        tail -n 20 "$work/logs/preflight.log" >&2
        die "sysroot probe link failed (log: $work/logs/preflight.log)"
    fi
fi
run_target "$work/tmp/probe" >/dev/null 2>&1 || die "the sysroot probe binary does not run"
check_probe_no_relr() {
    readelf -d "$1" > "$work/tmp/probe.dyn" 2>/dev/null || die "readelf -d failed on $2"
    ! grep -q '(RELR)' "$work/tmp/probe.dyn" || die "$2 carries DT_RELR"
    readelf -V "$1" > "$work/tmp/probe.ver" 2>/dev/null || die "readelf -V failed on $2"
    ! grep -q 'GLIBC_ABI_DT_RELR' "$work/tmp/probe.ver" || die "$2 carries GLIBC_ABI_DT_RELR"
}
check_sysroot_probe_elf() {
    if [ "$cross" = 0 ]; then
        readelf -n "$work/tmp/probe" > "$work/tmp/probe.notes" 2>/dev/null || die "readelf -n failed on sysroot probe binary"
        grep -q 'x86-64-v3' "$work/tmp/probe.notes" || die "sysroot probe binary does not declare x86-64-v3"
    fi
    check_probe_no_relr "$work/tmp/probe" "sysroot probe binary"
}
if [ "$cross" = 1 ]; then
    "$qemu_arm" -L "$sysroot" "$work/tmp/probe" >/dev/null 2>&1 ||
        die "the sysroot probe binary does not run against the AlmaLinux 8 sysroot"
    file -b "$work/tmp/probe" | grep -q 'ARM aarch64' ||
        die "sysroot probe binary is not ARM aarch64"
fi
check_sysroot_probe_elf
printf '%s\n' 'extern int posix_spawn_file_actions_addchdir_np(void *, const char *);' \
    'int laxi_probe_so(void) { return posix_spawn_file_actions_addchdir_np(0, "/") != 0; }' > "$work/tmp/probe_so.c"
if ! "$wrapper" -shared -fPIC -Wl,-soname,libprobe.so -Wl,-Bsymbolic -Wl,-z,defs -Wl,-z,noexecstack \
    "$work/tmp/probe_so.c" -o "$work/tmp/probe.so" >> "$work/logs/preflight.log" 2>&1; then
    tail -n 20 "$work/logs/preflight.log" >&2
    die "sysroot shared-library probe link failed (log: $work/logs/preflight.log)"
fi
[ "$cross" = 0 ] || file -b "$work/tmp/probe.so" | grep -q 'ARM aarch64' || die "sysroot shared-library probe is not ARM aarch64"
check_probe_no_relr "$work/tmp/probe.so" "sysroot shared-library probe"
readelf -Ws "$work/tmp/probe.so" > "$work/tmp/probe.syms" 2>/dev/null || die "readelf -Ws failed on sysroot shared-library probe"
! grep -q 'UND.*posix_spawn_file_actions_addchdir_np' "$work/tmp/probe.syms" || die "sysroot shared-library probe left posix_spawn_file_actions_addchdir_np unwrapped"
rm -rf "$work/tmp/probe" "$work/tmp/probe-in" "$work/tmp/probe-gen" "$work/tmp/probe.c" "$work/tmp/probe_so.c" "$work/tmp/probe.so" "$work/tmp/probe.profdata" "$work/tmp/probe-profraw" "$work/tmp/probe.notes" "$work/tmp/probe.dyn" "$work/tmp/probe.ver" "$work/tmp/probe.syms"

run_seed_build() {
    _log=$1
    _bin=$2
    _pgo_mode=$3
    _pgo_arg=$4
    rm -f "$work/logs/cc-flags"/*
    (
        unset LAXI_LTO LAXI_NO_LTO LAXI_PGO_GENERATE LAXI_PGO_USE LLVM_PROFILE_FILE 2>/dev/null || true
        if [ "$release_lto" = thin ]; then export LAXI_LTO=thin; fi
        case $_pgo_mode in
            gen) export LAXI_PGO_GENERATE="$_pgo_arg" ;;
            use) export LAXI_PGO_USE="$_pgo_arg" ;;
            off) ;;
        esac
        if [ "$cross" = 1 ]; then
            exec "$seed" --db "$work/db" build --target "$target_triple" laxi.drive.main -o "$_bin"
        fi
        exec "$seed" --db "$work/db" build laxi.drive.main -o "$_bin"
    ) > "$_log" 2>&1
}

cd "$work/src" || die "cannot enter staged source"
pgo_summary=off
if [ "$release_pgo" = 1 ] && [ -n "$profdata_in" ]; then
    cp -- "$profdata_in" "$work/laxi.profdata" || die "cannot read LAXI_RELEASE_PROFDATA: $profdata_in"
    pgo_saved=$(sha256_file "$work/laxi.profdata")
elif [ "$release_pgo" = 1 ]; then
    rm -rf "$work/profraw" "$work/train-db" "$work/laxi.profdata" "$work/bin/laxi-pgo-gen"
    mkdir -p "$work/profraw" || die "cannot create PGO profraw directory"
    phase pgo-gen 'seed builds instrumented Release laxi.drive.main'
    if ! run_seed_build "$work/logs/pgo-gen-build.log" "$work/bin/laxi-pgo-gen" gen "$work/profraw"; then
        tail -n 40 "$work/logs/pgo-gen-build.log" >&2
        die "seed PGO-generate laxi build failed (log: $work/logs/pgo-gen-build.log)"
    fi
    [ -e "$work/logs/cc-flags/pgo-gen" ] || die "LAXI_PGO_GENERATE did not reach the compiler wrapper"
    if [ "$release_lto" = thin ]; then
        [ -e "$work/logs/cc-flags/lto-thin" ] || die "LAXI_LTO=thin did not reach the compiler wrapper during PGO-generate"
    fi

    phase pgo-train 'laxi-pgo-gen check/show/map/lint/emit-ir/test/lsp on staged workspace'
    # Note: POSIX sh ignores `set -e` inside an `if ! ( ... )` condition, so every
    # step exits explicitly on failure via `|| exit $?`.
    if ! (
        unset LAXI_LTO LAXI_NO_LTO LAXI_PGO_GENERATE LAXI_PGO_USE 2>/dev/null || true
        export LLVM_PROFILE_FILE="$work/profraw/laxi-%p-%m.profraw"
        _gen="$work/bin/laxi-pgo-gen"
        _tdb="$work/train-db"
        _ir="$work/tmp/pgo-train-ir"
        _step() {
            _lbl=$1; shift
            printf '== pgo-train: %s ==\n' "$_lbl" >&2
            "$@" || exit $?
        }
        _lsp_msg() {
            _len=$(printf '%s' "$1" | wc -c | tr -d ' ')
            printf 'Content-Length: %s\r\n\r\n%s' "$_len" "$1"
        }
        # Keep $work/src strictly read-only: the PGO-use build below reuses it.
        _step "check ." "$_gen" --db "$_tdb" check .
        _step "show --sig --docs" "$_gen" --db "$_tdb" --frozen show --sig --docs laxi.drive.main >/dev/null
        _step "show --callers" "$_gen" --db "$_tdb" --frozen show --callers --kind all laxi.cfg.Cfg >/dev/null
        _step "show --expanded" "$_gen" --db "$_tdb" --frozen show --expanded laxi.cfg.Cfg >/dev/null
        _step "map compiler/cfg" "$_gen" --db "$_tdb" --frozen map --sig --deps --hotspots compiler/cfg/ >/dev/null
        _step "lint compiler/cfg" "$_gen" --db "$_tdb" --frozen lint compiler/cfg/ >/dev/null
        rm -rf "$_ir" || exit $?
        _step "build --emit ir" "$_gen" --db "$_tdb" --frozen build --emit ir laxi.drive.main -o "$_ir"
        rm -rf "$_ir" || exit $?
        _step "test array_eq_tests" "$_gen" --db "$_tdb" --frozen test compiler/cfg/array_eq_tests.laxi
        # `laxi lsp` does not accept --frozen; run a minimal stdio handshake (no edits).
        printf '== pgo-train: lsp handshake ==\n' >&2
        _root_uri=$(printf 'file://%s' "$work/src" | sed 's/\\/\\\\/g; s/"/\\"/g') || exit $?
        {
            _lsp_msg "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":\"$_root_uri\",\"capabilities\":{}}}"
            _lsp_msg '{"jsonrpc":"2.0","method":"initialized","params":{}}'
            _lsp_msg '{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}'
            _lsp_msg '{"jsonrpc":"2.0","method":"exit","params":null}'
        } | timeout 60 "$_gen" --db "$_tdb" lsp --stdio >/dev/null || exit $?
    ) > "$work/logs/pgo-train.log" 2>&1; then
        tail -n 40 "$work/logs/pgo-train.log" >&2
        die "PGO training workload failed (log: $work/logs/pgo-train.log)"
    fi
    profraw_count=$(find "$work/profraw" -maxdepth 1 -type f -name '*.profraw' -size +0c | wc -l | tr -d ' ')
    [ "$profraw_count" -ge 1 ] || die "PGO training produced no non-empty .profraw files in $work/profraw"

    phase pgo-merge 'llvm-profdata merge'
    if ! "$llvm_profdata" merge -o "$work/laxi.profdata" "$work/profraw"/*.profraw > "$work/logs/pgo-merge.log" 2>&1; then
        cat "$work/logs/pgo-merge.log" >&2
        die "llvm-profdata merge failed (log: $work/logs/pgo-merge.log)"
    fi
    [ -s "$work/laxi.profdata" ] || die "llvm-profdata merge produced an empty profile"
fi
if [ "$release_pgo" = 1 ]; then
    if ! "$llvm_profdata" show "$work/laxi.profdata" > "$work/logs/pgo-show.log" 2>&1; then
        cat "$work/logs/pgo-show.log" >&2
        die "llvm-profdata show failed (log: $work/logs/pgo-show.log)"
    fi
    cat "$work/logs/pgo-show.log"
    pgo_funcs=$(awk -F': ' '/^Total functions:/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$work/logs/pgo-show.log")
    pgo_max=$(awk -F': ' '/^Maximum function count:/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$work/logs/pgo-show.log")
    case ${pgo_funcs:-} in '' | *[!0-9]*) pgo_funcs=0 ;; esac
    case ${pgo_max:-} in '' | *[!0-9]*) pgo_max=0 ;; esac
    [ "$pgo_funcs" -gt 0 ] || die "merged PGO profile has 0 functions (log: $work/logs/pgo-show.log)"
    [ "$pgo_max" -gt 0 ] || die "merged PGO profile has 0 maximum function count (log: $work/logs/pgo-show.log)"
    if [ -n "$profdata_in" ]; then
        pgo_summary="saved profile $pgo_saved ($pgo_funcs functions, max count $pgo_max)"
    else
        pgo_summary="$profraw_count profraw, $pgo_funcs functions, max count $pgo_max"
    fi
    printf '  pgo-merge  %s\n' "$pgo_summary"
    # Recorded from a multi-threaded run, so no two are alike: it's the only build input that can't be recreated.
    if [ -n "$profdata_out" ]; then
        [ ! -L "$profdata_out" ] || die "LAXI_RELEASE_PROFDATA_OUT must not be a symlink: '$profdata_out'"
        [ ! -e "$profdata_out" ] || [ -f "$profdata_out" ] || die "LAXI_RELEASE_PROFDATA_OUT must be a regular file path: '$profdata_out'"
        _ptmp=$(mktemp -- "$(dirname -- "$profdata_out")/.laxi-profdata.XXXXXX") || die "cannot create temp file for LAXI_RELEASE_PROFDATA_OUT"
        if ! cp -- "$work/laxi.profdata" "$_ptmp" || ! chmod 0644 -- "$_ptmp" || ! mv -f -- "$_ptmp" "$profdata_out"; then
            rm -f -- "$_ptmp"
            die "cannot save the profile to $profdata_out"
        fi
    fi

    phase build 'seed builds PGO-optimized Release laxi.drive.main'
    if ! run_seed_build "$work/logs/compiler-build.log" "$work/bin/laxi" use "$work/laxi.profdata"; then
        tail -n 40 "$work/logs/compiler-build.log" >&2
        die "seed PGO-use laxi build failed (log: $work/logs/compiler-build.log)"
    fi
    [ -e "$work/logs/cc-flags/pgo-use" ] || die "LAXI_PGO_USE did not reach the compiler wrapper"
    if [ "$release_lto" = thin ]; then
        [ -e "$work/logs/cc-flags/lto-thin" ] || die "LAXI_LTO=thin did not reach the compiler wrapper"
    fi
    chmod -R u+rwX "$work/train-db" "$work/profraw" 2>/dev/null || :
    rm -rf "$work/bin/laxi-pgo-gen" "$work/train-db" "$work/profraw" "$work/laxi.profdata" "$work/tmp/pgo-train-ir" "$work/home/.cache/laxi/toolchain/pgo"
else
    phase build 'seed builds Release laxi.drive.main'
    if ! run_seed_build "$work/logs/compiler-build.log" "$work/bin/laxi" off ""; then
        tail -n 40 "$work/logs/compiler-build.log" >&2
        die "seed laxi build failed (log: $work/logs/compiler-build.log)"
    fi
    if [ "$release_lto" = thin ]; then
        [ -e "$work/logs/cc-flags/lto-thin" ] || die "LAXI_LTO=thin did not reach the compiler wrapper"
    fi
fi
unset LAXI_RELEASE_FLAG_DIR 2>/dev/null || true
unset LAXI_LTO LAXI_NO_LTO LAXI_PGO_GENERATE LAXI_PGO_USE LLVM_PROFILE_FILE 2>/dev/null || true
built_version=$(run_target "$work/bin/laxi" --version 2>&1) || die "built laxi --version failed"
built_first=$(printf '%s\n' "$built_version" | head -n 1)
printf '%s\n' "$built_version" > "$work/logs/compiler-version.log"
case $built_first in
    "laxi $version "* | "laxi $version") ;;
    *) die "built compiler --version printed '$built_first', expected laxi $version ..." ;;
esac
printf '  compiler   %s\n' "$built_first"

stage=$work/stage
mkdir -p "$stage" || die "cannot create staging directory"
cp "$work/bin/laxi" "$stage/laxi" || die "cannot stage laxi"
chmod 0755 "$stage/laxi"
readelf -sW "$stage/laxi" > "$work/tmp/laxi.syms" 2>/dev/null || die "readelf -sW failed on staged laxi"
readelf -SW "$stage/laxi" > "$work/tmp/laxi.sects" 2>/dev/null || die "readelf -SW failed on staged laxi"
if grep -q '__llvm_profile_' "$work/tmp/laxi.syms" || grep -q '__llvm_prf_' "$work/tmp/laxi.sects"; then
    die "staged laxi contains LLVM profile instrumentation"
fi
rm -f "$work/tmp/laxi.syms" "$work/tmp/laxi.sects"
if ! "$strip_cmd" --strip-all "$stage/laxi" > "$work/logs/strip.log" 2>&1; then
    cat "$work/logs/strip.log" >&2
    die "strip failed on the built compiler"
fi
if ! readelf -n "$stage/laxi" > "$work/logs/laxi-notes.log" 2>&1; then
    cat "$work/logs/laxi-notes.log" >&2
    die "readelf -n failed on stripped compiler"
fi
build_id_count=$(awk '/Build ID:/ { n++ } END { print n + 0 }' "$work/logs/laxi-notes.log")
[ "$build_id_count" -eq 1 ] || die "stripped compiler expected 1 NT_GNU_BUILD_ID, found $build_id_count"
build_id=$(awk '/Build ID:/ { print $3; exit }' "$work/logs/laxi-notes.log")
[ -n "$build_id" ] || die "stripped compiler is missing NT_GNU_BUILD_ID"
printf '  build-id   %s\n' "$build_id"
laxi_bytes=$(wc -c < "$stage/laxi" | tr -d ' ')
readelf -SW "$stage/laxi" > "$work/tmp/laxi.sects" 2>/dev/null || :
laxi_text_hex=$(awk '{ for (i = 1; i <= NF; i++) if ($i == ".text") { print $(i + 4); exit } }' "$work/tmp/laxi.sects")
if [ -n "$laxi_text_hex" ]; then
    laxi_text_bytes=$(printf '%d' "0x$laxi_text_hex" 2>/dev/null || printf '%s' "0x$laxi_text_hex")
    laxi_size="$laxi_bytes bytes (.text $laxi_text_bytes bytes, 0x$laxi_text_hex)"
else
    laxi_size="$laxi_bytes bytes"
fi
printf '  size       laxi %s\n' "$laxi_size"
rm -f "$work/tmp/laxi.sects"
stripped_version=$(run_target_clean "$stage/laxi" --version 2>&1) ||
    die "stripped laxi --version failed"
stripped_first=$(printf '%s\n' "$stripped_version" | head -n 1)
case $stripped_first in
    "laxi $version "* | "laxi $version") ;;
    *) die "stripped compiler --version printed '$stripped_first', expected laxi $version ..." ;;
esac

# The K2 seal binds the image. Strip first, then seal with the bytes in the archive.
phase std-store 'new compiler builds the sealed standard-library store'
if ! run_target "$stage/laxi" build --std-store "$stage/std-store" > "$work/logs/std-store.log" 2>&1; then
    tail -n 40 "$work/logs/std-store.log" >&2
    die "laxi build --std-store failed (log: $work/logs/std-store.log)"
fi
[ -s "$stage/std-store/sysroot.k2" ] || die "std-store build produced no K2 manifest"
if find "$stage/std-store" \( -name '.laxi-tmp-*' -o -name '*.pdb' \) -print | grep -q .; then
    die "std-store contains a temporary or debug-symbol file"
fi
store_files=$(find "$stage/std-store" -type f | wc -l | tr -d ' ')
[ "$store_files" -gt 0 ] || die "std-store is empty"

bdev_src=$work/bdev-src
mkdir -p "$bdev_src/pkg" "$bdev_src/apps" || die "cannot create laxi-dev staging workspace"
cp -R "$root/std" "$bdev_src/std" || die "cannot stage std for laxi-dev"
cp -R "$root/pkg/binfmt" "$root/pkg/tar" "$bdev_src/pkg/" || die "cannot stage laxi-dev dependencies"
cp -R "$root/apps/bdev" "$bdev_src/apps/bdev" || die "cannot stage apps/bdev"
printf 'Workspace { members: ["std", "pkg/binfmt", "pkg/tar", "apps/bdev"] }\n' > "$bdev_src/workspace.laxi"
phase laxi-dev 'new compiler builds Release bdev.main'
if [ "$cross" = 1 ] && [ -n "$host_laxi" ]; then
    if ! (cd "$bdev_src" && "$host_laxi" --db "$work/bdev-db" build --target "$target_triple" bdev.main -o "$work/bin/laxi-dev") > "$work/logs/bdev-build.log" 2>&1; then
        tail -n 40 "$work/logs/bdev-build.log" >&2
        die "laxi-dev cross-build failed (log: $work/logs/bdev-build.log)"
    fi
elif ! (cd "$bdev_src" && run_target "$stage/laxi" --db "$work/bdev-db" build bdev.main -o "$work/bin/laxi-dev") > "$work/logs/bdev-build.log" 2>&1; then
    tail -n 40 "$work/logs/bdev-build.log" >&2
    die "laxi-dev build failed (log: $work/logs/bdev-build.log)"
fi
cp "$work/bin/laxi-dev" "$stage/laxi-dev" || die "cannot stage laxi-dev"
chmod 0755 "$stage/laxi-dev"
if ! "$strip_cmd" --strip-all "$stage/laxi-dev" > "$work/logs/strip-bdev.log" 2>&1; then
    cat "$work/logs/strip-bdev.log" >&2
    die "strip failed on the built laxi-dev"
fi
bdev_version=$(run_target_clean "$stage/laxi-dev" --version 2>&1) ||
    die "stripped laxi-dev --version failed"
bdev_first=$(printf '%s\n' "$bdev_version" | head -n 1)
case $bdev_first in
    'bdev '* | 'laxi-dev '*) ;;
    *) die "stripped laxi-dev --version printed '$bdev_first', expected bdev ... or laxi-dev ..." ;;
esac
printf '  laxi-dev  %s\n' "$bdev_first"

[ -f "$root/THIRD-PARTY-NOTICES.md" ] && [ ! -L "$root/THIRD-PARTY-NOTICES.md" ] || die "missing THIRD-PARTY-NOTICES.md"
cp "$root/LICENSE" "$root/UNICODE-LICENSE.txt" "$root/THIRD-PARTY-NOTICES.md" "$stage/" || die "cannot stage release docs"
chmod 0644 "$stage/LICENSE" "$stage/UNICODE-LICENSE.txt" "$stage/THIRD-PARTY-NOTICES.md"

# gate_bdev is always built from this checkout's apps/bdev (never an externally supplied
# LAXI_HOST_BDEV, whose version is only prefix-checked and could omit newer gate checks).
gate_bdev=$stage/laxi-dev
share_bdev=$stage/laxi-dev
if [ "$cross" = 1 ]; then
    if [ -n "$host_laxi" ]; then
        phase laxi-dev 'host compiler builds native host laxi-dev for share staging and release-check'
        if ! (cd "$bdev_src" && env -u LAXI_CPU -u LAXI_NO_RELR LAXI_CC="$clang" "$host_laxi" --db "$work/host-bdev-db" build bdev.main -o "$work/bin/host-laxi-dev") > "$work/logs/host-bdev-build.log" 2>&1; then
            tail -n 40 "$work/logs/host-bdev-build.log" >&2
            die "host laxi-dev build failed (log: $work/logs/host-bdev-build.log)"
        fi
        chmod 0755 "$work/bin/host-laxi-dev"
        gate_bdev=$work/bin/host-laxi-dev
    else
        gate_bdev=$work/cc/run-bdev
        cat > "$gate_bdev" <<'RUN_BDEV' || die "cannot write laxi-dev qemu wrapper"
#!/bin/sh
set -eu
exec "$LAXI_RELEASE_QEMU" -L "$LAXI_RELEASE_RUN_SYSROOT" "$LAXI_RELEASE_STAGE_BDEV" "$@"
RUN_BDEV
        chmod 0755 "$gate_bdev"
    fi
    if [ -n "$host_bdev" ]; then
        share_bdev=$host_bdev
    else
        share_bdev=$gate_bdev
    fi
fi
set -- --stage --root "$root" --version "$version" --bdev "$share_bdev" \
    --share-out "$stage/share" --readme-out "$stage/README.md" --epoch "$epoch"
if [ -n "$prev_sigs_dir" ]; then
    set -- "$@" --prev-dir "$prev_sigs_dir"
fi
if [ "$require_upgrade" = 1 ]; then
    set -- "$@" --require-upgrade
fi
if [ -n "$meta_out" ]; then
    mkdir -p "$meta_out" || die "cannot create $meta_out"
    set -- "$@" --upgrade-out "$meta_out/UPGRADE.md" --diff-out "$meta_out/api-diff.txt" \
        --sigs-tar-out "$meta_out/api-sigs.tar.gz"
fi
phase share 'tools/stage-compiler-share.sh --stage'
if ! LAXI_RELEASE_QEMU="$qemu_arm" LAXI_RELEASE_RUN_SYSROOT="$run_sysroot" \
    LAXI_RELEASE_STAGE_BDEV="$stage/laxi-dev" \
    sh "$root/tools/stage-compiler-share.sh" "$@" > "$work/logs/share.log" 2>&1; then
    tail -n 40 "$work/logs/share.log" >&2
    die "stage-compiler-share failed (log: $work/logs/share.log)"
fi

archive_name="laxi-$version-$target.tar.gz"
archive_tmp=$work/$archive_name
phase package "tar + gzip $archive_name"
find "$stage" -exec touch -h -d "@$epoch" {} + ||
    die "cannot normalize archive timestamps"
tar -C "$stage" --sort=name --owner=0 --group=0 --numeric-owner --format=posix \
    --pax-option='exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime' \
    -cf "$work/archive.tar" laxi laxi-dev std-store share LICENSE README.md THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt ||
    die "cannot create the release tar"
gzip -n -9 -c "$work/archive.tar" > "$archive_tmp" || die "gzip failed on the release tar"
rm -f "$work/archive.tar"

if [ "$cross" = 1 ]; then
    phase gate "laxi-dev release-check --strict --max-glibc $max_glibc --aarch64-sysroot $run_sysroot"
    if ! LAXI_RELEASE_QEMU="$qemu_arm" LAXI_RELEASE_RUN_SYSROOT="$run_sysroot" \
        LAXI_RELEASE_STAGE_BDEV="$stage/laxi-dev" \
        "$gate_bdev" release-check --strict --name laxi --target "$target" \
        --max-glibc "$max_glibc" --aarch64-sysroot "$run_sysroot" "$archive_tmp" > "$work/logs/gate.log" 2>&1; then
        cat "$work/logs/gate.log"
        die "the release gate rejected $archive_name (log: $work/logs/gate.log)"
    fi
else
    phase gate "laxi-dev release-check --strict --max-glibc $max_glibc"
    if ! "$gate_bdev" release-check --strict --name laxi --target "$target" \
        --max-glibc "$max_glibc" "$archive_tmp" > "$work/logs/gate.log" 2>&1; then
        cat "$work/logs/gate.log"
        die "the release gate rejected $archive_name (log: $work/logs/gate.log)"
    fi
fi
cat "$work/logs/gate.log"
if grep -q '^skip ' "$work/logs/gate.log"; then
    die "the release gate skipped a check; --strict must inspect every asset"
fi
grep -q '^laxi-dev release-check: ok: 1 asset(s), 0 check(s) skipped$' "$work/logs/gate.log" ||
    die "the release gate did not report one clean asset (log: $work/logs/gate.log)"
glibc_check=$(awk '/\[glibc\] max GLIBC/ { sub(/^.*\[glibc\] /, ""); print; exit }' "$work/logs/gate.log")
[ -n "$glibc_check" ] || die "the release gate did not report the GLIBC ceiling"

rm -f "$out/$archive_name"
mv "$archive_tmp" "$out/$archive_name" || die "cannot publish archive into $out"
archive_sha=$(sha256_file "$out/$archive_name")
printf '%s  %s\n' "$archive_sha" "$archive_name" > "$out/SHA256SUMS.txt.tmp" &&
    mv "$out/SHA256SUMS.txt.tmp" "$out/SHA256SUMS.txt" || die "cannot write $out/SHA256SUMS.txt"

phase smoke 'extracted archive laxi and laxi-dev'
if [ "$cross" = 1 ]; then
    smoke_dir=$work/smoke
    mkdir -p "$smoke_dir" || die "cannot create cross smoke directory"
    tar -xzf "$out/$archive_name" -C "$smoke_dir" || die "cannot extract $archive_name for smoke"
    for req in laxi laxi-dev; do
        [ -f "$smoke_dir/$req" ] && [ -x "$smoke_dir/$req" ] || die "archive missing executable $req"
    done
    [ -s "$smoke_dir/std-store/sysroot.k2" ] || die "archive missing std-store/sysroot.k2"
    for doc in LICENSE README.md THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt; do
        [ -f "$smoke_dir/$doc" ] || die "archive missing $doc"
    done
    (
        _sv=$(env -i PATH=/usr/bin:/bin HOME="$work/home" TMPDIR="$work/tmp" \
            "$qemu_arm" -L "$run_sysroot" "$smoke_dir/laxi" --version) || exit 1
        _sv1=$(printf '%s\n' "$_sv" | head -n 1)
        case $_sv1 in "laxi $version "* | "laxi $version") ;; *) printf 'unexpected runtime laxi --version: %s\n' "$_sv1"; exit 1 ;; esac
        printf 'smoke (runtime): %s\n' "$_sv1"
        _sa=$(env -i PATH=/usr/bin:/bin HOME="$work/home" TMPDIR="$work/tmp" \
            "$qemu_arm" -L "$sysroot" "$smoke_dir/laxi" --version) || exit 1
        _sa1=$(printf '%s\n' "$_sa" | head -n 1)
        case $_sa1 in "laxi $version "* | "laxi $version") ;; *) printf 'unexpected almalinux8 laxi --version: %s\n' "$_sa1"; exit 1 ;; esac
        printf 'smoke (almalinux8): %s\n' "$_sa1"
        _sd=$(env -i PATH=/usr/bin:/bin HOME="$work/home" TMPDIR="$work/tmp" \
            "$qemu_arm" -L "$run_sysroot" "$smoke_dir/laxi-dev" --version) || exit 1
        _sd1=$(printf '%s\n' "$_sd" | head -n 1)
        case $_sd1 in 'bdev '* | 'laxi-dev '*) ;; *) printf 'unexpected laxi-dev --version: %s\n' "$_sd1"; exit 1 ;; esac
        printf 'smoke (laxi-dev): %s\n' "$_sd1"
        env -i PATH=/usr/bin:/bin HOME="$work/home" TMPDIR="$work/tmp" \
            "$qemu_arm" -L "$run_sysroot" "$smoke_dir/laxi-dev" --help >/dev/null || exit 1
    ) > "$work/logs/package-smoke.log" 2>&1 || {
        cat "$work/logs/package-smoke.log"
        die "packaged archive cross-smoke failed (log: $work/logs/package-smoke.log)"
    }
    cat "$work/logs/package-smoke.log"
elif ! sh "$root/tools/smoke-linux-compiler-release.sh" "$out/$archive_name" "$version" > "$work/logs/package-smoke.log" 2>&1; then
    cat "$work/logs/package-smoke.log"
    die "packaged archive smoke failed (log: $work/logs/package-smoke.log)"
else
    cat "$work/logs/package-smoke.log"
fi

phase 'done' "laxi $version $target"
printf '\nbuild-linux-compiler-release: laxi %s %s is ready\n' "$version" "$target"
printf '  archive    %s\n' "$out/$archive_name"
printf '  sha256     %s\n' "$archive_sha"
printf '  glibc      %s\n' "$glibc_check"
printf '  checksums  %s\n' "$out/SHA256SUMS.txt"
printf '  std-store  %s files\n' "$store_files"
printf '  size       %s\n' "$laxi_size"
printf '  lto        %s\n' "$release_lto"
printf '  pgo        %s\n' "$pgo_summary"
