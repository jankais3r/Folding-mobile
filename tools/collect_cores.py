#!/usr/bin/env python3
"""Finds the Folding@home macOS arm64 CPU cores to bundle, converts each to an iOS dylib
(core2dylib.py) and writes cores.json for the app.

Inputs (any mix, given as paths, searched a few levels deep):
  - fahcore-<type>-osx-64bit-aarch64-<version>.tar.bz2  (a8 style, cores2.foldingathome.org)
  - fahcore-<type>-macos-12-arm64-cpu-neon-release-<version>.tar.bz2  (a9), with
    its official URL next to it in <name>.tar.bz2.url
  - the folders the desktop client extracts those to (.../FahCore_<type> inside)
  - Core_<type>.fah packages (a9/aa style). Their name carries no version, so each needs its
    official URL next to it in Core_<type>.fah.url, e.g.
    https://cores.foldingathome.org/gromacs-core-a9/macos-12-arm64/cpu-neon-release/0xa9-0.0.12/Core_a9.fah
The newest version of each core type is bundled.

The package SHA-256 and name are what an assignment names (assignment.data.core.url/.sha256):
the app only accepts work whose core is exactly a bundled one. The SHA-256 is computed from the
package when it is present; for extracted folders it comes from a sibling .tar.bz2 or the
table below (values from the desktop client's client.db)."""
import argparse, bz2, hashlib, json, os, re, struct, subprocess, sys, tarfile

KNOWN_SHA256 = {
    "fahcore-a8-osx-64bit-aarch64-0.0.12": "045ecffcbc2a3e04edc6d29ab6d56f7dab8fb356042e263dddd26f02a496f0b6",
}
NAME = re.compile(r"^fahcore-(a[0-9a-f]+)-(?:osx-64bit-aarch64|macos-12-arm64-cpu-neon-release)-(\d+(?:\.\d+)*)$")
FAH = re.compile(r"^Core_(a[0-9a-f]+)\.fah$")
FAH_URL = re.compile(r"^https://cores2?\.foldingathome\.org/[\w./-]*/0x(a[0-9a-f]+)-(\d+\.\d+\.\d+)/Core_(a[0-9a-f]+)\.fah$")
SERVER = "https://cores2.foldingathome.org/"


def vtuple(v): return tuple(int(x) for x in v.split("."))


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""): h.update(chunk)
    return h.hexdigest()


def candidates(paths):
    out = []
    def consider(p):
        base = os.path.basename(p.rstrip("/"))
        fm = FAH.match(base)
        if fm and os.path.isfile(p):
            if not os.path.isfile(p + ".url"):
                print(f"skipping {p}: no {base}.url with its official URL", file=sys.stderr); return True
            url = open(p + ".url").read().strip()
            um = FAH_URL.match(url)
            if not um or um.group(1) != fm.group(1) or um.group(3) != fm.group(1):
                sys.exit(f"{p}.url: not an official {base} URL: {url}")
            t, v = um.group(1), um.group(2)
            out.append(dict(name=f"{t}-{v}", type=t, version=v, fah=p, url=url))
            return True
        name = base[:-8] if base.endswith(".tar.bz2") else base
        m = NAME.match(name)
        if not m: return False
        t, v = m.groups()
        if os.path.isfile(p) and base.endswith(".tar.bz2"):
            c = dict(name=name, type=t, version=v, package=p)
            if os.path.isfile(p + ".url"): c["url"] = open(p + ".url").read().strip()
            out.append(c)
        elif os.path.isdir(p) and os.path.isfile(os.path.join(p, "FahCore_" + t)):
            out.append(dict(name=name, type=t, version=v, dir=p))
        return True
    for p in paths:
        if not os.path.exists(p): continue
        if consider(p): continue
        if os.path.isfile(p) and os.path.basename(p).startswith("FahCore_"):  # a core's binary: the folder it is in
            consider(os.path.dirname(os.path.abspath(p))); continue
        if os.path.isdir(p):
            for root, dirs, files in os.walk(p):
                if root[len(p):].count(os.sep) >= 3: dirs[:] = []
                for e in sorted(dirs + files):
                    q = os.path.join(root, e)
                    consider(q)
                dirs[:] = [d for d in dirs if not NAME.match(d)]   # extracted core folders: done
    return out


