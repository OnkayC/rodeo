#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022
cd "$(dirname "$0")/.."

if [[ $# != 0 ]]; then
  echo 'Usage: bash scripts/package-macos.sh' >&2
  exit 2
fi
if [[ -L dist ]]; then
  echo 'Refusing to package into a symlinked dist directory.' >&2
  exit 1
fi

mkdir -p dist
stage=$(mktemp -d dist/.package.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM

# Retire whole output trees so even a failed package leaves no stale manifest.
for output in release mise; do
  if [[ -e dist/$output || -L dist/$output ]]; then
    mv "dist/$output" "$stage/old-$output"
  fi
done

binary=dist/computer-decisions
asset=computer-decisions-darwin-arm64
skill=skills/computer-decisions/SKILL.md
archive=computer-decisions-skill.tar.gz
release=$stage/release
mkdir -p "$release" "$stage/mise/bin"

# Inspect the executable without running it or replacing its signature.
if [[ ! -f $binary || -L $binary || ! -x $binary ]] ||
  [[ $(xcrun lipo -archs "$binary") != arm64 ]] ||
  ! xcrun otool -hv "$binary" | grep -w EXECUTE >/dev/null; then
  echo "Expected $binary to be an arm64 Mach-O executable." >&2
  exit 1
fi
if ! xcrun vtool -show-build "$binary" | awk '
  $1 == "platform" && $2 == "MACOS" { mac = 1 }
  $1 == "minos" && $2 ~ /^15\.0(\.0)?$/ { target = 1 }
  END { exit !(mac && target) }
'; then
  echo "Expected $binary to target macOS 15.0." >&2
  exit 1
fi
codesign --verify --strict \
  -R='!(entitlement["com.apple.security.cs.allow-jit"] exists) and !(entitlement["com.apple.security.cs.allow-unsigned-executable-memory"] exists)' \
  "$binary"

for document in LICENSE THIRD-PARTY-NOTICES.txt "$skill"; do
  if [[ ! -f $document || -L $document || ! -s $document ]]; then
    echo "Invalid release document: $document" >&2
    exit 1
  fi
done

install -m 755 "$binary" "$release/$asset"
install -m 755 "$release/$asset" "$stage/mise/bin/computer-decisions"
cp LICENSE THIRD-PARTY-NOTICES.txt "$release/"

# Build a single USTAR member from its contents, not checkout metadata or xattrs.
# Isolate Xcode's Python from the checkout, user packages and PYTHONPATH.
/usr/bin/python3 -IS - "$skill" "$release/$archive" <<'PY'
import gzip
import os
import sys
import tarfile

skill, archive = sys.argv[1:]
with open(skill, "rb") as source, open(archive, "wb") as output:
    member = tarfile.TarInfo(skill)
    member.size = os.fstat(source.fileno()).st_size
    member.mode = 0o644
    member.uid = member.gid = member.mtime = 0
    with gzip.GzipFile(filename="", mode="wb", fileobj=output, mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            tar.addfile(member, source)
PY

(
  cd "$release"
  shasum -a 256 LICENSE THIRD-PARTY-NOTICES.txt "$asset" "$archive" > SHA256SUMS.txt
)
mv "$stage/mise" dist/mise
mv "$release" dist/release
