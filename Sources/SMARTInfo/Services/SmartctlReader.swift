import Foundation

/// Optional smartctl fallback reader for external USB / SATA / SAS drives that IOKit NVMe doesn't cover.
enum SmartctlReader {
    static let candidatePaths = [
        "/opt/homebrew/bin/smartctl",
        "/usr/local/bin/smartctl",
        "/usr/sbin/smartctl"
    ]

    static func locateSmartctl() -> String? {
        for path in candidatePaths where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    static func enrichIfPossible(disk: DiskDevice) -> DiskDevice {
        guard !disk.smartSupported, let executable = locateSmartctl() else {
            return disk
        }

        // Try direct query first; only try SAT bridge fallback for USB / non-PCIe enclosures
        var attempts: [[String]] = [
            ["-j", "-a", "/dev/\(disk.bsdName)"]
        ]
        if !disk.protocolName.localizedCaseInsensitiveContains("PCI") &&
            !disk.protocolName.localizedCaseInsensitiveContains("NVMe") {
            attempts.append(["-j", "-a", "-d", "sat", "/dev/\(disk.bsdName)"])
        }

        var errors: [String] = []
        for args in attempts {
            let (json, errText) = runSmartctlJSON(executable: executable, arguments: args)
            if let json, let enriched = applySmartctlJSON(json, to: disk) {
                return enriched
            }
            if !errText.isEmpty {
                errors.append(errText)
            }
        }

        var copy = disk
        let combinedErr = errors.joined(separator: " | ")
        if disk.protocolName.localizedCaseInsensitiveContains("USB") {
            copy.smartNote = "macOS 默认 USB 大容量存储驱动不支持 S.M.A.R.T. 指令透传（雷电 / PCIe NVMe 硬盘盒可直接读取）。"
        } else if !combinedErr.isEmpty {
            copy.smartNote = "IOKit: \(disk.smartNote ?? "none") | smartctl: \(combinedErr)"
        } else if copy.smartNote == nil || copy.smartNote?.isEmpty == true {
            copy.smartNote = "该硬盘（或桥接芯片）未开放 S.M.A.R.T. 透传接口。"
        }
        return copy
    }

    private static func runSmartctlJSON(executable: String, arguments: [String]) -> ([String: Any]?, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return (nil, "无法启动 smartctl: \(error.localizedDescription)")
        }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stderrStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, stderrStr.isEmpty ? "smartctl 返回空输出 (exit \(process.terminationStatus))" : stderrStr)
        }

        // Ensure smartctl actually read SMART data (not just exit failure)
        if obj["nvme_smart_health_information_log"] != nil ||
            obj["ata_smart_attributes"] != nil ||
            obj["smart_status"] != nil {
            return (obj, "")
        }

        // Extract smartctl message if available
        if let sc = obj["smartctl"] as? [String: Any],
           let msgs = sc["messages"] as? [[String: Any]],
           let firstMsg = msgs.first?["string"] as? String {
            return (nil, firstMsg)
        }
        return (nil, stderrStr)
    }

    private static func applySmartctlJSON(_ json: [String: Any], to disk: DiskDevice) -> DiskDevice? {
        var updated = disk
        var hasUsefulSmart = false

        if let model = json["model_name"] as? String, !model.isEmpty {
            updated.model = model
        }
        if let serial = json["serial_number"] as? String, !serial.isEmpty {
            updated.serialNumber = serial
        }
        if let fw = json["firmware_version"] as? String, !fw.isEmpty {
            updated.firmwareRevision = fw
        }

        if let smartStatus = json["smart_status"] as? [String: Any],
           let passed = smartStatus["passed"] as? Bool {
            updated.healthStatus = passed ? .good : .critical
            hasUsefulSmart = true
        }

        if let tempDict = json["temperature"] as? [String: Any],
           let currentTemp = tempDict["current"] as? Int {
            updated.temperatureCelsius = currentTemp
            hasUsefulSmart = true
        }

        if let powerOn = json["power_on_time"] as? [String: Any],
           let hours = powerOn["hours"] as? Int, hours >= 0 {
            updated.powerOnHours = UInt64(hours)
            hasUsefulSmart = true
        }

        if let cycles = json["power_cycle_count"] as? Int, cycles >= 0 {
            updated.powerCycles = UInt64(cycles)
            hasUsefulSmart = true
        }

        // Case 1: NVMe SMART log from smartctl
        if let nvme = json["nvme_smart_health_information_log"] as? [String: Any] {
            hasUsefulSmart = true
            let pctUsed = (nvme["percentage_used"] as? NSNumber)?.intValue ?? 0
            let availSpare = (nvme["available_spare"] as? NSNumber)?.intValue ?? 100
            let availThresh = (nvme["available_spare_threshold"] as? NSNumber)?.intValue ?? 10
            let critWarn = UInt8((nvme["critical_warning"] as? NSNumber)?.intValue ?? 0)
            let tempC = (nvme["temperature"] as? NSNumber)?.intValue ?? updated.temperatureCelsius

            updated.percentageUsed = pctUsed
            updated.healthPercentage = max(0, min(100, 100 - pctUsed))
            updated.availableSpare = availSpare
            updated.availableSpareThreshold = availThresh
            updated.criticalWarning = critWarn
            updated.temperatureCelsius = tempC
            updated.isSolidState = true

            let duRead = (nvme["data_units_read"] as? NSNumber)?.doubleValue
            let duWritten = (nvme["data_units_written"] as? NSNumber)?.doubleValue
            if let duRead {
                updated.totalBytesRead = duRead * 512_000.0
            }
            if let duWritten {
                updated.totalBytesWritten = duWritten * 512_000.0
            }
            if let hr = (nvme["host_reads"] as? NSNumber)?.uint64Value {
                updated.hostReadCommands = hr
            }
            if let hw = (nvme["host_writes"] as? NSNumber)?.uint64Value {
                updated.hostWriteCommands = hw
            }
            if let busy = (nvme["controller_busy_time"] as? NSNumber)?.uint64Value {
                updated.controllerBusyMinutes = busy
            }
            if let cycles = (nvme["power_cycles"] as? NSNumber)?.uint64Value {
                updated.powerCycles = cycles
            }
            if let hours = (nvme["power_on_hours"] as? NSNumber)?.uint64Value {
                updated.powerOnHours = hours
            }
            if let unsafe = (nvme["unsafe_shutdowns"] as? NSNumber)?.uint64Value {
                updated.unsafeShutdowns = unsafe
            }
            if let mediaErr = (nvme["media_errors"] as? NSNumber)?.uint64Value {
                updated.mediaErrors = mediaErr
            }
            if let errLogs = (nvme["num_err_log_entries"] as? NSNumber)?.uint64Value {
                updated.errorLogEntries = errLogs
            }
            if let sensorsArr = nvme["temperature_sensors"] as? [NSNumber] {
                updated.temperatureSensors = sensorsArr.enumerated().compactMap { idx, num in
                    let c = num.intValue
                    return c > 0 ? TemperatureSensor(id: idx + 1, name: "传感器 \(idx + 1)", celsius: c) : nil
                }
            }

            let warnTime = (nvme["warning_temp_time"] as? NSNumber)?.uint32Value ?? 0
            let critTime = (nvme["critical_comp_time"] as? NSNumber)?.uint32Value ?? 0

            updated.attributes = IOKitDiskReader.buildNVMeAttributes(
                criticalWarning: critWarn,
                warningDetails: IOKitDiskReader.decodeCriticalWarning(critWarn),
                tempC: tempC,
                tempKelvin: tempC.map { UInt16($0 + 273) } ?? 0,
                availableSpare: availSpare,
                availableSpareThreshold: availThresh,
                percentageUsed: pctUsed,
                healthPercentage: updated.healthPercentage ?? 100,
                bytesRead: updated.totalBytesRead ?? 0,
                dataUnitsReadRaw: UInt64(duRead ?? 0),
                bytesWritten: updated.totalBytesWritten ?? 0,
                dataUnitsWrittenRaw: UInt64(duWritten ?? 0),
                hostReadCommands: updated.hostReadCommands ?? 0,
                hostWriteCommands: updated.hostWriteCommands ?? 0,
                controllerBusyMinutes: updated.controllerBusyMinutes ?? 0,
                powerCycles: updated.powerCycles ?? 0,
                powerOnHours: updated.powerOnHours ?? 0,
                unsafeShutdowns: updated.unsafeShutdowns ?? 0,
                mediaErrors: updated.mediaErrors ?? 0,
                errorLogEntries: updated.errorLogEntries ?? 0,
                warningTempTime: warnTime,
                criticalTempTime: critTime
            )
            updated.criticalWarningDetails = IOKitDiskReader.decodeCriticalWarning(critWarn)

            if critWarn != 0 || (updated.mediaErrors ?? 0) > 0 || pctUsed >= 95 {
                updated.healthStatus = .critical
            } else if pctUsed >= 80 || availSpare < 20 {
                updated.healthStatus = .warning
            }
        }

        // Case 2: ATA SMART attributes table (SATA / USB-SAT HDD/SSD)
        if let ata = json["ata_smart_attributes"] as? [String: Any],
           let table = ata["table"] as? [[String: Any]], !table.isEmpty {
            hasUsefulSmart = true
            var attrs: [SmartAttribute] = []
            var worstSeverity: AttributeSeverity = .normal

            for entry in table {
                let idNum = entry["id"] as? Int ?? 0
                let engName = entry["name"] as? String ?? "Unknown"
                let value = entry["value"] as? Int ?? 0
                let worst = entry["worst"] as? Int ?? 0
                let thresh = entry["thresh"] as? Int ?? 0
                let rawDict = entry["raw"] as? [String: Any]
                let rawStr = rawDict?["string"] as? String ?? "\(rawDict?["value"] ?? 0)"
                let rawInt = rawDict?["value"] as? Int ?? 0
                let whenFailed = entry["when_failed"] as? String ?? ""

                var sev: AttributeSeverity = .normal
                if !whenFailed.isEmpty {
                    sev = .critical
                } else if [5, 187, 197, 198].contains(idNum) && rawInt > 0 {
                    sev = rawInt > 10 ? .critical : .warning
                } else if thresh > 0 && value <= thresh {
                    sev = .critical
                }

                if sev == .critical { worstSeverity = .critical }
                else if sev == .warning && worstSeverity == .normal { worstSeverity = .warning }

                // Map known ATA life / temperature attributes if missing
                if [231, 233, 202].contains(idNum), updated.healthPercentage == nil {
                    let hp = idNum == 202 ? max(0, min(100, 100 - rawInt)) : max(0, min(100, value))
                    updated.healthPercentage = hp
                }
                if [194, 190].contains(idNum), updated.temperatureCelsius == nil, rawInt > 0 && rawInt < 100 {
                    updated.temperatureCelsius = rawInt
                }

                attrs.append(SmartAttribute(
                    id: "ata_\(idNum)",
                    code: String(format: "%02X", idNum),
                    name: translateATAAttribute(id: idNum, fallback: engName),
                    englishName: engName,
                    displayValue: "当前 \(value) / 最差 \(worst)",
                    rawValue: rawStr,
                    threshold: "\(thresh)",
                    severity: sev,
                    description: "ATA S.M.A.R.T. 属性 ID \(idNum)"
                ))
            }

            updated.attributes = attrs
            if updated.healthStatus != .critical {
                if worstSeverity == .critical { updated.healthStatus = .critical }
                else if worstSeverity == .warning { updated.healthStatus = .warning }
                else if updated.healthStatus == .unknown { updated.healthStatus = .good }
            }
        }

        guard hasUsefulSmart else { return nil }
        updated.dataSource = .smartctl
        updated.smartSupported = true
        updated.smartNote = nil
        return updated
    }

    private static func translateATAAttribute(id: Int, fallback: String) -> String {
        switch id {
        case 1: return "底层数据读取错误率"
        case 5: return "重新映射扇区计数"
        case 9: return "累计通电时间"
        case 12: return "通电次数"
        case 177: return "闪存磨损均衡计数"
        case 187: return "不可纠正错误计数"
        case 190: return "气流温度"
        case 192: return "断电磁头缩回次数"
        case 193: return "磁头加载/卸载循环次数"
        case 194: return "硬盘温度"
        case 196: return "扇区重映射事件计数"
        case 197: return "当前待映射扇区数"
        case 198: return "脱机无法校正扇区数"
        case 199: return "UltraDMA CRC 传输错误"
        case 202: return "已消耗寿命百分比"
        case 231: return "SSD 剩余寿命"
        case 233: return "介质磨损指标"
        case 241: return "主机累计写入量 (LBA)"
        case 242: return "主机累计读取量 (LBA)"
        default: return fallback.replacingOccurrences(of: "_", with: " ")
        }
    }
}
