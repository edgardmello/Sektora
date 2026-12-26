import Darwin
import Foundation

/// Walks the regular files under a Clean item with `getattrlistbulk(2)`: one call returns
/// each entry's type, allocated size, modification date and the storage attributes
/// `ReclaimTally` needs, so no file costs a `URL` or a per-file system call.
///
/// Depth-first, never follows symlinks and visits neither them nor directories. Descends
/// into every real directory, packages included, unless `shouldDescend` declines it.
/// Unreadable directories are skipped silently. A directory whose volume does not
/// support bulk enumeration is walked with `FileManager` instead.
nonisolated enum CleanTreeWalker {
    /// A regular file reached by the walk. Valid only inside the `visit` call that
    /// receives it: it borrows the walker's open directory and buffer.
    struct File {
        /// All forks, like `totalFileAllocatedSizeKey`.
        let allocatedSize: Int64
        let modifiedAt: Date?
        fileprivate let location: Location

        fileprivate enum Location {
            /// `sharing` is nil when the volume omits the identity attributes.
            case entry(directory: Int32, directoryPath: String, name: UnsafePointer<CChar>, sharing: FileStorageAttributes?)
            case url(URL)
        }

        /// Built on demand; most files never need one.
        var path: String {
            switch location {
            case let .entry(_, directoryPath, name, _): CleanTreeWalker.path(directoryPath, String(cString: name))
            case let .url(url): url.path
            }
        }

        var url: URL {
            switch location {
            case .entry: URL(fileURLWithPath: path, isDirectory: false)
            case let .url(url): url
            }
        }

        /// The attributes `FileStorageAttributes.read(at:)` reports, reusing the walk's:
        /// only a file in no family that may share blocks costs a second call, for its
        /// private size. Files from the `FileManager` fallback go through `probe`.
        func storageAttributes(probe: (URL) -> FileStorageAttributes? = FileStorageAttributes.read) -> FileStorageAttributes? {
            switch location {
            case let .entry(directory, _, name, sharing):
                guard var attributes = sharing else { return nil }
                if attributes.sharedStorage == nil, attributes.extendedFlags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 {
                    attributes.privateSize = FileStorageAttributes.readPrivateSize(directory: directory, name: name)
                }
                return attributes
            case let .url(url):
                return probe(url)
            }
        }
    }

    /// Calls `tick` for every entry and `visit` for every regular file under `root`.
    /// `shouldDescend` receives a subdirectory's parent path and name. `usesBulk: false`
    /// forces the `FileManager` path, for tests.
    static func walk(
        _ root: URL,
        skipsHiddenFiles: Bool = false,
        tick: () throws -> Void = {},
        shouldDescend: ((_ directoryPath: String, _ name: String) -> Bool)? = nil,
        usesBulk: Bool = true,
        onIncomplete: (() -> Void)? = nil,
        visit: (File) throws -> Void
    ) rethrows {
        let rootPath = root.path
        guard usesBulk else {
            return try walkWithFileManager(rootPath, skipsHiddenFiles, tick, shouldDescend, onIncomplete, visit)
        }
        let descriptor = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { onIncomplete?(); return }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        try walkDirectory(descriptor, rootPath, buffer, skipsHiddenFiles, tick, shouldDescend, onIncomplete, visit)
    }

    private static let bufferSize = 64 * 1024
    /// Same set as `BulkDirectoryEnumerator`: the volume cannot enumerate in bulk.
    private static let unsupportedErrors: Set<Int32> = [EINVAL, ENOTSUP, ENOSYS]

    private static func path(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    /// Reads all of `descriptor`'s entries, visiting files as they arrive, then descends
    /// into the subdirectories, so one buffer serves the whole walk and open descriptors
    /// never exceed the depth. Closes `descriptor`.
    private static func walkDirectory(
        _ descriptor: Int32,
        _ directoryPath: String,
        _ buffer: UnsafeMutableRawBufferPointer,
        _ skipsHiddenFiles: Bool,
        _ tick: () throws -> Void,
        _ shouldDescend: ((String, String) -> Bool)?,
        _ onIncomplete: (() -> Void)?,
        _ visit: (File) throws -> Void
    ) rethrows {
        defer { close(descriptor) }
        var subdirectories: [String] = []
        var attributes = requestedAttributes
        var readAny = false
        // A failure or malformed record stops reading this directory but still descends
        // into the subdirectories already seen.
        reading: while true {
            let count = getattrlistbulk(descriptor, &attributes, buffer.baseAddress, buffer.count, options)
            if count < 0 {
                // After entries were visited, walking the directory again would count them twice.
                if !readAny, unsupportedErrors.contains(errno) {
                    return try walkWithFileManager(directoryPath, skipsHiddenFiles, tick, shouldDescend, onIncomplete, visit)
                }
                onIncomplete?()
                break
            }
            guard count > 0, let base = UnsafeRawPointer(buffer.baseAddress) else { break }
            readAny = true
            let end = base.advanced(by: buffer.count)
            var entry = base
            for _ in 0..<count {
                guard MemoryLayout<UInt32>.size <= entry.distance(to: end) else { onIncomplete?(); break reading }
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                guard length >= MemoryLayout<UInt32>.size, length <= entry.distance(to: end) else { onIncomplete?(); break reading }
                defer { entry = entry.advanced(by: length) }
                try tick()
                guard let parsed = Entry(at: entry, end: entry.advanced(by: length)) else { onIncomplete?(); continue }
                guard !skipsHiddenFiles || !parsed.isHidden else { continue }
                switch parsed.kind {
                case .directory:
                    subdirectories.append(String(cString: parsed.name))
                case let .file(allocatedSize, modifiedAt, sharing):
                    let location = File.Location.entry(
                        directory: descriptor, directoryPath: directoryPath, name: parsed.name, sharing: sharing)
                    let size = allocatedSize
                        ?? Self.allocatedSize(of: URL(fileURLWithPath: path(directoryPath, String(cString: parsed.name))))
                    try visit(File(allocatedSize: size, modifiedAt: modifiedAt, location: location))
                case .other:
                    continue
                }
            }
        }
        for name in subdirectories {
            if let shouldDescend, !shouldDescend(directoryPath, name) { continue }
            let child = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { onIncomplete?(); continue }
            try walkDirectory(child, path(directoryPath, name), buffer, skipsHiddenFiles, tick, shouldDescend, onIncomplete, visit)
        }
    }

    /// The pre-walker path, for volumes without bulk enumeration.
    private static func walkWithFileManager(
        _ directoryPath: String,
        _ skipsHiddenFiles: Bool,
        _ tick: () throws -> Void,
        _ shouldDescend: ((String, String) -> Bool)?,
        _ onIncomplete: (() -> Void)?,
        _ visit: (File) throws -> Void
    ) rethrows {
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: directoryPath, isDirectory: true),
            includingPropertiesForKeys: keys,
            options: skipsHiddenFiles ? [.skipsHiddenFiles] : [],
            errorHandler: { _, _ in onIncomplete?(); return true }
        ) else { onIncomplete?(); return }
        while let url = enumerator.nextObject() as? URL {
            try tick()
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { onIncomplete?(); continue }
            // The enumerator never follows links; skipDescendants() here would skip the next directory.
            if values.isSymbolicLink == true { continue }
            if values.isDirectory == true {
                if let shouldDescend, !shouldDescend(url.deletingLastPathComponent().path, url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            try visit(File(
                allocatedSize: values.allocatedFileSize,
                modifiedAt: values.contentModificationDate,
                location: .url(url)
            ))
        }
    }

    private static func allocatedSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        return values?.allocatedFileSize ?? 0
    }

    // MARK: Bulk attributes

    private static let options = UInt64(FSOPT_PACK_INVAL_ATTRS | FSOPT_ATTR_CMN_EXTENDED)
    private static let identityAttributes = attrgroup_t(ATTR_CMN_DEVID | ATTR_CMN_FILEID)

    private static var requestedAttributes: attrlist {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        common |= attrgroup_t(ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE)
        common |= attrgroup_t(ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        attributes.commonattr = common
        attributes.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
        attributes.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT)
        return attributes
    }

    /// One `getattrlistbulk` record. `FSOPT_PACK_INVAL_ATTRS` packs every requested value
    /// of a group, so the layout is fixed; `returned` says which values are real.
    private struct Entry {
        enum Kind {
            /// `allocatedSize` is nil when the volume omits it.
            case file(allocatedSize: Int64?, modifiedAt: Date?, sharing: FileStorageAttributes?)
            case directory
            case other
        }

        /// NUL-terminated, inside the buffer.
        let name: UnsafePointer<CChar>
        let isHidden: Bool
        let kind: Kind

        /// Values follow `ATTR_CMN_RETURNED_ATTRS` and `ATTR_CMN_ERROR` in bit order per
        /// group: common (NAME, DEVID, OBJTYPE, MODTIME, FLAGS, FILEID), file (LINKCOUNT,
        /// ALLOCSIZE), then extended common (CLONEID, EXT_FLAGS, CLONE_REFCNT). Nil for a
        /// malformed record or one with an entry error.
        init?(at entry: UnsafeRawPointer, end: UnsafeRawPointer) {
            var cursor = AttributeBufferCursor(current: entry.advanced(by: MemoryLayout<UInt32>.size), end: end)
            guard let returned: attribute_set_t = cursor.read(),
                  let error: UInt32 = cursor.read(), error == 0 else { return nil }
            let nameAddress = cursor.current
            guard let nameReference: attrreference_t = cursor.read(),
                  nameReference.attr_dataoffset >= 0, nameReference.attr_length > 1,
                  Int(nameReference.attr_dataoffset) + Int(nameReference.attr_length) <= nameAddress.distance(to: end),
                  let device: dev_t = cursor.read(),
                  let objectType: fsobj_type_t = cursor.read(),
                  let modificationTime: timespec = cursor.read(),
                  let flags: UInt32 = cursor.read(),
                  let inode: UInt64 = cursor.read() else { return nil }
            let nameStart = nameAddress.advanced(by: Int(nameReference.attr_dataoffset))
            guard nameStart.load(fromByteOffset: Int(nameReference.attr_length) - 1, as: UInt8.self) == 0,
                  returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 else { return nil }
            name = nameStart.assumingMemoryBound(to: CChar.self)
            let hasFlags = returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0
            isHidden = name.pointee == CChar(UInt8(ascii: ".")) || (hasFlags && flags & UInt32(UF_HIDDEN) != 0)

            switch objectType {
            case VDIR.rawValue:
                kind = .directory
                return
            case VREG.rawValue:
                break
            default:
                kind = .other
                return
            }
            guard let linkCount: UInt32 = cursor.read(),
                  let allocatedSize: off_t = cursor.read(),
                  let cloneID: UInt64 = cursor.read(),
                  let extendedFlags: UInt64 = cursor.read(),
                  let cloneReferenceCount: UInt32 = cursor.read() else { return nil }
            let sharing: FileStorageAttributes? =
                returned.commonattr & identityAttributes == identityAttributes
                    && returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0
                ? FileStorageAttributes(
                    device: device, inode: inode, linkCount: linkCount,
                    cloneID: cloneID, cloneReferenceCount: cloneReferenceCount, extendedFlags: extendedFlags,
                    returnedExtended: returned.forkattr
                )
                : nil
            let modifiedAt = returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0
                // Same arithmetic as Foundation, so dates compare equal to `contentModificationDateKey`.
                ? Date(timeIntervalSinceReferenceDate: Double(modificationTime.tv_sec)
                    - Date.timeIntervalBetween1970AndReferenceDate + Double(modificationTime.tv_nsec) / 1_000_000_000)
                : nil
            kind = .file(
                allocatedSize: returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 ? max(Int64(allocatedSize), 0) : nil,
                modifiedAt: modifiedAt,
                sharing: sharing
            )
        }
    }
}

extension URLResourceValues {
    /// Allocated size, preferring the total over the data fork's; 0 when neither was read.
    nonisolated var allocatedFileSize: Int64 {
        Int64(totalFileAllocatedSize ?? fileAllocatedSize ?? 0)
    }
}
