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
                    .frame(maxWidth: 135)
                    .disabled(isThisDiskRunning)
                } else if let vol = targetVolume {
                    Text("卷：\(vol.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                Spacer()

                // File Size selector
                Picker("样本", selection: $benchmark.selectedSize) {
                    ForEach(BenchmarkSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 190)
                .disabled(benchmark.phase.isRunning)
                .help("临时测试文件大小（越大越容易测出 SLC 缓外真实速度）")

                // Sustained duration selector
                Picker("时长", selection: $benchmark.selectedDuration) {
                    ForEach(BenchmarkDuration.allCases) { dur in
                        Text(dur.shortLabel).tag(dur)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 112)
                .disabled(benchmark.phase.isRunning)
                .help("每项测速持续时长（共 4 项）")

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

            // Active progress bar with real-time telemetry
            if isThisDiskRunning {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(benchmark.phase.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        if !benchmark.liveDetailText.isEmpty {
                            Text(benchmark.liveDetailText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text("\(Int(benchmark.progress * 100))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: benchmark.progress)
                        .progressViewStyle(.linear)
                }
                .padding(.vertical, 2)
            }

            // 4-tile Speed Metrics Grid with live Sparkline
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                SpeedMetricTile(
                    title: "顺序读取",
                    tag: "SEQ 1M",
                    mbps: result?.seqReadMBps,
                    subtitle: formatSeqSubtitle(mbps: result?.seqReadMBps, bytes: result?.seqReadBytes ?? 0),
                    samples: result?.seqReadSamples ?? [],
                    tint: Color(red: 0.20, green: 0.56, blue: 0.96),
                    isActive: isThisDiskRunning && benchmark.phase == .sequentialRead
                )

                SpeedMetricTile(
                    title: "顺序写入",
                    tag: "SEQ 1M",
                    mbps: result?.seqWriteMBps,
                    subtitle: formatSeqSubtitle(mbps: result?.seqWriteMBps, bytes: result?.seqWriteBytes ?? 0),
                    samples: result?.seqWriteSamples ?? [],
                    tint: Color(red: 0.58, green: 0.36, blue: 0.92),
                    isActive: isThisDiskRunning && benchmark.phase == .sequentialWrite
                )

                SpeedMetricTile(
                    title: "随机 4K 读取",
                    tag: "RND 4K",
                    mbps: result?.rnd4KReadMBps,
                    subtitle: formatIOPS(result?.rnd4KReadIOPS),
                    samples: result?.rnd4KReadSamples ?? [],
                    tint: Color(red: 0.16, green: 0.72, blue: 0.42),
                    isActive: isThisDiskRunning && benchmark.phase == .randomRead4K
                )

                SpeedMetricTile(
                    title: "随机 4K 写入",
                    tag: "RND 4K",
                    mbps: result?.rnd4KWriteMBps,
                    subtitle: formatIOPS(result?.rnd4KWriteIOPS),
                    samples: result?.rnd4KWriteSamples ?? [],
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
                Text("测试文件 \(result.testedSize.label) · 持续 \(result.durationPerTest.label) · 卷「\(result.targetVolumeName)」· \(timeFormatter.string(from: result.testedAt)) · F_NOCACHE 稳态均速（已清理临时文件）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if !isThisDiskRunning {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text("使用不可压缩随机数据池 + F_NOCACHE 持续压测每项 \(benchmark.selectedDuration.shortLabel)（共约 \(benchmark.selectedDuration.rawValue * 4) 秒），测出真实稳态读写速度并自动清理临时文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func formatSeqSubtitle(mbps: Double?, bytes: Int64) -> String {
        guard let mbps else { return "等待测速" }
        var parts: [String] = []
        if mbps >= 1000 {
            parts.append(String(format: "%.2f GB/s", mbps / 1000.0))
        }
        if bytes > 0 {
            parts.append("累计 \(DiskFormatters.formatDataVolume(Double(bytes)))")
        }
        return parts.isEmpty ? "稳态均速" : parts.joined(separator: " · ")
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
    let samples: [Double]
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

            // Live Speed Sparkline (shows sustained stability / SLC cache drop)
            SpeedSparkline(samples: samples, tint: tint)
                .frame(height: 22)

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

private struct SpeedSparkline: View {
    let samples: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            if samples.count >= 2 {
                let maxVal = max(samples.max() ?? 1, 1)
                let minVal = max(0, (samples.min() ?? 0) * 0.7)
                let range = max(maxVal - minVal, maxVal * 0.25, 1)

                let points: [CGPoint] = samples.enumerated().map { idx, val in
                    let x = geo.size.width * CGFloat(idx) / CGFloat(samples.count - 1)
                    let normY = CGFloat((val - minVal) / range)
                    let y = geo.size.height * (1.0 - min(1.0, max(0.05, normY)))
                    return CGPoint(x: x, y: y)
                }

                ZStack {
                    // Area fill under curve
                    Path { path in
                        guard let first = points.first, let last = points.last else { return }
                        path.move(to: CGPoint(x: first.x, y: geo.size.height))
                        path.addLine(to: first)
                        for pt in points.dropFirst() {
                            path.addLine(to: pt)
                        }
                        path.addLine(to: CGPoint(x: last.x, y: geo.size.height))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.24), tint.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    // Line stroke
                    Path { path in
                        guard let first = points.first else { return }
                        path.move(to: first)
                        for pt in points.dropFirst() {
                            path.addLine(to: pt)
                        }
                    }
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                }
            } else {
                // Idle baseline
                ZStack(alignment: .bottom) {
                    Capsule()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
    }
}
