# NVK 运行时依赖许可证

从实际 conda 包的 `info/licenses` 原样保留，供只恢复 env、没有 package cache 的复现环境使用：

- spirv-tools 2026.4 / hf9f308f_0：Apache-2.0。
- libzlib 1.3.2 / hbb4bfdb_3：zlib。
- libcxx 23.1.3 / h19cb2f5_0：Apache-2.0 WITH LLVM-exception。

`manifest.json` 固定包名、版本、build、原始动态库 SHA256 和各许可证文件 SHA256。
`bundle-nvk.py` 优先使用本地 conda cache 许可证；缓存不存在时，仅接受与该清单完全一致的包和文件。
其他版本需要从对应包提取许可证并更新清单，不沿用本目录的版本声明。
