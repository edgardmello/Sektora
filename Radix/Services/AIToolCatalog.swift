import Foundation

/// Broad grouping used to describe what a piece of AI tool storage contains.
nonisolated enum AIUsageCategory: String, CaseIterable, Sendable {
    /// Downloaded model weights and VM images. Removal requires the tool to be closed.
    case models
    /// Regenerable caches. Generally safe to clear.
    case caches
    /// Settings, history, extensions and other application data.
    case appData
}

nonisolated struct AIToolLocationDefinition: Equatable, Sendable {
    /// Path relative to the home directory, or absolute when it starts with "/".
    let path: String
    let category: AIUsageCategory

    nonisolated init(path: String, category: AIUsageCategory) {
        self.path = path
        self.category = category
    }
}

/// How a tool lays out downloaded models on disk, so the scanner can offer a
/// per-model breakdown. Tools without a known layout report locations only.
nonisolated enum AIModelLayout: String, Equatable, Sendable {
    /// Ollama: manifests/<registry>/<namespace>/<model>/<tag> referencing blobs.
    case ollamaManifests
    /// A tree of .gguf weight files (LM Studio, Jan, GPT4All, llama.cpp, AnythingLLM).
    case ggufTree
}

nonisolated struct AIToolDefinition: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let symbolName: String
    /// Process-name prefixes that identify the tool (compared case-insensitively).
    let processNames: [String]
    /// Executable-path fragments that identify the tool (compared case-insensitively).
    let pathFragments: [String]
    let locations: [AIToolLocationDefinition]
    /// Optional per-model breakdown layout for this tool's models directory.
    let modelLayout: AIModelLayout?

    nonisolated init(
        id: String,
        name: String,
        symbolName: String,
        processNames: [String] = [],
        pathFragments: [String] = [],
        locations: [AIToolLocationDefinition],
        modelLayout: AIModelLayout? = nil
    ) {
        self.id = id
        self.name = name
        self.symbolName = symbolName
        self.processNames = processNames
        self.pathFragments = pathFragments
        self.locations = locations
        self.modelLayout = modelLayout
    }
}

