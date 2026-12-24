# Licences

| Path | Licence | Origin |
|---|---|---|
| `kext/PascalAccel/`, and `userland/nullmoth/*.patch` where they change `plugin/` | [PolyForm Noncommercial 1.0.0](licenses/PolyForm-Noncommercial-1.0.0.txt) | Derived from [NullMoth](https://github.com/nullmoth/nvidia-macos-driver) |
| `userland/nullmoth/*.patch` where they change `translator/` | LGPL-3.0-or-later ([LGPL](licenses/translator-LICENSE.txt), [GPL](licenses/translator-COPYING.txt)) | NullMoth's translator, based on [metal2vulkan](https://github.com/steelbrain/metal2vulkan), Copyright (C) Anees Iqbal |
| Two test shaders in patch 0001, `pascal_get_rows_iq2_xxs.ll` and `pascal_mul_mv_ext_q3_K.ll` | MIT | Compiled from [llama.cpp](https://github.com/ggml-org/llama.cpp), Copyright (c) 2023-2026 The ggml authors |
| `userland/mesa/` | MIT | For [Mesa](https://mesa3d.org); bundled libraries are in `userland/mesa/licenses` |
| Everything else | MIT, below | Ours. `rust/nvhw` and `docs/spec` follow nouveau (MIT) |

Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com)

## MIT License

Copyright (c) 2026 akatki (neri.moe)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy,
modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
