#!/usr/bin/env bash
# seed.sh <platform>: fetches the Laxi seed pinned in .github/release/seed.json for <platform>,
# checks its SHA-256 and puts `laxi` on PATH. Build jobs only, plus contributors bootstrapping
# from source.
#
# The archive is a GitHub Release asset (`laxi-<version>-<platform>.tar.gz`, or the pre-rename
# `blood-*` name for pins predating the rename; a legacy `blood` binary is renamed to `laxi` on
# unpack). Sources, tried in order:
#   1. $LAXI_RELEASE_REPO when set; otherwise this repository ($GITHUB_REPOSITORY) and then the
#      public crossberry-in/laxi.
#   2. For each, plain unauthenticated `curl` first, so fork pull requests and contributors
#      without `gh` or a token can bootstrap. When that fails and GH_TOKEN (or GITHUB_TOKEN) is
#      set, `gh release download` covers a repository whose releases are private.
# Whatever the source, the archive must match the SHA-256 in seed.json before it is unpacked.
#
# In Actions the seed lands in $RUNNER_TEMP/seed and its directory is appended to $GITHUB_PATH.
# Elsewhere it lands in ${TMPDIR:-/tmp}/seed (or $LAXI_SEED_DIR) and the PATH line is printed.
. "$(dirname "$0")/lib.sh"

[ $# -eq 1 ] || die "usage: seed.sh <platform>"
platform=$1
[[ "$platform" =~ ^[a-z0-9_-]+$ ]] || die "Invalid seed platform: $platform"

manifest=$(seed_manifest_path)
validate_seed_manifest "$manifest"
tag=$(jq -er '.tag' "$manifest")
sha256=$(jq -er --arg p "$platform" '.sha256[$p]' "$manifest") ||
  die "$manifest has no sha256 for $platform."
[[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "Invalid sha256 for $platform in $manifest."

# Release assets are named after the project: `laxi-*` since the rename, `blood-*` for the
# last pre-rename release (the current pin). Try the current name first, then the legacy one;
# the seed.json SHA-256 pin identifies the right archive either way.
archives=("laxi-${tag#v}-$platform.tar.gz" "blood-${tag#v}-$platform.tar.gz")
archive=${archives[0]}
dir="${LAXI_SEED_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/seed}"
token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

if [ -n "${LAXI_RELEASE_REPO:-}" ]; then
  repos=("$LAXI_RELEASE_REPO")
else
  repos=()
  if [ -n "${GITHUB_REPOSITORY:-}" ]; then repos+=("$GITHUB_REPOSITORY"); fi
  if [ "${GITHUB_REPOSITORY:-}" != crossberry-in/laxi ]; then repos+=(crossberry-in/laxi); fi
fi

umask go-w
mkdir -p "$dir"
chmod go-w "$dir" || die "Could not clear group/other write bits on $dir (check directory ownership)."
cd "$dir"
from=
for repo in "${repos[@]}"; do
  for candidate in "${archives[@]}"; do
    rm -f "$candidate"
    url="https://github.com/$repo/releases/download/$tag/$candidate"
    if curl -fsSL --retry 3 --retry-delay 2 -o "$candidate" "$url"; then
      archive=$candidate
      from=$url
      break 2
    fi
    rm -f "$candidate"
    if [ -n "$token" ] && command -v gh > /dev/null 2>&1 &&
      GH_TOKEN=$token gh release download "$tag" -R "$repo" -p "$candidate" --clobber; then
      archive=$candidate
      from="gh release download $tag -R $repo"
      break 2
    fi
    rm -f "$candidate"
  done
done
[ -n "$from" ] || die "Could not fetch ${archives[*]} from the $tag release of: ${repos[*]}."

actual=$(sha256_of "$archive")
if [ "$actual" != "$sha256" ]; then
  rm -f "$archive"
  die "$archive from $from has SHA-256 $actual, expected $sha256."
fi
echo "$archive ($tag): SHA-256 OK ($from)"
if [ -d std-store ] && [ ! -L std-store ]; then
  find -P std-store -type d -exec chmod u+rwx {} +
fi
rm -rf std-store laxi laxi-dev blood blood-dev
tar -xzf "$archive"
# Pre-rename archives ship `blood`/`blood-dev` binaries; present them under the current names.
if [ ! -f laxi ] && [ -f blood ] && [ ! -L blood ]; then
  mv blood laxi
fi
if [ ! -f laxi-dev ] && [ -f blood-dev ] && [ ! -L blood-dev ]; then
  mv blood-dev laxi-dev
fi
[ -f laxi ] && [ ! -L laxi ] || die "$archive did not unpack a regular laxi binary."
chmod +x laxi
if [ -f laxi-dev ] && [ ! -L laxi-dev ]; then
  chmod +x laxi-dev
fi

if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$dir" >> "$GITHUB_PATH"
else
  echo "export PATH=\"$dir:\$PATH\""
fi
