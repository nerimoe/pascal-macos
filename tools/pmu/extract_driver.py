#!/usr/bin/env python3
"""Take the signed PMU, SEC2 and ACR firmware for the GP108 out of NVIDIA's Linux driver 580.178.04.

Usage: extract_driver.py nv-kernel.o_binary OUTDIR      docs/pmu-files.md says where the object comes from.
Writes seven files into OUTDIR and overwrites none. They are NVIDIA's: do not publish them.
"""
import hashlib
from pathlib import Path
import struct
import sys
import zlib

SOURCE_SHA256 = "5269a23ffba19a17fe16f076463e7ad4151254659441d1711bee6c6221ff6f4b"
# name: offset, stored size, size, raw DEFLATE, SHA-256. The offsets hold for this one object.
ENTRIES = {
    "desc-v2": (0x31bd000, 679, 940, True, "02f2af6553e42fa4cdb07613799cff5a3abd62056bf59685806f910e68b6733a"),
    "image.bin": (0x319e3a0, 126032, 0x49500, True, "2980c0eea45a0bfcb93a5138b8ab222826e8248672672caef2a88b6eb0a45b5f"),
    "sig.bin": (0x484e4a0, 192, 192, False, "5f61eef8f1749300e248e7d5aa196d7abfc106d38ee00f3a4a924c9cb32211b5"),
    # linux-firmware's SEC2 wants a PMU of version 4 or later; this driver's own wants 2, which this PMU is.
    "sec2-image.bin": (0x1d180a0, 88529, 0x36100, True, "7b30debec1182643fd91aa003e8aa3b026a00058e22e3c6f9ada86ed8990868b"),
    "sec2-desc.bin": (0x1d17f40, 322, 656, True, "671429aebb50b2e4b01e8677528b4db1a86edaa3d8a5af0a74b7ab1af5d75d30"),
    "sec2-sig.bin": (0x1d17e80, 192, 192, False, "8403cfdb08fdc589fa671a12483709803a74fac25470decdd9667c42f6de35a8"),
    "acr-image": (0x1f00020, 7572, 17152, True, "8e5a8fcce81f04947b20d86a7a0071e99c7687ca04f734a110e31a98c8c99fae"),
    "acr-header": (0x1f00000, 27, 36, True, "910c2d7e54eb756119b14bba4d8df08a7e961540a92988824ad8669264da3865"),
    "acr-prod": (0x1effff0, 16, 16, False, "600638cf0bb29349d07ec773c06f0ee23e46a13c534f4375d0241944b9464870"),
    "acr-debug": (0x1efffe0, 16, 16, False, "ca58ad2a46730c4c1bb37b3dcb435608258c2f29ee78bf5fd70c44c0dcdd8030"),
    "acr-patch": (0x1efffd3, 4, 4, False, "da9d1ddace61f318ab9d1f034cfedbb61f700f7f693a8370f06c8efe969db576"),
}


def extract(source):
    if hashlib.sha256(source).hexdigest() != SOURCE_SHA256:
        raise SystemExit("not nv-kernel.o_binary of 580.178.04 from kernel/nvidia (kernel-open has a different one)")
    files = {}
    for name, (offset, stored, size, packed, digest) in ENTRIES.items():
        data = source[offset:offset + stored]
        if packed:
            data = zlib.decompress(data, -15)
        assert len(data) == size and hashlib.sha256(data).hexdigest() == digest, name
        files[name] = data
    # Our loader reads version 1 of the descriptor. Version 2 has one more word, zero on this chip.
    desc = files.pop("desc-v2")
    assert struct.unpack_from("<I", desc, 0x50)[0] == 0
    files["desc.bin"] = struct.pack("<I", 0x28c) + desc[4:0x50] + desc[0x54:]
    # The ACR loader in linux-firmware's container; image and signatures stay as they are.
    image, header, prod, debug, patch = (files.pop("acr-" + k) for k in ("image", "header", "prod", "debug", "patch"))
    b = bytearray(0x100 + len(image))
    struct.pack_into("<6I", b, 0, 0x3b1d14f0, 1, len(b), 0x20, 0x100, len(image))
    struct.pack_into("<7I", b, 0x20, 0x60, 16, 0x70, 16, struct.unpack("<I", patch)[0], 0, 0x80)
    b[0x60:0x70], b[0x70:0x80], b[0x80:0xa4], b[0x100:] = debug, prod, header, image
    files["acr-load.bin"] = bytes(b)
    return files


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    files, out = extract(Path(sys.argv[1]).read_bytes()), Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    for name, data in files.items():
        with (out / name).open("xb") as f:
            f.write(data)
        print(f"{name}: {len(data)} bytes")


if __name__ == "__main__":
    main()
