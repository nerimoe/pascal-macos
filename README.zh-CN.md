# pascal-macos

[English](README.md)

让 NVIDIA GeForce MX250（Pascal，GP108）在 Intel 黑苹果笔记本的 macOS Sequoia 和 Tahoe 上支持 Metal 的驱动。屏幕仍由核显驱动，MX250 作为第二块不接屏幕的 Metal 显卡出现，应用可以选它做计算和离屏渲染。

这是个人实验项目，只针对**一台机器**：MX250 `10de:1d13`、i7-10710U、macOS 15.7 或 26.7、OpenCore。驱动只认这台机器的 VBIOS，断电流程用的也是这台机器的 GPIO，换机器不能直接用。

**只靠这个仓库不能完整重建。** 升降频、显存压缩和睡眠断电需要 NVIDIA 的文件，这里没有公开（[说明](docs/build.md)）。也不提供现成的二进制文件。

## 现在能做什么

| 项目 | 状态 |
|---|---|
| Metal 计算和离屏渲染 | 可用。125 项测试中 123 项通过，2 项跳过 |
| Geekbench 7.1.0 GPU（Metal） | 11 项全部跑完，没有报错，11410 分 |
| llama.cpp（Metal） | 可用，GPU 和 CPU 生成的 64 个 token 一致 |
| 游戏 | Muse Dash 和 manosaba（Unity 6）可以运行 |
| Chrome | 可用，沙箱不用关。2600×1494 的动画测试页：没有模糊效果时 60 帧，和核显一样；有模糊效果时约 35 帧，核显 25–28 帧 |
| 升降频 | 在闲置、标准、加速之间自动切换，有温度限制 |
| 活动监视器 | 能显示 MX250 占用率 |
| 睡眠 | 睡眠时给显卡断电，睡前保存显存，醒后恢复。真实合盖 6 次全部正常。恢复失败会断电重试（0.9.6）；仍失败的话，之后睡眠照样断电 |
| GPU 程序卡死或出错 | 只有出错的进程会丢失设备，显卡会自动恢复。死循环着色器会在 60 秒后被终止；别的程序要用显卡时约 4 秒，进程退出时约 2 秒 |

不支持：用 MX250 接显示器、视频编解码、稀疏纹理。要显示的画面由 MX250 的复制引擎写进系统内存（2880×1800 约 8 毫秒），同时显卡继续画下一帧，再由核显送上屏幕。

**版本：** 仓库里的 PascalGPU 是 0.9.9，已通过编译、单元测试和链接检查，还没在笔记本上运行过。上一个实际用过的版本是 0.9.8。

## 怎么运行

### 第一次安装

完整步骤在[构建与安装](docs/build.md)，顺序是：

1. 下载依赖，编译两个 kext、Metal 插件和翻译器（第 1–4 步）。
2. **先备份 EFI**，再改 OpenCore，然后重启（第 5 步）。
3. 安装用户空间部分，再重启一次（第 6 步）。

### 确认驱动在工作

```
kmutil showloaded | grep -i pascal
ioreg -r -c PascalGPU -d 1 -l -w0 | grep -oE '"(SleepWakeState|CompressionLines|PascalGPUUtilization)" *= *[^,}]*'
clang -fobjc-arc -framework Foundation -framework Metal tests/metal/mtlprobe.m -o /tmp/mtlprobe && /tmp/mtlprobe
```

- 第一条应列出 `PascalGPU` 和 `PascalAccel`，括号里是版本号。
- 第二条里 `SleepWakeState` 应为 `awake`，`CompressionLines` 应为 `32769`（`0` 表示显存压缩没打开，显卡照常能用）。
- 第三条会在 MX250 上真正跑一次计算，并核对结果。

### 让程序用 MX250

macOS 默认把核显交给程序，所以要么在程序里选 MX250，要么用启动器。先装启动器（只需一次）：

```
tools/mx250run/build.sh        # 装到 ~/Applications/MX250
```

