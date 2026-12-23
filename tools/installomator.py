#!/usr/bin/env python3
"""Adds developer Team IDs, missing download links and a few apps from Installomator's labels.

usage: installomator.py LABELS_DIR SOURCES_JSON

Labels are shell scripts. They are only read as text here, never run, so anything they compute is skipped.
"""
import concurrent.futures as cf, json, pathlib, re, subprocess, sys
from urllib.parse import urlparse

labels_dir, path = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
sources = json.loads(path.read_text())

# Hosts that many unrelated vendors share, so matching on them proves nothing.
SHARED = {"github.com", "githubusercontent.com", "github.io", "amazonaws.com", "cloudfront.net", "googleapis.com", "brew.sh",
          "sourceforge.net", "azureedge.net", "windows.net", "digitaloceanspaces.com", "apple.com", "bitbucket.org",
          "gitlab.com", "appcenter.ms", "backblazeb2.com", "akamaized.net", "fastly.net", "r2.dev", "wikipedia.org"}
TWO = {"co", "com", "org", "net", "ac", "gov"}
def domain(u):
    try: p = (urlparse(u).hostname or "").lower().split(".")
    except ValueError: return ""
    n = 3 if len(p) > 2 and len(p[-1]) == 2 and p[-2] in TWO else 2
    return ".".join(p[-n:])
def domains(urls): return {domain(u) for u in urls if u} - SHARED - {""}
def repos(text): return {m.lower().removesuffix(".git") for m in re.findall(r"github\.com/([\w.-]+/[\w.-]+)", text)}

def parse(f):
    # Comments often credit people or cite unrelated pages.
    t = "\n".join(l for l in f.read_text(errors="replace").splitlines() if not l.lstrip().startswith("#"))
    def lits(k): return re.findall(rf'^\s*{k}=["\']?([^"\'$`()\n]+?)["\']?\s*;?\s*$', t, re.M)
    name = lits("name")
    git = {f"{a}/{b}" for a, b in re.findall(r'(?:downloadURLFromGit|versionFromGit)\s+"?([\w.-]+)"?\s+"?([\w.-]+)"?', t)}
    return dict(label=f.stem, name=name[0] if len(set(name)) == 1 else None, app=(lits("appName") or [None])[0],
                type=(lits("type") or [""])[0], teams=sorted({x for x in lits("expectedTeamID") if re.fullmatch(r"[A-Z0-9]{10}", x)}),
                ids=set(lits("bundleID")), git=git, urls=re.findall(r"https://[^\s\"'`)<>|]+", t),
                dl=[u for u in lits("downloadURL") if u.startswith("https://")], assigns=len(re.findall(r"^\s*downloadURL=", t, re.M)))

labels = [l for l in map(parse, sorted(labels_dir.glob("*.sh"))) if l["name"] and l["teams"]]
by_app = {}
for s in sources:
    for a in s["apps"]: by_app.setdefault(a.lower(), []).append(s)

def same_vendor(l, s):
    if l["ids"] & set(s["bundleIDs"]): return True
    mine = " ".join(str(s.get(k, "")) for k in ("url", "download", "homepage"))
    if {g.lower() for g in l["git"]} & repos(mine): return True
    # When both name a repository and they differ, it's a fork or a new owner.
    if l["git"] and repos(mine): return False
    return bool(domains(l["urls"]) & domains([s.get("homepage"), s.get("download"), s["url"]]))

teams, fills, new, skipped = {}, {}, {}, 0
for l in labels:
    file = (l["app"] or l["name"] + ".app").lower()
    hits = by_app.get(file, [])
    good = [s for s in hits if same_vendor(l, s)]
    skipped += bool(hits) and not good
    for s in good:
        teams.setdefault(s["id"], set()).update(l["teams"])
        if "download" not in s and "@" not in s["id"] and l["assigns"] == 1 and len(l["dl"]) == 1: fills.setdefault(s["id"], l["dl"][0])
    if not hits and len(l["git"]) == 1 and re.fullmatch(r"[\w .+&-]+", l["name"]): new.setdefault(file, l)

def head(u):
    r = subprocess.run(["curl", "-sIL", "-m", "15", "--max-redirs", "8", "--proto", "=https", "--proto-redir", "=https", "-A", "Mozilla/5.0 (Macintosh) OldHat/1.0",
                        "-o", "/dev/null", "-w", "%{http_code} %{url_effective} %{content_type}", "--", u], capture_output=True, text=True)
    return (r.stdout.split(" ") + ["", "", ""])[:3]
def live(u): c, _, t = head(u); return c == "200" and "text" not in t
def tagged(repo): return re.fullmatch(r"v?\d+(\.\d+)+", head(f"https://github.com/{repo}/releases/latest")[1].rpartition("/releases/tag/")[2])

with cf.ThreadPoolExecutor(32) as ex:
    fill_ok = dict(zip(fills, ex.map(live, fills.values())))
    new_ok = dict(zip(new, ex.map(lambda l: bool(tagged(next(iter(l["git"])))), new.values())))

for s in sources:
    s.pop("teamIDs", None)
    if s["id"] in teams: s["teamIDs"] = sorted(teams[s["id"]])
    if fill_ok.get(s["id"]): s["download"] = fills[s["id"]]
for file, l in new.items():
    if new_ok[file]:
        sources.append(dict(id="installomator-" + l["label"], name=l["name"], apps=[l["app"] or l["name"] + ".app"], bundleIDs=sorted(l["ids"]),
                            kind="github", url="https://github.com/" + next(iter(l["git"])), teamIDs=l["teams"]))
sources.sort(key=lambda s: s["id"])
path.write_text("[\n" + ",\n".join(json.dumps(s, ensure_ascii=False, separators=(",", ":")) for s in sources) + "\n]\n")
print(f"{len(labels)} usable labels; Team IDs on {len(teams)} apps; {sum(fill_ok.values())}/{len(fills)} new links; "
      f"{sum(new_ok.values())}/{len(new)} new apps; {skipped} labels skipped as a different vendor")
