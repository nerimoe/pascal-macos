#!/usr/bin/env python3
"""kc_missing.py KEXT_BINARY: prints the undefined symbols that this system's Boot and System kernel collections do not export.
Exit status 1 if there are any. Needed because kmutil on macOS 26 links such a kext without an error."""
import mmap, struct, subprocess, sys
KCS = '/System/Library/KernelCollections/'
def commands(d, base):
    p = base + 32
    for _ in range(struct.unpack_from('<I', d, base + 16)[0]):
        cmd, size = struct.unpack_from('<II', d, p); yield cmd, p; p += size
def exports():
    out = set()
    for name in ('BootKernelExtensions.kc', 'SystemKernelExtensions.kc'):
        with open(KCS + name, 'rb') as f:
            d = mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ)
            for cmd, p in list(commands(d, 0)):
                if cmd != 0x80000035: continue                      # LC_FILESET_ENTRY
                for c, q in commands(d, struct.unpack_from('<Q', d, p + 16)[0]):
                    if c != 2: continue                             # LC_SYMTAB
                    symoff, n, stroff, _ = struct.unpack_from('<IIII', d, q + 8)
                    for i in range(n):
                        x, t = struct.unpack_from('<IB', d, symoff + i * 16)
                        if not t & 0xe0 and t & 0x0e and t & 1 and not t & 0x10:   # defined, external, not private
                            s = stroff + x; out.add(d[s:d.find(b'\0', s)].decode(errors='replace'))
    return out
und = [l.split()[-1] for l in subprocess.run(['nm', '-u', sys.argv[1]], capture_output=True, text=True, check=True).stdout.split('\n') if l.strip()]
exp = exports()
if not und or len(exp) < 10000: sys.exit('kc_missing: could not read the symbols (%d undefined, %d exported)' % (len(und), len(exp)))
miss = [s for s in und if s not in exp]
print('\n'.join(miss) if miss else 'all %d undefined symbols are exported' % len(und))
sys.exit(1 if miss else 0)
