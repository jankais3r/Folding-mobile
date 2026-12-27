#!/usr/bin/env python3
"""Copies the Windows libraries that the GPU cores need, and those that these need.  pick_libraries.py from to"""
import os
import shutil
import struct
import sys

# What FahCore_27.exe, FahCore_28.exe and the libraries they bring import from Windows, and what Wine loads by name:
# mswsock for sockets, rsaenh and bcryptprimitives for random numbers.
ROOTS = """kernel32 kernelbase ntdll ucrtbase ws2_32 user32 advapi32 iphlpapi bcrypt win32u apisetschema xtajit64
           mswsock rsaenh bcryptprimitives""".split()


def imports(path):
    d = open(path, "rb").read()
    pe = struct.unpack_from("<I", d, 60)[0]
    sections, optional = struct.unpack_from("<H", d, pe + 6)[0], struct.unpack_from("<H", d, pe + 20)[0]
    table = [struct.unpack_from("<IIII", d, pe + 24 + optional + 40 * i + 8) for i in range(sections)]

    def at(rva):
        for _, start, size, raw in table:
            if start <= rva < start + size:
                return rva - start + raw
        return None

    def names(directory, step, field):
        rva = struct.unpack_from("<I", d, pe + 24 + 112 + 8 * directory)[0]
        p = at(rva) if rva else None
        while p is not None:
            name = struct.unpack_from("<I", d, p + field)[0]
            if not name:
                return
            n = at(name)
            yield d[n:d.index(b"\0", n)].decode().lower()
            p += step

    def forwards():  # exports that are another library's: "cryptbase.SystemFunction036"
        rva, size = struct.unpack_from("<II", d, pe + 24 + 112)
        if not rva:
            return
        count, functions = struct.unpack_from("<I", d, at(rva) + 20)[0], struct.unpack_from("<I", d, at(rva) + 28)[0]
        for f in struct.unpack_from(f"<{count}I", d, at(functions)):
            if rva <= f < rva + size:
                yield d[at(f):d.index(b"\0", at(f))].decode().rpartition(".")[0].lower() + ".dll"

    return [*names(1, 20, 12), *names(13, 32, 4), *forwards()]  # imports, delayed imports, exports


def main():
    source, target = sys.argv[1:]
    there = {f.lower(): f for f in os.listdir(source)}
    todo, done, missing = [r if "." in r else r + ".dll" for r in ROOTS], set(), set()
    while todo:
        name = todo.pop()
        if name in done or name.startswith(("api-ms-", "ext-ms-")):
            continue
        done.add(name)
        if name not in there:
            missing.add(name)
            continue
        path = os.path.join(source, there[name])
        shutil.copy(path, os.path.join(target, there[name]))
        todo += imports(path)
    print(f"   {len(done) - len(missing)} libraries" + (f", not there: {', '.join(sorted(missing))}" if missing else ""))


main()
