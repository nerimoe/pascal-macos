# 提取 PMU 文件

[English](pmu-files.md)

在 Pascal 显卡上，改频率和电压、打开显存压缩、为睡眠断电做准备，都只有 NVIDIA 签名的固件才能做。它运行在显卡里的一个小处理器上，叫 PMU。驱动为此需要 25 个文件。这些文件属于 NVIDIA，所以仓库里没有，但你可以自己提取：

| 文件 | 来源 | 工作量 |
|---|---|---|
| 7 个：签名固件（`image`、`desc`、`sig`、`sec2-*`、`acr-load`） | NVIDIA 的 Linux 驱动 580.178.04，直接下载 | 任意电脑上几分钟 |
| 18 个：主板配置（`object-setup`、`thermal-rm-init-body`）和显存调频脚本（其余全部） | 在笔记本上录制这个驱动的启动过程 | 需要在笔记本上运行 Linux |

**提取出来的文件只能自己用**，也不要公开发布包含它们的 kext。

## 你的机器能用吗

只有本项目针对的那台笔记本，或者**显卡 VBIOS 完全相同**的机器能用。驱动会核对 VBIOS，不一样就拒绝。频率、电压（`rust/nvhw/src/pmu.rs` 里的 `CoreState`）和断电流程也都是按这块主板写死的。

> **不要为了试别的显卡而去掉这些检查。** 这些脚本会重新训练显存，驱动还会设置核心电压。数值不对可能让机器死机，也不能排除损坏硬件。要移植，每个数值都得重新推导。

## 1. 签名固件

需要 Python 3 和支持 zstd 的 `tar`（macOS 自带的就行）。

```
curl -LO https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run
echo "5975a86ee45bffcb626f51ae33d1169b108186a2ea47ad651e72f13fa4b6d6f9  NVIDIA-Linux-x86_64-580.178.04.run" | shasum -a 256 -c
tail -n +1019 NVIDIA-Linux-x86_64-580.178.04.run | tar xf - ./kernel/nvidia/nv-kernel.o_binary
python3 tools/pmu/extract_driver.py kernel/nvidia/nv-kernel.o_binary ~/pascal-fw/nvidia/gp108/pmu
```

在 Linux 上，也可以不用 `tail` 那一行，改用 `sh NVIDIA-Linux-x86_64-580.178.04.run -x` 全部解开。

脚本只认这一个版本，并会核对每个文件。其他版本的驱动不能用，因为第 2 步录到的数据和这个版本的固件是配套的。

## 2. 录制驱动启动过程

其余文件是 NVIDIA 驱动启动时发给显卡的，Linux 的 `mmiotrace` 可以把这个过程录下来。

1. 在笔记本上启动 Linux，用 U 盘启动也行。关闭 Secure Boot。
2. 屏蔽 nouveau（在内核启动参数里加 `modprobe.blacklist=nouveau`）。
3. 安装 580.178.04，内核模块选专有版：`sh NVIDIA-Linux-x86_64-580.178.04.run -M proprietary`。开源版模块不支持 Pascal。
4. 切换到文字终端，确认没有东西在用 MX250：桌面不能跑在它上面，`nvidia-persistenced` 要关掉，`nvidia` 模块不能已经加载。
5. 用 root 运行：

   ```
   tools/pmu/trace.sh /root/mx250-trace
   ```

录制要一分多钟，期间机器会很慢。结束时会显示显卡状态：`P8` 和显存 `405 MHz` 说明驱动已经走完全部调频步骤。如果频率还比较高，把脚本里的 `sleep 60` 调大，重新录一次。

我们录到的 `mmiotrace.txt` 有 55 MB。里面还有你的硬件地址等多余信息，同样不要公开。

## 3. 从录制结果里取出文件

在任意电脑上运行：

```
python3 tools/pmu/extract_trace.py mmiotrace.txt ~/pascal-fw/nvidia/gp108/pmu
```

它会写出 18 个文件，并和 `rust/nvhw/src/pmu.rs` 里的指纹比较：

| 结果 | 含义 |
|---|---|
| `as pinned` | 和测试过的文件完全一样 |
| `not pinned` | `object-setup` 和 `thermal-rm-init-body`，驱动只检查它们的格式 |
| `same writes, other delays` | 写入的寄存器和数值都一样，只是间隔时间不同。**这是正常的**，每次录制的时间都不一样。把它打印出来的那一行放进 `pmu.rs`，替换同名的那行 |
| `DIFFERENT CONTENT` | 主板、VBIOS 或驱动版本不同，或者录制有问题。**到此为止，不要继续** |

如果提示丢失了事件，把 `trace.sh` 里的 `buffer_size_kb` 调大，重新录。

## 4. 编译和检查

编译 kext 时加上 `"CARGO_FEATURES=--features pmu"`（见[构建文档第 2 步](build.md#2-pascalgpukext)）。文件会被编进 kext，少一个就会编译失败。启动参数用 [README](../README.zh-CN.md#对系统做了哪些修改) 里那几个 `-pgpu_` 开头的。

重启后运行：

```
ioreg -r -c PascalGPU -d 1 -l -w0 | grep -oE '"(SleepWakeState|CompressionLines|DynamicCorePower)" *= *[^,}]*'
```

`DynamicCorePower` 应为 `Yes`，`CompressionLines` 应为 `32769`，`SleepWakeState` 应为 `awake`。不对的话，`sudo dmesg | grep PascalGPU` 会显示哪一步失败了。如果机器开不了机，见[还原](../README.zh-CN.md#还原)。

## 哪些测试过

- 第 1 步，在 macOS 上测过：7 个文件和我们在用的完全一样。
- 第 3 步，用我们自己的录制结果测过：18 个文件和在用的完全一样，换成别的 PCI 地址也一样。录制缺行或结束太早都能发现。
- **没有测试过：** 第 2 步的脚本。我们当时用的是更长的版本，中间还跑了一个 OpenCL 程序。而且只有这一份录制结果，所以重新录制得到的文件还没有在显卡上运行过。

## 原理

驱动和 PMU 共用显存里一块 2 MiB 的区域。驱动把 2 KiB 一条的命令写进里面的队列，再移动队列头（`0x10a4a0`、`0x10a4a4`）。`extract_trace.py` 从 PMU 启动开始跟踪这些写入：

- 20 条命令提交主板的各种表格：性能档位、功耗、电压、温度限制、频率。这些命令连同表格就是 `object-setup.bin`。
- 每一步显存调频都是一段由 PMU 执行的脚本（`seq-*`、`runtime-seq-*`），加上 CPU 在前后各写的一批寄存器（`memory-pre-*`、`memory-post-*`）。启动时有两步：405 和 3504 MHz。空闲后分三步降下来：2505、810、405 MHz。
- `memory-init.bin` 是第一条命令之前 CPU 对显存控制器的写入。
