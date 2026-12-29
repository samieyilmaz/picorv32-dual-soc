#!/usr/bin/env python3
"""table.py results.txt: the BENCH lines of fw/bench programs as scores."""
import re
import sys

rows = {}
for line in open(sys.argv[1], errors="replace"):
    m = re.search(r"BENCH (\w+)-(\w+)-(\w+)-(\w+) cores=(\d+) runs=(\d+) cycles=(\d+) hz=(\d+) (\w+)", line)
    if m:
        cpu, prog, where, opt = m.group(1, 2, 3, 4)
        cores, runs, cycles, hz = map(int, m.group(5, 6, 7, 8))
        per_mhz = runs * 1e6 / cycles
        if prog == "dhrystone":
            per_mhz /= 1757                       # DMIPS: the VAX 11/780's score
        rows[prog, where, opt, cpu] = (per_mhz, per_mhz * hz / 1e6, cycles / hz, m.group(9))
print(f"{'':28}{'processor':12}{'/MHz':>8}{'total':>9}{'time':>9}")
for k in sorted(rows):
    prog, where, opt, cpu = k
    a, b, t, ok = rows[k]
    unit = "DMIPS" if prog == "dhrystone" else "CoreMark"
    print(f"{unit + ' ' + where + ' -' + opt:28}{cpu:12}{a:8.3f}{b:9.2f}{t:8.2f}s  {ok}")
