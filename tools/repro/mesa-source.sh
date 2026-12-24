#!/bin/bash
# mesa-source.sh NEW_DIR: the NVK source we build: Mesa 17ca6174 + NullMoth 2.0.1's macOS port + userland/mesa.
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd); O=${1:?usage: mesa-source.sh NEW_DIR}
[ ! -e "$O" ] || { echo "$O exists" >&2; exit 1; }
MESA=${MESA_GIT:-https://gitlab.freedesktop.org/mesa/mesa.git}   # any mirror will do, the commit is checked
git init -q "$O"; O=$(cd "$O" && pwd); cd "$O"
git fetch -q --depth 1 "$MESA" 17ca6174dcc6cb22059ac343bc29f8af7800f42e
git checkout -q FETCH_HEAD
curl -fsSL -o .git/nvk-macos.patch https://raw.githubusercontent.com/nullmoth/nvidia-macos-driver/db3716fde712f0542ef7fcec29226b26e99e07dc/nvk/nvk-macos.patch
echo "682ce895af8dc1aa258ed219612ef72206d69fd0eb3a8c81da4a615be53c44d3  .git/nvk-macos.patch" | shasum -a 256 -c
git apply --whitespace=nowarn .git/nvk-macos.patch
for p in "$R"/userland/mesa/patches/0*.patch; do git apply --whitespace=nowarn "$p"; done
mkdir -p src/nouveau/vulkan/nvkmd/pascal; cp "$R"/userland/mesa/pascal/* src/nouveau/vulkan/nvkmd/pascal/
git clone -q --depth 1 -b 610.57.04 https://github.com/NVIDIA/open-gpu-kernel-modules.git src/nouveau/vulkan/nvkmd/nvrm/open-gpu-kernel-modules
echo "ready: $O"
