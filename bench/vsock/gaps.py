# SPDX-License-Identifier: GPL-2.0-or-later
# Compares what the guest sent (argv[1]) with what the host received (argv[2]): skipped ranges, and where they fall
# in the sender's writes (random sizes only; for fixed sizes the write mapping doesn't apply).
import sys
g = open(sys.argv[1], 'rb').read(); h = open(sys.argv[2], 'rb').read()
gi = hi = 0; gaps = []
while hi < len(h):
    step = 1 << 20
    while hi + step <= len(h) and g[gi:gi+step] == h[hi:hi+step]: gi += step; hi += step
    while hi < len(h) and gi < len(g) and g[gi] == h[hi]: gi += 1; hi += 1
    if hi >= len(h): break
    j = g.find(h[hi:hi+64], gi)
    if j < 0: print("no resync at host", hi, "guest", gi); break
    gaps.append((gi, j - gi)); gi = j
print("gaps:", len(gaps), "bytes skipped:", sum(n for _, n in gaps), "sizes:", sorted(n for _, n in gaps)[:8], "...", "tail missing:", len(g) - gi)
# The sender's write boundaries (vsocktest.swift: n = min(rest, 1024 + (seed >> 42)), LCG per write).
M = (1 << 64) - 1
seed = 0x9E3779B97F4A7C15; total = len(g); sent = 0; bounds = []
while sent < total:
    seed = (seed * 6364136223846793005 + 1442695040888963407) & M
    n = min(total - sent, 1024 + (seed >> 42)); bounds.append((sent, n)); sent += n
import bisect
starts = [b[0] for b in bounds]
for off, n in gaps:
    i = bisect.bisect_right(starts, off) - 1
    s, w = bounds[i]
    print(f"gap of {n} at {off}: write #{i} ({w} bytes, starts {s}), {off - s} bytes into it; gap ends {off + n - s} into it")
