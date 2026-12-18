#!/usr/bin/env python3
"""Current-vs-latest inventory of every service this repo deploys.

Reads ../components.yaml, extracts the pinned version from the repo (and the
node versions from the live cluster), asks upstream for the newest stable
release, and prints one row per component. Exits 2 if an image pinned in
apps/ is not described in components.yaml (add it; never skip it).

Usage: inventory.py [--json] [--track gitops|tofu|platform|toolchain] [--no-live]
Needs: python3 + PyYAML + packaging, `gh` (authenticated), kubectl (for --live).
"""
import argparse, concurrent.futures as cf, json, pathlib, re, subprocess, sys, urllib.request
import yaml
from packaging.version import InvalidVersion, Version

ROOT = pathlib.Path(__file__).resolve().parents[4]
COMPONENTS = pathlib.Path(__file__).resolve().parents[1] / "components.yaml"
ENV_HCL = ROOT / "tofu/live/prod/env.hcl"
MISE = ROOT / "mise.toml"


def sh(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
    return r.stdout.strip() if r.returncode == 0 else ""


def scan_files():
    files = [p for ext in ("yaml", "yml") for p in (ROOT / "apps").rglob(f"*.{ext}")
             if not p.name.endswith(".enc.yaml")]
    return files + [ENV_HCL]


def image_refs(files):
    """{(repo, tag): [relative file:line, ...]} for every `image: repo:tag` / `image = "repo:tag"`."""
    out = {}
    pat = re.compile(r'image\s*[:=]\s*["\']?([^\s"\'@:]+(?::\d+)?[^\s"\'@:]*):([^\s"\'@]+)')
    for f in files:
        for n, line in enumerate(f.read_text().splitlines(), 1):
            m = pat.search(line)
            if m and "${" not in line:
                out.setdefault((m.group(1), m.group(2)), []).append(f"{f.relative_to(ROOT)}:{n}")
    return out


def current_for(comp, refs, live):
    pin = comp["pin"]
    if "image" in pin:
        tags = sorted({t for (r, t) in refs if r == pin["image"]})
        locs = [l for (r, t), ls in refs.items() if r == pin["image"] for l in ls]
        return (", ".join(tags) or None), locs
    if "hcl" in pin:
        m = re.search(rf'^\s*{re.escape(pin["hcl"])}\s*=\s*"([^"]+)"', ENV_HCL.read_text(), re.M)
        return (m.group(1) if m else None), [str(ENV_HCL.relative_to(ROOT))]
    if "mise" in pin:
        m = re.search(rf'^"?{re.escape(pin["mise"])}"?\s*=\s*"([^"]+)"', MISE.read_text(), re.M)
        return (m.group(1) if m else None), ["mise.toml"]
    if "live" in pin:
        return live.get(pin["live"]), ["kubectl get nodes"]
    if "file" in pin:
        m = re.search(pin["re"], (ROOT / pin["file"]).read_text())
        return (m.group(1) if m else None), [pin["file"]]
    return None, []


def live_versions():
    out = sh("kubectl", "get", "nodes", "-o", "jsonpath={range .items[*]}{.status.nodeInfo.osImage}|{.status.nodeInfo.kubeletVersion}{\"\\n\"}{end}")
    talos, k8s = set(), set()
    for line in out.splitlines():
        os_, kv = line.split("|")
        m = re.search(r"v[\d.]+", os_)
        if m:
            talos.add(m.group(0))
        k8s.add(kv)
    return {"talos": "/".join(sorted(talos)) or None, "kubernetes": "/".join(sorted(k8s)) or None}


def latest_github(repo, strip):
    t = sh("gh", "api", f"repos/{repo}/releases/latest", "--jq", '.tag_name+" "+.published_at[:10]')
    if not t:
        t = sh("gh", "api", f"repos/{repo}/tags?per_page=1", "--jq", ".[0].name")
    if not t:
        return None, None
    tag, _, date = t.partition(" ")
    if strip:
        tag = re.sub(strip, "", tag)
        if re.fullmatch(r"\d+(_\d+)+", tag):
            tag = tag.replace("_", ".")
    return tag, date or None


def latest_helm(repo, chart):
    try:
        req = urllib.request.Request(repo.rstrip("/") + "/index.yaml", headers={"User-Agent": "update-all-services"})
        idx = yaml.safe_load(urllib.request.urlopen(req, timeout=90).read())
        best = None
        for e in idx["entries"][chart]:
            try:
                v = Version(e["version"].lstrip("v"))
            except InvalidVersion:
                continue
            if v.pre:
                continue
            if best is None or v > best[0]:
                best = (v, e["version"], e.get("appVersion"), (e.get("created") or "")[:10])
        return (f"{best[1]} (app {best[2]})", best[3]) if best else (None, None)
    except Exception as ex:  # noqa: BLE001 - report, don't crash the whole table
        return f"ERR {type(ex).__name__}", None


def fetch_latest(comp):
    up = comp["upstream"]
    if "github" in up:
        return latest_github(up["github"], comp.get("strip"))
    if "helm" in up:
        return latest_helm(up["helm"]["repo"], up["helm"]["chart"])
    return None, None


def norm(v):
    if not v:
        return None
    dotted = re.findall(r"\d+(?:[._]\d+)+", v)
    m = dotted[-1] if dotted else (re.search(r"\d+", v) or [None])[0]
    if not m:
        return None
    try:
        return Version(m.replace("_", "."))
    except InvalidVersion:
        return None


def delta(cur, lat):
    a, b = norm(cur), norm(lat)
    if not a or not b:
        return "?"
    if b <= a:
        return "same"
    if b.major != a.major:
        return f"MAJOR(+{b.major - a.major})"
    if b.minor != a.minor:
        n = b.minor - a.minor
        return f"minor(+{n})" if n > 1 else "minor"
    return "patch"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--track")
    ap.add_argument("--no-live", action="store_true")
    args = ap.parse_args()

    comps = yaml.safe_load(COMPONENTS.read_text())["components"]
    if args.track:
        comps = [c for c in comps if c["track"] == args.track]
    refs = image_refs(scan_files())
    live = {} if args.no_live else live_versions()

    with cf.ThreadPoolExecutor(8) as ex:
        lat = list(ex.map(fetch_latest, comps))

    rows = []
    for c, (latest, date) in zip(comps, lat):
        cur, locs = current_for(c, refs, live)
        rows.append({
            "id": c["id"], "track": c["track"], "current": cur, "latest": latest, "latest_date": date,
            "delta": "float" if c.get("floating") else delta(cur, latest),
            "floating": bool(c.get("floating")), "locations": locs, "note": c.get("note"),
            "upstream": c["upstream"],
        })

    covered = {c["pin"]["image"] for c in yaml.safe_load(COMPONENTS.read_text())["components"] if "image" in c["pin"]}
    unmapped = sorted({f"{r}:{t}  @ {ls[0]}" for (r, t), ls in refs.items() if r not in covered})

    if args.json:
        print(json.dumps({"rows": rows, "unmapped": unmapped}, indent=2))
    else:
        w = max(len(r["id"]) for r in rows)
        print(f"{'component':{w}}  {'track':8} {'current':22} {'latest':30} {'date':10}  delta")
        for r in rows:
            print(f"{r['id']:{w}}  {r['track']:8} {str(r['current'])[:22]:22} {str(r['latest'])[:30]:30} {str(r['latest_date'] or ''):10}  {r['delta']}")
    if unmapped:
        print("\nUNMAPPED images pinned in the repo but missing from components.yaml:", file=sys.stderr)
        for u in unmapped:
            print("  " + u, file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
