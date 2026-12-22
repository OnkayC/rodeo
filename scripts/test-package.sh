#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

fail() {
  echo "Package test failed: $*" >&2
  exit 1
}

root=$(cd "$(dirname "$0")/.." && pwd -P)
binary=dist/computer-decisions
darwin=computer-decisions-darwin-arm64
archive=computer-decisions-skill.tar.gz
skill=skills/computer-decisions/SKILL.md
manifest=dist/release/SHA256SUMS.txt
[[ -x $root/$binary ]] || fail 'Run make build first.'

# Copy the packager too: it resolves its project relative to its own path.
project=$(mktemp -d /tmp/computer-decisions-package.XXXXXXXX)
trap 'rm -rf "$project"' EXIT
cd "$project"
mkdir -p scripts dist/release skills/computer-decisions
for input in scripts/package-macos.sh "$binary" "$skill" LICENSE THIRD-PARTY-NOTICES.txt; do
  cp "$root/$input" "$input"
done
printf 'private draft\n' > skills/computer-decisions/draft
printf 'obsolete notices\n' > dist/release/THIRD-PARTY-NOTICES.txt
printf 'obsolete target\n' > dist/release/computer-decisions-linux-arm64
printf 'stale checksums\n' > "$manifest"

chmod 644 "$skill"
touch -t 202001011200 "$skill"
bash scripts/package-macos.sh
for output in "dist/release/$darwin" dist/mise/bin/computer-decisions; do
  [[ -f $output && -x $output && ! -L $output ]] || fail "Expected a regular executable at $output"
  cmp "$root/$binary" "$output"
done
if compgen -G 'dist/release/*linux*' >/dev/null; then
  fail 'Release includes a Linux artifact.'
fi
for document in LICENSE THIRD-PARTY-NOTICES.txt; do
  cmp "$root/$document" "dist/release/$document"
done

tar -tzf "dist/release/$archive" > members
printf '%s\n' "$skill" | diff -u - members
tar -xOzf "dist/release/$archive" "$skill" | cmp "$root/$skill" -
(
  cd dist/release
  shasum -a 256 "$darwin" "$archive" LICENSE THIRD-PARTY-NOTICES.txt | sort > "$project/expected"
  sort SHA256SUMS.txt | diff -u "$project/expected" -
)

mv "dist/release/$archive" "$archive"
chmod 600 "$skill"
touch -t 202501011200 "$skill"
source_metadata=$(stat -f '%Lp %m' "$skill")
bash scripts/package-macos.sh
[[ $(stat -f '%Lp %m' "$skill") == "$source_metadata" ]] ||
  fail 'Packaging modified the source skill permissions or timestamp.'
cmp "$archive" "dist/release/$archive" ||
  fail 'Skill archive changed when only source timestamps and permissions differed.'
/usr/bin/python3 -IS - "dist/release/$archive" "$skill" <<'PY'
import gzip
import sys
import tarfile

with gzip.open(sys.argv[1], "rb") as compressed:
    with tarfile.open(fileobj=compressed, mode="r:") as tar:
        member = tar.getmember(sys.argv[2])
        if (member.mode, member.uid, member.gid, member.mtime) != (0o644, 0, 0, 0):
            sys.exit("Unexpected skill archive permissions, ownership or timestamp.")
        if member.uname or member.gname or compressed.mtime != 0:
            sys.exit("Skill archive contains owner names or a gzip timestamp.")
PY

expect_rejection() {
  mkdir -p dist/release
  printf 'stale checksums\n' > "$manifest"
  if bash scripts/package-macos.sh 2>error.log; then
    fail "Accepted $1 binary."
  fi
  if ! grep -Fq "$binary" error.log; then
    cat error.log >&2
    fail "Did not diagnose $1 binary."
  fi
  [[ ! -e $manifest ]] || fail "Left stale checksums for $1 binary."
}

mv "$binary" dist/original
expect_rejection missing
ln -s original "$binary"
expect_rejection symlinked
rm "$binary"
# Retain the real Mach-O header but omit all of its declared load commands.
head -c 32 dist/original > "$binary"
chmod +x "$binary"
expect_rejection truncated
printf 'not a Mach-O executable\n' > "$binary"
expect_rejection wrong-format
