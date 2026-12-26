import Combine
import Foundation

/// Persists the user-marked primary location per project family.
nonisolated final class ProjectsPrimaryStore {
    nonisolated static let storageKey = "projectsPrimaryMarks"
    private let defaults: UserDefaults

    nonisolated init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    nonisolated func load() -> [String: URL] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let raw = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        var result: [String: URL] = [:]
        for (key, path) in raw { result[key] = URL(fileURLWithPath: path) }
        return result
    }

    nonisolated func save(_ marks: [String: URL]) {
        let raw = marks.mapValues { $0.path }
        if let data = try? JSONEncoder().encode(raw) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

/// Owns the Projects inspection area. Discovery runs in the background with
/// progress and cancellation; results are grouped into families. This first
/// version is inspection-only: it never moves, repairs or deletes a project.
@MainActor
final class ProjectsModel: ObservableObject {
    @Published private(set) var families: [ProjectFamily] = []
    @Published private(set) var buildBackups: [BuildBackupCandidate] = []
    @Published private(set) var coverageIssues: [String] = []
    @Published private(set) var isScanning = false
    @Published private(set) var examinedDirectories = 0
    @Published private(set) var scannedAt: Date?
    @Published var selectedFamilyID: String?
    @Published private(set) var roots: [URL] = []
    @Published private(set) var suggestedOrca: URL?

    let devRootsStore: CleanDevRootsStore
    let primaryStore: ProjectsPrimaryStore
    let fixtureHome: URL?
    private var scanTask: Task<Void, Never>?

    init(devRootsStore: CleanDevRootsStore = CleanDevRootsStore(), primaryStore: ProjectsPrimaryStore = ProjectsPrimaryStore(),
         fixtureHome: URL? = nil) {
        self.fixtureHome = fixtureHome
        self.devRootsStore = devRootsStore
        self.primaryStore = primaryStore
        self.roots = devRootsStore.load()
    }

    deinit {
        scanTask?.cancel()
    }

    var selectedFamily: ProjectFamily? {
        families.first { $0.id == selectedFamilyID }
    }

    var brokenWorktreeCount: Int {
        families.reduce(0) { $0 + $1.brokenWorktrees.count }
    }

    /// Runs discovery in the background, replacing any in-flight scan.
    func refresh() {
        scanTask?.cancel()
        isScanning = true
        examinedDirectories = 0
        let roots = devRootsStore.load()
        self.roots = roots
        let marks = primaryStore.load()
        let fixture = fixtureHome != nil
        let runner = fixture ? nil : GitRepositoryScanner.gitStatusRunner()
        scanTask = Task { [weak self] in
            let processes = await Task.detached(priority: .utility) { fixture ? [] : SystemProcessList.allProcesses() }.value
            let result = try? await GitRepositoryScanner.discover(roots: roots, processes: processes, statusRunner: runner) { count in
                Task { @MainActor in
                    guard let self, self.isScanning else { return }
                    self.examinedDirectories = count
                }
            }
            guard let self, !Task.isCancelled else { return }
            if let result {
                self.families = ProjectGrouping.families(from: result.facts, userPrimaryMarks: marks)
                self.buildBackups = result.buildBackups.sorted { $0.allocatedSize > $1.allocatedSize }
                self.coverageIssues = result.coverageIssues
                self.scannedAt = Date()
                if self.selectedFamilyID == nil { self.selectedFamilyID = self.families.first?.id }
            }
            self.isScanning = false
        }
    }

    func cancel() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    /// Marks the official primary location for a family (persisted).
    func markPrimary(_ family: ProjectFamily, path: URL) {
        var marks = primaryStore.load()
        marks[family.id] = path
        primaryStore.save(marks)
        let allFacts = families.flatMap { $0.copies }
        families = ProjectGrouping.families(from: allFacts, userPrimaryMarks: marks)
    }

    // MARK: - Roots (reuses the Clean developer-roots mechanism)

    func syncRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) async {
        roots = devRootsStore.load()
        let home = fixtureHome ?? home
        suggestedOrca = await Task.detached(priority: .utility) { CleanDevRoots.orcaRoot(home: home) }.value
    }

    func addRoot(_ url: URL) {
        if let fixtureHome, !url.resolvingSymlinksInPath().path.hasPrefix(fixtureHome.path + "/") { return }
        var current = devRootsStore.load().map { $0.path }
        current.append(url.path)
        roots = CleanDevRoots.normalized(current)
        devRootsStore.save(roots)
    }

    func removeRoot(_ url: URL) {
        roots = CleanDevRoots.normalized(devRootsStore.load().filter { $0.path != url.path }.map { $0.path })
        devRootsStore.save(roots)
    }

    /// Adds the common development folders that actually exist on this Mac.
    func suggestRoots() async {
        let home = fixtureHome ?? FileManager.default.homeDirectoryForCurrentUser
        let suggestions = await Task.detached(priority: .utility) {
            CleanDevRoots.suggestedRoots(home: home).filter { url in
                guard url.lastPathComponent != "orca",
                      let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
                return values.isDirectory == true && values.isSymbolicLink == false
            }
        }.value
        roots = CleanDevRoots.normalized((devRootsStore.load() + suggestions).map(\.path))
        devRootsStore.save(roots)
    }

    /// Removes the user's primary mark, falling back to the suggested primary.
    func clearPrimary(_ family: ProjectFamily) {
        var marks = primaryStore.load()
        marks[family.id] = nil
        primaryStore.save(marks)
        let allFacts = families.flatMap { $0.copies }
        families = ProjectGrouping.families(from: allFacts, userPrimaryMarks: marks)
    }
}
