#!/usr/bin/env bash
# Check that a Kit Server archive holds exactly a Kit Server bundle (ADR
# 0079): Kit Server.app with its Info.plist, kit, code signature and stapled
# notarization ticket. No other files, links, resource forks, or entries
# outside the bundle, and nothing larger than an installer takes.
#
#   check_server_archive.sh [--unstapled] ZIP
#
# --unstapled accepts a bundle without its ticket, for tests.
set -euo pipefail
unstapled=0
if [[ "${1:-}" == --unstapled ]]; then unstapled=1; shift; fi
[[ $# -eq 1 ]] || { echo "usage: $0 [--unstapled] ZIP" >&2; exit 2; }
python3 - "$1" "$unstapled" <<'PY'
import os, stat, sys, zipfile

# Kit's installer refuses archives over these sizes.
MAX_ENTRY = 256 << 20
MAX_TOTAL = 320 << 20
MAX_ARCHIVE = 128 << 20
ROOT = "Kit Server.app/"
FILES = {
    ROOT + "Contents/Info.plist",
    ROOT + "Contents/MacOS/kit",
    ROOT + "Contents/_CodeSignature/CodeResources",
}
TICKET = ROOT + "Contents/CodeResources"
DIRECTORIES = {ROOT, ROOT + "Contents/", ROOT + "Contents/MacOS/", ROOT + "Contents/_CodeSignature/"}

path, unstapled = sys.argv[1], sys.argv[2] == "1"
problems = []
seen = set()
total = compressed = 0
if os.path.getsize(path) > MAX_ARCHIVE:
    sys.exit(f"{path} is larger than {MAX_ARCHIVE} bytes")
with zipfile.ZipFile(path) as archive:
    for info in archive.infolist():
        name = info.filename
        mode = info.external_attr >> 16
        if name in seen:
            problems.append(f"{name} appears twice")
        seen.add(name)
        if stat.S_ISLNK(mode):
            problems.append(f"{name} is a link")
        elif name.endswith("/"):
            if name not in DIRECTORIES:
                problems.append(f"unexpected directory {name}")
        elif name not in FILES and name != TICKET:
            problems.append(f"unexpected file {name}")
        elif mode and not stat.S_ISREG(mode):
            problems.append(f"{name} isn't a regular file")
        if info.file_size > MAX_ENTRY:
            problems.append(f"{name} is larger than {MAX_ENTRY} bytes")
        total += info.file_size
        compressed += info.compress_size
        if name == ROOT + "Contents/MacOS/kit" and not mode & 0o100:
            problems.append("kit isn't executable")
for name in sorted(FILES - seen):
    problems.append(f"missing {name}")
if not unstapled and TICKET not in seen:
    problems.append(f"missing the stapled ticket, {TICKET}")
if total > MAX_TOTAL:
    problems.append(f"it unpacks to more than {MAX_TOTAL} bytes")
if compressed > MAX_ARCHIVE:
    problems.append(f"its entries hold more than {MAX_ARCHIVE} compressed bytes")
if problems:
    sys.exit(f"{path} isn't a Kit Server archive:\n  " + "\n  ".join(problems))
PY
