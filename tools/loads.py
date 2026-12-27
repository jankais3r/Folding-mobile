#!/usr/bin/env python3
"""Checks that iOS will load the app's binaries, and repairs what lld writes differently from Apple's linker.

  loads.py --merge <dylib>   one load command for each library that the dylib passes on (re-exports)
  loads.py <app>             checks every binary in the app; ends with an error if iOS would refuse one

dyld refuses more in binaries that were built with a newer SDK. These are its rules that came after the iOS 16 SDK
(mach_o/Policy.cpp and Header.cpp in github.com/apple-oss-distributions/dyld); the older ones hold for any linker.
lld 18 writes both LC_LOAD_DYLIB and LC_REEXPORT_DYLIB for a library that is passed on. With the iOS 26 SDK that is
"duplicate linked dylib", and the library isn't loaded.
"""
import os, struct, sys

MAGIC = b'\xcf\xfa\xed\xfe'                       # 64-bit, little-endian
SEGMENT, LOAD, WEAK, REEXPORT, UPWARD = 0x19, 0xc, 0x80000018, 0x8000001f, 0x80000023
LIBRARIES = (LOAD, WEAK, REEXPORT, UPWARD)
RPATH, UUID, BUILD, SPLIT, EXECUTE = 0x8000001c, 0x1b, 0x32, 0x1e, 2
READ, WRITE, READ_ONLY_LATER = 1, 2, 0x10


def commands(data):
    """(command, its bytes) for each load command"""
    count, at, found = struct.unpack_from('<I', data, 16)[0], 32, []
    for _ in range(count):
        cmd, size = struct.unpack_from('<2I', data, at)
        found.append((cmd, bytes(data[at:at + size])))
        at += size
    return found


def text(command):
    return command[struct.unpack_from('<I', command, 8)[0]:].split(b'\0')[0].decode()


def merge(path):
    data = bytearray(open(path, 'rb').read())
    old = commands(data)
    passed_on = {text(c) for cmd, c in old if cmd == REEXPORT}
    new, seen = [], set()
    for cmd, c in old:
        if cmd in LIBRARIES and text(c) in passed_on:
            if text(c) in seen: continue          # symbols name a library by its place, which the first one keeps
            seen.add(text(c))
            c = struct.pack('<I', REEXPORT) + c[4:]
        new.append(c)
    if len(new) == len(old): return
    before, block = struct.unpack_from('<I', data, 20)[0], b''.join(new)
    struct.pack_into('<2I', data, 16, len(new), len(block))
    data[32:32 + before] = block.ljust(before, b'\0')
    open(path, 'wb').write(data)
    print(f'{os.path.basename(path)}: {len(old) - len(new)} double load commands merged')


def problems(data):
    main, found = struct.unpack_from('<I', data, 12)[0] == EXECUTE, []
    cmds = commands(data)
    sdk = next((struct.unpack_from('<I', c, 16)[0] >> 8 for cmd, c in cmds if cmd == BUILD), 0)
    since = lambda major, minor: sdk >= major << 8 | minor
    libraries = [text(c) for cmd, c in cmds if cmd in LIBRARIES]
    rpaths = [text(c) for cmd, c in cmds if cmd == RPATH]
    if since(18, 4) and not libraries: found.append('links with no library')
    if since(26, 0):
        found += [f'duplicate linked dylib {x}' for x in sorted(set(libraries)) if libraries.count(x) > 1]
        found += [f'duplicate rpath {x}' for x in sorted(set(rpaths)) if rpaths.count(x) > 1]
    if not any(cmd == UUID for cmd, _ in cmds) and (since(26, 0) or not main): found.append('no UUID')
    names, last = [], 0
    for cmd, c in cmds:
        if cmd != SEGMENT: continue
        name = c[8:24].rstrip(b'\0').decode()
        address, _, _, _, _, allowed, _, flags = struct.unpack_from('<4Q4I', c, 24)
        if since(26, 0):
            if name in names: found.append(f'duplicate segment {name}')
            if name in ('__DATA', '__DATA_CONST') and allowed != READ | WRITE: found.append(f'{name} is not rw-')
            if name == '__DATA_CONST' and not flags & READ_ONLY_LATER and not any(k == SPLIT for k, _ in cmds):
                found.append(f'{name} is not marked read-only')
            if name == '__LINKEDIT' and allowed != READ: found.append(f'{name} is not r--')
        if address < last: found.append(f'{name} is out of order')
        names.append(name); last = address
    return sdk, found


def check(app):
    bad = count = 0
    for folder, _, files in os.walk(app):
        for f in sorted(files):
            path = os.path.join(folder, f)
            with open(path, 'rb') as h:
                if h.read(4) != MAGIC: continue
                data = MAGIC + h.read()
            count += 1
            sdk, found = problems(data)
            for x in found:
                bad += 1
                print(f'iOS will not load {os.path.relpath(path, app)} (SDK {sdk >> 8}.{sdk & 255}): {x}', file=sys.stderr)
    if not count: sys.exit(f'no binaries in {app}')
    if bad: sys.exit(1)
    print(f'{count} binaries follow the rules of dyld')


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--merge': merge(sys.argv[2])
    elif len(sys.argv) == 2: check(sys.argv[1])
    else: sys.exit(__doc__)
