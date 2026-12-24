#!/bin/bash
# firmware.sh NEW_DIR: the GP108 firmware the kext embeds, from linux-firmware, checked against the sums below.
# NVIDIA's licence for these files is LICENCE.nvidia in linux-firmware.
set -euo pipefail
O=${1:?usage: firmware.sh NEW_DIR}; [ ! -e "$O" ] || { echo "$O exists" >&2; exit 1; }
while read -r sum file source; do
  mkdir -p "$O/$(dirname "$file")"
  curl -fsSL -o "$O/$file" "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main/nvidia/$source"
  echo "$sum  $O/$file" | shasum -a 256 -c
done <<'EOF'
01326cc997716bebb0eab9fe1f463fffa0ee586079e4ca0e5bb096ab6fcfedab acr/bl.bin gp102/acr/bl.bin
5d2ce92a781c6c42a781a50badfbfc7db9267945996ee46aaa15429facdf2920 acr/ucode_load.bin gp102/acr/ucode_load.bin
1f139e5ada193fc191ed9a235a53901076d0008f3ea15ab7ca66d33748ea6a03 acr/ucode_unload.bin gp102/acr/ucode_unload.bin
dcee20bfa564da6a8fadc21dd9e0087d45f630b8b18f8e296954a3b8f0e28173 acr/unload_bl.bin gp102/acr/unload_bl.bin
e683be6f7b2012f4e5e6f4995086a5f0ef5bc4fd687f24dcedc5df7070f3a43d gr/fecs_bl.bin gp108/gr/fecs_bl.bin
a6655aadb7c6b4bcc55dc26221587634433ea2c87f332d95096bae40492e0130 gr/fecs_data.bin gp108/gr/fecs_data.bin
52516f129a4e646cc5be8ae9998add9e83c7232555f8566007980b63792405e7 gr/fecs_inst.bin gp108/gr/fecs_inst.bin
d020cc1812c2c3fe4495c47cdac62db658aa596a1cd5a898a8e17a8c86982eca gr/fecs_sig.bin gp108/gr/fecs_sig.bin
302d719d56b68b5641d659b05a84dde870072c31ecf931491f5303ebce1d62c5 gr/gpccs_bl.bin gp108/gr/gpccs_bl.bin
0a9da8135cfed3810e9715c50c1853f395b1b08a9833d35d2a14f644136900e7 gr/gpccs_data.bin gp108/gr/gpccs_data.bin
f76c317f4a4f9b4b1b542ed7fa41fec76339e84aed52b21e4cea6b330525db56 gr/gpccs_inst.bin gp108/gr/gpccs_inst.bin
3d612479349b75f56ed5986781e2ce2b0b5a26cdbc5601a17d2bcdca42fba8a2 gr/gpccs_sig.bin gp108/gr/gpccs_sig.bin
5f543872e72731f164e9e9f1fc19fc30e73a508629d2c6d0724fe6247c976c50 gr/sw_bundle_init.bin gp108/gr/sw_bundle_init.bin
c60f4e9ea298af2ebfb466accacae95e4a1baa7138971b280a97c4131ff29121 gr/sw_ctx.bin gp108/gr/sw_ctx.bin
1123176ec93df9046b3fb5071141235424c101e405294f505494e00ba925a719 gr/sw_method_init.bin gp108/gr/sw_method_init.bin
4890912b427bde77e4998a601ef8b282eae1ae5ce4dc20e5de2d7b50917f4ac0 gr/sw_nonctx.bin gp108/gr/sw_nonctx.bin
0f70a43c184d6db4c4c4f1821bc51576decc9e3d61f45349ed113621df1e06e7 nvdec/scrubber.bin gp102/nvdec/scrubber.bin
0d0ce7988281fc9115d3c6320e7b904d530719ddeacdd85ea29f744ba7b039ee sec2/desc.bin gp102/sec2/desc-1.bin
90404a9c365eb9b2d3f692c255bc3b50af9313ccae73306df369ec712c4b511e sec2/image.bin gp102/sec2/image-1.bin
14c3524427b08a6dca1fc846f3830387ee835c3257792860783e5e4148833ebb sec2/sig.bin gp102/sec2/sig-1.bin
EOF
