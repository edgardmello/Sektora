import SwiftUI

/// Live system statistics: CPU, memory, GPU, storage, network and battery,
/// plus the processes using the most memory.
struct MonitorView: View {
    @ObservedObject var model: SystemMonitorModel
    let clean: CleanModel
    let openClean: () -> Void
    let close: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 280, maximum: 420), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let snapshot = model.snapshot {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Recommendations", systemImage: "lightbulb").font(.headline)
                                CleanupSuggestionButton(clean: clean, open: openClean)
                                if let first = snapshot.topProcesses.first {
                                    Button {
                                        reader.scrollTo("processes", anchor: .top)
                                    } label: {
                                        Label(String(localized: "Review memory usage") + " · " + first.name
                                              + " · " + RadixFormatters.size(first.residentBytes), systemImage: "memorychip")
                                    }
                                }
                                if snapshot.wifi.weakSignal {
                                    Label("Weak Wi-Fi signal. Move closer to the router.", systemImage: "wifi.exclamationmark")
                                        .foregroundStyle(.orange)
                                }
                            }
                            .buttonStyle(.link)
                            LazyVGrid(columns: columns, spacing: 12) {
                                cpuCard(snapshot)
                                memoryCard(snapshot)
                                gpuCard(snapshot)
                                storageCard(snapshot)
                                networkCard(snapshot)
                                batteryCard(snapshot)
                            }
                            processesSection(snapshot).id("processes")
                        }
                        .padding(16)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Sampling system activity…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(WorkspaceTool.systemMonitor.title)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: WorkspaceTool.systemMonitor.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(WorkspaceTool.systemMonitor.title)
                    .font(.headline)
                Text(WorkspaceTool.systemMonitor.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.isRunning {
                HStack(spacing: 5) {
                    Circle()
                        .fill(.green)
                        .frame(width: 7, height: 7)
                    Text("Live")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .help(String(localized: "Back to scan workspace", comment: "Tooltip for closing a tool view."))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Metric cards

    private func cpuCard(_ snapshot: SystemMonitorSnapshot) -> some View {
        MonitorCard(title: String(localized: "CPU", comment: "System monitor card title."), symbolName: "cpu") {
            MetricValue(percentText(snapshot.cpuUsage))
            MonitorSparkline(values: model.history.cpu, maxValue: 1, color: .blue)
                .frame(height: 34)
            Text(
                String(
                    format: String(localized: "%lld cores · load %.2f", comment: "CPU detail: core count and 1-minute load average."),
                    locale: .current,
                    snapshot.cpuCoreCount,
                    snapshot.loadAverage ?? 0
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func memoryCard(_ snapshot: SystemMonitorSnapshot) -> some View {
        MonitorCard(title: String(localized: "Memory", comment: "System monitor card title."), symbolName: "memorychip") {
            MetricValue(snapshot.availableText)
            Text(String(localized: "Available memory (estimated)")).font(.caption).foregroundStyle(.secondary)
            ProgressView(value: snapshot.memoryUsedFraction)
                .accessibilityLabel(Text("Memory"))
                .tint(.purple)
            if snapshot.memoryTotal > 0 {
                Text(RadixFormatters.size(snapshot.memoryUsed) + " " + String(
                    format: String(localized: "of %@ · %@ cached"),
                    RadixFormatters.size(snapshot.memoryTotal), RadixFormatters.size(snapshot.memoryCached)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Release unused Sektora memory") {
                Task { await model.releaseUnusedMemory() }
            }
            .controlSize(.small)
            .disabled(model.releasing)
            if let bytes = model.releasedBytes {
                Text(String(format: String(localized: "Last release: %@"), RadixFormatters.size(bytes)))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func gpuCard(_ snapshot: SystemMonitorSnapshot) -> some View {
        MonitorCard(title: String(localized: "GPU", comment: "System monitor card title."), symbolName: "display") {
            MetricValue(percentText(snapshot.gpuUsage))
            if let usage = snapshot.gpuUsage {
                ProgressView(value: usage)
                    .tint(.orange)
            } else {
                Text("Usage unavailable on this Mac")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func storageCard(_ snapshot: SystemMonitorSnapshot) -> some View {
        MonitorCard(title: String(localized: "Storage", comment: "System monitor card title for the startup disk."), symbolName: "internaldrive") {
            MetricValue(
                String(
                    format: String(localized: "%@ free", comment: "Storage card headline: available space on the startup disk."),
                    locale: .current,
                    RadixFormatters.size(snapshot.diskAvailable)
                )
            )
            ProgressView(value: snapshot.diskUsedFraction)
                .tint(.teal)
            Text(
                String(
                    format: String(localized: "of %@ · read %@/s · write %@/s", comment: "Storage detail: total capacity and current read/write rates."),
                    locale: .current,
                    RadixFormatters.size(snapshot.diskTotal),
                    rateText(snapshot.diskReadRate),
                    rateText(snapshot.diskWriteRate)
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func networkCard(_ snapshot: SystemMonitorSnapshot) -> some View {
        MonitorCard(title: String(localized: "Network", comment: "System monitor card title."), symbolName: "network") {
            HStack(spacing: 16) {
                Label(rateText(snapshot.networkReceivedRate), systemImage: "arrow.down")
                Label(rateText(snapshot.networkSentRate), systemImage: "arrow.up")
            }
            .font(.title3.monospacedDigit())
            MonitorSparkline(values: model.history.networkReceived, maxValue: nil, color: .green)
                .frame(height: 34)
            Text("Received and sent across all interfaces")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            Label(snapshot.wifi.summary, systemImage: "wifi")
                .font(.callout.monospacedDigit())
            if case .connected(let channel, _, let rate) = snapshot.wifi {
                Text(String(format: String(localized: "Channel %lld"), channel)
                     + (rate.map { " · " + String(format: String(localized: "Link: %lld Mbps"), $0) } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func batteryCard(_ snapshot: SystemMonitorSnapshot) -> some View {
        MonitorCard(title: String(localized: "Battery", comment: "System monitor card title."), symbolName: "battery.100percent") {
            if let battery = snapshot.battery, battery.hasBattery {
                MetricValue("\(Int(battery.percent.rounded()))%")
                ProgressView(value: min(max(battery.percent / 100, 0), 1))
                    .tint(battery.percent <= 20 ? .red : .green)
                Text(batteryStatusText(battery))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                MetricValue("—")
                Text("No internal battery")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func processesSection(_ snapshot: SystemMonitorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Top Processes by Memory")
                .font(.headline)
            Table(snapshot.topProcesses) {
                TableColumn(String(localized: "Process", comment: "Process table column.")) { process in
                    Text(process.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                TableColumn(String(localized: "PID", comment: "Process table column for the process identifier.")) { process in
                    Text(verbatim: "\(process.pid)")
                        .monospacedDigit()
                }
                .width(60)
                TableColumn(String(localized: "Memory", comment: "Process table column for resident memory.")) { process in
                    Text(RadixFormatters.size(process.residentBytes))
                        .monospacedDigit()
                }
                .width(90)
                TableColumn(String(localized: "CPU", comment: "Process table column for CPU percent.")) { process in
                    Text(process.cpuPercent.map { "\(Int($0.rounded()))%" } ?? "—")
                        .monospacedDigit()
                }
                .width(60)
            }
            .frame(minHeight: 260)
        }
    }

    // MARK: - Formatting helpers

    private func percentText(_ fraction: Double?) -> String {
        guard let fraction else { return "—" }
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    private func rateText(_ rate: Double?) -> String {
        guard let rate else { return "—" }
        return RadixFormatters.size(Int64(rate))
    }

    private func batteryStatusText(_ battery: BatterySample) -> String {
        if battery.isCharging {
            return String(localized: "Charging", comment: "Battery state shown while charging.")
        }
        if battery.isOnACPower {
            return String(localized: "On AC power", comment: "Battery state when connected to power and not charging.")
        }
        if let minutes = battery.timeToEmptyMinutes {
            return String(
                format: String(localized: "%lld min remaining", comment: "Estimated battery runtime in minutes."),
                locale: .current,
                minutes
            )
        }
        return String(localized: "On battery", comment: "Battery state when running on battery power.")
    }
}

// MARK: - Shared pieces

private struct MonitorCard<Content: View>: View {
    let title: String
    let symbolName: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbolName)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
    }
}

private struct MetricValue: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.title2.monospacedDigit())
            .fontWeight(.semibold)
    }
}

/// Minimal line chart for rolling monitor history.
struct MonitorSparkline: View {
    let values: [Double]
    /// Fixed upper bound; when nil the series maximum is used.
    let maxValue: Double?
    let color: Color

    var body: some View {
        Canvas { context, size in
            guard values.count > 1, size.width > 0, size.height > 0 else { return }
            let upperBound = max(maxValue ?? values.max() ?? 1, 0.0001)
            var path = Path()
            for (index, value) in values.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
                let y = size.height * (1 - CGFloat(min(max(value / upperBound, 0), 1)))
                let point = CGPoint(x: x, y: y)
                if index == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
            context.stroke(path, with: .color(color), lineWidth: 1.5)
        }
    }
}
extension SystemMonitorSnapshot {
    var availableText: String { memoryAvailable.map { RadixFormatters.size($0) } ?? "—" }
}

extension WiFiLink {
    var summary: String {
        switch self {
        case .unavailable: String(localized: "Wi-Fi unavailable")
        case .off: String(localized: "Wi-Fi off")
        case .disconnected: String(localized: "Wi-Fi disconnected")
        case .connected(_, let signal, _): "Wi-Fi" + (signal.map { " · " + String($0) + " dBm" } ?? "")
        }
    }
}

struct CleanupSuggestionButton: View {
    @ObservedObject var clean: CleanModel
    let open: () -> Void

    var body: some View {
        Button {
            if let suggestion = clean.suggestion {
                clean.expandedCategory = suggestion.category
            } else if !clean.isScanning {
                clean.refresh()
            }
            open()
        } label: {
            if let suggestion = clean.suggestion {
                Label(String(format: String(localized: "Review %@ · estimated %@"), suggestion.category.title,
                             RadixFormatters.size(suggestion.bytes)), systemImage: "internaldrive")
            } else {
                Label(clean.isScanning ? String(localized: "Scanning cleanable data…")
                      : String(localized: "Scan for removable caches"), systemImage: "magnifyingglass")
            }
        }
        .disabled(clean.isCleaning)
    }
}
