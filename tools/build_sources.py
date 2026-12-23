#!/usr/bin/env python3
"""Generate Sources.json: a map of Mac apps -> the vendor's own update endpoint.

Reads `livecheck` definitions (BSD-2) from a homebrew-cask checkout purely as data,
then queries each vendor endpoint and keeps only the ones whose answer agrees with
the known current version. Old Hat itself never runs or needs brew.

usage: build_sources.py CASK_JSON CASK_CHECKOUT OUT_JSON [--shard i/n]
"""
import json, re, subprocess, sys, os, warnings
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

warnings.simplefilter("ignore", FutureWarning)
VER = r"\d+(?:\.\d+)+"
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15"

def nums(v): return [int(x) for x in re.findall(r"\d+", v)][:8]

def livecheck_block(rb):
    blocks = re.findall(r"^( *)livecheck do\n(.*?)^\1end", rb, re.S | re.M)
    good = [b for _, b in blocks if not re.search(r"^\s*skip\b", b, re.M)]
    return good[-1] if good else None

def ids_of(c):
    quit_ids, prefs = set(), set()
    for a in c["artifacts"]:
        if not isinstance(a, dict): continue
        for u in a.get("uninstall") or []:
            q = u.get("quit") if isinstance(u, dict) else None
            for i in ([q] if isinstance(q, str) else q or []): quit_ids.add(i)
        for z in a.get("zap") or []:
            t = z.get("trash") if isinstance(z, dict) else None
            for p in ([t] if isinstance(t, str) else t or []):
                m = re.match(r"~/Library/Preferences/([\w.-]+)\.plist$", p)
                if m: prefs.add(m[1])
    return sorted(i for i in quit_ids if "*" not in i), sorted(prefs - quit_ids)

def apps_of(c):
    out = []
    for a in c["artifacts"]:
        if isinstance(a, dict) and "app" in a:
            names = [os.path.basename(x) for x in a["app"] if isinstance(x, str)]
            t = [x.get("target") for x in a["app"] if isinstance(x, dict)]
            out += [os.path.basename(x) for x in t if x] or names
    return sorted(set(out))

def candidate(c, root, by_token, depth=0):
    rb = open(os.path.join(root, c["ruby_source_path"]), encoding="utf-8").read()
    b = livecheck_block(rb)
    if not b:
        # no explicit feed: a GitHub release download implies the repo's latest release
        g = re.match(r"https://github\.com/[^/]+/[^/]+(?=/releases/download/)", c["url"])
        return {"kind": "github_latest", "url": g[0], "regex": None} if g and "livecheck do" not in rb else None
    m = re.search(r'^\s*cask "([^"]+)"', b, re.M)
    if m and depth < 2 and m[1] in by_token:
        return candidate(by_token[m[1]], root, by_token, depth + 1)
    m = re.search(r'^\s*url (:\w+|"[^"]+")', b, re.M)
    if not m: return None
    url = {":url": c["url"], ":homepage": c["homepage"]}.get(m[1], m[1].strip('"'))
    if not url or url.startswith(":"): return None
    # resolve the small set of variables definitions use; anything else is dropped
    vars_ = {"arch": ("", "")}
    for name, x, y in re.findall(r'^\s*(\w+)(?: =)? (?:on_arch_conditional )?arm: +"([^"]*)",\s*intel: +"([^"]*)"', rb, re.M):
        vars_.setdefault(name, (x, y)); vars_["arch"] = (x, y) if name == "arch" else vars_["arch"]
    o = re.search(r'^\s*os macos: "([^"]*)"', rb, re.M)
    if o: vars_["os"] = (o[1], o[1])
    url = re.sub(r"[?&]\w+=#\{Time\.now\.to_i\}", "", url)
    ver = c["version"].split(",")[0]
    url = url.replace("#{version.major}", ver.split(".")[0]).replace("#{version.major_minor}", ".".join(ver.split(".")[:2]))
    if "?" in url:  # an old version is fine as a query hint, never as part of the path
        h, q = url.split("?", 1); url = h + "?" + q.replace("#{version}", ver)
    urls = []
    for i in (0, 1):
        u = re.sub(r"#\{(\w+)\}", lambda m: vars_[m[1]][i] if m[1] in vars_ else m[0], url)
        if "#{" in u: return None
        urls.append(u)
    s = re.search(r"strategy :(\w+)", b)
    kind = s[1] if s else "page_match"
    r = re.search(r"regex\((?:/(.*)/(\w*)|%r\{(.*)\}(\w*))\)\s*$", b, re.M)
    regex = None
    if r:
        regex, fl = (r[1], r[2]) if r[1] is not None else (r[3], r[4])
        if "#{" in regex: regex = None
        else: regex = ("(?i)" if "i" in fl else "") + regex.replace(r"\/", "/").replace(r"\h", "[0-9a-fA-F]")
    post = None
    p = re.search(r"post_json: \{(.*?)\}", b, re.S)
    if p:
        post = {}
        for k, v in re.findall(r'(\w+):\s*("[^"]*"|\d+|true|false)', p[1]): post[k] = json.loads(v)
    e = {"kind": kind, "url": urls[0], "regex": regex}
    if urls[1] != urls[0]: e["urlIntel"] = urls[1]
    if post is not None: e["post"] = post
    return e

