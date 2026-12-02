import SwiftUI

struct DiskSidebarView: View {
    @ObservedObject var monitor: DiskMonitorService

    private var timeFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }

    var body: some View {
        VStack(spacing: 0) {
            List(monitor.disks, selection: $monitor.selectedDiskID) { disk in
                DiskSidebarRow(disk: disk)
                    .tag(disk.id)
                    .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
            }
            .listStyle(.sidebar)
            .overlay {
                if monitor.disks.isEmpty && !monitor.isRefreshing {
                    ContentUnavailableView(
                        "未检测到物理硬盘",
                        systemImage: "externaldrive.badge.questionmark",
                        description: Text("请点击右上角刷新按钮重试")
                    )
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(monitor.isRefreshing ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                    Text(monitor.isRefreshing ? "正在读取硬盘数据..." : "已发现 \(monitor.disks.count) 块物理硬盘")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                if let date = monitor.lastRefreshedAt {
                    Text("上次更新：\(timeFormatter.string(from: date))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
        }
        .navigationSplitViewColumnWidth(min: 235, ideal: 265, max: 320)
    }
}

private struct DiskSidebarRow: View {
    let disk: DiskDevice

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: disk.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(disk.isInternal ? Color.accentColor : Color.secondary)
                    .frame(width: 34, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )

                Circle()
                    .fill(disk.healthStatus.color)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(disk.model)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 5) {
                    Text(DiskFormatters.formatCapacity(disk.capacityBytes))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(disk.locationLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(disk.bsdName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 3) {
                if let temp = disk.temperatureCelsius {
                    Text("\(temp)°C")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(disk.temperatureColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(disk.temperatureColor)
                }

                if let hp = disk.healthPercentage {
                    Text("\(hp)%")
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(disk.healthStatus.color)
                } else {
                    Text(disk.healthStatus.rawValue)
                        .font(.caption2)
                        .foregroundStyle(disk.healthStatus.color)
                }
            }
        }
        .padding(.vertical, 3)
    }
}
