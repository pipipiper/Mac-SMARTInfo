import Foundation
import Darwin

enum BenchmarkSize: Int, CaseIterable, Identifiable {
    case gb1 = 1024
    case gb2 = 2048
    case gb4 = 4096
    case gb8 = 8192

    var id: Int { rawValue }

    var label: String {
        "\(rawValue / 1024) GB"
    }

    var byteCount: Int64 {
        Int64(rawValue) * 1024 * 1024
    }
}

enum BenchmarkDuration: Int, CaseIterable, Identifiable {
    case sec5 = 5
    case sec10 = 10
    case sec20 = 20

    var id: Int { rawValue }

    var label: String {
        "\(rawValue) 秒/项"
    }

    var shortLabel: String {
        "\(rawValue)s"
    }

    var seconds: Double {
        Double(rawValue)
    }
}

enum BenchmarkPhase: Equatable {
    case idle
    case preparing
    case sequentialWrite
    case sequentialRead
    case randomRead4K
    case randomWrite4K
    case cleaningUp
    case completed
    case cancelled
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "就绪"
        case .preparing: return "正在生成高熵随机数据池..."
        case .sequentialWrite: return "正在持续测试顺序写入 (SEQ 1M)..."
        case .sequentialRead: return "正在持续测试顺序读取 (SEQ 1M)..."
        case .randomRead4K: return "正在持续测试随机 4K 读取 (RND 4K)..."
        case .randomWrite4K: return "正在持续测试随机 4K 写入 (RND 4K)..."
        case .cleaningUp: return "正在清理临时测试文件..."
        case .completed: return "稳态测速完成（F_NOCACHE 无缓存直读直写，已自动清理临时文件）"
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
    var seqReadBytes: Int64 = 0
    var seqReadSamples: [Double] = []

    var seqWriteMBps: Double?
    var seqWriteBytes: Int64 = 0
    var seqWriteSamples: [Double] = []

    var rnd4KReadMBps: Double?
    var rnd4KReadIOPS: Double?
    var rnd4KReadSamples: [Double] = []

    var rnd4KWriteMBps: Double?
    var rnd4KWriteIOPS: Double?
    var rnd4KWriteSamples: [Double] = []

    var testedSize: BenchmarkSize
    var durationPerTest: BenchmarkDuration
    var targetVolumeName: String
    var testedAt: Date
}

@MainActor
final class DiskBenchmarkManager: ObservableObject {
    @Published var resultsByDiskID: [String: DiskBenchmarkResult] = [:]
    @Published var activeDiskID: String?
    @Published var phase: BenchmarkPhase = .idle
    @Published var progress: Double = 0
    @Published var liveDetailText: String = ""
    @Published var selectedSize: BenchmarkSize = .gb2
    @Published var selectedDuration: BenchmarkDuration = .sec5

    private var currentTask: Task<Void, Never>?

    func isRunning(for diskID: String) -> Bool {
        activeDiskID == diskID && phase.isRunning
    }

