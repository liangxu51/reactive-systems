#!/usr/bin/env python3
"""Normalize a `helm template` render so renders of two commits can be diffed.

The chart and its subcharts generate some values at render time with
randAlphaNum - Mongo/API/Grafana passwords, the Mongo keyfile, the Kafka
cluster ID - because `lookup` returns nothing under `helm template`, so
two renders of the *same* commit already differ. Rather than keep a list
of those fields (which goes stale the moment a template adds another),
this takes two renders of one commit and masks every value that differs
between them. Whatever survives is deterministic, so a remaining diff
between two commits is a real change - including a change to a fixed
Secret value, which blanket Secret masking would hide.

Output is the first render with those values replaced by "<random>", in
Helm's own document order, each document headed by the template it came
from so a diff points at the file to look at.

Usage: normalize-render.py render-a.yaml render-b.yaml > normalized.yaml
"""

import re
import sys

import yaml

SOURCE = re.compile(r"^# Source: (.+)$", re.MULTILINE)
RANDOM = "<random>"


def documents(path):
    # Split on document markers ourselves rather than via safe_load_all so
    # each document keeps the "# Source:" comment Helm puts above it.
    with open(path) as f:
        text = f.read()
    docs = []
    for chunk in re.split(r"^---\s*$", text, flags=re.MULTILINE):
        body = yaml.safe_load(chunk)
        if body:
            source = SOURCE.search(chunk)
            docs.append((source.group(1) if source else "?", body))
    return docs


def mask(a, b):
    """Return a with every leaf that differs from b replaced by RANDOM."""
    if isinstance(a, dict) and isinstance(b, dict) and a.keys() == b.keys():
        return {k: mask(a[k], b[k]) for k in a}
    if isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        return [mask(x, y) for x, y in zip(a, b)]
    return a if a == b else RANDOM


def main():
    first, second = documents(sys.argv[1]), documents(sys.argv[2])
    if [s for s, _ in first] != [s for s, _ in second]:
        sys.exit("normalize-render: the two renders have different documents; "
                 "the chart's structure itself is non-deterministic")
    out = sys.stdout
    for (source, a), (_, b) in zip(first, second):
        out.write(f"---\n# Source: {source}\n")
        yaml.safe_dump(mask(a, b), out, sort_keys=False, width=1000)


if __name__ == "__main__":
    main()
