import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var monitor: DiskMonitorService
    @ObservedObject var benchmark: DiskBenchmarkManager
    @State private var toastMessage: String?

    var body: some View {
        NavigationSplitView {
            DiskSidebarView(monitor: monitor)
        } detail: {
            if let disk = monitor.selectedDisk {
                DiskDetailView(
                    disk: disk,
                    hideSerial: monitor.hideSerialNumber,
                    benchmark: benchmark,
                    isReadingUSBSmart: monitor.readingUSBSmartDiskIDs.contains(disk.id),
                    usbSmartError: monitor.usbSmartErrorByDiskID[disk.id],
                    timeMachineBusyNote: monitor.timeMachineBusyByDiskID[disk.id],
                    onReadUSBSmart: {
                        monitor.readUSBSmart(for: disk)
                    }
                )
            } else if monitor.isRefreshing {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text("正在扫描硬盘 S.M.A.R.T. 信息...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "请选择一块硬盘",
                    systemImage: "internaldrive",
                    description: Text("在左侧列表中选择物理磁盘查看详细健康状态")
                )
            }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle("SMART Info")
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    monitor.hideSerialNumber.toggle()
                } label: {
                    Label(
                        monitor.hideSerialNumber ? "显示序列号" : "隐藏序列号",
                        systemImage: monitor.hideSerialNumber ? "eye.slash" : "eye"
                    )
                }
                .help(monitor.hideSerialNumber ? "当前已脱敏序列号，点击显示" : "隐藏序列号以便截图分享")

                Menu {
                    ForEach(AutoRefreshInterval.allCases) { interval in
                        Button {
                            monitor.autoRefreshInterval = interval
                        } label: {
                            HStack {
                                Text(interval.label)
                                if monitor.autoRefreshInterval == interval {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("自动刷新", systemImage: "timer")
                }
                .help("设置自动刷新频率：\(monitor.autoRefreshInterval.label)")

                if let disk = monitor.selectedDisk {
                    Menu {
                        Button {
                            let report = monitor.generateMarkdownReport(
                                for: disk,
                                benchmark: benchmark.resultsByDiskID[disk.id]
                            )
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report, forType: .string)
                            showToast("已复制诊断报告到剪贴板")
                        } label: {
                            Label("复制 Markdown 报告", systemImage: "doc.on.clipboard")
                        }

                        Button {
                            exportReport(for: disk)
                        } label: {
                            Label("导出为 Markdown 文件...", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Label("导出报告", systemImage: "square.and.arrow.up")
                    }
                    .help("复制或导出当前硬盘的完整 S.M.A.R.T. 诊断报告")
                }

                Button {
                    monitor.refresh()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(monitor.isRefreshing)
                .help("立即重新读取所有硬盘健康状态 (⌘R)")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.1), lineWidth: 1))
                    .shadow(radius: 6, y: 2)
                    .padding(20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: toastMessage)
        .onAppear {
            if monitor.disks.isEmpty {
                monitor.refresh()
            }
        }
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toastMessage == msg {
                toastMessage = nil
            }
        }
    }

    private func exportReport(for disk: DiskDevice) {
        let report = monitor.generateMarkdownReport(
            for: disk,
            benchmark: benchmark.resultsByDiskID[disk.id]
        )
        let panel = NSSavePanel()
        panel.title = "导出 S.M.A.R.T. 诊断报告"
        panel.nameFieldStringValue = "SMART-Info-\(disk.bsdName).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try report.write(to: url, atomically: true, encoding: .utf8)
                showToast("已导出报告到 \(url.lastPathComponent)")
            } catch {
                showToast("导出失败：\(error.localizedDescription)")
            }
        }
    }
}