/// Curated registry of AI tools whose on-disk data Radix can account for.
nonisolated enum AIToolCatalog {
    nonisolated static let tools: [AIToolDefinition] = [
        AIToolDefinition(
            id: "ollama",
            name: "Ollama",
            symbolName: "cube.box",
            processNames: ["ollama"],
            pathFragments: ["/ollama.app/", "/ollama/"],
            locations: [
                .init(path: ".ollama/models", category: .models),
                .init(path: ".ollama/logs", category: .caches)
            ],
            modelLayout: .ollamaManifests
        ),
        AIToolDefinition(
            id: "lmstudio",
            name: "LM Studio",
            symbolName: "shippingbox",
            processNames: ["lm studio", "lms"],
            pathFragments: ["/lm studio.app/"],
            locations: [
                .init(path: ".lmstudio/models", category: .models),
                .init(path: ".cache/lm-studio", category: .caches),
                .init(path: "Library/Application Support/LM Studio", category: .appData)
            ],
            modelLayout: .ggufTree
        ),
        AIToolDefinition(
            id: "cursor",
            name: "Cursor",
            symbolName: "cursorarrow.rays",
            processNames: ["cursor"],
            pathFragments: ["/cursor.app/"],
            locations: [
                .init(path: "Library/Application Support/Cursor", category: .appData),
                .init(path: "Library/Application Support/Cursor/Cache", category: .caches),
                .init(path: "Library/Application Support/Cursor/Code Cache", category: .caches),
                .init(path: "Library/Application Support/Cursor/GPUCache", category: .caches),
                .init(path: "Library/Application Support/Cursor/CachedData", category: .caches),
                .init(path: ".cursor/extensions", category: .appData)
            ]
        ),
        AIToolDefinition(
            id: "claude",
            name: "Claude",
            symbolName: "bubble.left.and.bubble.right",
            processNames: ["claude"],
            pathFragments: ["/claude.app/"],
            locations: [
                .init(path: "Library/Application Support/Claude", category: .appData),
                .init(path: "Library/Application Support/Claude/Cache.noindex", category: .caches),
                .init(path: "Library/Application Support/Claude/Code Cache", category: .caches),
                .init(path: "Library/Application Support/Claude/GPUCache", category: .caches),
                .init(path: "Library/Application Support/Claude/GraphiteDawnCache", category: .caches),
                .init(path: "Library/Application Support/Claude/DawnWebGPUCache", category: .caches),
                .init(path: "Library/Application Support/Claude/DawnGraphiteCache", category: .caches),
                .init(path: "Library/Application Support/Claude/Shared Dictionary", category: .caches),
                .init(path: "Library/Application Support/Claude/vm_bundles", category: .models),
                .init(path: "Library/Application Support/Claude/claude-code-vm", category: .models)
            ]
        ),
        AIToolDefinition(
            id: "claude-code",
            name: "Claude Code",
            symbolName: "chevron.left.forwardslash.chevron.right",
            processNames: ["claude"],
            pathFragments: ["/.claude/", "/@anthropic-ai/claude-code/"],
            locations: [
                .init(path: ".claude", category: .appData)
            ]
        ),
        AIToolDefinition(
            id: "chatgpt",
            name: "ChatGPT",
            symbolName: "message",
            processNames: ["chatgpt"],
            pathFragments: ["/chatgpt.app/"],
            locations: [
                .init(path: "Library/Application Support/com.openai.chat", category: .appData),
                .init(path: "Library/Caches/com.openai.chat", category: .caches)
            ]
        ),
        AIToolDefinition(
            id: "codex",
            name: "Codex CLI",
            symbolName: "terminal",
            processNames: ["codex"],
            pathFragments: ["/@openai/codex/"],
            locations: [
                .init(path: ".codex", category: .appData)
            ]
        ),
        AIToolDefinition(
            id: "gemini",
            name: "Gemini CLI",
            symbolName: "sparkle",
            processNames: ["gemini", "antigravity"],
            pathFragments: ["/@google/gemini-cli/", "/.gemini/antigravity-cli/"],
            locations: [
                .init(path: ".gemini", category: .appData),
                .init(path: ".gemini/antigravity-cli/cache", category: .caches)
            ]
        ),
        AIToolDefinition(
            id: "hermes",
            name: "Hermes Agent",
            symbolName: "figure.run",
            processNames: ["hermes"],
            pathFragments: ["/hermes agent.app/", "/.hermes/"],
            locations: [
                .init(path: ".hermes", category: .appData),
                .init(path: ".hermes/cache", category: .caches)
            ]
        ),
        AIToolDefinition(
            id: "handy",
            name: "Handy",
            symbolName: "waveform",
            processNames: ["handy"],
            pathFragments: ["/handy.app/"],
            locations: [
                .init(path: "Library/Application Support/com.pais.handy", category: .appData),
                .init(path: "Library/Application Support/com.pais.handy/models", category: .models),
                .init(path: "Library/Application Support/com.pais.handy/cohere-mlx", category: .models)
            ]
        ),
        AIToolDefinition(
            id: "jan",
            name: "Jan",
            symbolName: "tray.full",
            processNames: ["jan"],
            pathFragments: ["/jan.app/"],
            locations: [
                .init(path: "jan/models", category: .models),
                .init(path: "Library/Application Support/Jan", category: .appData)
            ],
            modelLayout: .ggufTree
        ),
        AIToolDefinition(
            id: "gpt4all",
            name: "GPT4All",
            symbolName: "square.grid.3x3",
            processNames: ["gpt4all"],
            pathFragments: ["/gpt4all.app/"],
            locations: [
                .init(path: ".cache/gpt4all", category: .models),
                .init(path: "Library/Application Support/nomic.ai/GPT4All", category: .appData)
            ],
            modelLayout: .ggufTree
        ),
        AIToolDefinition(
            id: "huggingface",
            name: "Hugging Face",
            symbolName: "face.smiling",
            locations: [
                .init(path: ".cache/huggingface", category: .models)
            ]
        ),
        AIToolDefinition(
            id: "llamacpp",
            name: "llama.cpp",
            symbolName: "cpu",
            processNames: ["llama-server", "llama-cli", "llamafile"],
            pathFragments: ["/llama.cpp/"],
            locations: [
                .init(path: ".cache/llama.cpp", category: .models)
            ],
            modelLayout: .ggufTree
        ),
        AIToolDefinition(
            id: "anythingllm",
            name: "AnythingLLM",
            symbolName: "doc.text.magnifyingglass",
            processNames: ["anythingllm"],
            pathFragments: ["/anythingllm.app/"],
            locations: [
                .init(path: "Library/Application Support/anythingllm-desktop/storage/models", category: .models),
                .init(path: "Library/Application Support/anythingllm-desktop/storage/vector-cache", category: .caches),
                .init(path: "Library/Application Support/anythingllm-desktop/storage/tmp", category: .caches),
                .init(path: "Library/Application Support/anythingllm-desktop/storage", category: .appData)
            ],
            modelLayout: .ggufTree
        ),
        AIToolDefinition(
            id: "msty",
            name: "Msty",
            symbolName: "paintpalette",
            processNames: ["msty"],
            pathFragments: ["/msty.app/", "/mstystudio.app/"],
            locations: [
                .init(path: ".msty/models", category: .models),
                .init(path: "Library/Application Support/Msty", category: .appData),
                .init(path: "Library/Application Support/MstyStudio", category: .appData),
                .init(path: "Library/Logs/Msty", category: .caches),
                .init(path: "Library/Logs/MstyStudio", category: .caches)
            ],
            modelLayout: .ggufTree
        )
    ]

    /// Synthetic tool grouping user-added custom model folders. Its name is a
    /// localized key ("Custom folders") resolved by the UI.
    nonisolated static let customDefinition = AIToolDefinition(
        id: "custom",
        name: "Custom folders",
        symbolName: "folder",
        locations: [],
        modelLayout: .ggufTree
    )

    nonisolated static func tool(id: String) -> AIToolDefinition? {
        tools.first { $0.id == id }
    }

    nonisolated static func resolveURL(
        for location: AIToolLocationDefinition,
        home: URL
    ) -> URL {
        if location.path.hasPrefix("/") {
            return URL(filePath: location.path)
        }
        return home.appending(path: location.path)
    }

    /// Matches a running process against a tool using its name or executable path.
    nonisolated static func matchesProcess(
        _ tool: AIToolDefinition,
        processName: String,
        executablePath: String
    ) -> Bool {
        let name = processName.lowercased()
        let path = executablePath.lowercased()
        if !name.isEmpty, tool.processNames.contains(where: { name.hasPrefix($0) }) {
            return true
        }
        if !path.isEmpty, tool.pathFragments.contains(where: { path.contains($0) }) {
            return true
        }
        return false
    }

    /// Tools that claim a process, in catalog order. A process may match more
    /// than one tool (for example the Claude desktop app and Claude Code share
    /// a name prefix); callers decide how to present overlapping matches.
    nonisolated static func matchingTools(
        processName: String,
        executablePath: String
    ) -> [AIToolDefinition] {
        tools.filter { matchesProcess($0, processName: processName, executablePath: executablePath) }
    }
}