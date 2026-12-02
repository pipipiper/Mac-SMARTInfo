import SwiftUI

struct DiskBenchmarkCard: View {
    let disk: DiskDevice
    @ObservedObject var benchmark: DiskBenchmarkManager
    @State private var selectedVolumeID: String?

    private var targetVolume: MountedVolumeInfo? {
        if let id = selectedVolumeID, let matched = disk.mountedVolumes.first(where: { $0.id == id }) {
            return matched
        }
        return disk.mountedVolumes.first
    }

    private var result: DiskBenchmarkResult? {
        benchmark.resultsByDiskID[disk.id]
    }

    private var isThisDiskRunning: Bool {
        benchmark.isRunning(for: disk.id)
    }

    private var isAnotherDiskRunning: Bool {
        benchmark.phase.isRunning && benchmark.activeDiskID != disk.id
    }

    private var preflightIssue: String? {
        benchmark.preflightError(for: disk, volume: targetVolume, size: benchmark.selectedSize)
    }

    private var timeFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header + Controls
            HStack(spacing: 10) {
                Label("硬盘读写测速", systemImage: "speedometer")
                    .font(.headline)

                if disk.mountedVolumes.count > 1 {
                    Picker("目标卷", selection: Binding(
                        get: { targetVolume?.id ?? "" },
                        set: { selectedVolumeID = $0 }
                    )) {
                        ForEach(disk.mountedVolumes) { vol in
                            Text(vol.name).tag(vol.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 150)
                    .disabled(isThisDiskRunning)
                } else if let vol = targetVolume {
                    Text("目标卷：\(vol.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                Spacer()

                Picker("大小", selection: $benchmark.selectedSize) {
                    ForEach(BenchmarkSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
                .disabled(benchmark.phase.isRunning)

                if isThisDiskRunning {
                    Button(role: .destructive) {
                        benchmark.cancelBenchmark()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                } else {
                    Button {
                        benchmark.startBenchmark(for: disk, volume: targetVolume)
                    } label: {
                        Label(result == nil ? "开始测速" : "重新测速", systemImage: "play.fill")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(preflightIssue != nil || isAnotherDiskRunning)
                }
            }

            // Active progress bar
            if isThisDiskRunning {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(benchmark.phase.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        Text("\(Int(benchmark.progress * 100))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: benchmark.progress)
                        .progressViewStyle(.linear)
                }
                .padding(.vertical, 2)
            }

            // 4-tile Speed Metrics Grid
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                SpeedMetricTile(
                    title: "顺序读取",
                    tag: "SEQ 1M",
                    mbps: result?.seqReadMBps,
                    subtitle: formatGBpsHint(result?.seqReadMBps),
                    barMax: max(1000, max(result?.seqReadMBps ?? 0, result?.seqWriteMBps ?? 0) * 1.15),
                    tint: Color(red: 0.20, green: 0.56, blue: 0.96),
                    isActive: isThisDiskRunning && benchmark.phase == .sequentialRead
                )

                SpeedMetricTile(
                    title: "顺序写入",
                    tag: "SEQ 1M",
                    mbps: result?.seqWriteMBps,
                    subtitle: formatGBpsHint(result?.seqWriteMBps),
                    barMax: max(1000, max(result?.seqReadMBps ?? 0, result?.seqWriteMBps ?? 0) * 1.15),
                    tint: Color(red: 0.58, green: 0.36, blue: 0.92),
                    isActive: isThisDiskRunning && benchmark.phase == .sequentialWrite
                )

                SpeedMetricTile(
                    title: "随机 4K 读取",
                    tag: "RND 4K",
                    mbps: result?.rnd4KReadMBps,
                    subtitle: formatIOPS(result?.rnd4KReadIOPS),
                    barMax: max(100, max(result?.rnd4KReadMBps ?? 0, result?.rnd4KWriteMBps ?? 0) * 1.2),
                    tint: Color(red: 0.16, green: 0.72, blue: 0.42),
                    isActive: isThisDiskRunning && benchmark.phase == .randomRead4K
                )

                SpeedMetricTile(
                    title: "随机 4K 写入",
                    tag: "RND 4K",
                    mbps: result?.rnd4KWriteMBps,
                    subtitle: formatIOPS(result?.rnd4KWriteIOPS),
                    barMax: max(100, max(result?.rnd4KReadMBps ?? 0, result?.rnd4KWriteMBps ?? 0) * 1.2),
                    tint: Color(red: 0.95, green: 0.55, blue: 0.15),
                    isActive: isThisDiskRunning && benchmark.phase == .randomWrite4K
                )
            }

            // Footer status / preflight warning
            footerStatusRow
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
        .onChange(of: disk.id) { _, _ in
            selectedVolumeID = disk.mountedVolumes.first?.id
        }
    }

    @ViewBuilder
    private var footerStatusRow: some View {
        if let issue = preflightIssue, !isThisDiskRunning {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if benchmark.activeDiskID == disk.id, case .failed(let errMsg) = benchmark.phase {
            HStack(spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                Text(errMsg)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } else if isAnotherDiskRunning {
            HStack(spacing: 6) {
                Image(systemName: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("正在对其他硬盘执行测速，请等待当前测速完成或停止后再测试此盘。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let result, !isThisDiskRunning {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.16, green: 0.72, blue: 0.42))
                Text("测试样本 \(result.testedSize.label) · 卷「\(result.targetVolumeName)」· \(timeFormatter.string(from: result.testedAt)) · 已启用 F_NOCACHE 绕过系统缓存并自动清理临时文件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if !isThisDiskRunning {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text("通过 F_NOCACHE 直接读写临时文件测试真实硬盘速度，完成后自动删除临时文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func formatGBpsHint(_ mbps: Double?) -> String {
        guard let mbps else { return "等待测速" }
        if mbps >= 1000 {
            return String(format: "约 %.2f GB/s", mbps / 1000.0)
        }
        return "无缓存顺序吞吐"
    }

    private func formatIOPS(_ iops: Double?) -> String {
        guard let iops else { return "等待测速" }
        let formatted = NumberFormatter.localizedString(from: NSNumber(value: Int(round(iops))), number: .decimal)
        return "\(formatted) IOPS"
    }
}

private struct SpeedMetricTile: View {
    let title: String
    let tag: String
    let mbps: Double?
    let subtitle: String
    let barMax: Double
    let tint: Color
    let isActive: Bool

    private var formattedSpeed: String {
        guard let mbps else { return "--" }
        if mbps >= 1000 {
            let nf = NumberFormatter()
            nf.numberStyle = .decimal
            nf.maximumFractionDigits = 1
            nf.minimumFractionDigits = 1
            return nf.string(from: NSNumber(value: mbps)) ?? String(format: "%.1f", mbps)
        }
        return String(format: "%.1f", mbps)
    }

    private var barRatio: Double {
        guard let mbps, barMax > 0 else { return 0 }
        return min(1.0, max(0.04, mbps / barMax))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(tag)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.14), in: Capsule())
                    .foregroundStyle(tint)
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(formattedSpeed)
                    .font(.system(size: 21, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(mbps == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text("MB/s")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.07))
                        .frame(height: 5)
                    if mbps != nil {
                        Capsule()
                            .fill(tint)
                            .frame(width: max(6, geo.size.width * barRatio), height: 5)
                            .animation(.easeOut(duration: 0.35), value: barRatio)
                    }
                }
            }
            .frame(height: 5)

            Text(subtitle)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isActive ? tint.opacity(0.08) : Color.primary.opacity(0.025))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(isActive ? tint.opacity(0.45) : Color.primary.opacity(0.06), lineWidth: 1)
                )
        )
    }
}
