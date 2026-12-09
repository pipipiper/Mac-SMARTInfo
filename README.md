# SMART Info (macOS)

一款基于 **SwiftUI + IOKit** 开发的 macOS 原生硬盘 S.M.A.R.T. 健康状态监测工具，灵感来自 CrystalDiskInfo。

## 主要特性

- **原生零依赖直读 NVMe S.M.A.R.T.**：通过 macOS 原生 `IOKit` (`IONVMeSMARTInterface`) 免 `root` 权限直接读取内置 Apple Silicon / Intel NVMe SSD 以及外置雷电 / PCIe NVMe 硬盘的完整 512 字节 S.M.A.R.T. 健康日志。
- **USB 外置硬盘盒直通 S.M.A.R.T.（SmartDisk 模式）**：内置纯 C `IOUSBLib` USB BOT 直通引擎，支持 Realtek NVMe Pass-Through (`0xE4`, 如 RTL9210 / RTL9210B) 及标准 SAT ATA Pass-Through (`0x85`)。采用最小权限双进程协作（管理员授权临时卸载与捕获，用户会话内直读接口，读完自动归还并恢复挂载），并内置时间机器（Time Machine）正在备份保护，避免打断备份任务。
- **双引擎兼容外置硬盘**：当系统安装了 `smartctl`（`smartmontools`）时，自动作为 SATA / ATA 外置硬盘的补充采集引擎。
- **现代化原生仪表盘**：
  - 健康度环形仪表盘与状态分级（良好 / 注意 / 危急）
  - 实时运行温度、色阶进度条与多温度传感器显示
  - 累计读取 / 写入量（TBW）、累计通电时长、通电次数、非安全关机次数、介质错误数
  - 已挂载卷空间分布（自动穿透 APFS 容器映射回对应物理硬盘）
- **详细 S.M.A.R.T. 属性表**：中英文属性对照、原始值、参考阈值、异常高亮，支持实时关键词搜索过滤。
- **内置无缓存稳态硬盘测速**：基于 16 MB 不可压缩随机数据池 + POSIX `F_NOCACHE` + `F_FULLFSYNC` 绕过系统页缓存，支持顺序 1MB 读写与随机 4KB 读写（含 IOPS）与实时速度走势曲线，可选 1 GB / 2 GB / 4 GB / 8 GB 文件与 5s / 10s / 20s 持续压测时长，自动检测剩余空间余量并在完成后清理临时文件。
- **隐私与导出**：一键隐藏/显示硬盘序列号（方便截图分享）、支持一键复制或导出 Markdown 诊断报告（含测速结果）、支持定时自动刷新与 `⌘R` 手动刷新。

## 系统要求

- macOS 14.0 (Sonoma) 或更高版本（支持 Apple Silicon 与 Intel）
- 编译依赖：Xcode / Swift 6.0+ 工具链
- 可选：`brew install smartmontools`（用于补充读取部分外置 SATA/USB 硬盘的 S.M.A.R.T. 信息）

## 构建与安装

### 方式一：直接下载 Release（推荐）

前往本仓库的 [Releases](https://github.com/pipipiper/Mac-SMARTInfo/releases) 页面下载最新的通用版 `.dmg`（同时支持 Apple Silicon 与 Intel），将 `SMART Info.app` 拖入「应用程序」即可。

> 首次打开若遇到 macOS 未公证拦截提示，执行 `xattr -cr "/Applications/SMART Info.app"` 即可正常打开。

### 方式二：本地源码构建

在项目根目录下运行一键打包脚本，脚本会自动编译 Release 版本、生成 Retina `AppIcon.icns`、组装 `SMART Info.app` 并完成干净的本地自签名与严格校验：

```bash
# 编译当前架构版本
./scripts/build_app.sh

# 编译 Apple Silicon + Intel 通用二进制并生成 DMG 与 ZIP
./scripts/build_app.sh --universal --dmg --zip --version 1.0.0
```

打包产物位于 `dist/SMART Info.app`，复制到应用程序目录即可使用：

```bash
cp -R "dist/SMART Info.app" "/Applications/SMART Info.app"
open "/Applications/SMART Info.app"
```

### 自动发版（GitHub Actions）

仓库已配置 [.github/workflows/release.yml](.github/workflows/release.yml)，推送形如 `v*` 的标签即可自动触发云端编译 Universal Binary 并发布 Release（含 `.dmg`、`.zip` 和 `SHA256SUMS.txt`）：

```bash
git tag v1.0.0
git push origin v1.0.0
```

### 命令行快速探针与 USB 直通模式

支持通过 `--probe` 在终端快速打印物理硬盘摘要，或通过 `sudo ... --usb-smart <diskN>` 输出 JSON 格式的 USB 直通 S.M.A.R.T. 数据：

```bash
"dist/SMART Info.app/Contents/MacOS/SMARTInfo" --probe
sudo "/Applications/SMART Info.app/Contents/MacOS/SMARTInfo" --usb-smart disk4
```

## 项目结构

```text
SMARTInfo/
├── Package.swift
├── Sources/
│   ├── CNVMeSMART/                # C 语言 IOKit NVMe & USB BOT 直通桥接层
│   │   ├── include/
│   │   │   ├── nvme_smart_bridge.h
│   │   │   └── usb_smart_bridge.h
│   │   ├── nvme_smart_bridge.c
│   │   └── usb_smart_bridge.c
│   └── SMARTInfo/                 # SwiftUI 主应用
│       ├── main.swift
│       ├── SMARTInfoApp.swift
│       ├── Models/DiskModels.swift
│       ├── Services/
│       │   ├── IOKitDiskReader.swift
│       │   ├── USBSmartReader.swift
│       │   ├── SmartctlReader.swift
│       │   ├── DiskMonitorService.swift
│       │   └── DiskBenchmarkService.swift
│       └── Views/
│           ├── ContentView.swift
│           ├── DiskSidebarView.swift
│           ├── DiskDetailView.swift
│           ├── DiskBenchmarkCard.swift
│           ├── HealthGaugeView.swift
│           └── SmartAttributesTableView.swift
└── scripts/
    ├── generate_icon.swift        # CoreGraphics 矢量绘制并打包全分辨率 .icns
    └── build_app.sh               # Release 编译、打包、签名与校验脚本
```
