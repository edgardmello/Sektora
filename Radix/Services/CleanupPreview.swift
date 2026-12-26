import CryptoKit
import Darwin
import Foundation

/// Evidence for one path on one volume. Capture and validate off the main actor.
/// No file contents are read. Rechecking uses fresh kernel metadata, never cached
/// URL resource values. Directory enumeration failures invalidate the whole item.
nonisolated struct CleanupPreview: Equatable, Sendable {
    private enum Links: Sendable { case reject, internalOnly, browserClone, unlinkOnly, uvCache, npxCache }
    private let path: String
    private let volume: String
    private let links: Links
    private let signature: SHA256.Digest
    private let entrySignature: SHA256.Digest

    static func capture(
        _ url: URL, allowInternalLinks: Bool = false,
        volumeID: (URL) -> String? = CleanupPreview.volumeID
    ) -> Self? {
        capture(url, links: allowInternalLinks ? .internalOnly : .reject, volumeID: volumeID)
    }

    /// Only the command executor may grant these narrow exceptions after
    /// verifying the manager's destination, cache format and executable.
    static func nativeCache(_ url: URL, command: CacheCleanup, volumeID: (URL) -> String?) -> Self? {
        switch command {
        case .uv, .uvPrune: capture(url, links: .uvCache, volumeID: volumeID)
        case .npx: capture(url, links: .npxCache, volumeID: volumeID)
        case .npm: capture(url, links: .reject, volumeID: volumeID)
        default: nil
        }
    }

    /// The caller also verifies ownership, age, and the exact clone root.
    static func browserClone(_ url: URL) -> Self? {
        capture(url, links: .browserClone, volumeID: volumeID)
    }

    /// Only explicit manual file operations can remove a link as an entry.
    /// Neither the walk nor the descriptor-relative unlink follows that link.
    static func manual(_ url: URL) -> Self? {
        capture(url, links: .unlinkOnly, volumeID: volumeID)
    }

    func validate(
        _ url: URL,
        isIdle: (URL) -> Bool = CleanupPreview.isIdle,
        volumeID: (URL) -> String? = CleanupPreview.volumeID
    ) -> Bool {
        guard !Task.isCancelled, let currentPath = Self.safePath(url), path == currentPath,
              volumeID(URL(filePath: currentPath).deletingLastPathComponent()) == volume,
              isIdle(url), !Task.isCancelled else { return false }
        return self == Self.capture(url, links: links, volumeID: volumeID)
    }

    /// Final check across an actor hop after full validation. Reopen only
    /// the parent and re-read the selected entry, never enumerate descendants.
    func sameEntry(at url: URL, volumeID: (URL) -> String? = CleanupPreview.volumeID) -> Bool {
        guard let current = Self.capture(url, links: links, volumeID: volumeID, rootOnly: true) else { return false }
        return path == current.path && volume == current.volume && entrySignature == current.entrySignature
    }

    static func volumeID(_ url: URL) -> String? {
        let fresh = URL(filePath: url.path, directoryHint: .isDirectory)
        guard let values = try? fresh.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeUUIDStringKey]),
              values.volumeIsReadOnly == false else { return nil }
        return values.volumeUUIDString
    }

    static func safePath(_ url: URL) -> String? {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), !path.contains("\0"),
              !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else { return nil }
        // Darwin's standard aliases are the only redirects accepted.
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { return "/private" + path }
        return path
    }

    private static func capture(
        _ url: URL, links: Links, volumeID: (URL) -> String?, rootOnly: Bool = false
    ) -> Self? {
        guard !Task.isCancelled, let path = safePath(url), path != "/" else { return nil }
        let target = URL(filePath: path, directoryHint: .notDirectory)
        let parent = target.deletingLastPathComponent()
        let fd = open(parent.path, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var parentStatus = stat()
        guard fstat(fd, &parentStatus) == 0, let volume = volumeID(parent), !volume.isEmpty else { return nil }
        var tree = Tree(root: path, device: parentStatus.st_dev, links: links, rootOnly: rootOnly)
        tree.identify(parentStatus)
        guard tree.walk(fd, name: target.lastPathComponent), let entry = tree.entrySignature else { return nil }
        return Self(path: path, volume: volume, links: links, signature: tree.hash.finalize(), entrySignature: entry)
    }

    /// Hash the stream of length-delimited names and metadata, including nesting.
    /// Memory is bounded by directory depth, even in a million-file package cache.
    private struct Tree {
        let root: String
        let device: dev_t
        let links: Links
        let rootOnly: Bool
        var entrySignature: SHA256.Digest?
        var hash = SHA256()

        mutating func identify(_ s: stat) {
            var fields: [UInt64] = [UInt64(bitPattern: Int64(s.st_dev)), s.st_ino,
                                    UInt64(truncatingIfNeeded: s.st_birthtimespec.tv_sec),
                                    UInt64(truncatingIfNeeded: s.st_birthtimespec.tv_nsec)]
            fields.withUnsafeMutableBytes { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }

        struct Directory {
            let stream: UnsafeMutablePointer<DIR>
            let path: String
            let changed: timespec
        }

        // Explicit stack so even an adversarially deep tree cannot exhaust the
        // Swift task's call stack. Failure to open another descriptor is a veto.
        mutating func walk(_ parent: Int32, name: String) -> Bool {
            var stack: [Directory] = []
            defer { for frame in stack { closedir(frame.stream) } }
            guard inspect(parent, name: name, path: root, stack: &stack) else { return false }
            while let frame = stack.last {
                guard !Task.isCancelled else { return false }
                let fd = dirfd(frame.stream)
                errno = 0
                guard let entry = readdir(frame.stream) else {
                    var actual = stat()
                    guard errno == 0, fstat(fd, &actual) == 0,
                          actual.st_ctimespec.tv_sec == frame.changed.tv_sec,
                          actual.st_ctimespec.tv_nsec == frame.changed.tv_nsec else { return false }
                    closedir(stack.removeLast().stream)
                    continue
                }
                let count = Int(entry.pointee.d_namlen) + 1
                let child = withUnsafePointer(to: &entry.pointee.d_name) { p in
                    p.withMemoryRebound(to: CChar.self, capacity: count) { String(validatingCString: $0) }
                }
                guard let child else { return false }
                if child == "." || child == ".." { continue }
                guard inspect(fd, name: child, path: frame.path + "/" + child, stack: &stack) else { return false }
            }
            return true
        }

        mutating func inspect(_ parent: Int32, name: String, path: String, stack: inout [Directory]) -> Bool {
            let depth = stack.count
            guard depth < 512, !Task.isCancelled else { return false }
            var s = stat()
            guard fstatat(parent, name, &s, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  s.st_dev == device else { return false }
            if depth > 0, CleanupSafety.protectedContent(URL(filePath: path, directoryHint: .notDirectory)) {
                let lower = name.lowercased()
                switch links {
                case .browserClone:
                    guard depth == 1, s.st_mode & S_IFMT == S_IFDIR,
                          lower.hasSuffix(".app") || lower.hasSuffix(".app.bundle") else { return false }
                case .uvCache:
                    // uv creates a zero-byte .git marker in sdists-vN to stop
                    // Git discovery. A real Git file or directory stays protected.
                    guard depth == 2, name == ".git", s.st_mode & S_IFMT == S_IFREG, s.st_size == 0,
                          stack.last?.path.hasPrefix(root + "/sdists-v") == true else { return false }
                case .npxCache:
                    guard s.st_mode & S_IFMT == S_IFDIR, depth >= 2,
                          (name == "node_modules" || (depth > 3 && ["dist", "build", "out"].contains(name)))
                    else { return false }
                default: return false
                }
            }
            identify(s)
            var fields: [Int64] = [
                Int64(depth), Int64(s.st_mode), s.st_size,
                Int64(s.st_mtimespec.tv_sec), Int64(s.st_mtimespec.tv_nsec),
                Int64(s.st_ctimespec.tv_sec), Int64(s.st_ctimespec.tv_nsec),
                Int64(name.utf8.count)
            ]
            fields.withUnsafeMutableBytes { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
            hash.update(data: Data(name.utf8))
            if depth == 0 {
                entrySignature = hash.finalize()
                if rootOnly { return true }
            }
            switch s.st_mode & S_IFMT {
            case S_IFREG:
                return true
            case S_IFLNK:
                switch links {
                case .reject: return false
                case .unlinkOnly: return true
                case .internalOnly, .browserClone, .uvCache, .npxCache:
                    guard depth > 0, let resolved = realpath(path, nil) else { return false }
                    defer { free(resolved) }
                    return String(cString: resolved).hasPrefix(root + "/")
                }
            case S_IFDIR:
                let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { return false }
                guard let stream = fdopendir(fd) else { close(fd); return false }
                stack.append(Directory(stream: stream, path: path, changed: s.st_ctimespec))
                var actual = stat()
                return fstat(fd, &actual) == 0 && actual.st_dev == device && actual.st_ino == s.st_ino
            default:
                return false
            }
        }
    }

    /// No process names, arguments or file contents are retained. A diagnostic,
    /// interrupted lookup or timeout is not evidence that the item is idle.
    static func isIdle(_ url: URL) -> Bool {
        guard !Task.isCancelled, let path = safePath(url) else { return false }
        var s = stat()
        guard fstatat(AT_FDCWD, path, &s, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return false }
        if s.st_mode & S_IFMT == S_IFLNK { return true } // manual unlink only
        if s.st_mode & S_IFMT != S_IFDIR {
            var pid: pid_t = 0
            return proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0, &pid, Int32(MemoryLayout.size(ofValue: pid))) == 0
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-Fpf", "+D", path]
        process.environment = ["LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch { return false }
        let deadline = ContinuousClock.now + .seconds(30)
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning {
            guard !Task.isCancelled, ContinuousClock.now < deadline, poll(&descriptor, 1, 50) >= 0 else { return false }
            if descriptor.revents & Int16(POLLIN) != 0 {
                let size = read(descriptor.fd, &bytes, 4096)
                guard size >= 0, data.count + size <= 4096 else { return false }
                data.append(contentsOf: bytes.prefix(size))
            }
        }
        guard process.terminationReason == .exit else { return false }
        data.append(output.fileHandleForReading.readDataToEndOfFile())
        if data.isEmpty { return process.terminationStatus == 1 }

        // The scan's own FSEvents watch opens its root with O_EVTONLY.
        // Exempt precisely those descriptors; readers in our own process count.
        let fields = String(decoding: data, as: UTF8.self).split(separator: "\n")
        // +D may return 1 when only a subset of entries have open handles.
        guard [0, 1].contains(process.terminationStatus), fields.count > 1, fields.first == "p\(getpid())" else { return false }
        return fields.dropFirst().allSatisfy { field in
            guard field.first == "f", let fd = Int32(field.dropFirst()) else { return false }
            let flags = fcntl(fd, F_GETFL)
            return flags >= 0 && flags & O_EVTONLY != 0
        }
    }
}
