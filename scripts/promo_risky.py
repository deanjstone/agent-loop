#!/usr/bin/env python3
"""Classify a deploy range's changed paths as risky (config#2641).

Reads changed paths on stdin, one per line. Prints `<kind>\\t<path>` for each risky path and
exits 0; exits 1 when none is risky. The kinds and globs come from promo-risky-paths.txt beside
this file.
"""

import fnmatch
import os
import sys

RULES_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "promo-risky-paths.txt")


def load_rules(path):
    rules = []
    with open(path, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            kind, glob = line.split(None, 1)
            rules.append((kind, glob.strip()))
    return rules


def classify(path, rules):
    basename = os.path.basename(path)
    for kind, glob in rules:
        if fnmatch.fnmatch(path, glob) or fnmatch.fnmatch(basename, glob):
            return kind
    return None


def main():
    rules = load_rules(RULES_FILE)
    risky = []
    for raw in sys.stdin:
        path = raw.strip()
        if not path:
            continue
        kind = classify(path, rules)
        if kind:
            risky.append((kind, path))
    for kind, path in risky:
        print(f"{kind}\t{path}")
    return 0 if risky else 1


if __name__ == "__main__":
    sys.exit(main())
