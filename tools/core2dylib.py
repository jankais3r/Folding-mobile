#!/usr/bin/env python3
"""Converts a macOS arm64 FahCore executable (MH_EXECUTE) into a dylib that can be
dlopen()ed in-process (iOS apps cannot spawn executables).

  - drops __PAGEZERO (and renumbers segment indices in the rebase/bind opcode streams)
  - drops LC_MAIN and LC_LOAD_DYLINKER, adds LC_ID_DYLIB, sets filetype MH_DYLIB
  - redirects libSystem, CoreServices, Security and (for iOS) IOKit to our shim (which re-exports
    libSystem, Security and IOKit, and adds exit/signal interception and calls that iOS lacks or
    doesn't document), fixes framework paths for iOS
  - sets LC_BUILD_VERSION platform (ios or macos for host testing)
  - drops LC_CODE_SIGNATURE (re-sign afterwards with ldid / codesign)
  - makes the core leave the step it is at where the shim finds it (add_step_hook)
Prints the entry offset of main() (needed by the loader).
usage: core2dylib.py IN OUT --platform ios|macos [--shim @loader_path/fahshim.framework/fahshim]
"""
import struct, sys, argparse

LC_SEGMENT_64=0x19; LC_MAIN=0x80000028; LC_LOAD_DYLINKER=0xe; LC_LOAD_DYLIB=0xc
LC_ID_DYLIB=0xd; LC_BUILD_VERSION=0x32; LC_CODE_SIGNATURE=0x1d; LC_DYLD_INFO_ONLY=0x80000022
LC_SYMTAB=0x2
S_MOD_INIT_FUNC_POINTERS=9; S_INIT_FUNC_OFFSETS=0x16; MH_DYLIB=6; MH_PIE=0x200000; MH_WEAK_DEFINES=0x8000; MH_BINDS_TO_WEAK=0x10000

# install names checked against the iPhoneOS SDK .tbd files
IOS_FLAT = {"CoreFoundation.framework", "SystemConfiguration.framework", "Security.framework", "CoreServices.framework"}


def uleb(b, i):
    r = s = 0
    while True:
        x = b[i]; i += 1
        r |= (x & 0x7f) << s; s += 7
        if not x & 0x80: return r, i

def sleb(b, i):
    r = s = 0
    while True:
        x = b[i]; i += 1
        r |= (x & 0x7f) << s; s += 7
        if not x & 0x80:
            if x & 0x40: r -= 1 << s
            return r, i

def fix_bind(b, off, size, delta, lazy=False):
    i, end, n = off, off + size, 0
    while i < end:
        op, imm = b[i] & 0xf0, b[i] & 0x0f
        i += 1
        if op == 0x00:                            # DONE (lazy streams continue)
            if not lazy: break
            continue
        if op == 0x10 or op == 0x30: pass         # DYLIB_ORDINAL_IMM / SPECIAL_IMM
        elif op == 0x20: _, i = uleb(b, i)        # DYLIB_ORDINAL_ULEB
        elif op == 0x40:                          # SYMBOL_TRAILING_FLAGS_IMM
            while b[i]: i += 1
            i += 1
        elif op == 0x50: pass                     # TYPE_IMM
        elif op == 0x60: _, i = sleb(b, i)        # ADDEND_SLEB
        elif op == 0x70:                          # SET_SEGMENT_AND_OFFSET_ULEB
            assert imm >= delta, "bind into removed segment"
            b[i-1] = op | (imm - delta); n += 1; _, i = uleb(b, i)
        elif op == 0x80: _, i = uleb(b, i)        # ADD_ADDR_ULEB
        elif op == 0x90: pass                     # DO_BIND
        elif op == 0xa0: _, i = uleb(b, i)        # DO_BIND_ADD_ADDR_ULEB
        elif op == 0xb0: pass                     # DO_BIND_ADD_ADDR_IMM_SCALED
        elif op == 0xc0: _, i = uleb(b, i); _, i = uleb(b, i)
        else: raise ValueError("unknown bind opcode %#x at %d" % (op, i-1))
    return n

def fix_rebase(b, off, size, delta):
    i, end, n = off, off + size, 0
    while i < end:
        op, imm = b[i] & 0xf0, b[i] & 0x0f
        i += 1
        if op == 0x00: break
        elif op == 0x10: pass                     # SET_TYPE_IMM
        elif op == 0x20:
            assert imm >= delta
            b[i-1] = op | (imm - delta); n += 1; _, i = uleb(b, i)
        elif op == 0x30: _, i = uleb(b, i)        # ADD_ADDR_ULEB
        elif op == 0x40: pass                     # ADD_ADDR_IMM_SCALED
        elif op == 0x50: pass                     # DO_REBASE_IMM_TIMES
        elif op == 0x60: _, i = uleb(b, i)        # DO_REBASE_ULEB_TIMES
        elif op == 0x70: _, i = uleb(b, i)        # DO_REBASE_ADD_ADDR_ULEB
        elif op == 0x80: _, i = uleb(b, i); _, i = uleb(b, i)  # ULEB_TIMES_SKIPPING_ULEB
        else: raise ValueError("unknown rebase opcode %#x" % op)
    return n

