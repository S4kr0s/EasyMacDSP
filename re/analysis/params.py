#!/usr/bin/env python3
"""Extract the UR44 parameter table from MemAPI_UR44 (arm64 slice) -> analysis/params.json
Record layout (56 bytes, name pointer is the LAST field):
  u16 id, u16 0xffff, u8 size_bytes, u8 flagA, u16 0, u32 group, i32 f12, u32 0x38, u32 scope,
  i32 max, i32 min, i32 default, u32 0, u64 storage_ptr, u64 name_ptr
"""
import struct, sys, json, subprocess, re
path = sys.argv[1]; b = open(path, 'rb').read()
out = subprocess.run(['otool', '-l', path], capture_output=True, text=True).stdout
S = [(m.group(1), m.group(2), int(m.group(3), 16), int(m.group(4), 16), int(m.group(5)))
     for m in re.finditer(r'sectname (\S+)\n\s+segname (\S+)\n\s+addr (\S+)\n\s+size (\S+)\n\s+offset (\d+)', out)]
cs = next(s for s in S if s[0] == '__cstring')
def cstr(a): return b[a:b.index(b'\0', a)].decode('latin1')
params = []
for name, seg, addr, size, off in S:
    if seg != '__DATA_CONST' or name != '__const': continue
    for i in range(48, size - 7, 8):
        t = struct.unpack_from('<Q', b, off + i)[0] & 0xfffffffff
        if not (cs[2] <= t < cs[2] + cs[3]) or b[t - 1] != 0: continue
        pid, ff, nbytes, flagA, z, grp, f12, c38, scope, mx, mn, dflt, z2 = struct.unpack_from('<HHBBHIiIIiiiI', b, off + i - 48)
        if ff != 0xffff or c38 != 0x38: continue
        params.append(dict(id=pid, name=cstr(t), size_bytes=nbytes, flagA=flagA, group=grp, f12=f12, scope=scope, min=mn, max=mx, default=dflt))
json.dump(params, open(sys.argv[2], 'w'), indent=1)
print(len(params), 'params')
print(' id   name                     sz fA grp f12  scope    min   max  default')
for p in params: print(f"{p['id']:#04x} {p['name']:24s} {p['size_bytes']:2d} {p['flagA']:2d} {p['group']:3d} {p['f12']:3d} {p['scope']:#7x} {p['min']:5d} {p['max']:5d} {p['default']:5d}")