def downloads(c):
    """Vendor download URL with the version as a placeholder, for Apple silicon and Intel."""
    def one(url, version):
        ver, *rest = version.split(",")
        if not url.startswith("https://"): return None
        # a second version part (build number, commit) can't be predicted for the next release
        if any(len(x) > 1 and x in url for x in rest): return None
        return url.replace(ver, "{version}")
    arm = one(c["url"], c["version"])
    v = next((c["variations"][k] for k in ("golden_gate", "tahoe", "sequoia") if k in c["variations"]), {})
    intel = one(v.get("url", c["url"]), v.get("version", c["version"]))
    return {k: u for k, u in (("download", arm), ("downloadIntel", intel if intel != arm else None)) if u}

def curl(url, head=False, post=None):
    cmd = ["curl", "-sSL", "--compressed", "-m", "12", "--max-redirs", "8", "--max-filesize", "12000000",
           "--proto", "=https,http", "--proto-redir", "=https,http", "-A", UA]
    if head: cmd += ["-I"]
    if post is not None: cmd += ["-H", "Content-Type: application/json", "--data-raw", json.dumps(post)]
    r = subprocess.run(cmd + ["--", url], capture_output=True)
    return r.stdout.decode("utf-8", "replace") if r.returncode == 0 or head else ""

def agrees(got, want):
    """Exact only: a newer-looking answer may be a beta, and a beta must never be 'required'."""
    return bool(got) and got.strip().lstrip("v") == want

STABLE = {"", "stable", "release", "production"}
def sparkle_latest(t):
    """Highest stable item, mirroring SparkleFeed in the app. Returns the display version."""
    best_ = None
    for it in re.findall(r"<item\b.*?</item>", t, re.S):
        def f(tag):
            m = re.search(r"<sparkle:%s>\s*([^<]*?)\s*</" % tag, it) or re.search(r'sparkle:%s="([^"]*)"' % tag, it)
            return m[1] if m else ""
        if f("channel").lower() not in STABLE: continue
        build, short = f("version"), f("shortVersionString") or f("version")
        if build and (best_ is None or nums(build) > nums(best_[0])): best_ = (build, short)
    return best_[1] if best_ else None

def best(regex, text):
    try: hits = [m if isinstance(m, str) else m[0] for m in re.findall(regex, text)]
    except re.error: return None
    hits = [h for h in hits if re.search(r"\d", h)]
    return max(hits, key=nums) if hits else None

def find_path(node, want, path=(), depth=0):
    if depth > 7: return []
    if isinstance(node, str): return [path] if node.lstrip("v") == want else []
    out = []
    if isinstance(node, dict):
        for k, v in node.items(): out += find_path(v, want, path + (k,), depth + 1)
    elif isinstance(node, list) and node: out += find_path(node[0], want, path + (0,), depth + 1)
    return out

def derive_regex(text, want):
    """Turn 'Slack-4.53.304-macOS.dmg' into 'Slack-(\\d+(?:\\.\\d+)+)-macOS\\.dmg'."""
    for m in re.finditer(re.escape(want), text):
        pre = re.search(r"[A-Za-z][\w%+.-]*$", text[:m.start()][-40:])
        suf = re.match(r"[\w.-]*\.(?:dmg|zip|pkg|tar\.gz|tbz)", text[m.end():][:40])
        if pre and suf and not re.search(r"\d", pre[0]):
            sfx = re.sub(r"(?<!\w)[0-9a-f]{7,}|\d{3,}", "@@", suf[0])
            return re.escape(pre[0]) + "(" + VER + ")" + re.escape(sfx).replace("@@", r"\w+")

