import SwiftUI
import AppKit

struct DiskDetailView: View {
    let disk: DiskDevice
    let hideSerial: Bool
    @ObservedObject var benchmark: DiskBenchmarkManager
    var isReadingUSBSmart: Bool = false
    var usbSmartError: String? = nil
    var timeMachineBusyNote: String? = nil
    var onReadUSBSmart: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Header banner with disk name & quick badges
                headerSection

                // Critical warning banner if any hardware warning exists
                if !disk.criticalWarningDetails.isEmpty || (disk.mediaErrors ?? 0) > 0 {
                    warningBanner
                }

                // Hero Dashboard: Health Gauge + Temperature + Hardware Specs (strictly equal height)
                HStack(alignment: .top, spacing: 14) {
                    HealthGaugeCard(disk: disk)
                        .frame(width: 220, height: 224)

                    TemperatureCard(disk: disk)
                        .frame(width: 230, height: 224)

                    HardwareSpecsCard(disk: disk, hideSerial: hideSerial)
                        .frame(maxWidth: .infinity, minHeight: 224, maxHeight: 224)
                }

                // KPI Metrics Row
                if disk.smartSupported {
                    kpiGridSection
                    if disk.dataSource == .usbPassthrough {
                        usbPassthroughStatusBanner
                    }
                } else {
                    smartUnavailableBanner
                }

                // Mounted Volumes section
                if !disk.mountedVolumes.isEmpty {
                    MountedVolumesCard(volumes: disk.mountedVolumes)
                }

                // Disk Speed Benchmark section
                DiskBenchmarkCard(disk: disk, benchmark: benchmark)

                // Detailed SMART Attributes Table
                if !disk.attributes.isEmpty {
                    SmartAttributesTableView(attributes: disk.attributes)
                }
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea(.container, edges: .top))
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: disk.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                .font(.system(size: 32))
                .foregroundStyle(Color.accentColor)
                .frame(width: 48, height: 48)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(disk.model)
                        .font(.title2.weight(.bold))
                        .textSelection(.enabled)

                    Text(DiskFormatters.formatCapacity(disk.capacityBytes))
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }

                HStack(spacing: 10) {
                    Label(disk.driveTypeLabel, systemImage: "cpu")
                    Text("·")
                    Label(disk.locationLabel, systemImage: disk.isInternal ? "laptopcomputer" : "cable.connector")
                    Text("·")
                    Text("/dev/\(disk.bsdName)")
                        .font(.caption.monospaced())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    private var warningBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 4) {
                Text("检测到硬盘硬件健康告警，建议立即备份重要数据！")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                if !disk.criticalWarningDetails.isEmpty {
                    Text("严重警告：\(disk.criticalWarningDetails.joined(separator: "、"))")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                if let errors = disk.mediaErrors, errors > 0 {
                    Text("介质与数据完整性错误计数：\(errors)")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
            }
            Spacer()
        }
        .padding(14)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.red.opacity(0.35), lineWidth: 1)
        )
    }

    private var smartUnavailableBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: disk.isUSBMassStorage ? "cable.connector.horizontal" : "info.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("当前设备未能读取 S.M.A.R.T. 详细信息")
                            .font(.subheadline.weight(.semibold))
                        if let bridge = disk.usbBridgeDescription {
                            Text(bridge)
                                .font(.caption2.monospaced().weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }

                    if disk.isUSBMassStorage {
                        Text("macOS 默认 USB 驱动屏蔽了 S.M.A.R.T. 透传指令。可点击右侧按钮通过 USB 直通（SmartDisk 模式）临时卸载卷后直读 Realtek NVMe / SAT 健康日志，读完自动恢复挂载（需管理员授权）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(disk.smartNote ?? "部分外置硬盘盒的桥接芯片不支持 S.M.A.R.T. 指令透传（雷电 / NVMe 原生直连设备通常可直接读取）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                if disk.isUSBMassStorage, let onReadUSBSmart {
                    Button {
                        onReadUSBSmart()
                    } label: {
                        HStack(spacing: 6) {
                            if isReadingUSBSmart {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在读取...")
                            } else {
                                Image(systemName: "bolt.horizontal.circle.fill")
                                Text("USB 直通读取 S.M.A.R.T.")
                            }
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(isReadingUSBSmart || timeMachineBusyNote != nil)
                }
            }

            if let timeMachineBusyNote, !timeMachineBusyNote.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.orange)
                    Text(timeMachineBusyNote)
                        .foregroundStyle(.orange)
                }
                .font(.caption)
            } else if let usbSmartError, !usbSmartError.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(usbSmartError)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                .font(.caption)
            }
        }
        .padding(14)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.25), lineWidth: 1)
        )
    }

    private var usbPassthroughStatusBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已通过 USB 直通读取底层 S.M.A.R.T. 信息（\(disk.usbBridgeProtocol ?? "USB BOT")）")
                        .font(.caption.weight(.semibold))
                    Text("为避免打断磁盘读写，定时自动刷新不会重复卸载 USB 盘；如需获取最新温度和写入量，请手动点击重新读取。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let onReadUSBSmart {
                    Button {
                        onReadUSBSmart()
                    } label: {
                        HStack(spacing: 5) {
                            if isReadingUSBSmart {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("读取中...")
                            } else {
                                Image(systemName: "arrow.clockwise")
                                Text("重新读取 USB S.M.A.R.T.")
                            }
                        }
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isReadingUSBSmart || timeMachineBusyNote != nil)
                }
            }

            if let timeMachineBusyNote, !timeMachineBusyNote.isEmpty {
                Text(timeMachineBusyNote)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if let usbSmartError, !usbSmartError.isEmpty {
                Text("上次重新读取失败：\(usbSmartError)")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.green.opacity(0.22), lineWidth: 1)
        )
    }

    private var kpiGridSection: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
            KPICard(
                title: "主机累计读取",
                value: disk.totalBytesRead.map { DiskFormatters.formatDataVolume($0) } ?? "--",
                subtitle: disk.hostReadCommands.map { "\(DiskFormatters.formatCount($0)) 次命令" } ?? "数据读取总量",
                icon: "arrow.down.circle.fill",
                tint: Color(red: 0.20, green: 0.56, blue: 0.96)
            )

            KPICard(
                title: "主机累计写入",
                value: disk.totalBytesWritten.map { DiskFormatters.formatDataVolume($0) } ?? "--",
                subtitle: disk.hostWriteCommands.map { "\(DiskFormatters.formatCount($0)) 次命令" } ?? "TBW 累计写入量",
                icon: "arrow.up.circle.fill",
                tint: Color(red: 0.58, green: 0.36, blue: 0.92)
            )

            KPICard(
                title: "累计通电时间",
                value: disk.powerOnHours.map { "\(DiskFormatters.formatCount($0)) 小时" } ?? "--",
                subtitle: disk.powerOnHours.map { "约 \($0 / 24) 天 · 通电 \(disk.powerCycles ?? 0) 次" } ?? "工作总时长",
                icon: "clock.fill",
                tint: Color(red: 0.16, green: 0.72, blue: 0.42)
            )

            let mediaErrors = disk.mediaErrors ?? 0
            let unsafe = disk.unsafeShutdowns ?? 0
            KPICard(
                title: "介质错误 / 异常断电",
                value: "\(mediaErrors) / \(unsafe)",
                subtitle: mediaErrors == 0 ? "介质完整性 0 错误" : "检测到 \(mediaErrors) 处介质错误",
                icon: mediaErrors == 0 ? "checkmark.seal.fill" : "exclamationmark.octagon.fill",
                tint: mediaErrors == 0 ? Color(red: 0.95, green: 0.62, blue: 0.12) : Color(red: 0.90, green: 0.24, blue: 0.25)
            )
        }
    }
}

