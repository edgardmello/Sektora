import AppKit
import SwiftUI

/// Compact menu bar panel with live system health and an AI storage summary.
struct MenuBarHealthView: View {
    @ObservedObject var appModel: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HealthPanel(monitor: appModel.systemMonitor, aiUsage: appModel.aiUsage, clean: appModel.clean) { tool in
            appModel.selectTool(tool)
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

struct HealthPanel: View {
    @ObservedObject var monitor: SystemMonitorModel
    @ObservedObject var aiUsage: AIUsageModel
    let clean: CleanModel
    let openTool: (WorkspaceTool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sektora Health")
                    .font(.headline)
                Spacer()
                if monitor.isRunning {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.green)
                            .frame(width: 6, height: 6)
                        Text("Live")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let snapshot = monitor.snapshot {
                VStack(spacing: 6) {
                    healthRow(
                        "CPU",
                        symbolName: "cpu",
                        value: percentText(snapshot.cpuUsage)
                    )
                    healthRow(
                        "Memory",
                        symbolName: "memorychip",
                        value: "\(RadixFormatters.size(snapshot.memoryUsed)) / \(RadixFormatters.size(snapshot.memoryTotal))"
                    )
                    healthRow("Available memory (estimated)", symbolName: "memorychip", value: snapshot.availableText)
                    Label(snapshot.wifi.summary, systemImage: "wifi").font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    healthRow(
                        "GPU",
                        symbolName: "display",
                        value: percentText(snapshot.gpuUsage)
                    )
                    healthRow(
                        "Storage",
                        symbolName: "internaldrive",
                        value: String(
                            format: String(localized: "%@ free", comment: "Storage card headline: available space on the startup disk."),
                            locale: .current,
                            RadixFormatters.size(snapshot.diskAvailable)
                        )
                    )
                    healthRow(
                        "Network",
                        symbolName: "network",
                        value: "↓ \(rateText(snapshot.networkReceivedRate))  ↑ \(rateText(snapshot.networkSentRate))"
                    )
                    if let battery = snapshot.battery, battery.hasBattery {
                        healthRow(
                            "Battery",
                            symbolName: battery.isCharging ? "battery.100percent.bolt" : "battery.75percent",
                            value: "\(Int(battery.percent.rounded()))%"
                        )
                    }
                }
            } else {
                Text("Sampling system activity…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()
            CleanupSuggestionButton(clean: clean) { openTool(.clean) }
                .buttonStyle(.link)
                .font(.callout)

            VStack(alignment: .leading, spacing: 4) {
                Label("AI Usage", systemImage: "sparkles")
                    .font(.subheadline)
                if let aiSnapshot = aiUsage.snapshot {
                    Text(
                        String(
                            format: String(localized: "%@ across AI tools · %lld running", comment: "Menu bar AI summary: total AI storage and number of running tools."),
                            locale: .current,
                            RadixFormatters.size(aiSnapshot.totalAllocatedSize),
                            aiSnapshot.runningToolCount
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if aiUsage.isScanning {
                    Text("Measuring AI tool storage…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No AI tool data yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    openTool(.aiUsage)
                } label: {
                    Label("AI Usage", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    openTool(.systemMonitor)
                } label: {
                    Label("Monitor", systemImage: "gauge.with.dots.needle.67percent")
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            aiUsage.refresh()
        }
    }

    private func healthRow(_ title: LocalizedStringKey, symbolName: String, value: String) -> some View {
        HStack {
            Label(title, systemImage: symbolName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 128, alignment: .leading)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func percentText(_ fraction: Double?) -> String {
        guard let fraction else { return "—" }
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    private func rateText(_ rate: Double?) -> String {
        guard let rate else { return "—" }
        return RadixFormatters.size(Int64(rate))
    }
}