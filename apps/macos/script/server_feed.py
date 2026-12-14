#!/usr/bin/env python3
"""Read, check and write Kit's server feed, website/server.json (ADR 0079).

    server_feed.py check FEED
    server_feed.py add FEED VERSION PROTOCOL SHA256
    server_feed.py live FEED [URL] [--wait SECONDS]

check refuses a feed that clients wouldn't read in full: every item must be
one apps/cli/command_line/server_update/feed.ard accepts, each version
once, and it holds no more than it should. add prints FEED with a new item,
refusing one that isn't higher than every item in it or whose protocol is
lower than theirs; it keeps, for each protocol, the newest release and the
newest release candidate when that is newer. live checks that URL serves
FEED byte for byte, waiting for a deploy up to SECONDS (default 600).

Writes nothing: add prints the new feed for its caller to write.
"""
import json
import re
import sys
import time
import urllib.request

URL = "https://akonwi.io/kit/server.json"
MAX_BYTES = 1 << 20
VERSION = re.compile(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-rc\.([1-9]\d*))?")
DIGEST = re.compile(r"[0-9a-f]{64}")
FIELDS = {"version", "tag", "protocol", "channel", "sha256"}
# Clients parse version numbers and protocols as Go ints and drop an item
# that overflows one; the feed keeps them where any build's int holds them.
LARGEST = 2**31 - 1


def die(message):
    sys.exit(f"server_feed: {message}")


def version_key(version):
    match = VERSION.fullmatch(version)
    if not match:
        die(f"{version!r} isn't a release version")
    major, minor, patch, rc = match.groups()
    if any(int(part) > LARGEST for part in (major, minor, patch, rc or "0")):
        die(f"{version!r} has a number above {LARGEST}")
    # A candidate orders below its release: 0.70.0-rc.2 < 0.70.0.
    return (int(major), int(minor), int(patch), int(rc) if rc else float("inf"))


def is_candidate(version):
    return "-rc." in version


def make_item(version, protocol, digest):
    version_key(version)
    return {
        "version": version,
        "tag": "v" + version,
        "protocol": protocol,
        "channel": "beta" if is_candidate(version) else "stable",
        "sha256": digest,
    }


def check_item(item):
    if not isinstance(item, dict) or set(item) != FIELDS:
        die(f"{item!r} doesn't have exactly the fields {sorted(FIELDS)}")
    version, protocol = item["version"], item["protocol"]
    if not isinstance(version, str) or not VERSION.fullmatch(version):
        die(f"{version!r} isn't a release version")
    version_key(version)
    if type(protocol) is not int or not 1 <= protocol <= LARGEST:
        die(f"{version}'s protocol {protocol!r} isn't a session protocol")
    if not isinstance(item["sha256"], str) or not DIGEST.fullmatch(item["sha256"]):
        die(f"{version}'s sha256 isn't 64 lowercase hex digits")
    if item != make_item(version, protocol, item["sha256"]):
        die(f"{version}'s tag or channel doesn't follow from its version")


def retained(items):
    """For each protocol, the newest release, and the newest candidate when
    it is newer, newest first."""
    keep = []
    for protocol in sorted({item["protocol"] for item in items}):
        mine = [item for item in items if item["protocol"] == protocol]
        stable = [item for item in mine if not is_candidate(item["version"])]
        newest = max(mine, key=lambda item: version_key(item["version"]))
        if stable:
            release = max(stable, key=lambda item: version_key(item["version"]))
            keep.append(release)
            if newest is not release:
                keep.append(newest)
        else:
            keep.append(newest)
    return sorted(keep, key=lambda item: version_key(item["version"]), reverse=True)


def read(path):
    data = open(path, "rb").read()
    if len(data) > MAX_BYTES:
        die(f"{path} is larger than {MAX_BYTES} bytes")
    try:
        feed = json.loads(data, object_pairs_hook=no_duplicate_keys)
    except ValueError as error:
        die(f"{path} isn't JSON: {error}")
    if not isinstance(feed, dict) or set(feed) != {"servers"} or not isinstance(feed["servers"], list):
        die(f'{path} isn\'t an object with only a "servers" array')
    items = feed["servers"]
    for item in items:
        check_item(item)
    versions = [item["version"] for item in items]
    if len(set(versions)) != len(versions):
        die(f"{path} lists a version twice")
    # Higher versions never speak older protocols.
    ordered = sorted(items, key=lambda item: version_key(item["version"]))
    for lower, higher in zip(ordered, ordered[1:]):
        if higher["protocol"] < lower["protocol"]:
            die(f"{higher['version']} speaks protocol {higher['protocol']}, below {lower['version']}'s {lower['protocol']}")
    if items != retained(items):
        die(f"{path} isn't newest first, or keeps an item it shouldn't")
    if data != render(items):
        die(f"{path} isn't formatted as server_feed.py writes it")
    return items


def no_duplicate_keys(pairs):
    keys = [key for key, _ in pairs]
    if len(set(keys)) != len(keys):
        die("an object repeats a key")
    return dict(pairs)


def render(items):
    return (json.dumps({"servers": items}, indent=2) + "\n").encode()


def add(path, version, protocol, digest):
    items = read(path)
    try:
        protocol = int(protocol, 10)
    except ValueError:
        die(f"{protocol!r} isn't a session protocol")
    item = make_item(version, protocol, digest)
    check_item(item)
    for other in items:
        if version_key(other["version"]) >= version_key(version):
            die(f"{version} isn't higher than {other['version']}, already in the feed")
        if other["protocol"] > protocol:
            die(f"{version} speaks protocol {protocol}, below {other['version']}'s {other['protocol']}")
    sys.stdout.buffer.write(render(retained(items + [item])))


def live(path, url, wait):
    expected = open(path, "rb").read()
    deadline = time.monotonic() + wait
    while True:
        # A query string passes the CDN's cache.
        request = urllib.request.Request(f"{url}?check={int(time.time())}", headers={"Cache-Control": "no-cache"})
        served = None
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                served = response.read(MAX_BYTES + 1)
        except OSError as error:
            print(f"server_feed: {url}: {error}", file=sys.stderr)
        if served == expected:
            print(f"{url} serves {path}")
            return
        if time.monotonic() >= deadline:
            die(f"{url} doesn't serve {path}")
        time.sleep(15)


def main(argv):
    if len(argv) == 2 and argv[0] == "check":
        read(argv[1])
    elif len(argv) == 5 and argv[0] == "add":
        add(*argv[1:])
    elif argv[:1] == ["live"] and 2 <= len(argv) <= 5:
        args = argv[1:]
        wait = 600
        if "--wait" in args:
            index = args.index("--wait")
            if index + 1 >= len(args):
                die("--wait takes seconds")
            wait = int(args[index + 1])
            del args[index : index + 2]
        if len(args) not in (1, 2):
            die("usage: server_feed.py live FEED [URL] [--wait SECONDS]")
        live(args[0], args[1] if len(args) == 2 else URL, wait)
    else:
        print(__doc__.strip(), file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main(sys.argv[1:])