def lc_dylib(cmd, path, cur=0x10000, compat=0x10000):
    name = path.encode() + b"\0"
    size = (24 + len(name) + 7) & ~7
    return struct.pack("<IIIIII", cmd, size, 24, 2, cur, compat) + name.ljust(size - 24, b"\0")

STEP_MAGIC = b"FAHSTEP1"

def add_step_hook(b, segs, symtab, cave_end, used_end):
    """GROMACS calls fcReportProgress(total, step) after every step, but what the core writes to its files only has
    whole percent. The function gets a detour over four instructions that also store the step, in the bytes that are
    left over at the end of the core's __DATA segment. The instructions go into the padding before __text, behind
    a header for the shim: STEP_MAGIC and the place of the step, counted from the start of the file in memory."""
    def give_up(why): print(f"  no step hook: {why}")
    text = next(s for s in segs if s["name"] == "__TEXT")
    data = next((s for s in segs if s["name"] == "__DATA"), None)
    symoff, nsyms, stroff = symtab
    target = None
    for i in range(nsyms):
        strx, ntype, _, _, value = struct.unpack_from("<IBBHQ", b, symoff + 16 * i)
        if ntype & 0x0e == 0x0e and b[stroff + strx:stroff + strx + 18] == b"_fcReportProgress\0":
            target = value
    if target is None: return give_up("the core has no fcReportProgress")
    if data is None: return give_up("the core has no __DATA segment")
    slot = (max(a + n for a, n in data["sects"]) + 7) & ~7
    if slot + 8 > data["addr"] + data["size"]: return give_up("no room in __DATA")
    size = len(STEP_MAGIC) + 8 + 16
    cave = (cave_end - size) & ~15                # in the file; __TEXT starts at its beginning
    if cave < used_end + 256: return give_up("no room before __text")   # the signer adds a load command
    at = target - text["addr"]
    first = struct.unpack_from("<I", b, at)[0]
    if first & 0xffc003ff != 0xd10003ff: return give_up("fcReportProgress starts in an unknown way")   # sub sp, sp, #n
    code = cave + len(STEP_MAGIC) + 8
    pc = text["addr"] + code
    pages = (slot >> 12) - (pc >> 12)
    branch = lambda frm, to: 0x14000000 | ((to - frm) >> 2 & 0x3ffffff)
    ins = [0x90000010 | (pages & 3) << 29 | (pages >> 2 & 0x7ffff) << 5,   # adrp x16, slot
           0xb9000201 | (slot & 0xfff) >> 2 << 10,                         # str w1, [x16, slot]
           first,
           branch(pc + 12, target + 4)]
    assert not any(b[cave:cave + size]), "the padding is in use"
    b[cave:cave + size] = STEP_MAGIC + struct.pack("<Q4I", slot - text["addr"], *ins)
    struct.pack_into("<I", b, at, branch(target, pc))
    print(f"  step hook: fcReportProgress at {at:#x} by way of {code:#x}, step at {slot - text['addr']:#x}")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("inp"); ap.add_argument("out")
    ap.add_argument("--platform", choices=["ios", "macos"], required=True)
    ap.add_argument("--shim", default="@loader_path/fahshim.framework/fahshim")
    ap.add_argument("--id", default="@rpath/libFahCore_a8.dylib")
    ap.add_argument("--keep-init", action="store_true", help="let dyld run the static initializers")
    a = ap.parse_args()
    b = bytearray(open(a.inp, "rb").read())
    magic, cpu, sub, ftype, ncmds, _, flags, _ = struct.unpack_from("<IiiIIIII", b, 0)
    assert magic == 0xfeedfacf and ftype == 2, "not a 64-bit MH_EXECUTE"
    hdr = 32
    cmds, i = [], hdr
    for _ in range(ncmds):
        c, s = struct.unpack_from("<II", b, i); cmds.append((c, bytes(b[i:i+s]))); i += s
    first_sect = None
    entryoff = None; out = []; removed_pagezero = False
    for c, data in cmds:
        if c == LC_SEGMENT_64:
            segname = data[8:24].rstrip(b"\0").decode()
            nsects = struct.unpack_from("<I", data, 64)[0]
            d = bytearray(data)
            for k in range(nsects):
                so = 72 + 80 * k
                off = struct.unpack_from("<I", data, so + 48)[0]
                if off and (first_sect is None or off < first_sect): first_sect = off
                sflags = struct.unpack_from("<I", data, so + 64)[0]
                if (sflags & 0xff) in (S_MOD_INIT_FUNC_POINTERS, S_INIT_FUNC_OFFSETS) and not a.keep_init:
                    # The shim runs the initializers itself before every core run (after
                    # resetting the core's data segment), so dyld must not run them.
                    struct.pack_into("<I", d, so + 64, sflags & ~0xff)
                    w = 8 if (sflags & 0xff) == S_MOD_INIT_FUNC_POINTERS else 4
                    n = struct.unpack_from("<Q", data, so + 40)[0] // w
                    print(f"  {n} initializers in {d[so:so+16].rstrip(bytes(1)).decode()} left to the shim")
            data = bytes(d)
            if segname == "__PAGEZERO":
                removed_pagezero = True; continue
        if c == LC_MAIN:
            entryoff = struct.unpack_from("<Q", data, 8)[0]; continue
        if c in (LC_LOAD_DYLINKER, LC_CODE_SIGNATURE): continue
        if c == LC_LOAD_DYLIB:
            name = data[24:].split(b"\0")[0].decode()
            new = name
            if name == "/usr/lib/libSystem.B.dylib": new = a.shim
            elif "CoreServices.framework" in name: new = a.shim
            # Security: the shim re-exports it and adds the macOS-only calls that a9 names
            elif "/Security.framework/" in name: new = a.shim
            # IOKit: the shim re-exports it, but for the calls that iOS doesn't document
            elif a.platform == "ios" and "/IOKit.framework/" in name: new = a.shim
            elif a.platform == "ios" and "/Versions/" in name and name.split("/")[4] in IOS_FLAT:
                # frameworks that are flat on iOS: X.framework/Versions/A/X -> X.framework/X
                fw = name.split(".framework/")[0]
                new = fw + ".framework/" + fw.rsplit("/", 1)[1]
            if new != name:
                data = lc_dylib(c, new, *struct.unpack_from("<II", data, 16))
                print(f"  dylib {name} -> {new}")
        if c == LC_BUILD_VERSION:
            d = bytearray(data)
            if a.platform == "ios":
                struct.pack_into("<III", d, 8, 2, 14 << 16, (16 << 16) | (5 << 8))
            data = bytes(d)
        out.append((c, data))
    assert entryoff is not None
    # LC_ID_DYLIB first (after segments is fine too)
    out.insert(len([1 for c, _ in out if c == LC_SEGMENT_64]), (LC_ID_DYLIB, lc_dylib(LC_ID_DYLIB, a.id)))
    blob = b"".join(d for _, d in out)
    assert hdr + len(blob) <= first_sect, "no room for load commands"
    # fix dyld info opcode streams (segment indices shift by one)
    delta = 1 if removed_pagezero else 0
    for c, d in out:
        if c == LC_DYLD_INFO_ONLY and delta:
            ro, rs, bo, bs, wo, ws, lo, ls = struct.unpack_from("<8I", d, 8)
            nr = fix_rebase(b, ro, rs, delta)
            nb = fix_bind(b, bo, bs, delta)
            nw = fix_bind(b, wo, ws, delta) if ws else 0
            nl = fix_bind(b, lo, ls, delta, lazy=True) if ls else 0
            print(f"  renumbered segments: rebase {nr}, bind {nb}, weak {nw}, lazy {nl}")
    # remove code signature data from linkedit: keep bytes (harmless), signer will replace
    flags &= ~MH_PIE
    # Keep each loaded copy of the core self-contained: without these flags dyld does not
    # coalesce the core's weak symbols (e.g. cbang singletons) with another copy's.
    flags &= ~(MH_WEAK_DEFINES | MH_BINDS_TO_WEAK)
    struct.pack_into("<IiiIIIII", b, 0, magic, cpu, sub, MH_DYLIB, len(out), len(blob), flags, 0)
    b[hdr:first_sect] = (blob).ljust(first_sect - hdr, b"\0")
    segs, symtab = [], None
    for c, d in out:
        if c == LC_SEGMENT_64:
            addr, size = struct.unpack_from("<QQ", d, 24)
            n = struct.unpack_from("<I", d, 64)[0]
            segs.append({"name": d[8:24].rstrip(b"\0").decode(), "addr": addr, "size": size,
                         "sects": [struct.unpack_from("<QQ", d, 72 + 80 * k + 32) for k in range(n)]})
        if c == LC_SYMTAB: symtab = struct.unpack_from("<III", d, 8)
    if symtab: add_step_hook(b, segs, symtab, first_sect, hdr + len(blob))
    # truncate the old signature at end of file if it was last
    for c, data in cmds:
        if c == LC_CODE_SIGNATURE:
            off, size = struct.unpack_from("<II", data, 8)
            if off + size == len(b):
                del b[off:]
                # shrink __LINKEDIT filesize accordingly
                j = hdr
                for c2, d2 in out:
                    if c2 == LC_SEGMENT_64 and d2[8:24].rstrip(b"\0") == b"__LINKEDIT":
                        fo = struct.unpack_from("<Q", b, j + 40)[0]
                        struct.pack_into("<Q", b, j + 48, off - fo)
                    j += len(d2)
    open(a.out, "wb").write(b)
    print(f"entryoff={entryoff:#x} ({entryoff})")

main()