    func resolveWritableDirectory(for disk: DiskDevice, volume: MountedVolumeInfo?) -> (url: URL, volumeName: String, availableBytes: Int64)? {
        if let volume {
            if volume.mountPoint == "/" {
                let tempURL = FileManager.default.temporaryDirectory
                return (tempURL, volume.name, volume.availableBytes)
            }
            return (URL(fileURLWithPath: volume.mountPoint), volume.name, volume.availableBytes)
        }

        if disk.isInternal {
            let tempURL = FileManager.default.temporaryDirectory
            let vals = try? tempURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeNameKey])
            let avail = max(vals?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(vals?.volumeAvailableCapacity ?? 0))
            return (tempURL, vals?.volumeName ?? "Macintosh HD", avail)
        }

        return nil
    }

    func preflightError(for disk: DiskDevice, volume: MountedVolumeInfo?, size: BenchmarkSize) -> String? {
        guard let target = resolveWritableDirectory(for: disk, volume: volume) else {
            return "该硬盘暂无已挂载的可写卷，无法执行测速。"
        }

        // Require at least testSize + 256 MB safety margin
        let requiredBytes = size.byteCount + 256 * 1024 * 1024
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

    func startBenchmark(for disk: DiskDevice, volume: MountedVolumeInfo?) {
        cancelBenchmark()

        let testSize = selectedSize
        let duration = selectedDuration
        if let err = preflightError(for: disk, volume: volume, size: testSize) {
            activeDiskID = disk.id
            phase = .failed(err)
            progress = 0
            liveDetailText = ""
            return
        }

        guard let target = resolveWritableDirectory(for: disk, volume: volume) else { return }

        activeDiskID = disk.id
        phase = .preparing
        progress = 0.01
        liveDetailText = "准备 16 MB 高熵随机数据池..."

        resultsByDiskID[disk.id] = DiskBenchmarkResult(
            testedSize: testSize,
            durationPerTest: duration,
            targetVolumeName: target.volumeName,
            testedAt: Date()
        )

        let diskID = disk.id
        let directoryURL = target.url
        let volumeName = target.volumeName
        let targetDuration = duration.seconds

        currentTask = Task.detached(priority: .userInitiated) {
            let fileURL = directoryURL.appendingPathComponent(".smartinfo_bench_\(UUID().uuidString).tmp")
            let filePath = fileURL.path

            defer {
                try? FileManager.default.removeItem(at: fileURL)
            }

            let fileSizeBytes = testSize.byteCount
            let seqChunkSize = 1024 * 1024 // 1 MB
            let poolBlocks = 16 // 16 distinct 1 MB incompressible buffers

            // Build 16 MB incompressible pseudo-random pool (prevents SSD controller compression / dedup)
            var writePool: [[UInt8]] = []
            writePool.reserveCapacity(poolBlocks)
            var seedState: UInt64 = 0x9E3779B97F4A7C15 ^ UInt64(bitPattern: Int64(Date().timeIntervalSince1970 * 1000))
            for _ in 0..<poolBlocks {
                var buf = [UInt8](repeating: 0, count: seqChunkSize)
                buf.withUnsafeMutableBytes { rawBuf in
                    let ptr = rawBuf.bindMemory(to: UInt64.self)
                    for i in 0..<ptr.count {
                        seedState ^= seedState >> 12
                        seedState ^= seedState << 25
                        seedState ^= seedState >> 27
                        ptr[i] = seedState &* 2685821657736338717
                    }
                }
                writePool.append(buf)
            }

            let sampleInterval = 0.25

            do {
                // =========================================================================
                // 1. Sustained Sequential Write (SEQ 1M, F_NOCACHE + F_FULLFSYNC)
                //    Must write at least full fileSizeBytes AND run for at least targetDuration.
                // =========================================================================
                await MainActor.run {
                    self.phase = .sequentialWrite
                    self.progress = 0.02
                    self.liveDetailText = "0.0s / \(Int(targetDuration))s"
                }

                let wfd = Darwin.open(filePath, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
                guard wfd >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                        NSLocalizedDescriptionKey: "无法创建测试文件：\(String(cString: strerror(errno)))"
                    ])
                }
                _ = fcntl(wfd, F_NOCACHE, 1)

                let seqWriteStart = CFAbsoluteTimeGetCurrent()
                var lastSampleTime = seqWriteStart
                var windowBytes: Int64 = 0
                var totalWrittenBytes: Int64 = 0
                var currentFileOffset: Int64 = 0
                var writeSamples: [Double] = []
                var chunkIndex = 0

                while true {
                    if Task.isCancelled {
                        Darwin.close(wfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                            self.liveDetailText = ""
                        }
                        return
                    }

                    // Wrap back to start if we filled the test file before targetDuration elapsed
                    if currentFileOffset >= fileSizeBytes {
                        _ = Darwin.lseek(wfd, 0, SEEK_SET)
                        currentFileOffset = 0
                    }

                    let poolIdx = chunkIndex % poolBlocks
                    let written = writePool[poolIdx].withUnsafeBytes { ptr -> Int in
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

                    chunkIndex += 1
                    totalWrittenBytes += Int64(written)
                    currentFileOffset += Int64(written)
                    windowBytes += Int64(written)

                    let now = CFAbsoluteTimeGetCurrent()
                    let elapsed = now - seqWriteStart
                    if now - lastSampleTime >= sampleInterval {
                        let instMBps = (Double(windowBytes) / 1_000_000.0) / max(0.001, now - lastSampleTime)
                        let avgMBps = (Double(totalWrittenBytes) / 1_000_000.0) / max(0.001, elapsed)
                        writeSamples.append(instMBps)
                        lastSampleTime = now
                        windowBytes = 0

                        let timeFrac = min(1.0, elapsed / targetDuration)
                        let sizeFrac = min(1.0, Double(totalWrittenBytes) / Double(fileSizeBytes))
                        let stageFrac = min(timeFrac, sizeFrac)
                        let detail = String(format: "%.1fs / %.0fs · 瞬时 %.0f MB/s · 已写 %@", elapsed, targetDuration, instMBps, DiskFormatters.formatDataVolume(Double(totalWrittenBytes)))
                        let samplesCopy = writeSamples
                        let writtenCopy = totalWrittenBytes

                        await MainActor.run {
                            self.progress = 0.02 + 0.28 * stageFrac
                            self.liveDetailText = detail
                            self.resultsByDiskID[diskID]?.seqWriteMBps = avgMBps
                            self.resultsByDiskID[diskID]?.seqWriteBytes = writtenCopy
                            self.resultsByDiskID[diskID]?.seqWriteSamples = samplesCopy
                        }
                    }

                    if totalWrittenBytes >= fileSizeBytes && elapsed >= targetDuration {
                        break
                    }
                }

                // Force physical media flush before stopping timer
                if fcntl(wfd, F_FULLFSYNC) != 0 {
                    _ = Darwin.fsync(wfd)
                }
                let seqWriteElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - seqWriteStart)
                Darwin.close(wfd)

                let finalSeqWriteMBps = (Double(totalWrittenBytes) / 1_000_000.0) / seqWriteElapsed
                if writeSamples.isEmpty { writeSamples.append(finalSeqWriteMBps) }
                let finalWriteSamples = writeSamples
                let finalWriteBytes = totalWrittenBytes

                await MainActor.run {
                    self.resultsByDiskID[diskID]?.seqWriteMBps = finalSeqWriteMBps
                    self.resultsByDiskID[diskID]?.seqWriteBytes = finalWriteBytes
                    self.resultsByDiskID[diskID]?.seqWriteSamples = finalWriteSamples
                    self.phase = .sequentialRead
                    self.progress = 0.30
                    self.liveDetailText = "0.0s / \(Int(targetDuration))s"
                }

                // =========================================================================
                // 2. Sustained Sequential Read (SEQ 1M, F_NOCACHE)
                //    Must read at least full fileSizeBytes AND run for at least targetDuration.
                // =========================================================================
                let rfd = Darwin.open(filePath, O_RDONLY)
                guard rfd >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                        NSLocalizedDescriptionKey: "无法打开测试文件进行读取：\(String(cString: strerror(errno)))"
                    ])
                }
                _ = fcntl(rfd, F_NOCACHE, 1)

                var readBuffer = [UInt8](repeating: 0, count: seqChunkSize)
                let seqReadStart = CFAbsoluteTimeGetCurrent()
                lastSampleTime = seqReadStart
                windowBytes = 0
                var totalReadBytes: Int64 = 0
                var readSamples: [Double] = []

                while true {
                    if Task.isCancelled {
                        Darwin.close(rfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                            self.liveDetailText = ""
                        }
                        return
                    }

                    let bytesRead = readBuffer.withUnsafeMutableBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return -1 }
                        var offset = 0
                        while offset < seqChunkSize {
                            let n = Darwin.read(rfd, base.advanced(by: offset), seqChunkSize - offset)
                            if n == 0 { return offset } // EOF
                            if n < 0 { return -1 }
                            offset += n
                        }
                        return offset
                    }

                    if bytesRead < 0 {
                        let errCode = errno
                        Darwin.close(rfd)
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode), userInfo: [
                            NSLocalizedDescriptionKey: "顺序读取失败：\(String(cString: strerror(errCode)))"
                        ])
                    }

                    if bytesRead == 0 {
                        _ = Darwin.lseek(rfd, 0, SEEK_SET)
                        continue
                    }

                    totalReadBytes += Int64(bytesRead)
                    windowBytes += Int64(bytesRead)

                    let now = CFAbsoluteTimeGetCurrent()
                    let elapsed = now - seqReadStart
                    if now - lastSampleTime >= sampleInterval {
                        let instMBps = (Double(windowBytes) / 1_000_000.0) / max(0.001, now - lastSampleTime)
                        let avgMBps = (Double(totalReadBytes) / 1_000_000.0) / max(0.001, elapsed)
                        readSamples.append(instMBps)
                        lastSampleTime = now
                        windowBytes = 0

                        let timeFrac = min(1.0, elapsed / targetDuration)
                        let sizeFrac = min(1.0, Double(totalReadBytes) / Double(fileSizeBytes))
                        let stageFrac = min(timeFrac, sizeFrac)
                        let detail = String(format: "%.1fs / %.0fs · 瞬时 %.0f MB/s · 已读 %@", elapsed, targetDuration, instMBps, DiskFormatters.formatDataVolume(Double(totalReadBytes)))
                        let samplesCopy = readSamples
                        let readBytesCopy = totalReadBytes

                        await MainActor.run {
                            self.progress = 0.30 + 0.28 * stageFrac
                            self.liveDetailText = detail
                            self.resultsByDiskID[diskID]?.seqReadMBps = avgMBps
                            self.resultsByDiskID[diskID]?.seqReadBytes = readBytesCopy
                            self.resultsByDiskID[diskID]?.seqReadSamples = samplesCopy
                        }
                    }

                    if totalReadBytes >= fileSizeBytes && elapsed >= targetDuration {
                        break
                    }
                }

                let seqReadElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - seqReadStart)
                Darwin.close(rfd)

                let finalSeqReadMBps = (Double(totalReadBytes) / 1_000_000.0) / seqReadElapsed
                if readSamples.isEmpty { readSamples.append(finalSeqReadMBps) }
                let finalReadSamples = readSamples
                let finalReadBytes = totalReadBytes

                await MainActor.run {
                    self.resultsByDiskID[diskID]?.seqReadMBps = finalSeqReadMBps
                    self.resultsByDiskID[diskID]?.seqReadBytes = finalReadBytes
                    self.resultsByDiskID[diskID]?.seqReadSamples = finalReadSamples
                    self.phase = .randomRead4K
                    self.progress = 0.58
                    self.liveDetailText = "0.0s / \(Int(targetDuration))s"
                }

                // =========================================================================
                // 3. Sustained Random 4K Read (RND 4K Q1T1, F_NOCACHE, full targetDuration)
                // =========================================================================
                let block4K = 4096
                let total4KBlocks = max(1, Int(fileSizeBytes / Int64(block4K)))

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
                lastSampleTime = rndReadStart
                var windowOps = 0
                var totalRndReadOps = 0
                var rndReadSamples: [Double] = []

                while true {
                    if Task.isCancelled {
                        Darwin.close(rwfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                            self.liveDetailText = ""
                        }
                        return
                    }

                    // Run 64 ops per clock check to keep syscall overhead minimal
                    for _ in 0..<64 {
                        rng = rng &* 6364136223846793005 &+ 1442695040888963407
                        let blockIdx = Int(rng % UInt64(total4KBlocks))
                        let offset = off_t(blockIdx) * off_t(block4K)

                        let n = buf4K.withUnsafeMutableBytes { ptr -> Int in
                            guard let base = ptr.baseAddress else { return -1 }
                            return Darwin.pread(rwfd, base, block4K, offset)
                        }
                        if n != block4K { break }
                        totalRndReadOps += 1
                        windowOps += 1
                    }

                    let now = CFAbsoluteTimeGetCurrent()
                    let elapsed = now - rndReadStart
                    if now - lastSampleTime >= sampleInterval {
                        let winSec = max(0.001, now - lastSampleTime)
                        let instMBps = (Double(windowOps * block4K) / 1_000_000.0) / winSec
                        let avgIOPS = Double(totalRndReadOps) / max(0.001, elapsed)
                        let avgMBps = (Double(totalRndReadOps * block4K) / 1_000_000.0) / max(0.001, elapsed)
                        rndReadSamples.append(instMBps)
                        lastSampleTime = now
                        windowOps = 0

                        let stageFrac = min(1.0, elapsed / targetDuration)
                        let detail = String(format: "%.1fs / %.0fs · %.1f MB/s · %.0f IOPS", elapsed, targetDuration, instMBps, avgIOPS)
                        let samplesCopy = rndReadSamples

                        await MainActor.run {
                            self.progress = 0.58 + 0.20 * stageFrac
                            self.liveDetailText = detail
                            self.resultsByDiskID[diskID]?.rnd4KReadMBps = avgMBps
                            self.resultsByDiskID[diskID]?.rnd4KReadIOPS = avgIOPS
                            self.resultsByDiskID[diskID]?.rnd4KReadSamples = samplesCopy
                        }
                    }

                    if elapsed >= targetDuration {
                        break
                    }
                }

                let rndReadElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - rndReadStart)
                let finalRndReadIOPS = Double(totalRndReadOps) / rndReadElapsed
                let finalRndReadMBps = (Double(totalRndReadOps * block4K) / 1_000_000.0) / rndReadElapsed
                if rndReadSamples.isEmpty { rndReadSamples.append(finalRndReadMBps) }
                let finalRndReadSamples = rndReadSamples

                await MainActor.run {
                    self.resultsByDiskID[diskID]?.rnd4KReadMBps = finalRndReadMBps
                    self.resultsByDiskID[diskID]?.rnd4KReadIOPS = finalRndReadIOPS
                    self.resultsByDiskID[diskID]?.rnd4KReadSamples = finalRndReadSamples
                    self.phase = .randomWrite4K
                    self.progress = 0.78
                    self.liveDetailText = "0.0s / \(Int(targetDuration))s"
                }

                // =========================================================================
                // 4. Sustained Random 4K Write (RND 4K Q1T1, F_NOCACHE + fsync, full targetDuration)
                // =========================================================================
                for i in 0..<block4K {
                    buf4K[i] = writePool[0][i]
                }

                let rndWriteStart = CFAbsoluteTimeGetCurrent()
                lastSampleTime = rndWriteStart
                windowOps = 0
                var totalRndWriteOps = 0
                var rndWriteSamples: [Double] = []

                while true {
                    if Task.isCancelled {
                        Darwin.close(rwfd)
                        await MainActor.run {
                            self.phase = .cancelled
                            self.progress = 0
                            self.liveDetailText = ""
                        }
                        return
                    }

                    for _ in 0..<64 {
                        rng = rng &* 6364136223846793005 &+ 1442695040888963407
                        let blockIdx = Int(rng % UInt64(total4KBlocks))
                        let offset = off_t(blockIdx) * off_t(block4K)
                        buf4K[0] = UInt8(truncatingIfNeeded: rng)

                        let n = buf4K.withUnsafeBytes { ptr -> Int in
                            guard let base = ptr.baseAddress else { return -1 }
                            return Darwin.pwrite(rwfd, base, block4K, offset)
                        }
                        if n != block4K { break }
                        totalRndWriteOps += 1
                        windowOps += 1
                    }

                    let now = CFAbsoluteTimeGetCurrent()
                    let elapsed = now - rndWriteStart
                    if now - lastSampleTime >= sampleInterval {
                        let winSec = max(0.001, now - lastSampleTime)
                        let instMBps = (Double(windowOps * block4K) / 1_000_000.0) / winSec
                        let avgIOPS = Double(totalRndWriteOps) / max(0.001, elapsed)
                        let avgMBps = (Double(totalRndWriteOps * block4K) / 1_000_000.0) / max(0.001, elapsed)
                        rndWriteSamples.append(instMBps)
                        lastSampleTime = now
                        windowOps = 0

                        let stageFrac = min(1.0, elapsed / targetDuration)
                        let detail = String(format: "%.1fs / %.0fs · %.1f MB/s · %.0f IOPS", elapsed, targetDuration, instMBps, avgIOPS)
                        let samplesCopy = rndWriteSamples

                        await MainActor.run {
                            self.progress = 0.78 + 0.20 * stageFrac
                            self.liveDetailText = detail
                            self.resultsByDiskID[diskID]?.rnd4KWriteMBps = avgMBps
                            self.resultsByDiskID[diskID]?.rnd4KWriteIOPS = avgIOPS
                            self.resultsByDiskID[diskID]?.rnd4KWriteSamples = samplesCopy
                        }
                    }

                    if elapsed >= targetDuration {
                        break
                    }
                }

                if fcntl(rwfd, F_FULLFSYNC) != 0 {
                    _ = Darwin.fsync(rwfd)
                }
                let rndWriteElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - rndWriteStart)
                Darwin.close(rwfd)

                let finalRndWriteIOPS = Double(totalRndWriteOps) / rndWriteElapsed
                let finalRndWriteMBps = (Double(totalRndWriteOps * block4K) / 1_000_000.0) / rndWriteElapsed
                if rndWriteSamples.isEmpty { rndWriteSamples.append(finalRndWriteMBps) }
                let finalRndWriteSamples = rndWriteSamples

                await MainActor.run {
                    self.phase = .cleaningUp
                    self.progress = 0.99
                    self.liveDetailText = "删除临时文件..."
                }

                try? FileManager.default.removeItem(at: fileURL)

                let completedAt = Date()
                await MainActor.run {
                    self.resultsByDiskID[diskID] = DiskBenchmarkResult(
                        seqReadMBps: finalSeqReadMBps,
                        seqReadBytes: finalReadBytes,
                        seqReadSamples: finalReadSamples,
                        seqWriteMBps: finalSeqWriteMBps,
                        seqWriteBytes: finalWriteBytes,
                        seqWriteSamples: finalWriteSamples,
                        rnd4KReadMBps: finalRndReadMBps,
                        rnd4KReadIOPS: finalRndReadIOPS,
                        rnd4KReadSamples: finalRndReadSamples,
                        rnd4KWriteMBps: finalRndWriteMBps,
                        rnd4KWriteIOPS: finalRndWriteIOPS,
                        rnd4KWriteSamples: finalRndWriteSamples,
                        testedSize: testSize,
                        durationPerTest: duration,
                        targetVolumeName: volumeName,
                        testedAt: completedAt
                    )
                    self.progress = 1.0
                    self.liveDetailText = ""
                    self.phase = .completed
                }
            } catch {
                await MainActor.run {
                    self.phase = .failed(error.localizedDescription)
                    self.progress = 0
                    self.liveDetailText = ""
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
            liveDetailText = ""
        }
    }
}