def unpack_fah(pkg, t, dst):
    """.fah: 512-byte header (magic 0xDEAF0FAD, core type, sizes), bzip2'd payload, signature.
    Copies only FahCore_<t> out of it (nothing else is written or run)."""
    raw = open(pkg, "rb").read()
    magic, core = struct.unpack(">II", raw[:8])
    clen, tlen = struct.unpack(">QQ", raw[0x10:0x20])
    if magic != 0xDEAF0FAD or core != int(t, 16) or 512 + clen + tlen != len(raw):
        sys.exit(f"{pkg}: not a FAH core package for {t}")
    data = bz2.decompress(raw[512:512 + clen])
    if data[:4] == b"\xcf\xfa\xed\xfe":   # the payload is the core executable itself (a9)
        with open(dst, "wb") as f: f.write(data)
        return
    # or several files (aa: FahCore_aa + legacy.dylib), each a 68-byte name and a big-endian size
    off = 0
    while off + 72 <= len(data):
        name = data[off:off + 68].rstrip(b"\0").decode("ascii", "replace")
        size = struct.unpack(">I", data[off + 68:off + 72])[0]
        if off + 72 + size > len(data): break
        if name == "FahCore_" + t:
            with open(dst, "wb") as f: f.write(data[off + 72:off + 72 + size])
            return
        off += 72 + size
    sys.exit(f"{pkg}: no FahCore_{t} inside")


def extract_binary(pkg, t, dst):
    """Copies only FahCore_<t> out of the package (nothing else is written)."""
    with tarfile.open(pkg, "r:bz2") as tf:
        for m in tf.getmembers():
            if m.isfile() and os.path.basename(m.name) == "FahCore_" + t:
                with tf.extractfile(m) as src, open(dst, "wb") as f: f.write(src.read())
                return
    sys.exit(f"{pkg}: no FahCore_{t} inside")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--converter", required=True)
    ap.add_argument("--manifest", required=True, help="cores.manifest.json, for the same cores for Windows")
    ap.add_argument("paths", nargs="+")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)

    best = {}
    for c in candidates(a.paths):
        cur = best.get(c["type"])
        # newest version wins; for the same version prefer a package (it has the SHA-256)
        pkg = lambda x: "package" in x or "fah" in x
        if cur is None or vtuple(c["version"]) > vtuple(cur["version"]) or \
           (c["version"] == cur["version"] and pkg(c) and not pkg(cur)):
            best[c["type"]] = c
    if "a8" not in best: sys.exit("no a8 core found in: " + " ".join(a.paths))

    windows = {c["type"]: c for c in json.load(open(a.manifest))["cores"] if "windows" in c}
    manifest = []
    for t in sorted(best):
        c = best[t]
        work = os.path.join(a.out, c["name"]); os.makedirs(work, exist_ok=True)
        binary = os.path.join(work, "FahCore_" + t)
        url = c.get("url") or SERVER + c["name"] + ".tar.bz2"
        if "fah" in c:
            unpack_fah(c["fah"], t, binary)
            digest = sha256(c["fah"])
        elif "package" in c:
            extract_binary(c["package"], t, binary)
            digest = sha256(c["package"])
        else:
            with open(os.path.join(c["dir"], "FahCore_" + t), "rb") as s, open(binary, "wb") as d: d.write(s.read())
            sib = c["dir"].rstrip("/") + ".tar.bz2"
            digest = sha256(sib) if os.path.isfile(sib) else KNOWN_SHA256.get(c["name"], "")
        dylib = f"libFahCore_{t}.dylib"
        r = subprocess.run([sys.executable, "-I", a.converter, binary, os.path.join(a.out, dylib), "--platform", "ios",
                            "--id", "@rpath/" + dylib],
                           capture_output=True, text=True)
        sys.stderr.write(r.stdout + r.stderr)
        if r.returncode: sys.exit(f"converting {c['name']} failed")
        m = re.search(r"entryoff=0x[0-9a-f]+ \((\d+)\)", r.stdout)
        if not m: sys.exit(f"{c['name']}: no entry offset")
        manifest.append(dict(type="0x" + t, name=t, version=c["version"], url=url, sha256=digest,
                             dylib=dylib, entry=int(m.group(1))))
        if t in windows:   # the app names it in the ZIP that verify/ uses on a PC
            w, listed = windows[t]["windows"], windows[t]["version"]
            manifest[-1]["windows"] = dict(url=w["url"].format(version=c["version"]), sha256=w["sha256"] if c["version"] == listed else "")
        print(f"core {t} {c['version']}: {url} sha256 {digest or '(unknown)'} entry {m.group(1)}")
    with open(os.path.join(a.out, "cores.json"), "w") as f: json.dump(manifest, f, indent=1)


if __name__ == "__main__":
    main()
