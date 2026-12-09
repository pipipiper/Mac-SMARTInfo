import Foundation
import CNVMeSMART

enum IOKitDiskReader {
    static func readAllDisks() -> [DiskDevice] {
        let list = native_enumerate_disks()
        defer { native_free_disk_list(list) }

        guard list.count > 0, let basePtr = list.disks else {
            return []
        }

        var devices: [DiskDevice] = []
        let now = Date()

        for index in 0..<Int(list.count) {
            let raw = basePtr[index]
            let device = convert(raw: raw, timestamp: now)
            devices.append(device)
        }

        // Sort internal disks first, then by BSD name naturally (disk0, disk1, disk2...)
        return devices.sorted { lhs, rhs in
            if lhs.isInternal != rhs.isInternal {
                return lhs.isInternal && !rhs.isInternal
            }
            return lhs.bsdName.localizedStandardCompare(rhs.bsdName) == .orderedAscending
        }
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { rawBuffer in
            let bytes = rawBuffer.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func convert(raw: NativeDiskInfo, timestamp: Date) -> DiskDevice {
        let bsdName = cString(raw.bsd_name)
        let model = cString(raw.model)
        let serial = cString(raw.serial_number)
        let firmware = cString(raw.firmware_revision)
        let protocolName = cString(raw.protocol_name)
        let locationName = cString(raw.location_name)
        let smartError = cString(raw.smart_error_message)

        guard raw.has_nvme_smart else {
            return DiskDevice(
                id: bsdName,
                bsdName: bsdName,
                model: model.isEmpty ? "未知磁盘 (\(bsdName))" : model,
                serialNumber: serial,
                firmwareRevision: firmware,
                protocolName: protocolName.isEmpty ? "未知" : protocolName,
                locationName: locationName,
                capacityBytes: raw.capacity_bytes,
                blockSize: raw.block_size,
                isInternal: raw.is_internal,
                isSolidState: raw.is_solid_state,
                isRemovable: raw.is_removable,
                isUSBMassStorage: raw.is_usb_mass_storage,
                usbVendorID: raw.usb_vendor_id,
                usbProductID: raw.usb_product_id,
                usbLocationID: raw.usb_location_id,
                dataSource: .unavailable,
                smartSupported: false,
                smartNote: smartError.isEmpty ? "当前驱动未暴露原生 NVMe S.M.A.R.T. 接口" : smartError,
                healthStatus: .unknown,
                healthPercentage: nil,
                percentageUsed: nil,
                temperatureCelsius: nil,
                availableSpare: nil,
                availableSpareThreshold: nil,
                criticalWarning: 0,
                criticalWarningDetails: [],
                totalBytesRead: nil,
                totalBytesWritten: nil,
                hostReadCommands: nil,
                hostWriteCommands: nil,
                controllerBusyMinutes: nil,
                powerCycles: nil,
                powerOnHours: nil,
                unsafeShutdowns: nil,
                mediaErrors: nil,
                errorLogEntries: nil,
                temperatureSensors: [],
                attributes: [],
                mountedVolumes: [],
                lastUpdated: timestamp
            )
        }

        // Convert NVMe SMART Log Page 0x02 fields
        let tempC: Int? = raw.temperature_kelvin > 0 ? Int(raw.temperature_kelvin) - 273 : nil
        let pctUsed = Int(raw.percentage_used)
        let healthPct = max(0, min(100, 100 - pctUsed))
        let availSpare = Int(raw.available_spare)
        let availSpareThresh = Int(raw.available_spare_threshold)

        // Each NVMe data unit = 1000 * 512 bytes = 512,000 bytes
        let unitsRead = DiskFormatters.uint128ToDouble(lo: raw.data_units_read_lo, hi: raw.data_units_read_hi)
        let unitsWritten = DiskFormatters.uint128ToDouble(lo: raw.data_units_written_lo, hi: raw.data_units_written_hi)
        let bytesRead = unitsRead * 512_000.0
        let bytesWritten = unitsWritten * 512_000.0

        let warningDetails = decodeCriticalWarning(raw.critical_warning)
        let healthStatus = evaluateNVMeHealth(
            criticalWarning: raw.critical_warning,
            percentageUsed: pctUsed,
            availableSpare: availSpare,
            availableSpareThreshold: availSpareThresh,
            mediaErrors: raw.media_errors_lo,
            temperatureC: tempC
        )

        // Parse extended temperature sensors 1..8
        var sensors: [TemperatureSensor] = []
        withUnsafeBytes(of: raw.temp_sensors_kelvin) { buf in
            let typed = buf.bindMemory(to: UInt16.self)
            for i in 0..<typed.count {
                let k = Int(typed[i])
                if k > 200 && k < 450 {
                    sensors.append(TemperatureSensor(id: i + 1, name: "传感器 \(i + 1)", celsius: k - 273))
                }
            }
        }

        let attrs = buildNVMeAttributes(
            criticalWarning: raw.critical_warning,
            warningDetails: warningDetails,
            tempC: tempC,
            tempKelvin: raw.temperature_kelvin,
            availableSpare: availSpare,
            availableSpareThreshold: availSpareThresh,
            percentageUsed: pctUsed,
            healthPercentage: healthPct,
            bytesRead: bytesRead,
            dataUnitsReadRaw: raw.data_units_read_lo,
            bytesWritten: bytesWritten,
            dataUnitsWrittenRaw: raw.data_units_written_lo,
            hostReadCommands: raw.host_read_commands_lo,
            hostWriteCommands: raw.host_write_commands_lo,
            controllerBusyMinutes: raw.controller_busy_time_lo,
            powerCycles: raw.power_cycles_lo,
            powerOnHours: raw.power_on_hours_lo,
            unsafeShutdowns: raw.unsafe_shutdowns_lo,
            mediaErrors: raw.media_errors_lo,
            errorLogEntries: raw.error_info_log_entries_lo,
            warningTempTime: raw.warning_temp_time,
            criticalTempTime: raw.critical_temp_time
        )

        return DiskDevice(
            id: bsdName,
            bsdName: bsdName,
            model: model.isEmpty ? "Apple NVMe SSD (\(bsdName))" : model,
            serialNumber: serial,
            firmwareRevision: firmware,
            protocolName: protocolName.isEmpty ? "NVMe" : protocolName,
            locationName: locationName,
            capacityBytes: raw.capacity_bytes,
            blockSize: raw.block_size,
            isInternal: raw.is_internal,
            isSolidState: true,
            isRemovable: raw.is_removable,
            isUSBMassStorage: raw.is_usb_mass_storage,
            usbVendorID: raw.usb_vendor_id,
            usbProductID: raw.usb_product_id,
            usbLocationID: raw.usb_location_id,
            dataSource: .iokitNVMe,
            smartSupported: true,
            smartNote: nil,
            healthStatus: healthStatus,
            healthPercentage: healthPct,
            percentageUsed: pctUsed,
            temperatureCelsius: tempC,
            availableSpare: availSpare,
            availableSpareThreshold: availSpareThresh,
            criticalWarning: raw.critical_warning,
            criticalWarningDetails: warningDetails,
            totalBytesRead: bytesRead,
            totalBytesWritten: bytesWritten,
            hostReadCommands: raw.host_read_commands_lo,
            hostWriteCommands: raw.host_write_commands_lo,
            controllerBusyMinutes: raw.controller_busy_time_lo,
            powerCycles: raw.power_cycles_lo,
            powerOnHours: raw.power_on_hours_lo,
            unsafeShutdowns: raw.unsafe_shutdowns_lo,
            mediaErrors: raw.media_errors_lo,
            errorLogEntries: raw.error_info_log_entries_lo,
            temperatureSensors: sensors,
            attributes: attrs,
            mountedVolumes: [],
            lastUpdated: timestamp
        )
    }

    static func buildNVMeAttributes(
        criticalWarning: UInt8,
        warningDetails: [String],
        tempC: Int?,
        tempKelvin: UInt16,
        availableSpare: Int,
        availableSpareThreshold: Int,
        percentageUsed: Int,
        healthPercentage: Int,
        bytesRead: Double,
        dataUnitsReadRaw: UInt64,
        bytesWritten: Double,
        dataUnitsWrittenRaw: UInt64,
        hostReadCommands: UInt64,
        hostWriteCommands: UInt64,
        controllerBusyMinutes: UInt64,
        powerCycles: UInt64,
        powerOnHours: UInt64,
        unsafeShutdowns: UInt64,
        mediaErrors: UInt64,
        errorLogEntries: UInt64,
        warningTempTime: UInt32,
        criticalTempTime: UInt32
    ) -> [SmartAttribute] {
        var attrs: [SmartAttribute] = []

        attrs.append(SmartAttribute(
            id: "nvme_01",
            code: "0x01",
            name: "严重警告标志",
            englishName: "Critical Warning",
            displayValue: criticalWarning == 0 ? "无警告" : warningDetails.joined(separator: "；"),
            rawValue: String(format: "0x%02X", criticalWarning),
            threshold: "0x00",
            severity: criticalWarning == 0 ? .normal : .critical,
            description: "硬件级健康异常位掩码，正常应为 0x00"
        ))

        if let tempC {
            let sev: AttributeSeverity = tempC >= 65 ? .critical : (tempC >= 55 ? .warning : .normal)
            attrs.append(SmartAttribute(
                id: "nvme_02",
                code: "0x02",
                name: "综合温度",
                englishName: "Composite Temperature",
                displayValue: "\(tempC) °C (\(DiskFormatters.celsiusToFahrenheit(tempC)) °F)",
                rawValue: "\(tempKelvin) K",
                threshold: "< 65 °C",
                severity: sev,
                description: "控制器与闪存综合运行温度"
            ))
        }

        let spareSev: AttributeSeverity = (availableSpareThreshold > 0 && availableSpare <= availableSpareThreshold)
            ? .critical
            : (availableSpare < 20 ? .warning : .normal)
        attrs.append(SmartAttribute(
            id: "nvme_03",
            code: "0x03",
            name: "可用备用空间",
            englishName: "Available Spare",
            displayValue: "\(availableSpare)%",
            rawValue: "\(availableSpare)",
            threshold: "\(availableSpareThreshold)%",
            severity: spareSev,
            description: "用于替换坏块的剩余预留闪存比例，越高越健康"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_04",
            code: "0x04",
            name: "可用备用空间阈值",
            englishName: "Available Spare Threshold",
            displayValue: "\(availableSpareThreshold)%",
            rawValue: "\(availableSpareThreshold)",
            threshold: nil,
            severity: .normal,
            description: "当可用备用空间低于该值时将触发健康告警"
        ))

        let usedSev: AttributeSeverity = percentageUsed >= 95 ? .critical : (percentageUsed >= 80 ? .warning : .normal)
        attrs.append(SmartAttribute(
            id: "nvme_05",
            code: "0x05",
            name: "已消耗寿命百分比",
            englishName: "Percentage Used",
            displayValue: "\(percentageUsed)%（剩余健康度 \(healthPercentage)%）",
            rawValue: "\(percentageUsed)",
            threshold: "< 90%",
            severity: usedSev,
            description: "厂商估算的 SSD 擦写寿命消耗比例"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_06",
            code: "0x06",
            name: "主机累计读取量",
            englishName: "Data Units Read",
            displayValue: DiskFormatters.formatDataVolume(bytesRead),
            rawValue: DiskFormatters.formatCount(dataUnitsReadRaw) + " 单元",
            threshold: nil,
            severity: .normal,
            description: "每数据单元等于 512,000 字节（1000 × 512B）"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_07",
            code: "0x07",
            name: "主机累计写入量",
            englishName: "Data Units Written",
            displayValue: DiskFormatters.formatDataVolume(bytesWritten),
            rawValue: DiskFormatters.formatCount(dataUnitsWrittenRaw) + " 单元",
            threshold: nil,
            severity: .normal,
            description: "SSD 累计写入总量（TBW 重要参考指标）"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_08",
            code: "0x08",
            name: "主机读取命令数",
            englishName: "Host Read Commands",
            displayValue: DiskFormatters.formatCount(hostReadCommands),
            rawValue: String(format: "0x%llX", hostReadCommands),
            threshold: nil,
            severity: .normal,
            description: "控制器已完成的读取 I/O 命令总数"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_09",
            code: "0x09",
            name: "主机写入命令数",
            englishName: "Host Write Commands",
            displayValue: DiskFormatters.formatCount(hostWriteCommands),
            rawValue: String(format: "0x%llX", hostWriteCommands),
            threshold: nil,
            severity: .normal,
            description: "控制器已完成的写入 I/O 命令总数"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_0A",
            code: "0x0A",
            name: "控制器繁忙时间",
            englishName: "Controller Busy Time",
            displayValue: "\(DiskFormatters.formatCount(controllerBusyMinutes)) 分钟",
            rawValue: "\(controllerBusyMinutes)",
            threshold: nil,
            severity: .normal,
            description: "控制器处于忙碌处理 I/O 状态的总分钟数"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_0B",
            code: "0x0B",
            name: "通电次数",
            englishName: "Power Cycles",
            displayValue: "\(DiskFormatters.formatCount(powerCycles)) 次",
            rawValue: "\(powerCycles)",
            threshold: nil,
            severity: .normal,
            description: "硬盘完整上下电循环的总次数"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_0C",
            code: "0x0C",
            name: "累计通电时间",
            englishName: "Power On Hours",
            displayValue: DiskFormatters.formatPowerOnHours(powerOnHours),
            rawValue: "\(powerOnHours)",
            threshold: nil,
            severity: .normal,
            description: "硬盘累计通电工作时长"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_0D",
            code: "0x0D",
            name: "非安全关机次数",
            englishName: "Unsafe Shutdowns",
            displayValue: "\(DiskFormatters.formatCount(unsafeShutdowns)) 次",
            rawValue: "\(unsafeShutdowns)",
            threshold: nil,
            severity: unsafeShutdowns > 50 ? .warning : .normal,
            description: "未收到正常关机通知即断电（如强制重启/死机断电）的次数"
        ))

        let mediaErrSev: AttributeSeverity = mediaErrors > 0 ? .critical : .normal
        attrs.append(SmartAttribute(
            id: "nvme_0E",
            code: "0x0E",
            name: "介质与数据完整性错误",
            englishName: "Media and Data Integrity Errors",
            displayValue: "\(DiskFormatters.formatCount(mediaErrors))",
            rawValue: "\(mediaErrors)",
            threshold: "0",
            severity: mediaErrSev,
            description: "不可恢复的数据校验或闪存介质错误次数，正常应为 0"
        ))

        attrs.append(SmartAttribute(
            id: "nvme_0F",
            code: "0x0F",
            name: "错误日志条目数",
            englishName: "Error Information Log Entries",
            displayValue: "\(DiskFormatters.formatCount(errorLogEntries))",
            rawValue: "\(errorLogEntries)",
            threshold: nil,
            severity: .normal,
            description: "硬盘生命周期内记录的错误日志总数（包含非致命协议警告）"
        ))

        if warningTempTime > 0 || criticalTempTime > 0 {
            attrs.append(SmartAttribute(
                id: "nvme_10",
                code: "0x10",
                name: "高温警告累计时长",
                englishName: "Warning / Critical Temp Time",
                displayValue: "警告 \(warningTempTime) 分 / 危急 \(criticalTempTime) 分",
                rawValue: "\(warningTempTime) / \(criticalTempTime)",
                threshold: "0",
                severity: criticalTempTime > 0 ? .critical : .warning,
                description: "硬盘处于超温状态的累计分钟数"
            ))
        }

        return attrs
    }

    static func decodeCriticalWarning(_ flags: UInt8) -> [String] {
        var list: [String] = []
        if flags & 0x01 != 0 { list.append("可用备用空间低于阈值") }
        if flags & 0x02 != 0 { list.append("温度超出安全阈值") }
        if flags & 0x04 != 0 { list.append("NVM 子系统可靠性严重下降") }
        if flags & 0x08 != 0 { list.append("介质已进入只读保护模式") }
        if flags & 0x10 != 0 { list.append("易失性内存备份设备故障") }
        return list
    }

    static func evaluateNVMeHealth(
        criticalWarning: UInt8,
        percentageUsed: Int,
        availableSpare: Int,
        availableSpareThreshold: Int,
        mediaErrors: UInt64,
        temperatureC: Int?
    ) -> HealthStatus {
        if criticalWarning != 0 || mediaErrors > 0 || percentageUsed >= 95 {
            return .critical
        }
        if availableSpareThreshold > 0 && availableSpare <= availableSpareThreshold {
            return .critical
        }
        if percentageUsed >= 80 || availableSpare < 20 {
            return .warning
        }
        if let t = temperatureC, t >= 65 {
            return .warning
        }
        return .good
    }
}