| 程序 | 做法 |
|---|---|
| 游戏和普通应用 | 双击 `~/Applications/MX250/用 MX250 打开.app` 选应用，或者把应用拖上去 |
| 命令行 | `~/Applications/MX250/mx250run 应用或程序 [参数]` |
| Chrome | 先按 Cmd+Q 完全退出，再运行 `~/Applications/MX250/mx250run "/Applications/Google Chrome.app" --use-angle=metal`。照常打开 Chrome 就会换回核显 |
| Geekbench 7.1.0 | 图形界面的显卡下拉框不起作用。运行 `"/Applications/Geekbench 7.app/Contents/Resources/geekbench_avx2" --gpu Metal --gpu-platform-id 0 --gpu-device-id 1` |
| 自己写的代码 | 从 `MTLCopyAllDevices()` 里选名字带 `NVIDIA` 的那个。`MTLCreateSystemDefaultDevice()` 返回的是核显 |

- **怎么知道生效了：** 终端里会出现 `mx250run: pid … NVIDIA …`，双击启动时这行在 `/tmp/mx250run.log`；Chrome 看 `chrome://gpu`；也可以看活动监视器的 GPU 历史记录。没有这一行，说明启动器对这个程序不起作用。
- **显示帧率：** 在命令前加 `MTL_HUD_ENABLED=1`。
- **带反作弊的游戏不要用启动器**，它会往游戏里注入代码。
- **第一次运行会比较慢**，着色器要先翻译，之后走缓存。

### 不让某个程序看到 MX250

在 `/Library/GPUBundles/nvmtl-allow.txt` 的 `*` **上面**加一行 `-进程名`（活动监视器里显示的名字），然后重新打开那个程序。

### 出问题时

