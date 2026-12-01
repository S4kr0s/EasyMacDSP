#!/usr/bin/env python3
"""Reassemble SysEx messages from a urspy traffic log."""
import sys, re
def messages(path, direction='RX'):
    buf = bytearray(); out = []
    for line in open(path):
        m = re.match(r'(\S+) MIDI (TX|RX) \S+ len=\d+ ([0-9a-f]+)', line)
        if not m or m.group(2) != direction: continue
        buf += bytes.fromhex(m.group(3))
        while True:
            try: s = buf.index(0xf0)
            except ValueError: buf.clear(); break
            e = buf.find(0xf7, s)
            if e < 0: del buf[:s]; break
            out.append((float(m.group(1)), bytes(buf[s:e + 1]))); del buf[:e + 1]
    return out
if __name__ == '__main__':
    ms = messages(sys.argv[1])
    big = [m for t, m in ms if m[2] == 0x00]
    print(len(ms), 'RX msgs;', len(big), 'bulk;', [len(b) for b in big])
    b = big[0]; print('header', b[:8].hex(' '), '| count', (b[4] << 7) | b[5], '| total', len(b))
    open('analysis/bulk.bin', 'wb').write(b)
    body = b[6:-2]
    for i in range(0, 200, 32): print(f'{i:4d}', body[i:i + 32].hex(' '))
    print('checksum byte', hex(b[-2]), 'sum check', (-(sum(b[6:-2]))) & 0x7f)
