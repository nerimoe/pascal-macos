#!/usr/bin/env python3
"""Take the PMU's board configuration and the memory-clock scripts out of an mmiotrace of NVIDIA's Linux driver.

Usage: extract_trace.py mmiotrace.txt OUTDIR             docs/pmu-files.md says how to record the trace.
Writes 18 files into OUTDIR, overwrites none, and compares them with the fingerprints in rust/nvhw/src/pmu.rs.
They are NVIDIA's data for one board: do not publish them.

What it looks for (driver 580.178.04): the CPU puts 2 KiB commands into a surface in video memory, seen through BAR3, and
moves a queue head (0x10a4a0, 0x10a4a4). 20 commands configure the board. Each memory clock step is a script for the PMU, with
register writes by the CPU before and after it.
"""
from pathlib import Path
import re
import struct
import sys

SURFACE = 0x207a00          # size of the surface shared with the PMU
SCRIPT = 0x206f60           # memory scripts are uploaded here
TABLES = 0x10600            # board tables start here, after the queues
HEADS = (0x10a4a0, 0x10a4a4)
CPUCTL = 0x10a100
# (unit, class) of the commands that configure the board, as OBJECTS in pmu.rs
OBJECTS = [(0x13, 0x1c), (0x13, 0x1b), (0x13, 0x19), (0x13, 0x1a), (0x18, 0x26), (0x18, 0x27), (0x18, 0x28), (0x18, 0x29),
           (0x0e, 0x13), (0x0e, 0x12), (0x0e, 0x14), (0x14, 0x22), (0x14, 0x23), (0x14, 0x24),
           (0x0d, 1), (0x0d, 2), (0x0d, 3), (0x0d, 4), (0x0d, 5), (0x0d, 6)]
# the memory scripts in the order the driver runs them: 405 and 3504 MHz at start-up, then down in three steps when idle
STEPS = [("seq-low", "memory-{}-low"), ("seq-high", "memory-{}-high"), ("runtime-seq-2505", "runtime-memory-{}-2505"),
         ("runtime-seq-810", "runtime-memory-{}-810"), ("runtime-seq-low", "runtime-memory-{}-low")]

# The register writes of the tested files without their delays, which come from the recording's own timing.
WRITES = {
    "memory-init": 0x395e7fab543d03f2,
    "memory-post-high": 0x10d7dad1dc27d41f,
    "memory-post-low": 0xe08ded71e428a61d,
    "memory-pre-high": 0x218aa6cb08b82d35,
    "memory-pre-low": 0xfb0ce0bff8108769,
    "runtime-memory-post-2505": 0x49c0bf56b5ffb9bd,
    "runtime-memory-post-810": 0xee705a7633cb2746,
    "runtime-memory-post-low": 0x9d46b6894e61b4b5,
    "runtime-memory-pre-2505": 0xa60397243a9ba72f,
    "runtime-memory-pre-810": 0xa60397243a9ba72f,
    "runtime-memory-pre-low": 0xa60397243a9ba72f,
}


def need(ok, message):
    if not ok:
        raise SystemExit("extract_trace: " + message)


def memory_register(r):
    return 0x900000 <= r < 0x9b0000


class Writes:
    """Register writes as the driver replays them: address, value, microseconds since the previous one."""
    def __init__(self):
        self.data, self.last = bytearray(), None

    def add(self, t, register, value):
        delay = 0 if self.last is None else min(1000, round((t - self.last) * 1e6))
        self.last = t
        self.data += struct.pack("<III", register, value, delay)


def accesses(lines):
    """Yields (time, bar, offset, size, value) for every write to the GPU's BAR0 and BAR3."""
    bars = None
    for line in lines:
        s = line.split()
        if s and s[0] == "PCIDEV" and s[2].startswith("10de") and int(s[4], 16):
            need(bars is None, "more than one NVIDIA device in the trace")
            bars = (int(s[4], 16) & ~15, int(s[7], 16) & ~15)
        elif len(s) >= 7 and s[0] == "W":
            need(bars, "no PCIDEV line of an NVIDIA GPU before the first access")
            a = int(s[4], 16)
            if bars[0] <= a < bars[0] + 0x1000000:
                yield float(s[2]), 0, a - bars[0], int(s[1]), int(s[5], 16)
            elif bars[1] <= a < bars[1] + 0x2000000:
                yield float(s[2]), 3, a - bars[1], int(s[1]), int(s[5], 16)


def find_surface(mem, queue):
    """The first command is in slot 0 of its queue: where that is tells where the surface is."""
    found = [a for a in range(0, len(mem[0]) - 2048, 0x100)
             if all(mem[1][a:a + 2048]) and mem[0][a] == 0 and mem[0][a + 9] == 12 and mem[0][a + 16] == 20
             and mem[0][a + 8] == mem[0][a + 21] != 0 and 36 <= struct.unpack_from("<H", mem[0], a + 4)[0] <= 2048]
    need(len(found) == 1, f"{len(found)} candidates for the first PMU command")
    return found[0] - 0x200 - queue * 0x8000


