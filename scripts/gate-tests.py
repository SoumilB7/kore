#!/usr/bin/env python3
"""scripts/gate-tests.py [--failing] [--flakes <tsv> --reruns <dir>] <target>=<log> ...

Every swift-testing log of a gate run, read whole: one line per target with its summary, then one
✘ line per failing test (with its first issue), per hung target and per target that never
reported. Nothing is cut: the ✘ count of the gate's report is the number of things that failed.
--failing prints "<target>\t<test>" per failing test (what the gate reruns). With --flakes, a
failing test on the known-flakes list whose rerun (<dir>/<target>.<test>.log) ran that test and
passed it is counted as flaky, not failed; one that failed again, was skipped or didn't run stays a ✘.
"""
import re
import sys

ANSI = re.compile(r"\x1b\[[0-9;]*m")
FAILED = re.compile(r"✘ Test (?!run with )(.+?) failed after ([0-9.]+) seconds")
ISSUE = re.compile(r"✘ Test (.+?) recorded an issue(?: with \d+ arguments?.*?)? at ([^:]+:\d+)(?::\d+)?: (.*)")
RUN = re.compile(r"[✔✘] Test run with (\d+) tests? in (\d+) suites? (passed|failed) after ([0-9.]+) seconds")
HUNG = re.compile(r"^✘ (\S+) failed: hung past .*")


def base(name):
    return name.split("(")[0]


def flakes(path):
    out = {}
    for line in open(path):
        if line.strip() and not line.startswith("#"):
            cols = line.rstrip("\n").split("\t")
            if len(cols) >= 3:
                out[(cols[0], cols[1])] = cols[2]
    return out


def rerun_passed(directory, target, name):
    try:
        text = ANSI.sub("", open(f"{directory}/{target}.{base(name)}.log", errors="replace").read())
    except OSError:
        return None
    ran = re.compile(r"✔ Test " + re.escape(base(name)) + r"\(.*\) passed after")
    return any(int(r.group(1)) > 0 and r.group(3) == "passed" for r in RUN.finditer(text)) and bool(ran.search(text)) and "✘" not in text


def read(target, path):
    try:
        text = ANSI.sub("", open(path, errors="replace").read())
    except OSError:
        return [], [f"✘ {target}: no log"], []
    lines = text.split("\n")
    issues, failed, hung, runs = {}, [], [], []
    for line in lines:
        m = ISSUE.search(line)
        if m and m.group(1) not in issues:
            issues[m.group(1)] = f"{m.group(2)}: {m.group(3)[:160]}"
        m = FAILED.search(line)
        if m:
            failed.append((m.group(1), m.group(2)))
        if HUNG.match(line):
            hung.append(line.strip())
        m = RUN.search(line)
        if m:
            runs.append(m)
    head, crosses = [], []
    for run in runs:
        head.append(f"{target}: {run.group(1)} tests {run.group(3)} in {float(run.group(4)):.1f} s")
    seen = set()
    for name, secs in failed:
        if name in seen:
            continue
        seen.add(name)
        crosses.append(f"✘ test {target} {name} ({float(secs):.1f} s){': ' + issues[name] if name in issues else ''}")
    crosses += hung
    if not runs and not hung:
        crosses.append(f"✘ {target}: no summary (the test process died or never ran)")
    elif any(r.group(3) == "failed" for r in runs) and not failed and not hung:
        crosses.append(f"✘ {target}: the run failed with no failing test named")
    return head, crosses, [n for n, _ in failed]


def main(args):
    failing_only = "--failing" in args
    args = [a for a in args if a != "--failing"]
    known, reruns = {}, None
    if "--flakes" in args:
        i = args.index("--flakes")
        known = flakes(args[i + 1])
        del args[i:i + 2]
    if "--reruns" in args:
        i = args.index("--reruns")
        reruns = args[i + 1]
        del args[i:i + 2]
    heads, crosses, flaky = [], [], []
    for arg in args:
        target, _, path = arg.partition("=")
        h, c, names = read(target, path)
        if failing_only:
            for n in dict.fromkeys(names):
                print(f"{target}\t{n}")
            continue
        for n in dict.fromkeys(names):
            why = known.get((target, base(n)))
            if why is None or reruns is None:
                continue
            mark = next((x for x in c if x.startswith(f"✘ test {target} {n} ")), None)
            if rerun_passed(reruns, target, n):
                if mark:
                    c.remove(mark)
                flaky.append(f"flaky {target} {n}: failed, passed on its rerun alone ({why})")
            elif mark:
                c[c.index(mark)] = mark + " [known flaky: failed on its rerun too]"
        heads += h
        crosses += c
    if failing_only:
        return 0
    for line in heads + flaky + crosses:
        print(line)
    if known:
        print(f"flaky {len(flaky)} (passed on rerun), failed {sum(1 for c in crosses if c.startswith('✘ test '))}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
