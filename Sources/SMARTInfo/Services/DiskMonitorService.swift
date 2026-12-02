import Foundation
import Combine
import DiskArbitration
import IOKit

enum AutoRefreshInterval: Int, CaseIterable, Identifiable {
    case off = 0
    case thirtySeconds = 30
    case oneMinute = 60
    case fiveMinutes = 300

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭自动刷新"
        case .thirtySeconds: return "每 30 秒"
        case .oneMinute: return "每 1 分钟"
        case .fiveMinutes: return "每 5 分钟"
        }
    }
}

@MainActor
final class DiskMonitorService: ObservableObject {
    @Published var disks: [DiskDevice] = []
    @Published var selectedDiskID: String?
    @Published var isRefreshing: Bool = false
    @Published var lastRefreshedAt: Date?
    @Published var hideSerialNumber: Bool = false
    @Published var autoRefreshInterval: AutoRefreshInterval = .oneMinute {
        didSet {
            restartTimer()
        }
    }
    @Published var smartctlAvailable: Bool = false

    private var timer: Timer?

    var selectedDisk: DiskDevice? {
        if let id = selectedDiskID, let found = disks.first(where: { $0.id == id }) {
            return found
        }
        return disks.first
    }

    init() {
        smartctlAvailable = SmartctlReader.locateSmartctl() != nil
        restartTimer()
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true

        Task.detached(priority: .userInitiated) {
            let rawDisks = IOKitDiskReader.readAllDisks()
            let volumesByPhysical = Self.collectMountedVolumes()

            var enrichedDisks: [DiskDevice] = []
            for var disk in rawDisks {
                if !disk.smartSupported {
                    disk = SmartctlReader.enrichIfPossible(disk: disk)
                }
                disk.mountedVolumes = volumesByPhysical[disk.bsdName] ?? []
                enrichedDisks.append(disk)
            }

            let finalDisks = enrichedDisks
            let timestamp = Date()

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.disks = finalDisks
                if self.selectedDiskID == nil || !finalDisks.contains(where: { $0.id == self.selectedDiskID }) {
                    self.selectedDiskID = finalDisks.first?.id
                }
                self.lastRefreshedAt = timestamp
                self.isRefreshing = false
            }
        }
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        guard autoRefreshInterval != .off else { return }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(autoRefreshInterval.rawValue), repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    /// Map mounted volumes back to their whole disk BSD name (handles APFS synthesized containers via DiskArbitration + IOKit fallback).
    nonisolated private static func collectMountedVolumes() -> [String: [MountedVolumeInfo]] {
        var result: [String: [MountedVolumeInfo]] = [:]
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeLocalizedFormatDescriptionKey,
            .volumeIsBrowsableKey
        ]

        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return result
        }

        let session = DASessionCreate(kCFAllocatorDefault)

        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let total = Int64(vals.volumeTotalCapacity ?? 0)
            guard total > 0 else { continue }

            let available: Int64
            if let important = vals.volumeAvailableCapacityForImportantUsage {
                available = important
            } else {
                available = Int64(vals.volumeAvailableCapacity ?? 0)
            }

            let volumeName = vals.volumeName ?? url.lastPathComponent
            let fsName = vals.volumeLocalizedFormatDescription ?? "APFS"

            var bsdName = ""
            var wholeDisk = "disk0"

            if let session, let daDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) {
                if let cBsd = DADiskGetBSDName(daDisk) {
                    bsdName = String(cString: cBsd)
                }
                if let desc = DADiskCopyDescription(daDisk) as? [String: Any] {
                    if let mediaBsd = desc[kDADiskDescriptionMediaBSDNameKey as String] as? String, bsdName.isEmpty {
                        bsdName = mediaBsd
                    }
                    if let resolved = resolvePhysicalWholeDisk(for: bsdName) {
                        wholeDisk = resolved
                    } else if let isInternal = desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool, isInternal {
                        wholeDisk = "disk0"
                    } else if let base = extractWholeDiskName(from: bsdName) {
                        wholeDisk = base
                    }
                }
            } else if url.path == "/" {
                wholeDisk = "disk0"
            }

            let info = MountedVolumeInfo(
                id: "\(url.path)_\(bsdName)",
                name: volumeName,
                mountPoint: url.path,
                bsdName: bsdName,
                fileSystem: fsName,
                totalBytes: total,
                availableBytes: available
            )

            result[wholeDisk, default: []].append(info)
        }

        return result
    }

    nonisolated private static func resolvePhysicalWholeDisk(for bsdName: String) -> String? {
        guard !bsdName.isEmpty else { return nil }
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        var current: io_registry_entry_t = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard current != IO_OBJECT_NULL else { return nil }

        var candidateWholeDisk: String?
        var depth = 0
        while current != IO_OBJECT_NULL && depth < 16 {
            var classNameBuf = [CChar](repeating: 0, count: 128)
            IOObjectGetClass(current, &classNameBuf)
            let className = String(cString: classNameBuf)

            if className == "IOMedia" {
                let isWhole = (IORegistryEntryCreateCFProperty(current, "Whole" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
                if isWhole,
                   let name = IORegistryEntryCreateCFProperty(current, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                    candidateWholeDisk = name
                }
            }

            var parent: io_registry_entry_t = IO_OBJECT_NULL
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            if kr != KERN_SUCCESS || parent == IO_OBJECT_NULL {
                break
            }
            current = parent
            depth += 1
        }
        return candidateWholeDisk
    }

    nonisolated private static func extractWholeDiskName(from bsdName: String) -> String? {
        guard bsdName.hasPrefix("disk") else { return nil }
        if let sRange = bsdName.range(of: "s", range: bsdName.index(bsdName.startIndex, offsetBy: 4)..<bsdName.endIndex) {
            return String(bsdName[..<sRange.lowerBound])
        }
        return bsdName
    }

    func generateMarkdownReport(for disk: DiskDevice, benchmark: DiskBenchmarkResult? = nil) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var lines: [String] = [
            "# SMART Info 硬盘健康诊断报告",
            "",
            "- **生成时间**：\(formatter.string(from: Date()))",
            "- **硬盘型号**：\(disk.model)",
            "- **BSD 标识**：`/dev/\(disk.bsdName)`",
            "- **数据来源**：\(disk.dataSource.rawValue)",
            "- **序列号**：\(disk.maskedSerialNumber(hide: hideSerialNumber))",
            "- **固件版本**：\(disk.firmwareRevision.isEmpty ? "不可用" : disk.firmwareRevision)",
            "- **容量**：\(DiskFormatters.formatCapacity(disk.capacityBytes))",
            "- **接口 / 位置**：\(disk.protocolName) / \(disk.locationLabel)",
            "- **健康状态**：\(disk.healthStatus.rawValue)" + (disk.healthPercentage.map { " (\($0)%)" } ?? ""),
            "- **当前温度**：\(disk.temperatureCelsius.map { "\($0) °C" } ?? "不可用")",
            "- **累计读取**：\(disk.totalBytesRead.map { DiskFormatters.formatDataVolume($0) } ?? "不可用")",
            "- **累计写入**：\(disk.totalBytesWritten.map { DiskFormatters.formatDataVolume($0) } ?? "不可用")",
            "- **通电时间**：\(disk.powerOnHours.map { DiskFormatters.formatPowerOnHours($0) } ?? "不可用")",
            "- **通电次数**：\(disk.powerCycles.map { DiskFormatters.formatCount($0) + " 次" } ?? "不可用")",
            ""
        ]

        if let benchmark {
            lines.append("## 硬盘读写测速结果（文件 \(benchmark.testedSize.label)，持续 \(benchmark.durationPerTest.label)，卷「\(benchmark.targetVolumeName)」）")
            lines.append("")
            lines.append("- **顺序读取 (SEQ 1M)**：\(benchmark.seqReadMBps.map { String(format: "%.1f MB/s", $0) } ?? "不可用")" + (benchmark.seqReadBytes > 0 ? "（累计读取 \(DiskFormatters.formatDataVolume(Double(benchmark.seqReadBytes)))）" : ""))
            lines.append("- **顺序写入 (SEQ 1M)**：\(benchmark.seqWriteMBps.map { String(format: "%.1f MB/s", $0) } ?? "不可用")" + (benchmark.seqWriteBytes > 0 ? "（累计写入 \(DiskFormatters.formatDataVolume(Double(benchmark.seqWriteBytes)))）" : ""))
            lines.append("- **随机 4K 读取 (RND 4K)**：\(benchmark.rnd4KReadMBps.map { String(format: "%.1f MB/s", $0) } ?? "不可用")" + (benchmark.rnd4KReadIOPS.map { " (\(Int(round($0))) IOPS)" } ?? ""))
            lines.append("- **随机 4K 写入 (RND 4K)**：\(benchmark.rnd4KWriteMBps.map { String(format: "%.1f MB/s", $0) } ?? "不可用")" + (benchmark.rnd4KWriteIOPS.map { " (\(Int(round($0))) IOPS)" } ?? ""))
            lines.append("")
        }

        if !disk.attributes.isEmpty {
            lines.append("## S.M.A.R.T. 详细属性")
            lines.append("")
            lines.append("| ID | 属性名称 | 英文名 | 数值 | 原始值 | 阈值 |")
            lines.append("| --- | --- | --- | --- | --- | --- |")
            for attr in disk.attributes {
                lines.append("| `\(attr.code)` | \(attr.name) | \(attr.englishName) | \(attr.displayValue) | `\(attr.rawValue)` | \(attr.threshold ?? "-") |")
            }
        }

        return lines.joined(separator: "\n")
    }
}
