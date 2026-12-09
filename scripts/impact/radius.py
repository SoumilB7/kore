import json
import os
import re
import subprocess
import sys

changed_path, diff_path, package_path, plain = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
changed = [l.strip() for l in open(changed_path) if l.strip()]
diff = open(diff_path, errors="replace").read()
package = json.load(open(package_path))
here = os.path.dirname(os.path.abspath(__file__))

targets = {}
for t in package.get("targets", []):
    deps = []
    for d in t.get("dependencies", []):
        kind = next(iter(d))
        value = d[kind]
        name = value[0] if isinstance(value, list) else value
        if kind in ("byName", "target"):
            deps.append(name)
    root = "Tests" if t["type"] == "test" else "Sources"
    targets[t["name"]] = ((t.get("path") or f"{root}/{t['name']}").rstrip("/") + "/", deps, t["type"])

def owner(path):
    best = None
    for name, (prefix, _, _) in targets.items():
        if path.startswith(prefix) and (best is None or len(prefix) > len(targets[best][0])):
            best = name
    return best

dependents = {n: set() for n in targets}
for n, (_, deps, _) in targets.items():
    for d in deps:
        dependents.setdefault(d, set()).add(n)

def reach(start):
    seen, todo = set(start), list(start)
    while todo:
        for n in dependents.get(todo.pop(), ()):
            if n not in seen:
                seen.add(n)
                todo.append(n)
    return seen

def lines_by_file():
    out, cur = {}, None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            cur = line[6:] if line.startswith("+++ b/") else None
        elif line.startswith("--- a/") and cur is None:
            pass
        elif cur and line[:1] in "+-" and not line.startswith(("+++", "---")):
            out.setdefault(cur, []).append(line[1:])
    return out

edits = lines_by_file()
DECL = re.compile(r"\b(?:package|public|open)\s+(?:static\s+|final\s+|override\s+|nonisolated\s+|mutating\s+)*(?:func|var|let|init|case|struct|class|enum|protocol|actor|typealias)\s*(\w+)?")
LINKS = [
    ("hook", re.compile(r"\bKORE_[A-Z0-9_]+\b")),
    ("setting", re.compile(r'(?:forKey:\s*|AppStorage\(\s*)"([^"]{3,})"')),
    ("notification", re.compile(r'Notification\.Name\(\s*(?:rawValue:\s*)?"([^"]+)"')),
    ("wire", re.compile(r'"((?:chat|tab|board|box|link|file|folder|folders|fs|sync|pipe|mac|auth|agent|arsenal|account|device|net|term|git|history|group|window|login|usage|update)\.[a-zA-Z][\w.]*)"')),
]
TYPE = re.compile(r"^(\s*)(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:package|public|open|internal|private|fileprivate|final|indirect)\s+)*(?:struct|class|enum|actor|protocol|extension)\s+([\w.]+)")

def holders(path):
    out, stack = {}, []
    try:
        lines = open(path, errors="replace").read().split("\n")
    except OSError:
        return out
    for l in lines:
        if not l.strip():
            continue
        ind = len(l) - len(l.lstrip())
        while stack and stack[-1][0] >= ind:
            stack.pop()
        t = TYPE.match(l)
        m = DECL.search(l)
        if m and m.group(1):
            out.setdefault(m.group(1), set()).add(stack[-1][1].split(".")[-1] if stack else None)
        if t:
            stack.append((ind, t.group(2)))
    return out

contracts, links, held = {}, {}, {}
for path, ls in edits.items():
    if path.endswith(".swift"):
        for k, v in holders(path).items():
            held.setdefault(k, set()).update(v)
    if not path.endswith((".swift", ".kt")):
        continue
    for l in ls:
        m = DECL.search(l)
        if m and m.group(1) and owner(path) and targets[owner(path)][2] != "test":
            contracts.setdefault(m.group(1), set()).add(path)
        for kind, rx in LINKS:
            for hit in rx.finditer(l):
                tok = hit.group(1) if rx.groups else hit.group(0)
                links.setdefault((kind, tok), set()).add(path)

_text = {}
def users_of_type(t, f):
    if f not in _text:
        try:
            _text[f] = set(re.findall(r"\w+", open(f, errors="replace").read()))
        except OSError:
            _text[f] = set()
    return t in _text[f]

