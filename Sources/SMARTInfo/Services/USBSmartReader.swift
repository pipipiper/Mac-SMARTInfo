import Foundation
import CNVMeSMART

enum USBSmartError: LocalizedError {
    case invalidDiskName
    case executableNotFound
    case userCancelled
    case helperFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidDiskName:
            return "无效的磁盘设备名"
        case .executableNotFound:
            return "未找到应用主程序路径"
        case .userCancelled:
            return "已取消管理员授权"
        case .helperFailed(let msg):
            return msg
        }
    }
}

struct USBSmartPayload: Codable, Hashable {
    struct NVMePayload: Codable, Hashable {
        let criticalWarning: UInt8
        let temperatureKelvin: UInt16
        let availableSpare: UInt8
        let availableSpareThreshold: UInt8
        let percentageUsed: UInt8
        let dataUnitsReadLo: UInt64
        let dataUnitsReadHi: UInt64
        let dataUnitsWrittenLo: UInt64
        let dataUnitsWrittenHi: UInt64
        let hostReadCommandsLo: UInt64
        let hostWriteCommandsLo: UInt64
        let controllerBusyTimeLo: UInt64
        let powerCyclesLo: UInt64
        let powerOnHoursLo: UInt64
        let unsafeShutdownsLo: UInt64
        let mediaErrorsLo: UInt64
        let errorInfoLogEntriesLo: UInt64
        let warningTempTime: UInt32
        let criticalTempTime: UInt32
        let tempSensorsKelvin: [UInt16]
    }

    struct ATAPayloadEntry: Codable, Hashable {
        let id: UInt8
        let flags: UInt16
        let currentValue: UInt8
        let worstValue: UInt8
        let threshold: UInt8
        let rawU48: UInt64
    }

    let success: Bool
    let errorMessage: String?
    let bridgeProtocol: String?
    let usbVendorID: UInt16
    let usbProductID: UInt16
    let usbLocationID: UInt32
    let model: String?
    let serialNumber: String?
    let firmwareRevision: String?
    let isNVMe: Bool
    let nvme: NVMePayload?
    let isATA: Bool
    let ataSmartPassed: Bool?
    let ataAttributes: [ATAPayloadEntry]?
    let capturedAt: Date
}

enum USBSmartReader {
    struct ActiveTimeMachineBackup {
        let mountPoint: String
        let phase: String?
        let percent: Double?

        func warningMessage(volumeName: String?) -> String {
            let volLabel = volumeName.map { "卷「\($0)」" } ?? "路径「\(mountPoint)」"
            var detailParts: [String] = []
            if let phase, !phase.isEmpty {
                detailParts.append(phase)
            }
            if let percent, percent >= 0, percent <= 1.0 {
                detailParts.append(String(format: "%.0f%%", percent * 100.0))
            }
            let detail = detailParts.isEmpty ? "" : "（\(detailParts.joined(separator: " · "))）"
            return "\(volLabel)正在进行时间机器备份\(detail)，为保护备份数据完整性，已禁止卸载并中止 USB 直通读取。请等待备份完成后再试。"
        }
    }

