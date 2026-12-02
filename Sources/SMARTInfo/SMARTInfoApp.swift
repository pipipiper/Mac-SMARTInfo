import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct SMARTInfoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var monitor = DiskMonitorService()
    @StateObject private var benchmark = DiskBenchmarkManager()

    init() {
        // Support --probe CLI mode for quick terminal diagnostics/verification without launching UI
        if CommandLine.arguments.contains("--probe") {
            let disks = IOKitDiskReader.readAllDisks()
            for var disk in disks {
                if !disk.smartSupported {
                    disk = SmartctlReader.enrichIfPossible(disk: disk)
                }
                print("========================================")
                print("Disk: /dev/\(disk.bsdName) | \(disk.model)")
                print("Source: \(disk.dataSource.rawValue) | Internal: \(disk.isInternal) | Protocol: \(disk.protocolName)")
                print("Capacity: \(DiskFormatters.formatCapacity(disk.capacityBytes)) | Serial: \(disk.serialNumber) | FW: \(disk.firmwareRevision)")
                print("Health: \(disk.healthStatus.rawValue) (\(disk.healthPercentage.map { "\($0)%" } ?? "N/A")) | Temp: \(disk.temperatureCelsius.map { "\($0)°C" } ?? "N/A")")
                print("Read: \(disk.totalBytesRead.map { DiskFormatters.formatDataVolume($0) } ?? "N/A") | Written: \(disk.totalBytesWritten.map { DiskFormatters.formatDataVolume($0) } ?? "N/A")")
                print("Power On: \(disk.powerOnHours.map { DiskFormatters.formatPowerOnHours($0) } ?? "N/A") | Cycles: \(disk.powerCycles.map { "\($0)" } ?? "N/A")")
                print("Attributes: \(disk.attributes.count)")
                if let note = disk.smartNote {
                    print("Note: \(note)")
                }
            }
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(monitor: monitor, benchmark: benchmark)
                .frame(minWidth: 960, minHeight: 620)
        }
        .defaultSize(width: 1080, height: 700)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button("立即刷新硬盘信息") {
                    monitor.refresh()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}