private struct HardwareSpecsCard: View {
    let disk: DiskDevice
    let hideSerial: Bool
    @State private var copiedSerial = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("硬件规格与状态", systemImage: "info.square.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !disk.serialNumber.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(disk.serialNumber, forType: .string)
                        copiedSerial = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedSerial = false
                        }
                    } label: {
                        Label(copiedSerial ? "已复制序列号" : "复制序列号", systemImage: copiedSerial ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
                SpecRow(label: "序列号", value: disk.maskedSerialNumber(hide: hideSerial), monospaced: true)
                SpecRow(label: "固件版本", value: disk.firmwareRevision.isEmpty ? "不可用" : disk.firmwareRevision, monospaced: true)
                SpecRow(label: "传输协议", value: disk.usbBridgeDescription.map { "\(disk.protocolName) · \($0)" } ?? disk.protocolName)
                SpecRow(label: "物理块大小", value: disk.blockSize > 0 ? "\(disk.blockSize) 字节" : "不可用")
                SpecRow(label: "通电次数", value: disk.powerCycles.map { "\(DiskFormatters.formatCount($0)) 次" } ?? "不可用")
                SpecRow(label: "错误日志数", value: disk.errorLogEntries.map { "\(DiskFormatters.formatCount($0)) 条" } ?? "不可用")
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
        )
    }
}

private struct SpecRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false

    var body: some View {
        GridRow {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption.monospaced().weight(.medium) : .caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

private struct KPICard: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(tint)
            }

            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
        )
    }
}

private struct MountedVolumesCard: View {
    let volumes: [MountedVolumeInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("已挂载卷空间分布", systemImage: "externaldrive.connected.to.line.below")
                .font(.headline)

            VStack(spacing: 10) {
                ForEach(volumes) { vol in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(vol.name)
                                .font(.subheadline.weight(.semibold))
                            Text(vol.fileSystem)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .foregroundStyle(.secondary)
                            Text(vol.mountPoint)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Text("已用 \(DiskFormatters.formatVolumeBytes(vol.usedBytes)) / 共 \(DiskFormatters.formatVolumeBytes(vol.totalBytes))（剩余 \(DiskFormatters.formatVolumeBytes(vol.availableBytes))）")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.primary.opacity(0.08))
                                    .frame(height: 8)
                                Capsule()
                                    .fill(vol.usedRatio > 0.9 ? Color.red : (vol.usedRatio > 0.78 ? Color.orange : Color.accentColor))
                                    .frame(width: max(6, geo.size.width * vol.usedRatio), height: 8)
                            }
                        }
                        .frame(height: 8)
                    }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
        )
    }
}
