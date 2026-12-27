#!/usr/bin/env python3
"""Downloads the Folding@home cores listed in cores.manifest.json into a cache folder and
prints the package paths (one per line) for collect_cores.py.

For every core it looks for a newer version than the one listed (the servers have no
listing, so it asks for the next patch, minor and major numbers and keeps going while they
exist) and takes the newest. The listed version must match its pinned SHA-256. A newer,
unpinned version is used with a warning (or refused with --strict); pin it in the manifest.
Either way the app only folds work whose assignment names exactly this package and SHA-256,
so a package the servers don't assign is never used.

Uses curl (macOS and Linux have it). --offline: use only what is in the cache."""
import argparse, hashlib, json, os, subprocess, sys
from urllib.parse import urlparse


def log(msg): print(msg, file=sys.stderr)


def parts(v): return tuple(int(x) for x in v.split("."))


def exists(url):
    r = subprocess.run(["curl", "-sIL", "--max-time", "20", "-o", "/dev/null", "-w", "%{http_code}", url],
                       capture_output=True, text=True)
    return r.stdout.strip() == "200"


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""): h.update(chunk)
    return h.hexdigest()


def newest(template, start):
    """Highest version reachable from `start` by probing the next patch/minor/major numbers."""
    best = start
    while True:
        a, b, c = parts(best)
        tries = [f"{a}.{b}.{c + i}" for i in (1, 2, 3)] + [f"{a}.{b + 1}.{i}" for i in (0, 1)] + [f"{a + 1}.0.{i}" for i in (0, 1)]
        found = next((v for v in tries if exists(template.format(version=v))), None)
        if not found: return best
        log(f"  found newer {found}")
        best = found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--cache", required=True)
    ap.add_argument("--offline", action="store_true")
    ap.add_argument("--strict", action="store_true", help="refuse versions without a pinned SHA-256")
    a = ap.parse_args()
    cores = json.load(open(a.manifest))["cores"]
    out = []
    for c in cores:
        t, tmpl, pinned_v, pinned_sha = c["type"], c["url"], c["version"], c["sha256"].lower()
        log(f"core {t}: listed {pinned_v}")
        v = pinned_v
        if not a.offline:
            if not exists(tmpl.format(version=pinned_v)):
                log(f"  warning: {tmpl.format(version=pinned_v)} is not on the server (any more)")
            v = newest(tmpl, pinned_v)
        url = tmpl.format(version=v)
        path = os.path.join(a.cache, urlparse(url).path.lstrip("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        want = pinned_sha if v == pinned_v else ""
        if v != pinned_v:
            msg = f"  {t} {v} is newer than the pinned {pinned_v} and has no pinned SHA-256"
            if a.strict: sys.exit(msg + " (--strict)")
            log(msg + "; using it. Pin it in cores.manifest.json after checking it.")
        if not (os.path.isfile(path) and (not want or sha256(path) == want)):
            if a.offline: sys.exit(f"  {url} is not in the cache ({path}) and --offline was given")
            log(f"  downloading {url}")
            tmp = path + ".part"
            r = subprocess.run(["curl", "-fsSL", "--retry", "2", "--max-time", "600", "-o", tmp, url])
            if r.returncode: sys.exit(f"  download of {url} failed")
            os.replace(tmp, path)
        got = sha256(path)
        if want and got != want:
            os.remove(path)
            sys.exit(f"  {url}: SHA-256 {got} does not match the pinned {want}; removed it")
        log(f"  {os.path.basename(path)} {v} sha256 {got}" + (" (pinned)" if want else " (NOT pinned)"))
        if path.endswith(".fah") or "/" in urlparse(url).path.lstrip("/"):   # not where collect_cores.py assumes
            with open(path + ".url", "w") as f: f.write(url + "\n")
        out.append(path)
    print("\n".join(out))


if __name__ == "__main__":
    main()
