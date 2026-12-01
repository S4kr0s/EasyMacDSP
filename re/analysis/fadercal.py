#!/usr/bin/env python3
"""Fader law from a sweep: pairs each DawSendMixBus2Level value sent with the settled DAW meter. usage: fadercal.py <log> <tone_dBFS>"""
import sys, os, re
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dump import messages
log = sys.argv[1]; ref = float(sys.argv[2])
frames = [(t, ((m[7 + 36] << 14) | (m[8 + 36] << 7) | m[9 + 36])) for t, m in messages(log) if m[5:7] == b'\x02\x02' and len(m) == 140]   # slot 12 = meter 6 level
sets = [(t, m[-2]) for t, m in messages(log, 'TX') if m[5:11] == bytes([1, 1, 0, 0, 0x16, 0][:6]) or m[5:10] == bytes([1, 1, 0, 0, 0x16])]
out = []
for i, (t, v) in enumerate(sets):
    tn = sets[i + 1][0] if i + 1 < len(sets) else t + 1500
    fr = [x for ft, x in frames if t + 250 <= ft <= tn - 20]
    if len(fr) < 2: continue
    val = sorted(fr)[len(fr) // 2]
    out.append((v, val))
print('fader  meter   gain_dB')
for v, val in out: print(f'{v:5d} {val:6d} {((val - 8192) / 102.4 - ref) if val else float("-inf"):8.2f}')