| 现象 | 处理 |
|---|---|
| 程序里找不到 MX250 | 先看上面三条检查。都正常就运行 `sudo dmesg \| grep PascalGPU`：出现 `no free channel` 说明同时用显卡的程序太多，退出一些再开。0.9.9 和新版 NVK 让每个程序少占一半 |
| 某个程序的图形突然失效 | 只有那个程序丢了显卡，重新打开即可 |
| Chrome 变得很卡，`chrome://gpu` 显示软件渲染 | 它的显卡进程连续崩溃过，完全退出再打开 |
| 唤醒后显卡不可用 | 看第二条检查里的 `SleepWakeState`，不是 `awake` 就重启 |
| 要收集日志 | `NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH=/tmp/nvmtl.log ~/Applications/MX250/mx250run …`。缺了前一个变量，后一个会被忽略 |
| 开不了机，或想完全去掉 | 见[还原](#还原) |

macOS 更新或驱动更新后要做什么，见[构建与安装](docs/build.md#7-update)。

## 组成

```
Metal 应用
  └─ NVMTLDriver.bundle        NullMoth 3.2 的 Metal 插件 + userland/nullmoth 补丁
       ├─ libnvmtl_translate   AIR → SPIR-V 翻译器
       └─ libvulkan_nouveau    Mesa NVK/NAK + userland/mesa（对接本驱动的后端）
PascalAccel.kext               注册不接屏幕的 Metal 设备（在辅助内核集合里）
PascalGPU.kext                 驱动本体：C++ 写 IOKit 外壳，Rust 写硬件部分（由 OpenCore 注入）
SSDT-RP13PWR                   睡眠时控制显卡供电
```

| 目录 | 内容 |
|---|---|
| `kext/` | `PascalGPU` 和 `PascalAccel` |
| `rust/` | `nvhw`（硬件代码）、`pascal-gpu-ffi`（供 kext 链接） |
| `include/` | 内核与用户空间的接口 |
| `userland/` | Mesa 后端和补丁、NullMoth 补丁 |
| `acpi/` | 自己写的 SSDT 源码 |
| `tests/` | [测试](tests/README.md) |
| `tools/` | `install/` 安装、`repro/` 构建、`mx250run/` 启动器 |
| `docs/` | [构建与安装](docs/build.md)、[架构](docs/architecture.md)、[硬件资料](docs/spec/) |

## 对系统做了哪些修改

**没有改动**密封的系统卷，也没有添加开机服务、登录项、sudoers 或 sysctl 配置。

### OpenCore（EFI 分区）

| 修改 | 用途 |
|---|---|
| `Kexts/PascalGPU.kext` | 驱动本体 |
| `ACPI/SSDT-RP13PWR.aml`，并把 SSDT `NvdTable` 里 RP13 的 `_PS0`/`_PS3` 改名为 `XPS0`/`XPS3` | 睡眠时给显卡断电 |
| 禁用开机关闭 MX250 的 `SSDT-NDGP_OFF-AOAC` | 显卡需要通电 |
| `csr-active-config` = `0x0A03` | **会降低系统安全性**：关闭 SIP 的 kext 签名、kext 批准、文件系统和系统卷认证保护。这台机器原来就是 `0x0803`，本项目只多关了 kext 批准这一位（`0x200`） |
| `SecureBootModel` = `Disabled` | 加载非苹果签名的 kext 需要，这台机器原来就是这样 |

| 启动参数 | 用途 |
|---|---|
| `pascalaccel=1` | 允许 PascalAccel 启动 |
| `-pgpu_pmu -pgpu_power` | 使用签名的 PMU 固件，自动升降频 |
| `-pgpu_retained_s3 -pgpu_d3cold` | 支持睡眠，并在睡眠时断电 |
| `agdpmod=ignore applbkl=1` | WhateverGreen 参数：MX250 通电时亮度调节仍可用 |

### macOS

| 路径 | 内容 |
|---|---|
| `/Library/Extensions/PascalAccel.kext` | kext |
| `/Library/KernelCollections/AuxiliaryKernelExtensions.kc` | 重建过，加入了 PascalAccel |
| `/Library/GPUBundles/NVMTLDriver.bundle` | Metal 插件 |
| `/Library/GPUBundles/nvmtl/` | NVK、Vulkan 加载器、翻译器和着色器缓存。缓存目录**所有用户可写**，可能占用几百 MB |
| `/Library/GPUBundles/nvmtl-allow.txt` | 哪些进程能看到 MX250：除 WindowServer 和 loginwindow 外全部允许 |
| `/Library/PascalAccel/` | 安装脚本留下的备份 |

本项目不修改任何 macOS 偏好设置。同一台笔记本的合盖和风扇修复是另一个项目 LidSleep，其中包括一项 `powerd` 设置。

### 还原

1. 运行 `sudo tools/install/deploy.sh uninstall`，删除上表除备份以外的文件并重建内核集合。
2. 在 OpenCore 里删除 `PascalGPU.kext`、`SSDT-RP13PWR`、两条改名补丁和上面的启动参数，重新启用关闭 MX250 的 SSDT。
3. 恢复原来的 `csr-active-config` 和 `SecureBootModel`，然后重启。
4. 需要的话再删除 `/Library/PascalAccel`。

如果无法开机，可以从其他系统去掉 `pascalaccel=1` 或禁用 `PascalGPU.kext`，也可以在 OpenCore 选单按住 Shift 启动 macOS（安全模式不加载 PascalAccel）。

## 许可证

详见 [LICENSE.md](LICENSE.md)，简单说：

- 自己写的代码（包括内核驱动）用 MIT，Rust 部分参考了 nouveau 的 nvkm。
- `PascalAccel` 和插件补丁源自 NullMoth，PolyForm Noncommercial 1.0.0，**禁止商用**。翻译器补丁为 LGPL-3.0-or-later。
- 仓库里没有 NVIDIA 固件。构建时会编入 kext，适用 NVIDIA 自己的许可证。

与 NVIDIA、Apple、NullMoth 无关。
