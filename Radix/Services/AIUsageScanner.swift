import Foundation

nonisolated struct AIUsageLocation: Equatable, Identifiable, Sendable {
    let toolID: String
    let url: URL
    let category: AIUsageCategory
    let allocatedSize: Int64
    let fileCount: Int
    var preview: CleanupPreview?
    var isIncomplete = false

    nonisolated init(toolID: String, url: URL, category: AIUsageCategory, allocatedSize: Int64, fileCount: Int) {
        self.toolID = toolID
        self.url = url
        self.category = category
        self.allocatedSize = allocatedSize
        self.fileCount = fileCount
    }

    nonisolated var id: String { url.path }
}

nonisolated enum AIProcessKind: String, Equatable, Sendable {
    case tool
    case mcp
}

nonisolated struct AIRunningProcess: Equatable, Identifiable, Sendable {
    let pid: Int32
    let name: String
    let toolID: String
    let listeningPorts: [Int]
    let residentBytes: UInt64
    let cpuTimeNanos: UInt64
    let cpuPercent: Double?
    let kind: AIProcessKind

    nonisolated init(
        pid: Int32,
        name: String,
        toolID: String,
        listeningPorts: [Int],
        residentBytes: UInt64 = 0,
        cpuTimeNanos: UInt64 = 0,
        cpuPercent: Double? = nil,
        kind: AIProcessKind = .tool
    ) {
        self.pid = pid
        self.name = name
        self.toolID = toolID
        self.listeningPorts = listeningPorts
        self.residentBytes = residentBytes
        self.cpuTimeNanos = cpuTimeNanos
        self.cpuPercent = cpuPercent
        self.kind = kind
    }

    nonisolated var id: Int32 { pid }
}

nonisolated struct AIToolUsage: Equatable, Identifiable, Sendable {
    let definition: AIToolDefinition
    /// Existing locations, measured. May include nested paths (for example an
    /// app-data root and its cache subfolders); totals avoid double counting.
    let locations: [AIUsageLocation]
    let processes: [AIRunningProcess]
    /// Per-model breakdown when the tool exposes one (currently Ollama).
    let models: [AIModelEntry]

    nonisolated init(
        definition: AIToolDefinition,
        locations: [AIUsageLocation],
        processes: [AIRunningProcess],
        models: [AIModelEntry] = []
    ) {
        self.definition = definition
        self.locations = locations
        self.processes = processes
        self.models = models
    }

    nonisolated var id: String { definition.id }
    nonisolated var isRunning: Bool { !processes.isEmpty }
    nonisolated var totalAllocatedSize: Int64 {
        AIUsageScanner.nonNestedTotal(of: locations)
    }
}

nonisolated struct AIUsageSnapshot: Equatable, Sendable {
    let tools: [AIToolUsage]
    let scannedAt: Date
    /// MCP servers that do not belong to a catalog tool.
    let mcpProcesses: [AIRunningProcess]

    let reclaim: CleanReclaimIndex
    let isIncomplete: Bool

    nonisolated init(tools: [AIToolUsage], scannedAt: Date, mcpProcesses: [AIRunningProcess] = [],
                     reclaim: CleanReclaimIndex = .empty, isIncomplete: Bool = false) {
        self.reclaim = reclaim
        self.isIncomplete = isIncomplete
        self.tools = tools
        self.scannedAt = scannedAt
        self.mcpProcesses = mcpProcesses
    }

    nonisolated var totalAllocatedSize: Int64 {
        AIUsageScanner.nonNestedTotal(of: tools.flatMap(\.locations))
    }

    nonisolated var runningToolCount: Int {
        tools.filter(\.isRunning).count
    }

    nonisolated var runningProcesses: [AIRunningProcess] {
        tools.flatMap(\.processes) + mcpProcesses
    }

    nonisolated var totalResidentBytes: UInt64 {
        runningProcesses.reduce(UInt64(0)) { $0 + $1.residentBytes }
    }

    nonisolated var totalCPUPercent: Double {
        runningProcesses.reduce(0) { $0 + ($1.cpuPercent ?? 0) }
    }

    nonisolated var aiListeningPortCount: Int {
        Set(runningProcesses.flatMap(\.listeningPorts)).count
    }

    nonisolated func totalSize(ofCategory category: AIUsageCategory) -> Int64 {
        AIUsageScanner.nonNestedTotal(of: tools.flatMap(\.locations).filter { $0.category == category })
    }
}

