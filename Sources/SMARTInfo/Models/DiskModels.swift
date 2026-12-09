import Foundation
import SwiftUI

enum HealthStatus: String, Codable, CaseIterable {
    case good = "良好"
    case warning = "注意"
    case critical = "危急"
    case unknown = "未知"

    var color: Color {
        switch self {
        case .good: return Color(red: 0.16, green: 0.72, blue: 0.42)
        case .warning: return Color(red: 0.95, green: 0.62, blue: 0.12)
        case .critical: return Color(red: 0.90, green: 0.24, blue: 0.25)
        case .unknown: return .secondary
        }
    }

    var symbolName: String {
        switch self {
        case .good: return "checkmark.shield.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }
}

enum AttributeSeverity: String, Codable {
    case normal
    case warning
    case critical

    var color: Color {
        switch self {
        case .normal: return Color(red: 0.16, green: 0.72, blue: 0.42)
        case .warning: return Color(red: 0.95, green: 0.62, blue: 0.12)
        case .critical: return Color(red: 0.90, green: 0.24, blue: 0.25)
        }
    }
}

enum SmartDataSource: String, Codable {
    case iokitNVMe = "IOKit NVMe 原生"
    case smartctl = "smartctl"
    case usbPassthrough = "USB 直通 (SmartDisk)"
    case unavailable = "不支持 S.M.A.R.T."
}

struct SmartAttribute: Identifiable, Hashable {
    let id: String
    let code: String
    let name: String
    let englishName: String
    let displayValue: String
    let rawValue: String
    let threshold: String?
    let severity: AttributeSeverity
    let description: String
}

struct TemperatureSensor: Identifiable, Hashable {
    let id: Int
    let name: String
    let celsius: Int
}

struct MountedVolumeInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let mountPoint: String
    let bsdName: String
    let fileSystem: String
    let totalBytes: Int64
    let availableBytes: Int64

    var usedBytes: Int64 {
        max(0, totalBytes - availableBytes)
    }

    var usedRatio: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }
}

struct DiskDevice: Identifiable, Hashable {
    let id: String // BSD name, e.g. "disk0"
    let bsdName: String
    var model: String
    var serialNumber: String
    var firmwareRevision: String
    var protocolName: String
    var locationName: String
    var capacityBytes: UInt64
    var blockSize: UInt32
    var isInternal: Bool
    var isSolidState: Bool
    var isRemovable: Bool

    var isUSBMassStorage: Bool = false
    var usbVendorID: UInt16 = 0
    var usbProductID: UInt16 = 0
    var usbLocationID: UInt32 = 0
    var usbBridgeProtocol: String? = nil

    var dataSource: SmartDataSource
    var smartSupported: Bool
    var smartNote: String?

    // Core SMART metrics
    var healthStatus: HealthStatus
    var healthPercentage: Int? // 0...100
    var percentageUsed: Int? // 0...255
    var temperatureCelsius: Int?
    var availableSpare: Int?
    var availableSpareThreshold: Int?
    var criticalWarning: UInt8
    var criticalWarningDetails: [String]

    var totalBytesRead: Double?
    var totalBytesWritten: Double?
    var hostReadCommands: UInt64?
    var hostWriteCommands: UInt64?
    var controllerBusyMinutes: UInt64?
    var powerCycles: UInt64?
    var powerOnHours: UInt64?
    var unsafeShutdowns: UInt64?
    var mediaErrors: UInt64?
    var errorLogEntries: UInt64?

    var temperatureSensors: [TemperatureSensor]
    var attributes: [SmartAttribute]
    var mountedVolumes: [MountedVolumeInfo]
    var lastUpdated: Date

    var driveTypeLabel: String {
        if isSolidState {
            return protocolName.localizedCaseInsensitiveContains("NVMe") || protocolName.localizedCaseInsensitiveContains("Fabric") || protocolName.localizedCaseInsensitiveContains("PCI")
                ? "NVMe SSD"
                : "SSD 固态硬盘"
        }
        return "机械硬盘 / 外部存储"
    }

