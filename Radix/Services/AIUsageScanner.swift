import Foundation

nonisolated struct AIUsageLocation: Equatable, Identifiable, Sendable {
    let toolID: String
    let url: URL
    let category: AIUsageCategory
    let allocatedSize: Int64
    let fileCount: Int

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

    nonisolated init(tools: [AIToolUsage], scannedAt: Date, mcpProcesses: [AIRunningProcess] = []) {
        self.tools = tools
        self.scannedAt = scannedAt
        self.mcpProcesses = mcpProcesses
    }

    nonisolated var totalAllocatedSize: Int64 {
        tools.reduce(Int64(0)) { $0 + $1.totalAllocatedSize }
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
        tools.reduce(Int64(0)) { total, usage in
            total + AIUsageScanner.nonNestedTotal(
                of: usage.locations.filter { $0.category == category }
            )
        }
    }
}

nonisolated enum AIUsageScanner {
    /// Sums allocated sizes while skipping locations nested inside another
    /// measured location of the same tool, so shared bytes count once.
    nonisolated static func nonNestedTotal(of locations: [AIUsageLocation]) -> Int64 {
        // APFS is case-insensitive by default; compare lowercased so a
        // parent/child pair differing only in case is not double counted.
        let paths = locations.map { $0.url.standardizedFileURL.path.lowercased() }
        var total: Int64 = 0
        for (index, location) in locations.enumerated() {
            let path = paths[index]
            let isNested = paths.enumerated().contains { otherIndex, otherPath in
                otherIndex != index && path.hasPrefix(otherPath + "/")
            }
            if !isNested {
                total += location.allocatedSize
            }
        }
        return total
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
        let runningProcesses = processes ?? SystemProcessList.allProcesses()
        let env = environment ?? AIUsageOverrides.liveEnvironment()
        let classifyResult = matchAndClassify(runningProcesses)
        let matches = classifyResult.tools

        var tools: [AIToolUsage] = []
        for definition in AIToolCatalog.tools {
            try Task.checkCancellation()
            let toolProcesses = matches[definition.id] ?? []
            let modelsOverride = AIUsageOverrides.modelsDirectory(
                toolID: definition.id, home: home, environment: env
            ) ?? AIUsageConfigOverrides.modelsDirectory(toolID: definition.id, home: home)
            var locations: [AIUsageLocation] = []
            var modelsDirectory: URL?
            for location in definition.locations {
                try Task.checkCancellation()
                var url = AIToolCatalog.resolveURL(for: location, home: home)
                if location.category == .models {
                    // Honor OLLAMA_MODELS / HF_HOME when set, so both the measured
                    // location and the per-model breakdown point at real storage.
                    if let modelsOverride { url = modelsOverride }
                    modelsDirectory = url
                }
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let measurement = try DirectorySizeMeasurer.measure(url)
                locations.append(
                    AIUsageLocation(
                        toolID: definition.id,
                        url: url,
                        category: location.category,
                        allocatedSize: measurement.allocatedSize,
                        fileCount: measurement.fileCount
                    )
                )
            }
            guard !locations.isEmpty || !toolProcesses.isEmpty else { continue }
            locations.sort { $0.allocatedSize > $1.allocatedSize }
            var models: [AIModelEntry] = []
            if let layout = definition.modelLayout, let modelsDirectory {
                models = AIModelScanner.models(layout: layout, modelsDirectory: modelsDirectory)
            }
            tools.append(
                AIToolUsage(definition: definition, locations: locations, processes: toolProcesses, models: models)
            )
        }
        // User-added custom model folders, grouped under a synthetic tool.
        var customLocations: [AIUsageLocation] = []
        for url in AIUsageCustomPaths.normalized(customPaths) {
            try Task.checkCancellation()
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let measurement = try DirectorySizeMeasurer.measure(url)
            customLocations.append(
                AIUsageLocation(
                    toolID: AIToolCatalog.customDefinition.id,
                    url: url,
                    category: .models,
                    allocatedSize: measurement.allocatedSize,
                    fileCount: measurement.fileCount
                )
            )
        }
        if !customLocations.isEmpty {
            customLocations.sort { $0.allocatedSize > $1.allocatedSize }
            var customModels: [AIModelEntry] = []
            for location in customLocations {
                customModels += GGUFModelScanner.models(modelsDirectory: location.url)
            }
            customModels.sort { $0.allocatedSize > $1.allocatedSize }
            tools.append(
                AIToolUsage(
                    definition: AIToolCatalog.customDefinition,
                    locations: customLocations,
                    processes: [],
                    models: customModels
                )
            )
        }
        tools.sort { $0.totalAllocatedSize > $1.totalAllocatedSize }
        return AIUsageSnapshot(tools: tools, scannedAt: Date(), mcpProcesses: classifyResult.mcp)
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

        nonisolated init(allocatedSize: Int64, fileCount: Int) {
            self.allocatedSize = allocatedSize
            self.fileCount = fileCount
        }
    }

    nonisolated static func measure(_ url: URL) throws -> Measurement {
        var tally: ReclaimTally?
        return try measure(url, tally: &tally)
    }

    /// Also feeds every file to `tally` when it is non-nil.
    nonisolated static func measure(_ url: URL, tally: inout ReclaimTally?) throws -> Measurement {
        let keys: Set<URLResourceKey> = [
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .isDirectoryKey,
            .isSymbolicLinkKey
        ]
        var rootStatus = stat()
        let hasRootStatus = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &rootStatus) == 0
        }
        var allocatedSize: Int64 = hasRootStatus ? Int64(rootStatus.st_blocks) * 512 : 0
        var fileCount = 0

        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return Measurement(allocatedSize: allocatedSize, fileCount: fileCount)
        }

        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()
            guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }
            if values.isSymbolicLink == true {
                // The enumerator never follows links; skipDescendants() here would skip the next directory.
                continue
            }
            if values.isDirectory == true {
                continue
            }
            let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            allocatedSize += size
            fileCount += 1
            tally?.addFile(at: fileURL, allocatedSize: size)
        }
        return Measurement(allocatedSize: allocatedSize, fileCount: fileCount)
    }
}