nonisolated enum AIUsageScanner {
    /// Sums allocated sizes while skipping locations nested inside another
    /// measured location, including parents shared across multiple tools.
    nonisolated static func nonNestedTotal(of locations: [AIUsageLocation]) -> Int64 {
        CleanReclaimIndex.nonOverlapping(locations, url: \.url)
            .reduce(0) { ScanIntegerMath.saturatingAdd($0, $1.allocatedSize) }
    }

    /// Measures AI tool storage and matches running processes. Safe to call
    /// from a detached task; checks cancellation between directories.
    @concurrent
    nonisolated static func scan(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        processes: [SystemProcessInfo]? = nil,
        environment: [String: String]? = nil,
        customPaths: [URL] = []
    ) async throws -> AIUsageSnapshot {
        let liveHome = home == FileManager.default.homeDirectoryForCurrentUser
        let runningProcesses = processes ?? (liveHome ? SystemProcessList.allProcesses() : [])
        let env = environment ?? (liveHome ? AIUsageOverrides.liveEnvironment() : [:])
        let classifyResult = matchAndClassify(runningProcesses)
        let matches = classifyResult.tools

        // Resolve the entire inventory first. A custom model location can
        // overlap a catalog cache, including via System/Data aliases.
        typealias Request = (tool: String, category: AIUsageCategory, url: URL, configured: Bool)
        var requests: [Request] = []
        for definition in AIToolCatalog.tools {
            try Task.checkCancellation()
            let override = AIUsageOverrides.modelsDirectory(toolID: definition.id, home: home, environment: env)
                ?? AIUsageConfigOverrides.modelsDirectory(toolID: definition.id, home: home)
            for location in definition.locations {
                let standard = AIToolCatalog.resolveURL(for: location, home: home)
                let url = location.category == .models ? override ?? standard : standard
                requests.append((definition.id, location.category, url, location.category == .models && override != nil))
            }
        }
        for url in AIUsageCustomPaths.normalized(customPaths) {
            requests.append((AIToolCatalog.customDefinition.id, .models, url, true))
        }
        let modelRoots = requests.filter { $0.category == .models }.map(\.url)
        let policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [],
                                       protectedLocations: TrashSafetyPolicy.includingResolvedAliases(modelRoots))
        let ggufRoots = Set(requests.compactMap { request -> String? in
            guard request.category == .models,
                  request.tool == AIToolCatalog.customDefinition.id ||
                  AIToolCatalog.tool(id: request.tool)?.modelLayout == .ggufTree else { return nil }
            return CleanupSafety.canonical(request.url)
        })
        var ggufModels: [String: [AIModelEntry]] = [:]
        var incomplete = false
        var measured: [String: DirectorySizeMeasurer.Measurement] = [:]
        var reclaims: [URL: ItemReclaim] = [:]
        var byTool: [String: [AIUsageLocation]] = [:]
        // Measure leaves first. A parent incorporates completed child totals
        // at the directory boundary, avoiding a second pass through its files.
        let ordered = requests.map { (request: $0, key: CleanupSafety.canonical($0.url)) }
            .sorted { $0.key.count > $1.key.count }
        for (request, key) in ordered {
            try Task.checkCancellation()
            let url = request.url
            guard let path = CleanupPreview.safePath(url) else { incomplete = true; continue }
            var status = stat()
            guard fstatat(AT_FDCWD, path, &status, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
                if errno != ENOENT || request.configured { incomplete = true }
                continue
            }
            guard status.st_mode & S_IFMT == S_IFDIR else { incomplete = true; continue }
            if byTool[request.tool]?.contains(where: { CleanupSafety.canonical($0.url) == key }) == true { continue }
            let nested = measured.filter { $0.key.hasPrefix(key + "/") }
            let candidate = request.category == .caches && nested.isEmpty && !policy.overlapsModels(url)
            var tally = candidate ? ReclaimTally() : nil
            let measurement: DirectorySizeMeasurer.Measurement
            if let existing = measured[key] {
                measurement = existing
            } else {
                let modelParents = ggufRoots.filter { key == $0 || key.hasPrefix($0 + "/") }
                measurement = try DirectorySizeMeasurer.measure(url, tally: &tally, nested: nested) { file in
                    // Keep GGUF metadata from this pass, including when two
                    // providers share the same folder or one contains another.
                    guard !modelParents.isEmpty, file.path.suffix(5).lowercased() == ".gguf" else { return }
                    let filePath = file.path.split(separator: "/")
                    let depth = CleanupSafety.canonical(file.url).split(separator: "/").count
                    for parent in modelParents {
                        let name = filePath.suffix(max(0, depth - parent.split(separator: "/").count))
                        guard !name.isEmpty, !name.contains(where: { $0.hasPrefix(".") }) else { continue }
                        ggufModels[parent, default: []].append(AIModelEntry(
                            name: name.joined(separator: "/"), allocatedSize: file.allocatedSize, modifiedAt: file.modifiedAt
                        ))
                    }
                }
                measured[key] = measurement
                if let tally { reclaims[url] = tally.finish() }
            }
            var item = AIUsageLocation(toolID: request.tool, url: url, category: request.category,
                                       allocatedSize: measurement.allocatedSize, fileCount: measurement.fileCount)
            item.isIncomplete = !measurement.isComplete
            incomplete = incomplete || item.isIncomplete
            if measurement.isComplete, reclaims[url] != nil, candidate,
               processes != nil || !runningProcesses.isEmpty,
               AIUsageCleanup.canTrash(item, toolRunning: false), !BuildArtifactScanner.hasRepositoryAncestor(url) {
                item.preview = CleanupPreview.capture(url)
            }
            byTool[request.tool, default: []].append(item)
        }

        var tools: [AIToolUsage] = []
        for definition in AIToolCatalog.tools + [AIToolCatalog.customDefinition] {
            try Task.checkCancellation()
            let locations = (byTool[definition.id] ?? []).sorted { $0.allocatedSize > $1.allocatedSize }
            let toolProcesses = matches[definition.id] ?? []
            guard !locations.isEmpty || !toolProcesses.isEmpty else { continue }
            var models: [AIModelEntry] = []
            if let layout = definition.modelLayout {
                let roots = locations.filter { $0.category == .models }
                for root in CleanReclaimIndex.nonOverlapping(roots, url: \.url) {
                    switch layout {
                    case .ggufTree: models += ggufModels[CleanupSafety.canonical(root.url)] ?? []
                    case .ollamaManifests: models += OllamaModelScanner.models(modelsDirectory: root.url)
                    }
                }
                models.sort { $0.allocatedSize > $1.allocatedSize }
            }
            tools.append(AIToolUsage(definition: definition, locations: locations, processes: toolProcesses, models: models))
        }
        tools.sort { $0.totalAllocatedSize > $1.totalAllocatedSize }
        return AIUsageSnapshot(tools: tools, scannedAt: Date(), mcpProcesses: classifyResult.mcp,
                               reclaim: CleanReclaimIndex(reclaims), isIncomplete: incomplete)
    }

    /// Assigns each process to one tool. Path evidence wins over name evidence
    /// so shared names (Claude desktop vs. Claude Code) resolve to the right tool.
    nonisolated static func matchProcesses(
        _ processes: [SystemProcessInfo]
    ) -> [String: [AIRunningProcess]] {
        matchAndClassify(processes).tools
    }

    /// Matches catalog tools and collects MCP servers separately, attaching
    /// resident memory and cumulative CPU time to every matched process.
    nonisolated static func matchAndClassify(
        _ processes: [SystemProcessInfo]
    ) -> (tools: [String: [AIRunningProcess]], mcp: [AIRunningProcess]) {
        var matches: [String: [AIRunningProcess]] = [:]
        var mcp: [AIRunningProcess] = []
        for process in processes {
            let candidates = AIToolCatalog.matchingTools(
                processName: process.name,
                executablePath: process.executablePath
            )
            let isMCP = isMCPProcess(name: process.name, path: process.executablePath)
            guard !candidates.isEmpty || isMCP else { continue }
            let pathLowercased = process.executablePath.lowercased()
            let tool = candidates.first { candidate in
                !pathLowercased.isEmpty
                    && candidate.pathFragments.contains { pathLowercased.contains($0) }
            } ?? candidates.first
            let ports = SystemProcessList.listeningTCPPorts(pid: process.pid)
            let usage = SystemProcessList.resourceUsage(pid: process.pid)
            let displayName = process.name.isEmpty ? process.executablePath : process.name
            if let tool {
                matches[tool.id, default: []].append(
                    AIRunningProcess(
                        pid: process.pid,
                        name: displayName,
                        toolID: tool.id,
                        listeningPorts: ports,
                        residentBytes: usage?.residentBytes ?? 0,
                        cpuTimeNanos: usage?.cpuTimeNanos ?? 0,
                        kind: isMCP ? .mcp : .tool
                    )
                )
            } else {
                mcp.append(
                    AIRunningProcess(
                        pid: process.pid,
                        name: displayName,
                        toolID: "mcp",
                        listeningPorts: ports,
                        residentBytes: usage?.residentBytes ?? 0,
                        cpuTimeNanos: usage?.cpuTimeNanos ?? 0,
                        kind: .mcp
                    )
                )
            }
        }
        mcp.sort { $0.residentBytes > $1.residentBytes }
        return (matches, mcp)
    }

    /// Heuristic: an "mcp" token in the process name, the executable file
    /// name or its parent folder (ha-mcp, ghidra-mcp, ha_mcp.stdio_…,
    /// mcp-for-blender), or an "mcp-server" path segment for interpreters
    /// running a server script (node …/mcp-server-github/dist/index.js).
    nonisolated static func isMCPProcess(name: String, path: String) -> Bool {
        func hasMCPToken(_ text: String) -> Bool {
            text.lowercased()
                .split { !$0.isLetter && !$0.isNumber }
                .contains("mcp")
        }
        if hasMCPToken(name) { return true }
        let lowercased = path.lowercased()
        if lowercased.contains("mcp-server") || lowercased.contains("mcp_server") { return true }
        return lowercased.split(separator: "/").suffix(2).contains { hasMCPToken(String($0)) }
    }
}

