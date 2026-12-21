import Foundation

/// Where CoreSpotlight keeps the document-processing journals that macOS 26
/// keeps appending instead of replacing the finished ones. Spotlight rebuilds
/// them from indexed documents, so removing one only costs a re-index.
nonisolated enum SpotlightJournals {
    nonisolated static let location = "Library/Metadata/CoreSpotlight/DocumentProcessing/PipelineStorage"

    nonisolated static func root(_ home: URL) -> URL {
        home.appendingPathComponent(location)
    }

    /// `<root>/<pipeline>/Journals`, nothing shallower or deeper.
    nonisolated static func isJournalsFolder(_ url: URL) -> Bool {
        let pipeline = url.deletingLastPathComponent().standardizedFileURL
        return url.standardizedFileURL.lastPathComponent == "Journals"
            && !pipeline.lastPathComponent.isEmpty
            && pipeline.deletingLastPathComponent().path.hasSuffix("/" + location)
    }
}