def users(word, fixed):
    args = ["rg", "-l", "--no-config", "--no-messages", "-g", "*.swift", "-g", "*.kt", "-g", "*.sh", "-g", "*.py"]
    args += ["-F", word] if fixed else ["-w", word]
    args += ["Sources", "Tests", "android", "scripts"]
    try:
        return set(subprocess.run(args, capture_output=True, text=True).stdout.split())
    except FileNotFoundError:
        return set()

reached = {}
for name, where in contracts.items():
    if len(name) < 4:
        continue
    homes = {owner(w) for w in where if owner(w)}
    allowed = reach(homes)
    types = held.get(name, {None})
    for f in users(name, False) - set(changed):
        if f.endswith(".swift") and owner(f) in allowed and (None in types or any(users_of_type(t, f) for t in types)):
            reached.setdefault(f, set()).add(f"contract {name}")
link_users = {}
for (kind, tok), where in links.items():
    us = users(tok, True)
    link_users[(kind, tok)] = us
    for f in us - set(changed):
        reached.setdefault(f, set()).add(f"{kind} {tok}")

def table(name):
    out = {}
    p = os.path.join(here, name)
    if os.path.exists(p):
        for line in open(p):
            k, _, v = line.rstrip("\n").partition("\t")
            out[k] = v.split()
    return out

suites_by_file, stories_by_file = table("tests.tsv"), table("stories.tsv")
scope = list(changed) + sorted(reached)
suites, stories, fallback = set(), set(), set()
for f in scope:
    if f in suites_by_file:
        suites.update(suites_by_file[f])
    elif f.startswith(("Sources/", "Tests/")) and owner(f):
        t = owner(f)
        if targets[t][2] == "test":
            fallback.add(t)
        else:
            fallback.update(n for n in reach({t}) if targets[n][2] == "test")
    stories.update(stories_by_file.get(f, []))
    if f.startswith("Sources/KoreStorylines/Catalogue/"):
        text = open(f, errors="replace").read() if os.path.exists(f) else ""
        fam = set(re.findall(r"isFamily: Bool \{ self == (\w+)\.self", text))
        stories.update(n for n in re.findall(r"^(?:final )?class (\w+)\s*:", text, re.M) if n not in fam)

all_stories = any(f.startswith(("Sources/KoreStorylines/Engine/", "Sources/kore-storylines/")) for f in changed)
touched_targets = sorted({owner(f) for f in changed if owner(f)})
android = any(f.startswith("android/") for f in scope)

if plain:
    for f in changed:
        print(f"file\t{f}")
    for f in sorted(reached):
        print(f"reach\t{f}")
    for k, t in sorted(links):
        print(f"link\t{k}\t{t}")
    for s in sorted(suites):
        print(f"suite\t{s}")
    for t in sorted(fallback):
        print(f"target\t{t}")
    if all_stories:
        print("story\t*")
    for s in sorted(stories):
        print(f"story\t{s}")
    sys.exit(0)

print(f"== changed {len(changed)} files; targets {' '.join(touched_targets) or '-'}")
print(f"== contracts {len(contracts)}" + ("" if not contracts else ": " + ", ".join(sorted(contracts)[:12]) + (" …" if len(contracts) > 12 else "")))
print(f"== hidden links {len(links)}")
for (kind, tok) in sorted(links):
    others = sorted(link_users[(kind, tok)] - set(changed))
    print(f"  {kind:12} {tok}  also in {len(others)}: {', '.join(others[:5])}{' …' if len(others) > 5 else ''}")
print(f"== reached {len(reached)} more files")
for f in sorted(reached)[:25]:
    print(f"  {f}  ({'; '.join(sorted(reached[f])[:2])})")
if len(reached) > 25:
    print(f"  … {len(reached) - 25} more")
print(f"== tests: {len(suites)} suites from the index" + (f"; whole targets (not in the index): {' '.join(sorted(fallback))}" if fallback else ""))
for s in sorted(suites)[:40]:
    print(f"  {s}")
if len(suites) > 40:
    print(f"  … {len(suites) - 40} more")
if all_stories:
    print("== storylines: every one (the storyline engine changed)")
print(f"== storylines {len(stories)}: {', '.join(sorted(stories)[:30])}{' …' if len(stories) > 30 else ''}")
if android:
    print("== android check")
