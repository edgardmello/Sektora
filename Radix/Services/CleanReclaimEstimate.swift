import Darwin
import Foundation

/// Storage that several files share, so deleting one of them frees nothing on its own.
nonisolated enum SharedStorageKey: Hashable, Sendable {
    case hardLink(device: UInt64, inode: UInt64)
    case clone(device: UInt64, cloneID: UInt64)
}

/// What `getattrlist(2)` reports about how a file's blocks are shared.
nonisolated struct FileStorageAttributes: Equatable, Sendable {
    var device: UInt64
    var inode: UInt64
    var linkCount: UInt32
    /// Bytes no other file references. Nil counts the whole allocated size: the file
    /// never shared blocks, or the volume does not report it.
    var privateSize: Int64?
    var cloneID: UInt64
    var cloneReferenceCount: UInt32
    var extendedFlags: UInt64

    /// `EF_SHARES_ALL_BLOCKS` from `<sys/stat.h>`.
    static let sharesAllBlocks = UInt64(EF_SHARES_ALL_BLOCKS)

    private static let options = UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)

    /// The hard-link or clone family whose bytes this file shares, with its member count;
    /// nil when the file's private bytes are its own.
    var sharedStorage: (key: SharedStorageKey, totalMembers: Int)? {
        if linkCount > 1 {
            return (.hardLink(device: device, inode: inode), Int(linkCount))
        }
        if cloneID > 0, cloneReferenceCount > 1, extendedFlags & Self.sharesAllBlocks != 0 {
            return (.clone(device: device, cloneID: cloneID), Int(cloneReferenceCount))
        }
        return nil
    }

    /// Reads the attributes with `getattrlist(2)`, or nil when the call fails or the volume
    /// omits the identity attributes. `ATTR_CMNEXT_PRIVATESIZE` walks the file's extents
    /// and costs ~10x the other attributes, so a second call reads it only for files that
    /// belong to no family and may share some blocks.
    @Sendable static func read(at url: URL) -> FileStorageAttributes? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, var attributes = readSharing(path) else { return nil }
            if attributes.sharedStorage == nil, attributes.extendedFlags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 {
                attributes.privateSize = readPrivateSize(path)
            }
            return attributes
        }
    }

    /// Values arrive in bit order per group: common (DEVID, FILEID), file (LINKCOUNT),
    /// then extended common (CLONEID, EXT_FLAGS, CLONE_REFCNT).
    private static func readSharing(_ path: UnsafePointer<CChar>) -> FileStorageAttributes? {
        getAttributes(
            { getattrlist(path, $0, $1, $2, options) },
            common: attrgroup_t(ATTR_CMN_DEVID | ATTR_CMN_FILEID),
            file: attrgroup_t(ATTR_FILE_LINKCOUNT),
            extended: attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT)
        ) { returned, cursor in
            guard returned.commonattr & attrgroup_t(ATTR_CMN_DEVID | ATTR_CMN_FILEID)
                      == attrgroup_t(ATTR_CMN_DEVID | ATTR_CMN_FILEID),
                  returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0,
                  let device: dev_t = cursor.read(),
                  let inode: UInt64 = cursor.read(),
                  let linkCount: UInt32 = cursor.read() else { return nil }
            func optional<T>(_ bit: Int32) -> T? {
                returned.forkattr & attrgroup_t(bit) != 0 ? cursor.read() : nil
            }
            let cloneID: UInt64? = optional(ATTR_CMNEXT_CLONEID)
            let flags: UInt64? = optional(ATTR_CMNEXT_EXT_FLAGS)
            let referenceCount: UInt32? = optional(ATTR_CMNEXT_CLONE_REFCNT)
            return FileStorageAttributes(
                device: device, inode: inode, linkCount: linkCount,
                cloneID: cloneID ?? 0, cloneReferenceCount: referenceCount ?? 0, extendedFlags: flags ?? 0,
                returnedExtended: returned.forkattr
            )
        }
    }

    private static func readPrivateSize(_ path: UnsafePointer<CChar>) -> Int64? {
        readPrivateSize { getattrlist(path, $0, $1, $2, options) }
    }

    /// `ATTR_CMNEXT_PRIVATESIZE` of the entry `name` in the open directory `directory`.
    static func readPrivateSize(directory: Int32, name: UnsafePointer<CChar>) -> Int64? {
        readPrivateSize { getattrlistat(directory, name, $0, $1, $2, UInt(options)) }
    }

    private static func readPrivateSize(
        _ call: (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int) -> Int32
    ) -> Int64? {
        getAttributes(call, common: 0, file: 0, extended: attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)) { returned, cursor in
            returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 ? cursor.read() as off_t? : nil
        }
    }

    /// One `getattrlist(2)`-family call into a stack buffer; `parse` reads the values after
    /// the returned-attributes set.
    private static func getAttributes<T>(
        _ call: (_ list: UnsafeMutableRawPointer, _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int32,
        common: attrgroup_t,
        file: attrgroup_t,
        extended: attrgroup_t,
        parse: (attribute_set_t, inout AttributeBufferCursor) -> T?
    ) -> T? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | common
        attributes.fileattr = file
        attributes.forkattr = extended
        return withUnsafeTemporaryAllocation(byteCount: 128, alignment: 8) { buffer in
            guard let address = buffer.baseAddress,
                  call(&attributes, address, buffer.count) == 0,
                  let base = UnsafeRawPointer(buffer.baseAddress) else { return nil }
            let length = Int(base.loadUnaligned(as: UInt32.self))
            guard length >= MemoryLayout<UInt32>.size, length <= buffer.count else { return nil }
            var cursor = AttributeBufferCursor(
                current: base.advanced(by: MemoryLayout<UInt32>.size),
                end: base.advanced(by: length)
            )
            guard let returned: attribute_set_t = cursor.read() else { return nil }
            return parse(returned, &cursor)
        }
    }
}

