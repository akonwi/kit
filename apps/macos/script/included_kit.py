#!/usr/bin/env python3
"""Choose and check the CLI release a Kit for Mac package includes (ADR 0076,
ADR 0079), for include_kit.sh. Reads only what it is given; never touches the
network.

  included_kit.py tag release|beta < TAGS
    Prints the newest CLI release vX.Y.Z among TAGS, one tag per line. For a
    beta, prints instead the newest release candidate vX.Y.Z-rc.N when it is
    newer than that release. A candidate orders below its release and above
    every earlier release. Fails when there is no release.
  included_kit.py asset RELEASE_JSON TAG NAME
    Prints the URL and SHA-256 of the asset NAME of GitHub's release
    RELEASE_JSON, which must be TAG's published release: a prerelease
    exactly when TAG is a release candidate.
"""
import json
import re
import sys

# A release's tag, as include_kit.sh has always matched it.
RELEASE = re.compile(r"v([0-9]+)\.([0-9]+)\.([0-9]+)")
# A release candidate's tag, which a beta alone may include, canonical only.
CANDIDATE = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-rc\.([1-9][0-9]*)")


def parse(tag):
    """The order key of a CLI release or candidate tag, or None for any
    other tag. A release orders above each of its candidates."""
    match = RELEASE.fullmatch(tag)
    if match:
        return tuple(int(part) for part in match.groups()) + (float("inf"),)
    match = CANDIDATE.fullmatch(tag)
    if match:
        return tuple(int(part) for part in match.groups())
    return None


def is_candidate(tag):
    return "-rc." in tag


def newest(kind, tags):
    keyed = [(parse(tag), tag) for tag in tags]
    releases = [(key, tag) for key, tag in keyed if key and not is_candidate(tag)]
    if not releases:
        return None
    release = max(releases)
    if kind == "beta":
        candidates = [(key, tag) for key, tag in keyed if key and is_candidate(tag)]
        if candidates and max(candidates) > release:
            return max(candidates)[1]
    return release[1]


def asset(release, tag, name):
    candidate = is_candidate(tag)
    if (release.get("tag_name") != tag or release.get("draft") or
            bool(release.get("prerelease")) != candidate):
        kind = "release candidate" if candidate else "stable release"
        sys.exit(f"{tag} is not a published {kind}")
    assets = [a for a in release.get("assets", []) if a.get("name") == name]
    if len(assets) != 1:
        sys.exit(f"{tag} has no {name}")
    digest = assets[0].get("digest") or ""
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        sys.exit(f"GitHub reports no sha256 digest for {name}")
    return assets[0]["browser_download_url"], digest[len("sha256:"):]


def main(argv):
    if len(argv) == 3 and argv[1] == "tag" and argv[2] in ("release", "beta"):
        tag = newest(argv[2], sys.stdin.read().split())
        if not tag:
            sys.exit("No CLI release tag")
        print(tag)
    elif len(argv) == 5 and argv[1] == "asset" and parse(argv[3]):
        with open(argv[2]) as file:
            print(*asset(json.load(file), argv[3], argv[4]))
    else:
        sys.exit("usage: included_kit.py tag release|beta < TAGS | asset RELEASE_JSON TAG NAME")


if __name__ == "__main__":
    main(sys.argv)
