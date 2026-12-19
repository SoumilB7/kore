#!/usr/bin/env python3
"""scripts/gate-stories.py rerun-passed <rerun report.json> <first run's storylines dir> <name>

A known-flaky storyline's rerun clears its first failure only if it ran every variant the first
run had, and each of them passed a step and failed none: an empty report, a skipped variant or a
missing one is not a pass. Exit 0 when it passed.
"""
import glob
import json
import sys


def variants(path, name):
    out = {}
    for story in json.load(open(path)).get("stories", []):
        if story.get("name") == name:
            out[story.get("variant")] = [step.get("outcome") for step in story.get("steps", [])]
    return out


def rerun_passed(rerun, root, name):
    want = set()
    for path in glob.glob(f"{root}/s*/report.json"):
        want |= set(variants(path, name))
    try:
        got = variants(rerun, name)
    except (OSError, ValueError):
        return False
    return bool(want) and want <= set(got) and all("pass" in o and "fail" not in o for o in got.values())


if __name__ == "__main__":
    if len(sys.argv) != 5 or sys.argv[1] != "rerun-passed":
        sys.exit(__doc__)
    sys.exit(0 if rerun_passed(*sys.argv[2:]) else 1)
