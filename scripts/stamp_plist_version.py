#!/usr/bin/env python3
"""Set the Alfred workflow version string in info.plist.

Object `<key>version</key><integer>` entries are Alfred's object schema
versions and are left alone. The workflow version is the single `<string>`
under `<key>version</key>`. Pass the release tag with the leading `v` removed.
"""

import re
import sys
from pathlib import Path

VERSION_RE = re.compile(r"[0-9]+(?:\.[0-9]+){1,3}(?:[-+][0-9A-Za-z.]+)?")
WORKFLOW_VERSION_RE = re.compile(r"(<key>version</key>\s*<string>)([^<]*)(</string>)")


def die(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)


def main():
    if len(sys.argv) != 3:
        die("usage: stamp_plist_version.py <info.plist> <version>")
    path = Path(sys.argv[1])
    version = sys.argv[2]
    if not VERSION_RE.fullmatch(version):
        die(
            "invalid workflow version %r "
            "(use the tag without a leading v, e.g. 1.2.0)" % version
        )
    if not path.is_file():
        die("plist not found: %s" % path)
    text = path.read_text(encoding="utf-8")
    found = WORKFLOW_VERSION_RE.findall(text)
    if len(found) != 1:
        die("expected one workflow version string in %s, found %d" % (path, len(found)))
    updated = WORKFLOW_VERSION_RE.sub(r"\g<1>" + version + r"\g<3>", text, count=1)
    if updated != text:
        path.write_text(updated, encoding="utf-8")


if __name__ == "__main__":
    main()
