#!/usr/bin/env bash
# Check that a Kit Server archive holds exactly a Kit Server bundle (ADR
# 0079): Kit Server.app with its Info.plist, kit, code signature and, once
# stapled, its notarization ticket. No other files, links, resource forks,
# or entries outside the bundle, and nothing larger than an installer takes.
#
#   check_server_archive.sh ZIP
set -euo pipefail
[[ $# -eq 1 ]] || { echo "usage: $0 ZIP" >&2; exit 2; }
python3 - "$1" <<'PY'
import stat, sys, zipfile

# Kit's installer refuses archives over these sizes.
MAX_ENTRY = 256 << 20
MAX_TOTAL = 320 << 20
ROOT = "Kit Server.app/"
FILES = {
    ROOT + "Contents/Info.plist",
    ROOT + "Contents/MacOS/kit",
    ROOT + "Contents/_CodeSignature/CodeResources",
}
TICKET = ROOT + "Contents/CodeResources"
DIRECTORIES = {ROOT, ROOT + "Contents/", ROOT + "Contents/MacOS/", ROOT + "Contents/_CodeSignature/"}

path = sys.argv[1]
problems = []
seen = set()
total = 0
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
        if name == ROOT + "Contents/MacOS/kit" and not mode & 0o100:
            problems.append("kit isn't executable")
for name in sorted(FILES - seen):
    problems.append(f"missing {name}")
if total > MAX_TOTAL:
    problems.append(f"it unpacks to more than {MAX_TOTAL} bytes")
if problems:
    sys.exit(f"{path} isn't a Kit Server archive:\n  " + "\n  ".join(problems))
PY
