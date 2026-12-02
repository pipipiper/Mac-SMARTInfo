import SwiftUI

struct HealthGaugeCard: View {
    let disk: DiskDevice

    private var progress: Double {
        if let hp = disk.healthPercentage {
            return Double(hp) / 100.0
        }
        return disk.healthStatus == .good ? 1.0 : 0.0
    }

    var body: some View {
        VStack(spacing: 11) {
            HStack {
                Label("健康状态", systemImage: "heart.text.square.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(disk.dataSource.rawValue)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }

            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.08), lineWidth: 12)

                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [disk.healthStatus.color.opacity(0.7), disk.healthStatus.color]),
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 12, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.6), value: progress)

                VStack(spacing: 3) {
                    if let hp = disk.healthPercentage {
                        Text("\(hp)%")
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                    } else {
                        Image(systemName: disk.healthStatus.symbolName)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(disk.healthStatus.color)
                    }

                    Text(disk.healthStatus.rawValue)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)
                        .background(disk.healthStatus.color.opacity(0.15), in: Capsule())
                        .foregroundStyle(disk.healthStatus.color)
                }
            }
            .frame(width: 118, height: 118)
            .padding(.vertical, 2)

            HStack(spacing: 12) {
                if let used = disk.percentageUsed {
                    Label("已损耗 \(used)%", systemImage: "flame")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let spare = disk.availableSpare {
                    Label("备用 \(spare)%", systemImage: "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
            )
    }
}

struct TemperatureCard: View {
    let disk: DiskDevice

    private var normalizedTemp: Double {
        guard let temp = disk.temperatureCelsius else { return 0 }
        return min(1.0, max(0.0, Double(temp - 15) / 65.0))
    }

    private var tempStatusText: String {
        guard let temp = disk.temperatureCelsius else { return "暂无传感器数据" }
        if temp >= 65 { return "温度过高，建议检查散热" }
        if temp >= 50 { return "偏高，处于高负载状态" }
        if temp >= 38 { return "温热，运行正常" }
        return "凉爽，温度非常理想"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("运行温度", systemImage: "thermometer.medium")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let temp = disk.temperatureCelsius {
                    Text("\(DiskFormatters.celsiusToFahrenheit(temp)) °F")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let temp = disk.temperatureCelsius {
                    Text("\(temp)")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(disk.temperatureColor)
                    Text("°C")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(disk.temperatureColor.opacity(0.85))
                } else {
                    Text("--")
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text("°C")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                            .frame(height: 7)
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.16, green: 0.72, blue: 0.42),
                                        Color(red: 0.20, green: 0.62, blue: 0.95),
                                        Color(red: 0.95, green: 0.62, blue: 0.12),
                                        Color(red: 0.90, green: 0.24, blue: 0.25)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(8, geo.size.width * normalizedTemp), height: 7)
                            .animation(.easeOut(duration: 0.5), value: normalizedTemp)
                    }
                }
                .frame(height: 7)

                Text(tempStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if !disk.temperatureSensors.isEmpty {
                Divider()
                HStack(spacing: 6) {
                    ForEach(disk.temperatureSensors.prefix(3)) { sensor in
                        HStack(spacing: 4) {
                            Text(sensor.name)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("\(sensor.celsius)°C")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
        )
    }
}