nonisolated extension FileStorageAttributes {
    /// The one rule for raw attribute values, so every reader builds the same family keys:
    /// extended values whose bit is missing from `returnedExtended` count as 0.
    init(
        device: dev_t, inode: UInt64, linkCount: UInt32,
        cloneID: UInt64, cloneReferenceCount: UInt32, extendedFlags: UInt64,
        returnedExtended: attrgroup_t
    ) {
        func has(_ bit: Int32) -> Bool { returnedExtended & attrgroup_t(bit) != 0 }
        self.init(
            device: UInt64(UInt32(bitPattern: device)),
            inode: inode,
            linkCount: linkCount,
            privateSize: nil,
            cloneID: has(ATTR_CMNEXT_CLONEID) ? cloneID : 0,
            cloneReferenceCount: has(ATTR_CMNEXT_CLONE_REFCNT) ? cloneReferenceCount : 0,
            extendedFlags: has(ATTR_CMNEXT_EXT_FLAGS) ? extendedFlags : 0
        )
    }
}

/// The space deleting one Clean item frees, before considering other items.
nonisolated struct ItemReclaim: Equatable, Sendable {
    /// Members of one shared-storage family seen inside an item.
    struct Family: Equatable, Sendable {
        var bytes: Int64
        var membersInside: Int
        var totalMembers: Int
    }

    /// Bytes only this item references.
    var exclusiveBytes: Int64 = 0
    /// Shared storage with members outside this item; freed only with all its members.
    var families: [SharedStorageKey: Family] = [:]
}

/// Builds an `ItemReclaim` from a walk of one item, fed one regular file at a time.
nonisolated struct ReclaimTally {
    typealias Probe = @Sendable (URL) -> FileStorageAttributes?

    private let probe: Probe
    private var reclaim = ItemReclaim()

    init(probe: @escaping Probe = FileStorageAttributes.read) {
        self.probe = probe
    }

    /// Adds a regular file (never a symlink or directory) with its allocated size.
    mutating func addFile(at url: URL, allocatedSize: Int64) {
        addFile(allocatedSize: allocatedSize, attributes: probe(url))
    }

    /// Adds a regular file the walker reached, from the attributes it already read.
    mutating func addFile(_ file: CleanTreeWalker.File) {
        addFile(allocatedSize: file.allocatedSize, attributes: file.storageAttributes(probe: probe))
    }

    /// Adds a regular file whose attributes the walker already read, for example from
    /// `getattrlistbulk(2)`, which returns them far more cheaply than a per-file probe.
    /// Nil attributes count the whole allocated size.
    mutating func addFile(allocatedSize: Int64, attributes: FileStorageAttributes?) {
        guard let (key, totalMembers) = attributes?.sharedStorage else {
            reclaim.exclusiveBytes += attributes?.privateSize ?? allocatedSize
            return
        }
        reclaim.families[key, default: .init(bytes: allocatedSize, membersInside: 0, totalMembers: totalMembers)]
            .membersInside += 1
    }

    /// Folds families whose members all lie inside the item into its exclusive bytes.
    func finish() -> ItemReclaim {
        var result = reclaim
        for (key, family) in reclaim.families where family.membersInside >= family.totalMembers {
            result.exclusiveBytes += family.bytes
            result.families[key] = nil
        }
        return result
    }
}

/// Estimates the space a selection of Clean items frees, counting shared storage only
/// when every member is selected.
///
/// Known limitations: selecting an item nested inside another selected item counts the
/// shared members of the overlap twice, which can over-estimate; local Time Machine
/// snapshots can keep deleted blocks allocated until they expire.
nonisolated struct CleanReclaimIndex: Sendable {
    static let empty = CleanReclaimIndex([:])

    let items: [URL: ItemReclaim]

    /// Drops every family with a member outside all items: no selection can free it.
    init(_ items: [URL: ItemReclaim]) {
        var membersInside: [SharedStorageKey: Int] = [:]
        for reclaim in items.values {
            for (key, family) in reclaim.families {
                membersInside[key, default: 0] += family.membersInside
            }
        }
        self.items = items.mapValues { reclaim in
            var pruned = reclaim
            pruned.families = reclaim.families.filter { key, family in
                membersInside[key, default: 0] >= family.totalMembers
            }
            return pruned
        }
    }

    /// Bytes freed by deleting `urls`. Unknown URLs contribute nothing.
    func reclaimableBytes(for urls: some Sequence<URL>) -> Int64 {
        var total: Int64 = 0
        var selected: [SharedStorageKey: ItemReclaim.Family] = [:]
        for url in Set(urls) {
            guard let reclaim = items[url] else { continue }
            total += reclaim.exclusiveBytes
            for (key, family) in reclaim.families {
                selected[key, default: .init(bytes: family.bytes, membersInside: 0, totalMembers: family.totalMembers)]
                    .membersInside += family.membersInside
            }
        }
        for family in selected.values where family.membersInside >= family.totalMembers {
            total += family.bytes
        }
        return total
    }

    /// Whether `freed` is below 90% of `listed`, worth showing next to the listed size.
    static func isMeaningfullyLower(freed: Int64, listed: Int64) -> Bool {
        listed > 0 && freed * 10 < listed * 9
    }
}
