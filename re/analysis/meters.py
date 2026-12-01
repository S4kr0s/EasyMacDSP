#!/usr/bin/env python3
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dump import messages
ms = [(t, m) for t, m in messages(sys.argv[1]) if m[5:7] == b'\x02\x02' and m[2] == 0x10]
print(len(ms), 'meter msgs, len', set(len(m) for t, m in ms), 'interval ms', round((ms[-1][0] - ms[0][0]) / (len(ms) - 1), 1))
rows = [[(m[7 + 3 * i] << 14) | (m[8 + 3 * i] << 7) | m[9 + 3 * i] for i in range((len(m) - 8) // 3)] for t, m in ms]
n = len(rows[0])
print('slot  min   max   mean  first8')
for i in range(n):
    col = [r[i] for r in rows]
    print(f'{i:3d} {min(col):6d} {max(col):6d} {sum(col) // len(col):6d}  {col[:8]}')
