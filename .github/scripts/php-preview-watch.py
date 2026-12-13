#!/usr/bin/env python3
"""Looks for stable releases that could replace a preview version's pins.

Reads docker-library/php/pie/<version>, where each pinned line ends in
"# after X.Y.Z": the last stable release known not to work on that version.
For each, asks Packagist for the newest stable release above it and prints
one line per candidate:  <package> <current pin> <candidate>

Whether a candidate actually builds is the workflow's job, not this one's:
a release that declares support can still fail to compile (apcu 5.1.28 did).
"""
import json, re, sys, urllib.request

STABLE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")

def key(v):
    m = STABLE.match(v)
    return tuple(int(x) for x in m.groups()) if m else None

def releases(package):
    url = f"https://repo.packagist.org/p2/{package}.json"
    with urllib.request.urlopen(url, timeout=30) as r:
        data = json.load(r)
    return [v["version"] for v in data["packages"][package]]

def main(path):
    found = 0
    for line in open(path):
        m = re.match(r"^([\w.-]+/[\w.-]+):(\S+)\s+#\s*after\s+v?(\S+)", line)
        if not m:
            continue
        package, pin, after = m.groups()
        floor = key(after)
        stable = [v for v in releases(package) if key(v) and key(v) > floor]
        if stable:
            best = max(stable, key=key)
            print(package, pin, best)
            found += 1
    return found

if __name__ == "__main__":
    main(sys.argv[1])
