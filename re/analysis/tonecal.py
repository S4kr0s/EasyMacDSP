#!/usr/bin/env python3
"""Pair tone segments (from tools/tone output) with meter frames. usage: tonecal.py <traffic.log> <tone.txt>"""
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dump import messages
frames = [(t, [(m[7 + 3 * i] << 14) | (m[8 + 3 * i] << 7) | m[9 + 3 * i] for i in range(44)]) for t, m in messages(sys.argv[1]) if m[5:7] == b'\x02\x02' and len(m) == 140]
segs = [(int(l.split()[0]), l.split()[1]) for l in open(sys.argv[2])]
for (t, lab) in segs:
    ch, db, dur = lab.split(':'); dur = float(dur)
    fr = [f for ft, f in frames if t + min(600, dur * 400) <= ft <= t + dur * 1000 - 100]   # settled part
    if not fr: print(lab, 'no frames'); continue
    med = [sorted(f[i] for f in fr)[len(fr) // 2] for i in range(44)]
    print(f'{lab:12s} even slots (meter 0-21):', med[0:44:2])
