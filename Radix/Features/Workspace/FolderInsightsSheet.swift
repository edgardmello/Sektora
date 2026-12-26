import SwiftUI

/// Presents the AI safety advisory for one scanned folder, observing the shared
/// `FolderInsightsModel`. The app's risk verdict is authoritative; the model only
/// explains it. Cards mirror the Clean tab's risk coloring, and each item can be
/// moved to the Trash through the standard confirmation flow (explicit action).
struct FolderInsightsSheet: View {
    let model: FolderInsightsModel
    let onStart: () -> Void
    let onCancel: () -> Void
    let onTrash: (FolderInsightsSummary.Entry) -> Void
    let isReadOnly: Bool

    @State private var question = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            privacyBanner
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 600, height: 560)
        .onExitCommand(perform: onCancel)
        .task { onStart() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Explain with AI")
                    .font(.headline)
                if !model.folderPath.isEmpty {
                    Text(verbatim: model.folderPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
            .help(Text("Close"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var privacyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: model.providerIsLocal ? "lock.shield" : "hand.raised")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: model.providerName + (model.providerIsLocal ? " · " + String(localized: "Local") : ""))
                    .font(.caption.weight(.semibold))
                Text("Sends paths, names, and sizes — never file contents.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            SettingsLink {
                Text("Settings…")
                    .font(.caption)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.4))
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle, .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Analyzing folder…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        case .ready(let result):
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    markdown(result.summary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !result.cards.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(result.cards) { card in
                                cardRow(card)
                            }
                        }
                    }
                    followUpSection
                }
                .padding(16)
            }
        case .unavailable:
            ContentUnavailableView(
                "Folder Not Available",
                systemImage: "questionmark.folder",
                description: Text("This folder is no longer part of the current scan.")
            )
        case .failed(let error):
            ContentUnavailableView {
                Label("Could Not Explain Folder", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: error.errorDescription ?? String(localized: "The AI request failed."))
            } actions: {
                Button("Try Again", action: onStart)
            }
        }
    }

    private func cardRow(_ card: FolderInsightCard) -> some View {
        HStack(alignment: .top, spacing: 10) {
            riskBadge(card.entry.risk)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: card.entry.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(verbatim: ByteCountFormatter.string(fromByteCount: card.entry.bytes, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: card.entry.detail ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let why = card.why, !why.isEmpty {
                    markdown(why)
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Button {
                onTrash(card.entry)
            } label: {
                Image(systemName: "trash")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isReadOnly || CleanupSafety.blocksManual(URL(filePath: card.entry.id)))
            .help(Text("Move to Trash"))
            .accessibilityLabel(Text("Move to Trash"))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }

    private func riskBadge(_ risk: CleanRisk) -> some View {
        Text(Self.riskLabel(risk))
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Self.riskColor(risk).opacity(0.18)))
            .foregroundStyle(Self.riskColor(risk))
    }

    @ViewBuilder
    private var followUpSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            switch model.followUpPhase {
            case .ready(let answer):
                markdown(answer)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .failed(let error):
                Text(verbatim: error.errorDescription ?? String(localized: "The AI request failed."))
                    .font(.caption)
                    .foregroundStyle(.red)
            case .loading:
                ProgressView()
                    .controlSize(.small)
            case .idle:
                EmptyView()
            }
            HStack(spacing: 8) {
                TextField("Ask a follow-up…", text: $question)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submitFollowUp)
                Button("Ask", action: submitFollowUp)
                    .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.followUpPhase == .loading)
            }
        }
    }

    private func submitFollowUp() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        model.ask(trimmed)
        question = ""
    }

    private func markdown(_ text: String) -> Text {
        let attributed = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        return Text(attributed)
    }

    static func riskLabel(_ risk: CleanRisk) -> String {
        switch risk {
        case .safe: String(localized: "Safe")
        case .review: String(localized: "Review")
        case .care: String(localized: "Care")
        }
    }

    static func riskColor(_ risk: CleanRisk) -> Color {
        switch risk {
        case .safe: .green
        case .review: .orange
        case .care: .red
        }
    }
}
