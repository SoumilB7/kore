import os
import re

cat = "Sources/KoreStorylines/Catalogue"
lib = ["Sources/KoreStorylines/Locate", "Sources/KoreStorylines/Steps"]
ui = "Sources/KoreUI"

def swift(root):
    for r, _, fs in os.walk(root):
        for f in fs:
            if f.endswith(".swift"):
                p = os.path.join(r, f)
                yield p, open(p, encoding="utf-8", errors="replace").read()

ID = re.compile(r"\bStoryID\.(\w+(?:\.\w+)?)")
HOOK = re.compile(r"\b(story[A-Z]\w*)")
CALL = re.compile(r"\.(\w+)\b")
ENV = re.compile(r"\bKORE_[A-Z0-9_]+\b")

ui_files = dict(swift(ui))
id_sites, member_sites, env_sites = {}, {}, {}
for p, text in ui_files.items():
    for m in ID.finditer(text):
        id_sites.setdefault(m.group(1), set()).add(p)
    for m in re.finditer(r"(?:func|var|let)\s+(story[A-Z]\w*)", text):
        member_sites.setdefault(m.group(1), set()).add(p)
    for m in ENV.finditer(text):
        env_sites.setdefault(m.group(0), set()).add(p)

member_sites = {k: v for k, v in member_sites.items() if len(v) == 1}
helpers = {}
for root in lib:
    for p, text in swift(root):
        for m in re.finditer(r"(?:static\s+)?func\s+(\w+)|static\s+var\s+(\w+)", text):
            name = m.group(1) or m.group(2)
            helpers.setdefault(name, []).append((p, text))

memo = {}

def reached(text, depth=0):
    if (id(text), depth) in memo:
        return memo[(id(text), depth)]
    out = set()
    for m in ID.finditer(text):
        key = m.group(1)
        out |= id_sites.get(key, set())
    for m in HOOK.finditer(text):
        out |= member_sites.get(m.group(1), set())
    for m in ENV.finditer(text):
        out |= env_sites.get(m.group(0), set())
    if depth < 2:
        for m in CALL.finditer(text):
            for p, body in helpers.get(m.group(1), []):
                out.add(p)
                out |= reached(body, depth + 1)
    memo[(id(text), depth)] = out
    return out

by_file = {}
for p, text in swift(cat):
    names = re.findall(r"^(?:final )?class (\w+)\s*:", text, re.M)
    families = set(re.findall(r"isFamily: Bool \{ self == (\w+)\.self", text))
    names = [n for n in names if n not in families and n[0].isupper()]
    if not names:
        continue
    chunks = re.split(r"^(?=(?:final )?class \w+\s*:)", text, flags=re.M)
    for chunk in chunks:
        m = re.match(r"(?:final )?class (\w+)\s*:", chunk)
        if not m or m.group(1) not in names:
            continue
        for f in reached(chunk) | {p}:
            by_file.setdefault(f, set()).add(m.group(1))

areas = []
mp = "scripts/gate-radius.map"
for line in open(mp):
    line = line.split("#", 1)[0].rstrip()
    if not line.strip() or line.startswith("smoke"):
        continue
    key, _, value = line.partition("\t")
    areas.append((key, value.split()))
stories_in = {}
for p, text in swift(cat):
    stem = os.path.basename(p)[:-6]
    stem = stem[: -len("Storylines")] if stem.endswith("Storylines") else stem
    fam = set(re.findall(r"isFamily: Bool \{ self == (\w+)\.self", text))
    stories_in[stem] = [n for n in re.findall(r"^(?:final )?class (\w+)\s*:", text, re.M) if n not in fam]
for p in ui_files:
    hit = next((files for prefix, files in sorted(areas, key=lambda a: -len(a[0])) if p.startswith(prefix)), None)
    if hit and hit != ["ALL"]:
        for stem in hit:
            by_file.setdefault(p, set()).update(stories_in.get(stem, []))

for f in sorted(by_file):
    print(f + "\t" + " ".join(sorted(by_file[f])))
