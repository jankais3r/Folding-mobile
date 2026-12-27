#!/usr/bin/env python3
"""Writes gpucores.json for the app: which GPU core packages it carries, as cores.json does for the CPU cores.

  list_cores.py --manifest cores.manifest.json --cache build/deps/cores --out gpucores.json core28-8.3.1 ...

An assignment names its core package by address and SHA-256, so both are needed: the SHA-256 of the package in the
download cache, or else the manifest's if it names the same version."""
import argparse, hashlib, json, os, re, sys

ap = argparse.ArgumentParser()
ap.add_argument("--manifest", required=True)
ap.add_argument("--cache", required=True)
ap.add_argument("--out", required=True)
ap.add_argument("folders", nargs="+")
a = ap.parse_args()
known = {c["type"]: c for c in json.load(open(a.manifest))["cores"]}
cores = []
for folder in a.folders:
    name = os.path.basename(folder.rstrip("/"))
    m = re.fullmatch(r"core([0-9a-f]+)-([0-9.]+)", name)
    if not m or m[1] not in known: sys.exit(f"{name}: not a folder like core28-8.3.1 of a core in {a.manifest}")
    core, version = known[m[1]], m[2]
    url = core["url"].replace("{version}", version)
    package = os.path.join(a.cache, os.path.basename(url))
    if os.path.isfile(package):
        with open(package, "rb") as f: digest = hashlib.sha256(f.read()).hexdigest()
    else:
        digest = core["sha256"] if core["version"] == version else ""
    cores.append(dict(type="0x" + m[1], name=m[1], version=version, url=url, sha256=digest, folder=name))
    print(f"GPU core {m[1]} {version}: {url} sha256 {digest or '(unknown)'}")
with open(a.out, "w") as f: json.dump(sorted(cores, key=lambda c: c["type"]), f, indent=1)
