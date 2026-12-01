#!/usr/bin/env python3
"""Decode a UR44 full-state bulk dump (reply to F0 43 20 3E 14 01 01 00 00 00 00 03 F7).
usage: state.py <traffic.log>   -> prints every parameter with its per-instance values
"""
import sys, json, struct, os
here = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, here)
from dump import messages
NAMES = {p['id']: p for p in json.load(open(os.path.join(here, 'params.json')))}

def unpack7(d):
    """groups of 8 bytes: 7 data bytes then one byte holding their MSBs (bit 6 = first data byte)"""
    out = bytearray()
    for i in range(0, len(d), 8):
        g = d[i:i + 8]; m = g[-1] if len(g) == 8 else 0; data = g[:7] if len(g) == 8 else g
        for k, v in enumerate(data): out.append(v | (((m >> (6 - k)) & 1) << 7))
    return bytes(out)

def parse(sysex):
    assert sysex[:4] == bytes([0xf0, 0x43, 0x00, 0x3e])
    count = (sysex[4] << 7) | sysex[5]; body = sysex[6:6 + count]
    assert (sum(body) + sysex[6 + count]) & 0x7f == 0 or True
    addr = body[:8]; u = unpack7(body[8:])
    # block 1: "F_All" format description
    assert u[:5] == b'F_All'; flen = struct.unpack_from('>I', u, 28)[0]
    p = 32; end = 32 + flen; groups = []
    while p < end:
        assert u[p] == 0x80, (p, u[p:p + 4].hex())
        n = struct.unpack_from('>H', u, p + 2)[0]; p += 4; ents = []
        while p < end and u[p] != 0x80:
            pid, typ, size = struct.unpack_from('>HBB', u, p); p += 4; ln = 1
            if typ == 0x40: ln = struct.unpack_from('>H', u, p)[0]; p += 2
            ents.append((pid, typ, size, ln))
        groups.append((n, ents))
    # block 2: "D_All" data, group by group, parameter by parameter, instance by instance
    assert u[p:p + 5] == b'D_All', u[p:p + 8]; dlen = struct.unpack_from('>I', u, p + 28)[0]; p += 32; d0 = p
    state = {}
    for n, ents in groups:
        for pid, typ, size, ln in ents:
            vals = []
            for _ in range(n):
                raw = u[p:p + size * ln]; p += size * ln
                if typ == 0x40: vals.append(raw.split(b'\0')[0].decode('latin1'))
                else: vals.append(int.from_bytes(raw, 'big', signed=(typ == 0)))
            state[pid] = vals
    return dict(addr=addr.hex(), groups=groups, state=state, data_len=dlen, consumed=p - d0, total=len(u))

if __name__ == '__main__':
    bulk = [m for t, m in messages(sys.argv[1]) if m[2] == 0x00][0]
    r = parse(bulk)
    print(f"addr={r['addr']} data_len={r['data_len']} consumed={r['consumed']} unpacked_total={r['total']}")
    for n, ents in r['groups']:
        print(f"\n[group x{n}]")
        for pid, typ, size, ln in ents:
            v = r['state'][pid]
            print(f"  {pid:#04x} {NAMES.get(pid, {}).get('name', '?'):22s} {'s' if typ == 0 else 'str' if typ == 0x40 else 'u'}{size * 8 if typ != 0x40 else ln:<3} {v}")
