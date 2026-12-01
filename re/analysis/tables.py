#!/usr/bin/env python3
"""Extract value->display-string tables (arrays of cstring pointers) from MemAPI_UR44 -> analysis/display_tables.json"""
import struct, sys, json, subprocess, re
path = 'build/MemAPI.arm64'; b = open(path, 'rb').read()
out = subprocess.run(['otool', '-l', path], capture_output=True, text=True).stdout
S = [(m.group(1), m.group(2), int(m.group(3), 16), int(m.group(4), 16), int(m.group(5)))
     for m in re.finditer(r'sectname (\S+)\n\s+segname (\S+)\n\s+addr (\S+)\n\s+size (\S+)\n\s+offset (\d+)', out)]
cs = next(s for s in S if s[0] == '__cstring'); lo, hi = cs[2], cs[2] + cs[3]
def cstr(a): return b[a:b.index(b'\0', a)].decode('latin1')
tables = []
for name, seg, addr, size, off in S:
    if seg not in ('__DATA_CONST', '__DATA') or off == 0: continue
    run = []; start = None
    for i in range(0, size - 7, 8):
        t = struct.unpack_from('<Q', b, off + i)[0] & 0xfffffffff
        ok = lo <= t < hi and (t == lo or b[t - 1] == 0)
        if ok:
            if not run: start = addr + i
            run.append(cstr(t))
        else:
            if len(run) >= 2: tables.append((start, run))
            run = []
    if len(run) >= 2: tables.append((start, run))
json.dump([{'va': va, 'n': len(r), 'values': r} for va, r in tables], open('analysis/display_tables.json', 'w'))
for va, r in tables: print(f'{va:#x} n={len(r):4d}  {r[0]!r} {r[1]!r} … {r[-2]!r} {r[-1]!r}')
