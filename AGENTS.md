# 工作约定

- 目标机是装了黑苹果的 MX250 笔记本。kext 构建、链接检查和真机测试都在它的 macOS 上做。
- 构建输出放在仓库外（例如 `~/pascal-build/<日期>-<名称>/`）或被忽略的 `build/`、`target/`。不要提交产物、NVIDIA 固件、VBIOS 或 ACPI 转储（里面有 Windows 密钥）。
- 安装 kext 前必须先做 `make linkcheck`，缺少内核符号只有这一步或开机时才会发现。
- 加载未签名 kext、改 OpenCore 配置、替换系统组件等会影响本机启动的操作，以及重启，先和用户确认。
- 不要安装 NullMoth 的 NVRM / NVAccel kext，它们会改写 MX250 的 BAR。
- 密码、内网地址和个人信息不写进仓库。
- 如果有 `PRIVATE.md`，先读它。
- 改完代码运行 `tests/run.sh`。改了对系统的影响，同步更新两份 README。