def verify(e, version):
    want = version.split(",")[0]
    k, url = e["kind"], e["url"]
    if k in ("github_latest", "github_releases"):
        m = re.match(r"https://github\.com/([^/]+/[^/#?]+)", url)
        if not m: return None
        # Tags are resolved through github.com redirects at runtime (no API quota), so the
        # tag must look exactly like the known-good one; other tags in the repo are ignored.
        tag = re.search(r"/releases/download/([^/]+)/", e["download"])
        if not tag or tag[1].count(want) != 1: return None
        pre, suf = tag[1].split(want)
        if re.search(r"\d", suf): return None
        rx = "^" + re.escape(pre) + r"(\d+(?:\.\d+)*)" + re.escape(suf) + "$"
        return {"kind": "github", "url": "https://github.com/" + re.sub(r"\.git$", "", m[1]), "regex": rx}
    if not re.search(VER, want) or not url.startswith("https://"): return None
    if k == "header_match":
        t = curl(url, head=True)
        t = "\n".join(l for l in t.splitlines() if re.match(r"(?i)(location|content-disposition):", l))
        for rx in (e["regex"], derive_regex(t, want)):
            if rx and agrees(best(rx, t), want): return {**e, "kind": "header", "regex": rx}
        return None
    if k == "extract_plist": return None
    t = curl(url, post=e.get("post"))
    if not t: return None
    if k == "sparkle":
        v = sparkle_latest(t)
        return {**e, "kind": "sparkle", "regex": None} if v and agrees(v.split(" ")[0], want) else None
    if k == "electron_builder":
        m = re.search(r"^version:\s*['\"]?([\w.+-]+)", t, re.M)
        return {**e, "kind": "electron", "regex": None} if m and agrees(m[1], want) else None
    if k == "json":
        try: ps = find_path(json.loads(t), want)
        except ValueError: ps = []
        if ps: return {**e, "kind": "json", "path": list(min(ps, key=len)), "regex": None}
    body = t.replace("\\/", "/")
    if e["regex"] and agrees(best(e["regex"], body), want): return {**e, "kind": "page"}
    rx = derive_regex(body, want)
    if rx and best(rx, body) == want: return {**e, "kind": "page", "regex": rx}
    return None

def main():
    casks = json.load(open(sys.argv[1])); root = sys.argv[2]; out = sys.argv[3]
    i, n = map(int, sys.argv[5].split("/")) if len(sys.argv) > 5 else (0, 1)
    by = {c["token"]: c for c in casks}
    jobs, stat = [], Counter()
    for c in casks:
        q, p = ids_of(c); apps = apps_of(c)
        if c["disabled"] or not (apps or q): continue
        jobs.append((c, q, p, apps))
    jobs = jobs[i::n]
    def run(j):
        c, q, p, apps = j
        try: e = candidate(c, root, by); k = e["kind"] if e else "none"; v = verify({**e, "download": c["url"]}, c["version"]) if e else None
        except Exception as x: return None, "error:" + type(x).__name__
        if not v:
            # no usable vendor endpoint: fall back to the public registry's record of the version
            if c["version"] == "latest" or not re.search(VER, c["version"]): return None, k + ":no"
            v = {"kind": "json", "url": f"https://formulae.brew.sh/api/cask/{c['token']}.json", "path": ["version"], "registry": True}
            k += ":registry"
        v = {k2: v2 for k2, v2 in v.items() if v2 is not None and k2 != "download"}
        return {"id": c["token"], "name": (c["name"] or [c["token"]])[0], "apps": apps, "bundleIDs": q,
                "hintIDs": p, "homepage": c["homepage"], **downloads(c), **v}, k if "registry" in k else k + ":ok"
    res = []
    with ThreadPoolExecutor(24) as ex:
        for r, s in ex.map(run, jobs):
            stat[s] += 1
            if r: res.append(r)
    # an ID listed by several apps (updaters, helpers) identifies none of them
    family = lambda c: c["token"].split("@")[0]
    owners = {}
    for c in casks:
        for x in ids_of(c)[0]: owners.setdefault(x.lower(), set()).add(family(c))
    # on its own, but still confirms a file name match (Chrome's ID is also listed by a video tool).
    for r in res:
        shared = [x for x in r["bundleIDs"] if len(owners[x.lower()]) > 1]
        r["bundleIDs"] = [x for x in r["bundleIDs"] if x not in shared]
        r["hintIDs"] = r["hintIDs"] + shared
    cur = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "curated.json"))) if i == 0 else []
    for x in cur:
        if x["id"] in by: x.update({k: u for k, u in downloads(by[x["id"]]).items() if k not in x})
    curated = {c["id"] for c in json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "curated.json")))}
    res = [r for r in res if r["id"] not in curated and (r["apps"] or r["bundleIDs"])] + cur
    res.sort(key=lambda r: r["id"])
    json.dump(res, open(out, "w"), indent=0, ensure_ascii=False)
    print(len(jobs), "candidates ->", len(res), dict(stat))
main()