    static func queryActiveTimeMachineBackup() -> ActiveTimeMachineBackup? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = ["status"]

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8),
              let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else {
            return nil
        }

        let plistText = String(text[start...end])
        guard let plistData = plistText.data(using: .utf8),
              let dict = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] else {
            return nil
        }

        let runningVal = dict["Running"]
        let isRunning: Bool
        if let s = runningVal as? String {
            isRunning = (s == "1" || s.lowercased() == "true")
        } else if let n = runningVal as? NSNumber {
            isRunning = n.intValue != 0
        } else {
            isRunning = false
        }
        guard isRunning else { return nil }

        guard let mountPoint = dict["DestinationMountPoint"] as? String, !mountPoint.isEmpty else {
            return nil
        }

        let phase = dict["BackupPhase"] as? String
        var percent: Double? = nil
        if let progress = dict["Progress"] as? [String: Any] {
            if let pStr = progress["Percent"] as? String, let pVal = Double(pStr) {
                percent = pVal
            } else if let pNum = progress["Percent"] as? NSNumber {
                percent = pNum.doubleValue
            }
        }
        return ActiveTimeMachineBackup(mountPoint: mountPoint, phase: phase, percent: percent)
    }

    static func activeTimeMachineWarning(for disk: DiskDevice) -> String? {
        guard let backup = queryActiveTimeMachineBackup() else { return nil }
        let normalizedTarget = URL(fileURLWithPath: backup.mountPoint).standardizedFileURL.path
        for vol in disk.mountedVolumes {
            let normalizedVol = URL(fileURLWithPath: vol.mountPoint).standardizedFileURL.path
            if normalizedTarget == normalizedVol || normalizedTarget.hasPrefix(normalizedVol + "/") {
                return backup.warningMessage(volumeName: vol.name)
            }
        }
        return nil
    }

    private struct CaptureReadySignal: Decodable {
        let ready: Bool
        let vid: UInt16?
        let pid: UInt16?
        let locationID: UInt32?
        let error: String?
    }

    /// Privileged helper entry point for `--usb-capture <bsdName> --location-id <hex> --sync-dir <path>`.
    /// Only performs unmount + USB device capture + wait + unconditional kernel-driver reattach,
    /// leaving IOUSBHostInterface access to the caller's GUI user session (auid=501) so macOS TCC works cleanly.
    static func runCaptureHelperCLI(arguments: [String]) -> Never {
        var bsdName = ""
        var hintLoc: UInt32 = 0
        var syncDir = ""

        if let idx = arguments.firstIndex(of: "--usb-capture"), idx + 1 < arguments.count {
            bsdName = arguments[idx + 1]
        }
        if let locIdx = arguments.firstIndex(of: "--location-id"), locIdx + 1 < arguments.count {
            let raw = arguments[locIdx + 1]
            let cleaned = raw.hasPrefix("0x") || raw.hasPrefix("0X") ? String(raw.dropFirst(2)) : raw
            hintLoc = UInt32(cleaned, radix: 16) ?? UInt32(raw) ?? 0
        }
        if let syncIdx = arguments.firstIndex(of: "--sync-dir"), syncIdx + 1 < arguments.count {
            syncDir = arguments[syncIdx + 1]
        }

        let validDisk = bsdName.range(of: "^disk[0-9]+$", options: .regularExpression) != nil
        let validSync = syncDir.hasPrefix("/tmp/smartinfo-usb-") && !syncDir.contains("..")
        guard validDisk, validSync else {
            fputs("无效的捕获参数\n", stderr)
            exit(2)
        }

        let readyPath = (syncDir as NSString).appendingPathComponent("ready.json")
        let donePath = (syncDir as NSString).appendingPathComponent("done.flag")

        // Second line of defense: refuse to unmount if Time Machine is actively backing up to this disk
        if let backup = queryActiveTimeMachineBackup() {
            let volsByDisk = DiskMonitorService.collectMountedVolumes()
            let normalizedTarget = URL(fileURLWithPath: backup.mountPoint).standardizedFileURL.path
            if let diskVols = volsByDisk[bsdName],
               let matched = diskVols.first(where: {
                   let vp = URL(fileURLWithPath: $0.mountPoint).standardizedFileURL.path
                   return normalizedTarget == vp || normalizedTarget.hasPrefix(vp + "/")
               }) {
                let msg = backup.warningMessage(volumeName: matched.name)
                let obj: [String: Any] = ["ready": false, "error": msg]
                if let data = try? JSONSerialization.data(withJSONObject: obj) {
                    try? data.write(to: URL(fileURLWithPath: readyPath), options: .atomic)
                    chmod(readyPath, 0o644)
                }
                exit(0)
            }
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = bsdName.withCString { cBsd in
            readyPath.withCString { cReady in
                donePath.withCString { cDone in
                    usb_capture_and_hold_for_disk(cBsd, hintLoc, cReady, cDone, 30, &errBuf, errBuf.count)
                }
            }
        }
        if rc != 0 {
            let msg = String(cString: errBuf)
            if !msg.isEmpty {
                fputs("\(msg)\n", stderr)
            }
        }
        exit(0)
    }

    /// Entry point for `--usb-smart <bsdName> [--location-id 0x...]` running with root privileges (terminal sudo CLI).
    static func runHeadlessCLI(arguments: [String]) -> Never {
        var bsdName = ""
        var hintLoc: UInt32 = 0

        if let idx = arguments.firstIndex(of: "--usb-smart"), idx + 1 < arguments.count {
            bsdName = arguments[idx + 1]
        }
        if let locIdx = arguments.firstIndex(of: "--location-id"), locIdx + 1 < arguments.count {
            let raw = arguments[locIdx + 1]
            let cleaned = raw.hasPrefix("0x") || raw.hasPrefix("0X") ? String(raw.dropFirst(2)) : raw
            hintLoc = UInt32(cleaned, radix: 16) ?? UInt32(raw) ?? 0
        }

        // Second line of defense: refuse to unmount if Time Machine is actively backing up to this disk
        if let backup = queryActiveTimeMachineBackup() {
            let volsByDisk = DiskMonitorService.collectMountedVolumes()
            let normalizedTarget = URL(fileURLWithPath: backup.mountPoint).standardizedFileURL.path
            if let diskVols = volsByDisk[bsdName],
               let matched = diskVols.first(where: {
                   let vp = URL(fileURLWithPath: $0.mountPoint).standardizedFileURL.path
                   return normalizedTarget == vp || normalizedTarget.hasPrefix(vp + "/")
               }) {
                let blocked = USBSmartPayload(
                    success: false,
                    errorMessage: backup.warningMessage(volumeName: matched.name),
                    bridgeProtocol: nil,
                    usbVendorID: 0,
                    usbProductID: 0,
                    usbLocationID: hintLoc,
                    model: nil,
                    serialNumber: nil,
                    firmwareRevision: nil,
                    isNVMe: false,
                    nvme: nil,
                    isATA: false,
                    ataSmartPassed: nil,
                    ataAttributes: nil,
                    capturedAt: Date()
                )
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                if let data = try? encoder.encode(blocked), let jsonStr = String(data: data, encoding: .utf8) {
                    print(jsonStr)
                }
                fflush(stdout)
                exit(0)
            }
        }

        let rawResult = bsdName.withCString { cBsd in
            usb_read_smart_for_disk(cBsd, hintLoc)
        }

        let payload = convertCResult(rawResult)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(payload),
           let jsonStr = String(data: data, encoding: .utf8) {
            print(jsonStr)
        } else {
            print("{\"success\":false,\"errorMessage\":\"无法序列化 USB SMART 结果\"}")
        }
        fflush(stdout)
        exit(0)
    }

    /// Split-privilege USB S.M.A.R.T. passthrough for GUI:
    /// 1. Root helper (via standard macOS admin authorization dialog) unmounts & captures the USB device.
    /// 2. GUI process (in user session auid=501) opens IOUSBHostInterface so macOS TCC Removable Volumes works natively,
    ///    reads Realtek NVMe / SAT S.M.A.R.T. over BOT, and closes the interface.
    /// 3. Root helper immediately re-enumerates the device back to macOS kernel drivers for automatic remount.
    static func readViaAdminPrompt(for disk: DiskDevice) async throws -> USBSmartPayload {
        let validPattern = "^disk[0-9]+$"
        guard disk.bsdName.range(of: validPattern, options: .regularExpression) != nil else {
            throw USBSmartError.invalidDiskName
        }

        guard let execPath = Bundle.main.executablePath ?? CommandLine.arguments.first else {
            throw USBSmartError.executableNotFound
        }

        let bsdName = disk.bsdName
        let locationID = disk.usbLocationID
        let fallbackVID = disk.usbVendorID
        let fallbackPID = disk.usbProductID

        return try await Task.detached(priority: .userInitiated) {
            let syncDir = "/tmp/smartinfo-usb-\(UUID().uuidString)"
            let fm = FileManager.default
            try fm.createDirectory(atPath: syncDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            defer {
                try? fm.removeItem(atPath: syncDir)
            }

            let readyPath = (syncDir as NSString).appendingPathComponent("ready.json")
            let donePath = (syncDir as NSString).appendingPathComponent("done.flag")

            let escapedExec = execPath.replacingOccurrences(of: "'", with: "'\\''")
            var shellCmd = "'\(escapedExec)' --usb-capture '\(bsdName)'"
            if locationID != 0 {
                let locHex = String(format: "0x%08X", locationID)
                shellCmd += " --location-id '\(locHex)'"
            }
            shellCmd += " --sync-dir '\(syncDir)'"

            let appleScriptCmd = shellCmd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")

            let appleScript = "do shell script \"\(appleScriptCmd)\" with administrator privileges"

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            do {
                try process.run()
            } catch {
                throw USBSmartError.helperFailed("无法启动系统授权弹窗：\(error.localizedDescription)")
            }

            // Wait for ready.json while admin prompt & device capture run (up to 120s for user auth)
            var readySignal: CaptureReadySignal? = nil
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if fm.fileExists(atPath: readyPath),
                   let data = try? Data(contentsOf: URL(fileURLWithPath: readyPath)),
                   let decoded = try? JSONDecoder().decode(CaptureReadySignal.self, from: data) {
                    readySignal = decoded
                    break
                }
                if !process.isRunning {
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }

            // Always signal done.flag before exiting so the privileged helper unconditionally returns the USB device
            let signalDone: () -> Void = {
                if !fm.fileExists(atPath: donePath) {
                    fm.createFile(atPath: donePath, contents: Data("done\n".utf8), attributes: [.posixPermissions: 0o644])
                }
            }

            guard let signal = readySignal else {
                signalDone()
                process.waitUntilExit()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if stderrStr.contains("-128") ||
                    stderrStr.localizedCaseInsensitiveContains("User canceled") ||
                    stderrStr.contains("用户已取消") {
                    throw USBSmartError.userCancelled
                }
                throw USBSmartError.helperFailed(stderrStr.isEmpty ? "管理员授权执行失败或已超时 (exit \(process.terminationStatus))" : stderrStr)
            }

            if !signal.ready {
                signalDone()
                process.waitUntilExit()
                throw USBSmartError.helperFailed(signal.error ?? "接管 USB 设备失败")
            }

            let targetLoc = signal.locationID ?? locationID
            let targetVID = signal.vid ?? fallbackVID
            let targetPID = signal.pid ?? fallbackPID

            // Perform IOUSBHostInterface open & BOT S.M.A.R.T. query directly in our user-session GUI process (auid=501)
            let rawResult: USBSmartResult
            do {
                defer {
                    signalDone()
                }
                rawResult = usb_read_smart_on_captured_location(targetLoc, targetVID, targetPID)
            }

            // Wait for root helper to re-enumerate the USB device back to macOS kernel drivers
            process.waitUntilExit()

            let payload = convertCResult(rawResult)
            if !payload.success {
                throw USBSmartError.helperFailed(payload.errorMessage ?? "USB 直通读取 S.M.A.R.T. 失败")
            }
            return payload
        }.value
    }

    static func apply(payload: USBSmartPayload, to disk: DiskDevice) -> DiskDevice {
        var updated = disk
        updated.usbVendorID = payload.usbVendorID != 0 ? payload.usbVendorID : disk.usbVendorID
        updated.usbProductID = payload.usbProductID != 0 ? payload.usbProductID : disk.usbProductID
        updated.usbLocationID = payload.usbLocationID != 0 ? payload.usbLocationID : disk.usbLocationID
        updated.usbBridgeProtocol = payload.bridgeProtocol

        if let m = payload.model, !m.isEmpty {
            updated.model = m
        }
        if let s = payload.serialNumber, !s.isEmpty {
            updated.serialNumber = s
        }
        if let fw = payload.firmwareRevision, !fw.isEmpty {
            updated.firmwareRevision = fw
        }

        if payload.isNVMe, let nvme = payload.nvme {
            let tempC: Int? = nvme.temperatureKelvin > 0 ? Int(nvme.temperatureKelvin) - 273 : nil
            let pctUsed = Int(nvme.percentageUsed)
            let healthPct = max(0, min(100, 100 - pctUsed))
            let availSpare = Int(nvme.availableSpare)
            let availThresh = Int(nvme.availableSpareThreshold)

            let unitsRead = DiskFormatters.uint128ToDouble(lo: nvme.dataUnitsReadLo, hi: nvme.dataUnitsReadHi)
            let unitsWritten = DiskFormatters.uint128ToDouble(lo: nvme.dataUnitsWrittenLo, hi: nvme.dataUnitsWrittenHi)
            let bytesRead = unitsRead * 512_000.0
            let bytesWritten = unitsWritten * 512_000.0

            let warningDetails = IOKitDiskReader.decodeCriticalWarning(nvme.criticalWarning)
            let healthStatus = IOKitDiskReader.evaluateNVMeHealth(
                criticalWarning: nvme.criticalWarning,
                percentageUsed: pctUsed,
                availableSpare: availSpare,
                availableSpareThreshold: availThresh,
                mediaErrors: nvme.mediaErrorsLo,
                temperatureC: tempC
            )

            var sensors: [TemperatureSensor] = []
            for (idx, k) in nvme.tempSensorsKelvin.enumerated() {
                let ki = Int(k)
                if ki > 200 && ki < 450 {
                    sensors.append(TemperatureSensor(id: idx + 1, name: "传感器 \(idx + 1)", celsius: ki - 273))
                }
            }

            updated.attributes = IOKitDiskReader.buildNVMeAttributes(
                criticalWarning: nvme.criticalWarning,
                warningDetails: warningDetails,
                tempC: tempC,
                tempKelvin: nvme.temperatureKelvin,
                availableSpare: availSpare,
                availableSpareThreshold: availThresh,
                percentageUsed: pctUsed,
                healthPercentage: healthPct,
                bytesRead: bytesRead,
                dataUnitsReadRaw: nvme.dataUnitsReadLo,
                bytesWritten: bytesWritten,
                dataUnitsWrittenRaw: nvme.dataUnitsWrittenLo,
                hostReadCommands: nvme.hostReadCommandsLo,
                hostWriteCommands: nvme.hostWriteCommandsLo,
                controllerBusyMinutes: nvme.controllerBusyTimeLo,
                powerCycles: nvme.powerCyclesLo,
                powerOnHours: nvme.powerOnHoursLo,
                unsafeShutdowns: nvme.unsafeShutdownsLo,
                mediaErrors: nvme.mediaErrorsLo,
                errorLogEntries: nvme.errorInfoLogEntriesLo,
                warningTempTime: nvme.warningTempTime,
                criticalTempTime: nvme.criticalTempTime
            )

            updated.isSolidState = true
            updated.healthStatus = healthStatus
            updated.healthPercentage = healthPct
            updated.percentageUsed = pctUsed
            updated.temperatureCelsius = tempC
            updated.availableSpare = availSpare
            updated.availableSpareThreshold = availThresh
            updated.criticalWarning = nvme.criticalWarning
            updated.criticalWarningDetails = warningDetails
            updated.totalBytesRead = bytesRead
            updated.totalBytesWritten = bytesWritten
            updated.hostReadCommands = nvme.hostReadCommandsLo
            updated.hostWriteCommands = nvme.hostWriteCommandsLo
            updated.controllerBusyMinutes = nvme.controllerBusyTimeLo
            updated.powerCycles = nvme.powerCyclesLo
            updated.powerOnHours = nvme.powerOnHoursLo
            updated.unsafeShutdowns = nvme.unsafeShutdownsLo
            updated.mediaErrors = nvme.mediaErrorsLo
            updated.errorLogEntries = nvme.errorInfoLogEntriesLo
            updated.temperatureSensors = sensors
            updated.dataSource = .usbPassthrough
            updated.smartSupported = true
            updated.smartNote = nil
            updated.lastUpdated = payload.capturedAt
            return updated
        }

        if payload.isATA, let entries = payload.ataAttributes {
            var attrs: [SmartAttribute] = []
            var worstSeverity: AttributeSeverity = .normal

            for entry in entries {
                let idNum = Int(entry.id)
                let engName = ataEnglishName(id: idNum)
                let cur = Int(entry.currentValue)
                let worst = Int(entry.worstValue)
                let thresh = Int(entry.threshold)
                let raw48 = entry.rawU48
                let rawDisplay = formatATARawValue(id: idNum, raw48: raw48)

                var sev: AttributeSeverity = .normal
                if thresh > 0 && cur <= thresh {
                    sev = .critical
                } else if [5, 187, 197, 198].contains(idNum) && raw48 > 0 {
                    sev = raw48 > 10 ? .critical : .warning
                }

                if sev == .critical { worstSeverity = .critical }
                else if sev == .warning && worstSeverity == .normal { worstSeverity = .warning }

                if [194, 190].contains(idNum), updated.temperatureCelsius == nil {
                    let tempLow = Int(raw48 & 0xFF)
                    if tempLow > 0 && tempLow < 110 {
                        updated.temperatureCelsius = tempLow
                    }
                }
                if idNum == 9, updated.powerOnHours == nil {
                    updated.powerOnHours = raw48 & 0xFFFF_FFFF
                }
                if idNum == 12, updated.powerCycles == nil {
                    updated.powerCycles = raw48 & 0xFFFF_FFFF
                }
                if [231, 233, 202].contains(idNum), updated.healthPercentage == nil {
                    let hp = idNum == 202 ? max(0, min(100, 100 - Int(raw48 & 0xFF))) : max(0, min(100, cur))
                    updated.healthPercentage = hp
                }
                if idNum == 241, updated.totalBytesWritten == nil {
                    updated.totalBytesWritten = Double(raw48) * 512.0
                }
                if idNum == 242, updated.totalBytesRead == nil {
                    updated.totalBytesRead = Double(raw48) * 512.0
                }

                attrs.append(SmartAttribute(
                    id: "ata_\(idNum)",
                    code: String(format: "%02X", idNum),
                    name: SmartctlReader.translateATAAttribute(id: idNum, fallback: engName),
                    englishName: engName,
                    displayValue: "当前 \(cur) / 最差 \(worst)",
                    rawValue: rawDisplay,
                    threshold: "\(thresh)",
                    severity: sev,
                    description: "ATA S.M.A.R.T. 属性 ID \(idNum)"
                ))
            }

            updated.attributes = attrs
            if payload.ataSmartPassed == false || worstSeverity == .critical {
                updated.healthStatus = .critical
            } else if worstSeverity == .warning {
                updated.healthStatus = .warning
            } else {
                updated.healthStatus = .good
            }

            updated.dataSource = .usbPassthrough
            updated.smartSupported = true
            updated.smartNote = nil
            updated.lastUpdated = payload.capturedAt
            return updated
        }

        return disk
    }

    private static func convertCResult(_ res: USBSmartResult) -> USBSmartPayload {
        let err = cString(res.error_message)
        let proto = cString(res.bridge_protocol)
        let model = cString(res.model)
        let serial = cString(res.serial_number)
        let fw = cString(res.firmware_revision)

        var nvmePayload: USBSmartPayload.NVMePayload? = nil
        if res.is_nvme && res.nvme_info.has_nvme_smart {
            let n = res.nvme_info
            var sensors: [UInt16] = []
            withUnsafeBytes(of: n.temp_sensors_kelvin) { buf in
                let typed = buf.bindMemory(to: UInt16.self)
                sensors.append(contentsOf: typed)
            }
            nvmePayload = USBSmartPayload.NVMePayload(
                criticalWarning: n.critical_warning,
                temperatureKelvin: n.temperature_kelvin,
                availableSpare: n.available_spare,
                availableSpareThreshold: n.available_spare_threshold,
                percentageUsed: n.percentage_used,
                dataUnitsReadLo: n.data_units_read_lo,
                dataUnitsReadHi: n.data_units_read_hi,
                dataUnitsWrittenLo: n.data_units_written_lo,
                dataUnitsWrittenHi: n.data_units_written_hi,
                hostReadCommandsLo: n.host_read_commands_lo,
                hostWriteCommandsLo: n.host_write_commands_lo,
                controllerBusyTimeLo: n.controller_busy_time_lo,
                powerCyclesLo: n.power_cycles_lo,
                powerOnHoursLo: n.power_on_hours_lo,
                unsafeShutdownsLo: n.unsafe_shutdowns_lo,
                mediaErrorsLo: n.media_errors_lo,
                errorInfoLogEntriesLo: n.error_info_log_entries_lo,
                warningTempTime: n.warning_temp_time,
                criticalTempTime: n.critical_temp_time,
                tempSensorsKelvin: sensors
            )
        }

        var ataEntries: [USBSmartPayload.ATAPayloadEntry]? = nil
        if res.is_ata && res.ata_attr_count > 0 {
            var list: [USBSmartPayload.ATAPayloadEntry] = []
            withUnsafeBytes(of: res.ata_attrs) { buf in
                let typed = buf.bindMemory(to: USBSmartATAEntry.self)
                let count = min(Int(res.ata_attr_count), typed.count)
                for i in 0..<count {
                    let e = typed[i]
                    list.append(USBSmartPayload.ATAPayloadEntry(
                        id: e.id,
                        flags: e.flags,
                        currentValue: e.current_value,
                        worstValue: e.worst_value,
                        threshold: e.threshold,
                        rawU48: e.raw_u48
                    ))
                }
            }
            ataEntries = list
        }

        return USBSmartPayload(
            success: res.success,
            errorMessage: err.isEmpty ? nil : err,
            bridgeProtocol: proto.isEmpty ? nil : proto,
            usbVendorID: res.usb_vendor_id,
            usbProductID: res.usb_product_id,
            usbLocationID: res.usb_location_id,
            model: model.isEmpty ? nil : model,
            serialNumber: serial.isEmpty ? nil : serial,
            firmwareRevision: fw.isEmpty ? nil : fw,
            isNVMe: res.is_nvme,
            nvme: nvmePayload,
            isATA: res.is_ata,
            ataSmartPassed: res.ata_smart_passed_known ? res.ata_smart_passed : nil,
            ataAttributes: ataEntries,
            capturedAt: Date()
        )
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { rawBuffer in
            let bytes = rawBuffer.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func formatATARawValue(id: Int, raw48: UInt64) -> String {
        if [194, 190].contains(id) {
            return "\(raw48 & 0xFF) °C"
        }
        return "\(raw48)"
    }

    private static func ataEnglishName(id: Int) -> String {
        switch id {
        case 1: return "Raw Read Error Rate"
        case 5: return "Reallocated Sector Ct"
        case 9: return "Power On Hours"
        case 12: return "Power Cycle Count"
        case 177: return "Wear Leveling Count"
        case 187: return "Reported Uncorrect"
        case 190: return "Airflow Temperature Cel"
        case 192: return "Power-Off Retract Count"
        case 193: return "Load Cycle Count"
        case 194: return "Temperature Celsius"
        case 196: return "Reallocated Event Count"
        case 197: return "Current Pending Sector"
        case 198: return "Offline Uncorrectable"
        case 199: return "UDMA CRC Error Count"
        case 202: return "Percent Lifetime Used"
        case 231: return "SSD Life Left"
        case 233: return "Media Wearout Indicator"
        case 241: return "Total LBAs Written"
        case 242: return "Total LBAs Read"
        default: return "ATA Attribute \(id)"
        }
    }
}
