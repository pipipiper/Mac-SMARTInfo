import Foundation
import Darwin

enum BenchmarkSize: Int, CaseIterable, Identifiable {
    case mb256 = 256
    case mb512 = 512
    case gb1 = 1024
    case gb2 = 2048

    var id: Int { rawValue }

    var label: String {
        rawValue >= 1024 ? "\(rawValue / 1024) GB" : "\(rawValue) MB"
    }

    var byteCount: Int64 {
        Int64(rawValue) * 1024 * 1024
    }
}

enum BenchmarkPhase: Equatable {
    case idle
    case preparing
    case sequentialWrite
    case sequentialRead
    case randomWrite4K
    case randomRead4K
    case cleaningUp
    case completed
    case cancelled
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "就绪"
        case .preparing: return "正在准备测试数据..."
        case .sequentialWrite: return "正在测试顺序写入 (SEQ 1M)..."
        case .sequentialRead: return "正在测试顺序读取 (SEQ 1M)..."
        case .randomWrite4K: return "正在测试随机 4K 写入 (RND 4K)..."
        case .randomRead4K: return "正在测试随机 4K 读取 (RND 4K)..."
        case .cleaningUp: return "正在清理临时测试文件..."
        case .completed: return "测速完成（已启用 F_NOCACHE 绕过系统缓存并清理临时文件）"
        case .cancelled: return "已取消测速并清理临时文件"
        case .failed(let msg): return msg
        }
    }

    var isRunning: Bool {
        switch self {
        case .preparing, .sequentialWrite, .sequentialRead, .randomWrite4K, .randomRead4K, .cleaningUp:
            return true
        default:
            return false
        }
    }
}

struct DiskBenchmarkResult: Equatable {
    var seqReadMBps: Double?
    var seqWriteMBps: Double?
    var rnd4KReadMBps: Double?
    var rnd4KReadIOPS: Double?
    var rnd4KWriteMBps: Double?
    var rnd4KWriteIOPS: Double?
    var testedSize: BenchmarkSize
    var targetVolumeName: String
    var testedAt: Date
}

@MainActor
final class DiskBenchmarkManager: ObservableObject {
    @Published var resultsByDiskID: [String: DiskBenchmarkResult] = [:]
    @Published var activeDiskID: String?
    @Published var phase: BenchmarkPhase = .idle
    @Published var progress: Double = 0
    @Published var selectedSize: BenchmarkSize = .mb512

    private var currentTask: Task<Void, Never>?

    func isRunning(for diskID: String) -> Bool {
        activeDiskID == diskID && phase.isRunning
    }

