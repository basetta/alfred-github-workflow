#!/bin/bash
# The release tag is written into info.plist before the workflow is zipped.
# Alfred object schema versions (<integer>) stay put.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/workflow/info.plist"
PY="$ROOT/scripts/stamp_plist_version.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$*"
}

assert_version() {
  local file=$1 want=$2
  /usr/bin/python3 - "$file" "$want" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
strings = re.findall(r"<key>version</key>\s*<string>([^<]*)</string>", text)
integers = re.findall(r"<key>version</key>\s*<integer>([^<]*)</integer>", text)
if strings != [sys.argv[2]]:
    sys.exit("workflow version %r != %r" % (strings, [sys.argv[2]]))
if integers != ["3", "2", "3", "2", "1"]:
    sys.exit("object versions changed: %r" % (integers,))
PY
}

cp "$SRC" "$TMP/info.plist"
assert_version "$TMP/info.plist" "1.1.2"

if /usr/bin/python3 "$PY" "$TMP/info.plist" "v9.9.9" 2>"$TMP/err"; then
  fail "leading v was accepted"
fi
grep -q "without a leading v" "$TMP/err" || fail "missing guidance on stderr: $(cat "$TMP/err")"
assert_version "$TMP/info.plist" "1.1.2"

if /usr/bin/python3 "$PY" "$TMP/info.plist" "1.2.3<script>" 2>"$TMP/err"; then
  fail "XML payload was accepted"
fi
assert_version "$TMP/info.plist" "1.1.2"

/usr/bin/python3 "$PY" "$TMP/info.plist" "9.9.9"
assert_version "$TMP/info.plist" "9.9.9"
/usr/bin/python3 "$PY" "$TMP/info.plist" "1.2.0-rc.1"
assert_version "$TMP/info.plist" "1.2.0-rc.1"
/usr/bin/python3 "$PY" "$TMP/info.plist" "1.2.0+build.7"
assert_version "$TMP/info.plist" "1.2.0+build.7"

# Restoring the version string makes the plist byte-identical.
/usr/bin/python3 "$PY" "$TMP/info.plist" "1.1.2"
cmp -s "$SRC" "$TMP/info.plist" || fail "stamp changed more than the workflow version string"

work="$TMP/work"
mkdir -p "$work"
cp "$SRC" "$work/info.plist"
if make -C "$ROOT" stamp-version SRC_DIR="$work" >/dev/null 2>"$TMP/err"; then
  fail "make stamp-version without VERSION succeeded"
fi
if make -C "$ROOT" stamp-version VERSION="v1.2.0" SRC_DIR="$work" >/dev/null 2>"$TMP/err"; then
  fail "make stamp-version accepted a leading v"
fi
assert_version "$work/info.plist" "1.1.2"
make -C "$ROOT" stamp-version VERSION="9.8.7" SRC_DIR="$work" >/dev/null
assert_version "$work/info.plist" "9.8.7"
cmp -s "$SRC" "$ROOT/workflow/info.plist" || fail "stamp test modified workflow/info.plist"

/usr/bin/python3 - "$ROOT/.github/workflows/release.yml" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
stamp = text.find("stamp-version")
build = text.find("make build")
if stamp < 0 or build < 0 or stamp > build:
    sys.exit("release workflow must stamp the plist version before make build")
if "${GITHUB_REF_NAME#v}" not in text:
    sys.exit("release workflow must strip the leading v from GITHUB_REF_NAME")
PY

pass "plist version stamp"