/// Measures the allocated size of a directory tree without following symlinks.
nonisolated enum DirectorySizeMeasurer {
    nonisolated struct Measurement: Equatable, Sendable {
        let allocatedSize: Int64
        let fileCount: Int
        let isComplete: Bool
    }

    nonisolated static func measure(_ url: URL) throws -> Measurement {
        var tally: ReclaimTally?
        return try measure(url, tally: &tally)
    }

    /// Also feeds every file to `tally` when it is non-nil.
    nonisolated static func measure(
        _ url: URL, tally: inout ReclaimTally?, nested: [String: Measurement] = [:],
        observe: (CleanTreeWalker.File) -> Void = { _ in }
    ) throws -> Measurement {
        var rootStatus = stat()
        let hasRootStatus = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &rootStatus) == 0
        }
        var allocatedSize: Int64 = hasRootStatus ? Int64(rootStatus.st_blocks) * 512 : 0
        var fileCount = 0
        var complete = hasRootStatus
        try CleanTreeWalker.walk(url, tick: { try Task.checkCancellation() }, shouldDescend: { parent, name in
            guard !nested.isEmpty else { return true }
            let child = URL(filePath: parent + "/" + name, directoryHint: .isDirectory)
            guard let measurement = nested[CleanupSafety.canonical(child)] else { return true }
            allocatedSize = ScanIntegerMath.saturatingAdd(allocatedSize, measurement.allocatedSize)
            fileCount += measurement.fileCount
            complete = complete && measurement.isComplete
            return false
        }, onIncomplete: { complete = false }) { file in
            allocatedSize = ScanIntegerMath.saturatingAdd(allocatedSize, file.allocatedSize)
            fileCount += 1
            tally?.addFile(file)
            observe(file)
        }
        return Measurement(allocatedSize: allocatedSize, fileCount: fileCount, isComplete: complete)
    }
}