    func resolveWritableDirectory(for disk: DiskDevice, volume: MountedVolumeInfo?) -> (url: URL, volumeName: String, availableBytes: Int64)? {
        if let volume {
            if volume.mountPoint == "/" {
                // macOS root volume is read-only; use user's temporary directory on the same physical internal SSD
                let tempURL = FileManager.default.temporaryDirectory
                return (tempURL, volume.name, volume.availableBytes)
            }
            return (URL(fileURLWithPath: volume.mountPoint), volume.name, volume.availableBytes)
        }

        if disk.isInternal {
            let tempURL = FileManager.default.temporaryDirectory
            let vals = try? tempURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeNameKey])
            let avail = vals?.volumeAvailableCapacityForImportantUsage ?? 0
            return (tempURL, vals?.volumeName ?? "Macintosh HD", avail)
        }

        return nil
    }

    func preflightError(for disk: DiskDevice, volume: MountedVolumeInfo?, size: BenchmarkSize) -> String? {
        guard let target = resolveWritableDirectory(for: disk, volume: volume) else {
            return "该硬盘暂无已挂载的可写卷，无法执行测速。"
        }

        // Require at least testSize + 128 MB safety margin
        let requiredBytes = size.byteCount + 128 * 1024 * 1024
        if target.availableBytes < requiredBytes {
            let availStr = DiskFormatters.formatVolumeBytes(target.availableBytes)
            let needStr = DiskFormatters.formatVolumeBytes(requiredBytes)
            return "卷「\(target.volumeName)」剩余空间不足（当前 \(availStr)，需至少 \(needStr)）。"
        }

        if !FileManager.default.isWritableFile(atPath: target.url.path) {
            return "卷「\(target.volumeName)」当前不可写（可能为只读文件系统或缺少写入权限）。"
        }

        return nil
    }

    func startBenchmark(for disk: DiskDevice, volume: MountedVolumeInfo?, size: BenchmarkSize? = nil) {
        cancelBenchmark()

        let testSize = size ?? selectedSize
        if let err = preflightError(for: disk, volume: volume, size: testSize) {
            activeDiskID = disk.id
            phase = .failed(err)
            progress = 0
            return
        }

        guard let target = resolveWritableDirectory(for: disk, volume: volume) else { return }

        activeDiskID = disk.id
        phase = .preparing
        progress = 0.02

        var initialResult = DiskBenchmarkResult(
            seqReadMBps: nil,
            seqWriteMBps: nil,
            rnd4KReadMBps: nil,
            rnd4KReadIOPS: nil,
            rnd4KWriteMBps: nil,
            rnd4KWriteIOPS: nil,
            testedSize: testSize,
            targetVolumeName: target.volumeName,
            testedAt: Date()
        )
        resultsByDiskID[disk.id] = initialResult

        let diskID = disk.id
        let directoryURL = target.url
        let volumeName = target.volumeName

        currentTask = Task.detached(priority: .userInitiated) {
            let fileURL = directoryURL.appendingPathComponent(".smartinfo_bench_\(UUID().uuidString).tmp")
            let filePath = fileURL.path

            defer {
                try? FileManager.default.removeItem(at: fileURL)
            }

            let totalBytes = testSize.byteCount
            let seqChunkSize = 1024 * 1024 // 1 MB
            let seqIterations = Int(totalBytes / Int64(seqChunkSize))

            // Prepare incompressible pseudo-random 1 MB buffer (fast xorshift64* fill)
            var writeBuffer = [UInt8](repeating: 0, count: seqChunkSize)
            writeBuffer.withUnsafeMutableBytes { rawBuf in
                let ptr = rawBuf.bindMemory(to: UInt64.self)
                var state: UInt64 = 0x9E3779B97F4A7C15 ^ UInt64(bitPattern: Int64(Date().timeIntervalSince1970 * 1000))
                for i in 0..<ptr.count {
                    state ^= state >> 12
                    state ^= state << 25
                    state ^= state >> 27
                    ptr[i] = state &* 2685821657736338717
                }
            }

            do {
                // 1. Sequential Write (1 MB chunks, F_NOCACHE + fsync)
                await MainActor.run {
                    self.phase = .sequentialWrite
                    self.progress = 0.05
                }

                let wfd = Darwin.open(filePath, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
                guard wfd >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                        NSLocalizedDescriptionKey: "无法创建测试文件：\(String(cString: strerror(errno)))"
                    ])
                }
                _ = fcntl(wfd, F_NOCACHE, 1)

                let seqWriteStart = CFAbsoluteTimeGetCurrent()
                var bytesWrittenTotal: Int64 = 0

                for i in 0..<seqIterations {
                    if Task.isCancelled {
                        Darwin.close(wfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                        }
                        return
                    }

                    let written = writeBuffer.withUnsafeBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return -1 }
                        var offset = 0
                        while offset < seqChunkSize {
                            let n = Darwin.write(wfd, base.advanced(by: offset), seqChunkSize - offset)
                            if n <= 0 { return -1 }
                            offset += n
                        }
                        return offset
                    }

                    if written < 0 {
                        let errCode = errno
                        Darwin.close(wfd)
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode), userInfo: [
                            NSLocalizedDescriptionKey: "顺序写入失败：\(String(cString: strerror(errCode)))"
                        ])
                    }

                    bytesWrittenTotal += Int64(written)
                    if i % max(1, seqIterations / 20) == 0 || i == seqIterations - 1 {
                        let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - seqWriteStart)
                        let currentMBps = (Double(bytesWrittenTotal) / 1_000_000.0) / elapsed
                        let frac = 0.05 + 0.35 * (Double(i + 1) / Double(seqIterations))
                        await MainActor.run {
                            self.progress = frac
                            self.resultsByDiskID[diskID]?.seqWriteMBps = currentMBps
                        }
                    }
                }

                // Flush to physical storage before finalizing sequential write measurement
                if fcntl(wfd, F_FULLFSYNC) != 0 {
                    _ = Darwin.fsync(wfd)
                }
                let seqWriteElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - seqWriteStart)
                Darwin.close(wfd)

                let finalSeqWriteMBps = (Double(bytesWrittenTotal) / 1_000_000.0) / seqWriteElapsed
                initialResult.seqWriteMBps = finalSeqWriteMBps
                await MainActor.run {
                    self.resultsByDiskID[diskID]?.seqWriteMBps = finalSeqWriteMBps
                    self.phase = .sequentialRead
                    self.progress = 0.42
                }

                // 2. Sequential Read (1 MB chunks, F_NOCACHE)
                let rfd = Darwin.open(filePath, O_RDONLY)
                guard rfd >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                        NSLocalizedDescriptionKey: "无法打开测试文件进行读取：\(String(cString: strerror(errno)))"
                    ])
                }
                _ = fcntl(rfd, F_NOCACHE, 1)

                var readBuffer = [UInt8](repeating: 0, count: seqChunkSize)
                let seqReadStart = CFAbsoluteTimeGetCurrent()
                var bytesReadTotal: Int64 = 0

                for i in 0..<seqIterations {
                    if Task.isCancelled {
                        Darwin.close(rfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                        }
                        return
                    }

                    let bytesRead = readBuffer.withUnsafeMutableBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return -1 }
                        var offset = 0
                        while offset < seqChunkSize {
                            let n = Darwin.read(rfd, base.advanced(by: offset), seqChunkSize - offset)
                            if n <= 0 { return offset == 0 ? -1 : offset }
                            offset += n
                        }
                        return offset
                    }

                    if bytesRead <= 0 { break }
                    bytesReadTotal += Int64(bytesRead)

                    if i % max(1, seqIterations / 20) == 0 || i == seqIterations - 1 {
                        let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - seqReadStart)
                        let currentMBps = (Double(bytesReadTotal) / 1_000_000.0) / elapsed
                        let frac = 0.42 + 0.30 * (Double(i + 1) / Double(seqIterations))
                        await MainActor.run {
                            self.progress = frac
                            self.resultsByDiskID[diskID]?.seqReadMBps = currentMBps
                        }
                    }
                }

                let seqReadElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - seqReadStart)
                Darwin.close(rfd)

                let finalSeqReadMBps = (Double(bytesReadTotal) / 1_000_000.0) / seqReadElapsed
                await MainActor.run {
                    self.resultsByDiskID[diskID]?.seqReadMBps = finalSeqReadMBps
                    self.phase = .randomRead4K
                    self.progress = 0.74
                }

                // 3. Random 4K Read (aligned 4096B offsets, time-bounded ~1.5s or 2000 ops)
                let block4K = 4096
                let total4KBlocks = max(1, Int(totalBytes / Int64(block4K)))
                let maxRandomOps = 2400
                let maxRandomDuration = 1.6

                let rwfd = Darwin.open(filePath, O_RDWR)
                guard rwfd >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                        NSLocalizedDescriptionKey: "无法打开测试文件进行随机 4K 测速：\(String(cString: strerror(errno)))"
                    ])
                }
                _ = fcntl(rwfd, F_NOCACHE, 1)

                var buf4K = [UInt8](repeating: 0, count: block4K)
                var rng: UInt64 = 0xD1B54A32D192ED03
                let rndReadStart = CFAbsoluteTimeGetCurrent()
                var rndReadOps = 0

                while rndReadOps < maxRandomOps {
                    if Task.isCancelled {
                        Darwin.close(rwfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                        }
                        return
                    }

                    rng = rng &* 6364136223846793005 &+ 1442695040888963407
                    let blockIdx = Int(rng % UInt64(total4KBlocks))
                    let offset = off_t(blockIdx) * off_t(block4K)

                    let n = buf4K.withUnsafeMutableBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return -1 }
                        return Darwin.pread(rwfd, base, block4K, offset)
                    }
                    if n != block4K { break }
                    rndReadOps += 1

                    if rndReadOps % 120 == 0 {
                        let elapsed = CFAbsoluteTimeGetCurrent() - rndReadStart
                        let iops = Double(rndReadOps) / max(0.001, elapsed)
                        let mbps = (Double(rndReadOps * block4K) / 1_000_000.0) / max(0.001, elapsed)
                        let frac = 0.74 + 0.12 * min(1.0, max(Double(rndReadOps) / Double(maxRandomOps), elapsed / maxRandomDuration))
                        await MainActor.run {
                            self.progress = frac
                            self.resultsByDiskID[diskID]?.rnd4KReadMBps = mbps
                            self.resultsByDiskID[diskID]?.rnd4KReadIOPS = iops
                        }
                        if elapsed >= maxRandomDuration { break }
                    }
                }

                let rndReadElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - rndReadStart)
                let finalRndReadIOPS = Double(rndReadOps) / rndReadElapsed
                let finalRndReadMBps = (Double(rndReadOps * block4K) / 1_000_000.0) / rndReadElapsed

                await MainActor.run {
                    self.resultsByDiskID[diskID]?.rnd4KReadMBps = finalRndReadMBps
                    self.resultsByDiskID[diskID]?.rnd4KReadIOPS = finalRndReadIOPS
                    self.phase = .randomWrite4K
                    self.progress = 0.87
                }

                // 4. Random 4K Write (aligned 4096B offsets, time-bounded ~1.5s or 2000 ops)
                for i in 0..<block4K {
                    buf4K[i] = writeBuffer[i]
                }

                let rndWriteStart = CFAbsoluteTimeGetCurrent()
                var rndWriteOps = 0

                while rndWriteOps < maxRandomOps {
                    if Task.isCancelled {
                        Darwin.close(rwfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                        }
                        return
                    }

                    rng = rng &* 6364136223846793005 &+ 1442695040888963407
                    let blockIdx = Int(rng % UInt64(total4KBlocks))
                    let offset = off_t(blockIdx) * off_t(block4K)

                    let n = buf4K.withUnsafeBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return -1 }
                        return Darwin.pwrite(rwfd, base, block4K, offset)
                    }
                    if n != block4K { break }
                    rndWriteOps += 1

                    if rndWriteOps % 120 == 0 {
                        let elapsed = CFAbsoluteTimeGetCurrent() - rndWriteStart
                        let iops = Double(rndWriteOps) / max(0.001, elapsed)
                        let mbps = (Double(rndWriteOps * block4K) / 1_000_000.0) / max(0.001, elapsed)
                        let frac = 0.87 + 0.11 * min(1.0, max(Double(rndWriteOps) / Double(maxRandomOps), elapsed / maxRandomDuration))
                        await MainActor.run {
                            self.progress = frac
                            self.resultsByDiskID[diskID]?.rnd4KWriteMBps = mbps
                            self.resultsByDiskID[diskID]?.rnd4KWriteIOPS = iops
                        }
                        if elapsed >= maxRandomDuration { break }
                    }
                }

                _ = Darwin.fsync(rwfd)
                let rndWriteElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - rndWriteStart)
                Darwin.close(rwfd)

                let finalRndWriteIOPS = Double(rndWriteOps) / rndWriteElapsed
                let finalRndWriteMBps = (Double(rndWriteOps * block4K) / 1_000_000.0) / rndWriteElapsed

                await MainActor.run {
                    self.phase = .cleaningUp
                    self.progress = 0.99
                }

                // Remove temp file explicitly before reporting completion
                try? FileManager.default.removeItem(at: fileURL)

                let completedAt = Date()
                await MainActor.run {
                    self.resultsByDiskID[diskID] = DiskBenchmarkResult(
                        seqReadMBps: finalSeqReadMBps,
                        seqWriteMBps: finalSeqWriteMBps,
                        rnd4KReadMBps: finalRndReadMBps,
                        rnd4KReadIOPS: finalRndReadIOPS,
                        rnd4KWriteMBps: finalRndWriteMBps,
                        rnd4KWriteIOPS: finalRndWriteIOPS,
                        testedSize: testSize,
                        targetVolumeName: volumeName,
                        testedAt: completedAt
                    )
                    self.progress = 1.0
                    self.phase = .completed
                }
            } catch {
                await MainActor.run {
                    self.phase = .failed(error.localizedDescription)
                    self.progress = 0
                }
            }
        }
    }

    func cancelBenchmark() {
        currentTask?.cancel()
        currentTask = nil
        if phase.isRunning {
            phase = .cancelled
            progress = 0
        }
    }
}