    var locationLabel: String {
        if isInternal { return "内置" }
        if !locationName.isEmpty {
            if locationName.localizedCaseInsensitiveContains("External") { return "外置" }
            return locationName
        }
        return "外置"
    }

    var usbBridgeDescription: String? {
        guard isUSBMassStorage else { return nil }
        guard usbVendorID != 0 || usbProductID != 0 else { return "USB 大容量存储" }
        let hex = String(format: "%04X:%04X", usbVendorID, usbProductID)
        let vendorHint: String
        switch usbVendorID {
        case 0x0BDA: vendorHint = "Realtek (\(hex))"
        case 0x174C: vendorHint = "ASMedia (\(hex))"
        case 0x152D: vendorHint = "JMicron (\(hex))"
        case 0x04E8: vendorHint = "Samsung (\(hex))"
        case 0x0781: vendorHint = "SanDisk (\(hex))"
        default: vendorHint = "USB Bridge (\(hex))"
        }
        if let proto = usbBridgeProtocol, !proto.isEmpty {
            let shortProto: String
            if proto.contains("0xE4") {
                shortProto = "NVMe 0xE4"
            } else if proto.contains("0x85") {
                shortProto = "SAT 0x85"
            } else {
                shortProto = proto
            }
            return "\(vendorHint) · \(shortProto)"
        }
        return vendorHint
    }

    var temperatureColor: Color {
        guard let temp = temperatureCelsius else { return .secondary }
        if temp >= 65 { return Color(red: 0.90, green: 0.24, blue: 0.25) }
        if temp >= 50 { return Color(red: 0.95, green: 0.62, blue: 0.12) }
        if temp >= 38 { return Color(red: 0.20, green: 0.62, blue: 0.95) }
        return Color(red: 0.16, green: 0.72, blue: 0.42)
    }

    func maskedSerialNumber(hide: Bool) -> String {
        guard !serialNumber.isEmpty else { return "不可用" }
        guard hide else { return serialNumber }
        if serialNumber.count <= 4 {
            return String(repeating: "•", count: serialNumber.count)
        }
        let prefix = serialNumber.prefix(2)
        let suffix = serialNumber.suffix(2)
        return "\(prefix)\(String(repeating: "•", count: min(10, serialNumber.count - 4)))\(suffix)"
    }
}

enum DiskFormatters {
    static func formatCapacity(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        formatter.allowedUnits = [.useGB, .useTB, .useMB]
        formatter.includesUnit = true
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func formatDataVolume(_ bytes: Double) -> String {
        if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", bytes / 1024.0)
        }
        let gb = bytes / 1_000_000_000.0
        if gb >= 1000.0 {
            return String(format: "%.2f TB", gb / 1000.0)
        }
        if gb >= 1.0 {
            return String(format: "%.2f GB", gb)
        }
        let mb = bytes / 1_000_000.0
        return String(format: "%.1f MB", mb)
    }

    static func formatVolumeBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        formatter.allowedUnits = [.useGB, .useTB, .useMB]
        return formatter.string(fromByteCount: bytes)
    }

    static func formatPowerOnHours(_ hours: UInt64) -> String {
        let formattedHours = NumberFormatter.localizedString(from: NSNumber(value: hours), number: .decimal)
        if hours < 24 {
            return "\(formattedHours) 小时"
        }
        let days = hours / 24
        let remHours = hours % 24
        return "\(formattedHours) 小时（\(days) 天 \(remHours) 小时）"
    }

    static func formatCount(_ value: UInt64) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
    }

    static func celsiusToFahrenheit(_ celsius: Int) -> Int {
        Int(round(Double(celsius) * 9.0 / 5.0 + 32.0))
    }

    static func uint128ToDouble(lo: UInt64, hi: UInt64) -> Double {
        Double(hi) * 18446744073709551616.0 + Double(lo)
    }
}