def extract(lines):
    mem = window = (bytearray(0x2000000), bytearray(0x2000000))   # BAR3 as written since the PMU was started: values, known
    base, heads, count = None, [0, 0], 0
    init, cpu, steps, setup, thermal, surface = Writes(), {}, [], [], None, None
    for t, bar, r, size, value in accesses(lines):
        if bar == 3:
            mem[0][r:r + size] = value.to_bytes(size, "little")
            mem[1][r:r + size] = b"\1" * size
            continue
        if size != 4:
            continue
        if count == 0 and r == CPUCTL and value & 2:
            mem = (bytearray(len(window[0])), bytearray(len(window[0])))
        elif count == 0 and memory_register(r):
            init.add(t, r, value)
        elif memory_register(r) or r in (0x132000, 0x137300):
            cpu.setdefault(count, Writes()).add(t, r, value)
        if r not in HEADS or value == heads[HEADS.index(r)]:
            continue
        q = HEADS.index(r)
        need(value == (heads[q] + 1) % 16, "a queue head jumped: the trace lost events")
        slot, heads[q] = heads[q], value
        if base is None:
            base = find_surface(mem, q)
        a = base + 0x200 + q * 0x8000 + slot * 2048
        need(all(mem[1][a:a + 2048]), f"command {count} is incomplete: the trace lost events")
        c = bytes(mem[0][a:a + 2048])
        mem[1][a:a + 2048] = bytes(2048)
        need(c[0] == slot and c[9] == 12 and c[8] == c[21], f"command {count} has an unknown layout")
        if len(setup) < len(OBJECTS) and c[20] == 0 and c[22] == 0 and (c[21], c[36]) == OBJECTS[len(setup)]:
            setup.append(c)
            if len(setup) == len(OBJECTS):
                known = bytes(v if k else 0 for v, k in zip(mem[0][base + TABLES:base + SURFACE], mem[1][base + TABLES:base + SURFACE]))
                surface = bytes(TABLES) + known + b"".join(setup)
        if c[21:23] == b"\x02\0" and c[20] == 1 and len(steps) < len(STEPS):
            n = struct.unpack_from("<I", c, 44)[0]
            need(0 < n <= SURFACE - SCRIPT and all(mem[1][base + SCRIPT:base + SCRIPT + n]), "incomplete memory script")
            steps.append((count, bytes(mem[0][base + SCRIPT:base + SCRIPT + n])))
        if thermal is None and c[21:23] == b"\x08\x04":
            thermal = c[36:struct.unpack_from("<H", c, 4)[0]]
        count += 1
        if len(steps) == len(STEPS) and count == steps[-1][0] + 2:
            break
    need(count, "no PMU commands: is this driver 580.178.04, loaded while the trace was running?")
    need(surface, f"only {len(setup)} of {len(OBJECTS)} board configurations")
    need(len(steps) == len(STEPS), f"only {len(steps)} of {len(STEPS)} memory steps: let the GPU idle longer before unloading")
    need(thermal, "no thermal set-up command")
    files = {"object-setup": surface, "thermal-rm-init-body": thermal, "memory-init": bytes(init.data)}
    for (index, script), (name, writes) in zip(steps, STEPS):
        files[name] = script
        for when, n in (("pre", index), ("post", index + 1)):
            need(n in cpu, f"no register writes {when} {name}")
            files[writes.format(when)] = bytes(cpu[n].data)
    return files


def fingerprint(data):
    h = 0xcbf29ce484222325
    for v in data:
        h = (h ^ v) * 0x100000001b3 & 0xffffffffffffffff
    return h


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    with open(sys.argv[1], errors="replace") as f:
        files = extract(f)
    out = Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    source = (Path(__file__).resolve().parents[2] / "rust/nvhw/src/pmu.rs").read_text()
    pins = {n: (int(s), int(h, 16)) for n, s, h in re.findall(r'\("pmu/([a-z0-9-]+)\.bin", (\d+), (0x[0-9a-f_]+)', source)}
    other = 0
    for name, data in sorted(files.items()):
        with (out / (name + ".bin")).open("xb") as f:
            f.write(data)
        state = "not pinned"
        if name in pins:
            same = pins[name] == (len(data), fingerprint(data))
            other += not same
            row = f'pmu.rs would need ("pmu/{name}.bin", {len(data)}, {fingerprint(data):#x})'
            writes = b"".join(data[i:i + 8] for i in range(0, len(data), 12))
            timing = name in WRITES and WRITES[name] == fingerprint(writes)
            state = "as pinned" if same else ("same writes, other delays; " if timing else "DIFFERENT CONTENT; ") + row
        print(f"{name}.bin: {len(data)} bytes, {state}")
    if other:
        print(f"{other} files are not the ones this driver was tested with. Read docs/pmu-files.md before you change a pin.")


if __name__ == "__main__":
    main()
