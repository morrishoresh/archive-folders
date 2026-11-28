import Foundation

/// Snapshot of one item, safe to hand to other threads.
struct NodeInfo {
    let name: String
    let isDirectory: Bool
    let size: UInt64
    let modDate: Date
    let createDate: Date
    let etag: String
}

enum DAVError: Error {
    case notFound, conflict, exists, forbidden, readOnly, isDirectory, preconditionFailed
    case failed(String)
}

private enum Content {
    case none
    case zip(ZipEntry, ZipReader)
    case la(Int)
    case local(URL)
}

private struct ZipMeta {
    var versionMadeBy: UInt16
    var externalAttributes: UInt32
    var internalAttributes: UInt16
    var extra: [UInt8]
}

private final class Node {
    private static var nextID: UInt64 = 1
    private static let idLock = NSLock()
    let id: UInt64
    var name: String
    weak var parent: Node?
    let isDirectory: Bool
    var children: [String: Node] = [:]
    var content: Content = .none
    var size: UInt64 = 0
    var modDate: Date
    var createDate: Date
    var generation = 0
    var hidden = false
    var zipMeta: ZipMeta?
    var laHeader: LAEntryBox?
    var cacheURL: URL?
    let extractLock = NSLock()

    init(name: String, isDirectory: Bool, date: Date) {
        Node.idLock.lock()
        id = Node.nextID
        Node.nextID += 1
        Node.idLock.unlock()
        self.name = name
        self.isDirectory = isDirectory
        modDate = date
        createDate = date
    }

    var info: NodeInfo {
        NodeInfo(name: name, isDirectory: isDirectory, size: isDirectory ? 0 : size, modDate: modDate,
                 createDate: createDate, etag: "\"\(id)-\(generation)-\(size)\"")
    }
}

/// Unicode-normalised lookup key (Finder may send decomposed names for precomposed entries and vice versa).
private func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping }

/// Names macOS creates for its own bookkeeping. They are kept in memory only, never written to the archive.
func isEphemeralName(_ name: String) -> Bool {
    name.hasPrefix("._") || name.contains("(A Document Being Saved By ") || [
        ".DS_Store", ".TemporaryItems", ".Trashes", ".fseventsd", ".Spotlight-V100",
        ".metadata_never_index", ".metadata_never_index_unless_rootfs", ".apdisk",
    ].contains(name)
}

final class ArchiveSession {
    enum Status: Equatable {
        case clean, dirty, saving
        case failed(String)
    }

    /// Follows the archive file when it is renamed or moved (e.g. to the Trash).
    let tracker: FileTracker
    /// The archive file's current location.
    var archiveURL: URL { tracker.url }
    let displayName: String
    let formatName: String
    private(set) var readOnly: Bool
    var onStatusChange: ((Status) -> Void)?
    private var currentStatus: Status = .clean
    private(set) var status: Status {
        get { lock.lock(); defer { lock.unlock() }; return currentStatus }
        set {
            lock.lock()
            let changed = currentStatus != newValue
            currentStatus = newValue
            lock.unlock()
            if changed { DispatchQueue.main.async { self.onStatusChange?(newValue) } }
        }
    }

    private enum Format {
        case zip(comment: [UInt8])
        case libarchive(format: Int32, filters: [Int32])
    }

    private let format: Format
    private let tempDir: URL
    private let lock = NSRecursiveLock()
    private let root: Node
    private var unrepresentableZip: [(ZipEntry, ZipReader)] = []
    private var unrepresentableLA: [LAItem] = []
    private var laExtracted = false
    private let laExtractLock = NSLock()
    private var mutationCounter = 0
    private var committedCounter = 0
    private var pendingDeletion: [URL] = []
    private let commitQueue = DispatchQueue(label: "ArchiveSession.commit")
    private var commitScheduled = false
    private var lastMutation = Date()
    private static let commitDelay: TimeInterval = 1.5

    init(url: URL) throws {
        let fileURL = url.resolvingSymlinksInPath()
        tracker = try FileTracker(url: fileURL)
        displayName = fileURL.lastPathComponent
        let fm = FileManager.default
        tempDir = fm.temporaryDirectory.appendingPathComponent("ArchiveFolders-\(UUID().uuidString)")
        for sub in ["put", "extract", "la"] {
            try fm.createDirectory(at: tempDir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let attrs = try fm.attributesOfItem(atPath: fileURL.path)
        let fileDate = attrs[.modificationDate] as? Date ?? Date()
        root = Node(name: "", isDirectory: true, date: fileDate)

        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let ext = fileURL.pathExtension.lowercased()
        var magic: [UInt8] = []
        if size >= 4, let f = try? RandomAccessFile(url: fileURL) { magic = (try? f.read(at: 0, count: 4)) ?? [] }
        let looksZip = magic.count == 4 && magic[0] == 0x50 && magic[1] == 0x4b && [3, 5, 7].contains(magic[2])

        var writable = access(fileURL.path, W_OK) == 0
            && access(fileURL.deletingLastPathComponent().path, W_OK) == 0
        var zipToLoad: ZipReader?
        var laToLoad: LAListing?
        if size == 0 && ext == "zip" {
            format = .zip(comment: [])
            formatName = "ZIP"
        } else if looksZip || ["zip", "jar", "epub", "apk", "ipa", "cbz"].contains(ext), let reader = try? ZipReader(url: fileURL) {
            format = .zip(comment: reader.comment)
            formatName = "ZIP"
            zipToLoad = reader
        } else {
            let listing = try LibArchive.list(fileURL)
            format = .libarchive(format: listing.format, filters: listing.filters)
            formatName = listing.formatName
            writable = writable && LibArchive.canWrite(format: listing.format, filters: listing.filters)
            laToLoad = listing
        }
        readOnly = !writable
        if let r = zipToLoad { loadZip(r) }
        if let l = laToLoad { loadLA(l) }
    }

    deinit { try? FileManager.default.removeItem(at: tempDir) }

    // MARK: Loading

    private func splitPath(_ s: String) -> [String]? {
        let comps = s.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        if comps.isEmpty || comps.contains("..") || comps.contains(where: { $0.contains("\0") }) { return nil }
        return comps
    }

    /// Creates `comps` (and missing parents) or returns what's there, replacing a node of the other kind.
    @discardableResult
    private func insert(_ comps: [String], isDirectory: Bool, date: Date) -> Node {
        var dir = root
        for (i, name) in comps.enumerated() {
            let last = i == comps.count - 1
            let wantDir = last ? isDirectory : true
            if let existing = dir.children[key(name)], existing.isDirectory == wantDir, !(last && !wantDir) {
                dir = existing
                continue
            }
            let node = Node(name: name, isDirectory: wantDir, date: date)
            node.parent = dir
            dir.children[key(name)] = node
            dir = node
        }
        return dir
    }

    private func loadZip(_ reader: ZipReader) {
        for e in reader.entries {
            let name = e.versionMadeBy >> 8 == 0 ? e.name.replacingOccurrences(of: "\\", with: "/") : e.name
            guard let comps = splitPath(name) else { unrepresentableZip.append((e, reader)); continue }
            let node = insert(comps, isDirectory: e.isDirectory, date: e.modDate)
            node.modDate = e.modDate
            node.createDate = e.modDate
            node.zipMeta = ZipMeta(versionMadeBy: e.versionMadeBy, externalAttributes: e.externalAttributes,
                                   internalAttributes: e.internalAttributes, extra: e.extra)
            if !e.isDirectory {
                node.content = .zip(e, reader)
                node.size = e.uncompressedSize
                node.hidden = e.isSymlink
            }
        }
        root.children[key("__MACOSX")]?.hidden = true
    }

    private func loadLA(_ listing: LAListing) {
        for (i, item) in listing.items.enumerated() {
            guard let comps = splitPath(item.path) else { unrepresentableLA.append(item); continue }
            let node = insert(comps, isDirectory: item.isDirectory, date: item.modDate)
            node.modDate = item.modDate
            node.createDate = item.modDate
            node.laHeader = item.header
            if !item.isDirectory {
                node.size = item.size
                node.content = .la(i)
                node.hidden = !item.isRegular
            }
        }
        root.children[key("__MACOSX")]?.hidden = true
    }

    // MARK: Lookup

    private func node(at path: [String], includeHidden: Bool = false) -> Node? {
        var n = root
        for c in path {
            guard let next = n.children[key(c)], includeHidden || !next.hidden else { return nil }
            n = next
        }
        return n
    }

    private func parentDir(of path: [String]) throws -> Node {
        guard !path.isEmpty else { throw DAVError.forbidden }
        guard let p = node(at: Array(path.dropLast())), p.isDirectory else { throw DAVError.conflict }
        return p
    }

    private func checkName(_ name: String) throws {
        if name.isEmpty || name.contains("/") || name.contains("\0") || name == "." || name == ".." {
            throw DAVError.forbidden
        }
    }

    func info(_ path: [String]) -> NodeInfo? {
        lock.lock(); defer { lock.unlock() }
        return node(at: path)?.info
    }

    func list(_ path: [String]) -> (NodeInfo, [NodeInfo])? {
        lock.lock(); defer { lock.unlock() }
        guard let n = node(at: path) else { return nil }
        let kids = n.isDirectory ? n.children.values.filter { !$0.hidden }.map(\.info) : []
        return (n.info, kids)
    }

    // MARK: Reading

    /// Opens the plain (decompressed) content of a file.
    func openContent(_ path: [String]) throws -> (FileHandle, NodeInfo) {
        lock.lock()
        guard let n = node(at: path) else { lock.unlock(); throw DAVError.notFound }
        guard !n.isDirectory else { lock.unlock(); throw DAVError.isDirectory }
        if let h = openCached(n) { lock.unlock(); return h }
        let content = n.content
        lock.unlock()

        switch content {
        case .la:
            try ensureLAExtracted()
            lock.lock(); defer { lock.unlock() }
            if let h = openCached(n) { return h }
            throw DAVError.failed("content unavailable")
        case .zip(let entry, let reader):
            n.extractLock.lock(); defer { n.extractLock.unlock() }
            lock.lock()
            if let h = openCached(n) { lock.unlock(); return h }
            let generation = n.generation
            let info = n.info
            lock.unlock()
            let url = tempDir.appendingPathComponent("extract/\(UUID().uuidString)")
            do { try reader.extract(entry, to: url) } catch {
                try? FileManager.default.removeItem(at: url)
                throw DAVError.failed(error.localizedDescription)
            }
            guard let handle = try? FileHandle(forReadingFrom: url) else { throw DAVError.failed("cannot open") }
            lock.lock()
            if n.generation == generation, n.cacheURL == nil { n.cacheURL = url } else { pendingDeletion.append(url) }
            lock.unlock()
            return (handle, info)
        case .none, .local:
            throw DAVError.failed("content unavailable")
        }
    }

    private func openCached(_ n: Node) -> (FileHandle, NodeInfo)? {
        var url = n.cacheURL
        if case .local(let u) = n.content { url = u }
        guard let u = url, let h = try? FileHandle(forReadingFrom: u) else { return nil }
        return (h, n.info)
    }

    private func laCacheURL(_ i: Int) -> URL { tempDir.appendingPathComponent("la/\(i)") }

    private func ensureLAExtracted() throws {
        laExtractLock.lock(); defer { laExtractLock.unlock() }
        if laExtracted { return }
        guard case .libarchive = format else { return }
        var wanted = Set<Int>()
        lock.lock()
        walk(root) { n, _ in if case .la(let i) = n.content, !n.hidden { wanted.insert(i) } }
        lock.unlock()
        do {
            try LibArchive.extractAll(archiveURL) { i in wanted.contains(i) ? laCacheURL(i) : nil }
        } catch { throw DAVError.failed(error.localizedDescription) }
        lock.lock()
        walk(root) { n, _ in
            if case .la(let i) = n.content, wanted.contains(i) { n.cacheURL = laCacheURL(i) }
        }
        laExtracted = true
        lock.unlock()
    }

    private func walk(_ n: Node, _ path: [String] = [], _ body: (Node, [String]) -> Void) {
        for child in n.children.values.sorted(by: { $0.name < $1.name }) {
            let p = path + [child.name]
            body(child, p)
            if child.isDirectory { walk(child, p, body) }
        }
    }

    // MARK: Mutations

    private func retire(_ n: Node) {
        if case .local(let u) = n.content { pendingDeletion.append(u) }
        if let u = n.cacheURL, !u.path.hasPrefix(tempDir.appendingPathComponent("la").path) { pendingDeletion.append(u) }
        n.cacheURL = nil
        for c in n.children.values { retire(c) }
    }

    private func touch(_ dir: Node) {
        dir.modDate = Date()
        dir.generation += 1
    }

    private func markDirty(_ paths: [[String]]) {
        guard paths.contains(where: { !$0.contains(where: isEphemeralName) }) else { return }
        mutationCounter += 1
        status = .dirty
        lastMutation = Date()
        if !commitScheduled {
            commitScheduled = true
            commitQueue.asyncAfter(deadline: .now() + Self.commitDelay) { [weak self] in self?.debouncedCommit() }
        }
    }

    func newUploadURL() -> URL { tempDir.appendingPathComponent("put/\(UUID().uuidString)") }

    /// Replaces or creates a file with the content of `file` (taken over by the session). Returns true if created.
    func putFile(_ path: [String], from file: URL) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw DAVError.readOnly }
        let parent = try parentDir(of: path)
        let name = path.last!
        try checkName(name)
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        var created = false
        let n: Node
        if let existing = parent.children[key(name)] {
            guard !existing.hidden else { throw DAVError.forbidden }
            guard !existing.isDirectory else { throw DAVError.isDirectory }
            retire(existing)
            n = existing
        } else {
            n = Node(name: name, isDirectory: false, date: Date())
            n.parent = parent
            parent.children[key(name)] = n
            touch(parent)
            created = true
        }
        n.content = .local(file)
        n.size = size
        n.modDate = Date()
        n.generation += 1
        markDirty([path])
        return created
    }

    /// Creates an empty file if nothing exists at `path` (used by LOCK on an unmapped URL).
    func createEmptyIfMissing(_ path: [String]) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if node(at: path, includeHidden: true) != nil { return false }
        let url = newUploadURL()
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try putFile(path, from: url)
    }

    func makeDirectory(_ path: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw DAVError.readOnly }
        let parent = try parentDir(of: path)
        let name = path.last!
        try checkName(name)
        guard parent.children[key(name)] == nil else { throw DAVError.exists }
        let n = Node(name: name, isDirectory: true, date: Date())
        n.parent = parent
        parent.children[key(name)] = n
        touch(parent)
        markDirty([path])
    }

    func delete(_ path: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw DAVError.readOnly }
        guard !path.isEmpty else { throw DAVError.forbidden }
        guard let n = node(at: path), let parent = n.parent else { throw DAVError.notFound }
        retire(n)
        parent.children[key(n.name)] = nil
        touch(parent)
        for companion in macCompanions(path) {
            if let c = node(at: companion, includeHidden: true), let p = c.parent {
                retire(c)
                p.children[key(c.name)] = nil
            }
        }
        markDirty([path])
    }

    /// Moves or copies `src` to `dst`. Returns true if `dst` did not exist before.
    func transfer(_ src: [String], to dst: [String], overwrite: Bool, copy: Bool) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw DAVError.readOnly }
        guard let s = node(at: src), !src.isEmpty else { throw DAVError.notFound }
        let dstParent = try parentDir(of: dst)
        let name = dst.last!
        try checkName(name)
        if dst.count >= src.count, zip(src, dst).allSatisfy({ key($0) == key($1) }) { throw DAVError.forbidden }
        var created = true
        if let existing = dstParent.children[key(name)] {
            guard overwrite, !existing.hidden else { throw DAVError.preconditionFailed }
            retire(existing)
            dstParent.children[key(name)] = nil
            created = false
        }
        let moved: Node
        if copy {
            moved = try clone(s, name: name)
        } else {
            s.parent?.children[key(s.name)] = nil
            if let p = s.parent { touch(p) }
            s.name = name
            moved = s
        }
        moved.parent = dstParent
        dstParent.children[key(name)] = moved
        touch(dstParent)

        for (from, to) in zip(macCompanions(src), macCompanions(dst)) {
            guard let c = node(at: from, includeHidden: true) else { continue }
            let target = insert(Array(to.dropLast()), isDirectory: true, date: Date())
            if let old = target.children[key(to.last!)] { retire(old) }
            let m = copy ? try clone(c, name: to.last!) : c
            if !copy { c.parent?.children[key(c.name)] = nil; c.name = to.last! }
            m.parent = target
            target.children[key(m.name)] = m
        }
        markDirty([src, dst])
        return created
    }

    private func clone(_ s: Node, name: String) throws -> Node {
        let n = Node(name: name, isDirectory: s.isDirectory, date: s.createDate)
        n.modDate = s.modDate
        n.size = s.size
        n.hidden = s.hidden
        n.zipMeta = s.zipMeta
        n.laHeader = s.laHeader
        switch s.content {
        case .local(let u):
            let copy = newUploadURL()
            do { try FileManager.default.copyItem(at: u, to: copy) } catch { throw DAVError.failed(error.localizedDescription) }
            n.content = .local(copy)
        case .la:
            n.content = s.content
            if let c = s.cacheURL, c.path.hasPrefix(tempDir.appendingPathComponent("la").path) { n.cacheURL = c }
        default:
            n.content = s.content
        }
        for c in s.children.values {
            let cc = try clone(c, name: c.name)
            cc.parent = n
            n.children[key(cc.name)] = cc
        }
        return n
    }

    /// Paths of the AppleDouble entries macOS's Archive Utility stores for `path` under __MACOSX.
    private func macCompanions(_ path: [String]) -> [[String]] {
        guard let last = path.last, root.children[key("__MACOSX")] != nil else { return [] }
        return [["__MACOSX"] + path.dropLast() + ["._" + last], ["__MACOSX"] + path]
    }

    // MARK: Committing

    private func debouncedCommit() {
        lock.lock()
        let wait = Self.commitDelay - Date().timeIntervalSince(lastMutation)
        if wait > 0.05 {
            lock.unlock()
            commitQueue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.debouncedCommit() }
            return
        }
        commitScheduled = false
        lock.unlock()
        try? commit()
    }

    /// Writes pending changes now. Safe to call from any thread except the commit queue.
    func flush() throws {
        try commitQueue.sync { try commit() }
    }

    var hasUnsavedChanges: Bool {
        lock.lock(); defer { lock.unlock() }
        return mutationCounter != committedCounter
    }

    private struct SnapshotItem {
        let node: Node?
        let generation: Int
        let zip: ZipWriteItem?
        let la: LAWriteItem?
    }

    private func commit(to destination: URL? = nil) throws {
        // Deleted permanently: unsaved changes are discarded rather than recreating the file.
        if destination == nil && tracker.isDeleted { return }
        if case .libarchive = format {
            do { try ensureLAExtracted() } catch { status = .failed("\(error)"); throw error }
        }
        lock.lock()
        guard mutationCounter != committedCounter || destination != nil else { lock.unlock(); return }
        let target = mutationCounter
        var items: [SnapshotItem] = []
        switch format {
        case .zip:
            for (e, r) in unrepresentableZip { items.append(rawZipItem(e, r)) }
        case .libarchive:
            for item in unrepresentableLA { items.append(SnapshotItem(node: nil, generation: 0, zip: nil, la: .special(path: item.path, header: item.header))) }
        }
        // Hidden entries (e.g. __MACOSX/._name) came from the archive and are always kept.
        func visit(_ n: Node, _ path: [String], hidden: Bool) {
            for child in n.children.values.sorted(by: { $0.name < $1.name }) {
                let childHidden = hidden || child.hidden
                if !childHidden && isEphemeralName(child.name) { continue }
                let p = path + [child.name]
                items.append(snapshotItem(child, p.joined(separator: "/")))
                if child.isDirectory { visit(child, p, hidden: childHidden) }
            }
        }
        visit(root, [], hidden: false)
        lock.unlock()
        status = .saving

        let fm = FileManager.default
        let finalURL = destination ?? archiveURL
        let tmp = finalURL.deletingLastPathComponent()
            .appendingPathComponent(".\(finalURL.lastPathComponent).saving-\(UUID().uuidString.prefix(8))")
        do {
            switch format {
            case .zip(let comment):
                try ZipWriter.write(items: items.compactMap(\.zip), comment: comment, to: tmp)
            case .libarchive(let f, let filters):
                try LibArchive.write(items.compactMap(\.la), format: f, filters: filters, to: tmp)
            }
            if let mode = (try? fm.attributesOfItem(atPath: archiveURL.path))?[.posixPermissions] as? NSNumber {
                chmod(tmp.path, mode_t(mode.uint16Value))
            }
            if let destination {
                guard rename(tmp.path, destination.path) == 0 else {
                    throw ArchiveError.io("Cannot replace \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
                }
            } else {
                // Replaces the archive wherever it is now, in case it was moved during the save.
                try tracker.replace(with: tmp)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            status = .failed(error.localizedDescription)
            throw error
        }
        if destination != nil { status = hasUnsavedChanges ? .dirty : .clean; return }

        // Point unchanged files at the new archive so later commits copy their compressed data as is.
        var newReader: ZipReader?
        if case .zip = format { newReader = try? ZipReader(url: archiveURL) }
        lock.lock()
        if let reader = newReader {
            let zipItems = items.filter { $0.zip != nil }
            if reader.entries.count == zipItems.count {
                for (item, entry) in zip(zipItems, reader.entries) {
                    guard let n = item.node, n.generation == item.generation else { continue }
                    n.zipMeta = ZipMeta(versionMadeBy: entry.versionMadeBy, externalAttributes: entry.externalAttributes,
                                        internalAttributes: entry.internalAttributes, extra: entry.extra)
                    if n.isDirectory { continue }
                    if case .local(let u) = n.content, n.cacheURL == nil { n.cacheURL = u }
                    n.content = .zip(entry, reader)
                }
            }
        }
        committedCounter = target
        let doomed = pendingDeletion
        pendingDeletion = []
        status = mutationCounter == committedCounter ? .clean : .dirty
        lock.unlock()
        for u in doomed { try? fm.removeItem(at: u) }
    }

    /// Writes the current content to another file (used when saving in place failed).
    func saveCopy(to url: URL) throws {
        try commitQueue.sync { try commit(to: url) }
    }

    private func rawZipItem(_ e: ZipEntry, _ reader: ZipReader) -> SnapshotItem {
        SnapshotItem(node: nil, generation: 0, zip: ZipWriteItem(
            path: e.name, source: e.isDirectory ? .directory : .raw(e, reader),
            modDate: e.modDate, versionMadeBy: e.versionMadeBy, externalAttributes: e.externalAttributes,
            internalAttributes: e.internalAttributes, extra: e.extra), la: nil)
    }

    private func snapshotItem(_ n: Node, _ path: String) -> SnapshotItem {
        switch format {
        case .zip:
            let meta = n.zipMeta ?? ZipMeta(
                versionMadeBy: 0x031e,
                externalAttributes: n.isDirectory ? (0o40755 << 16) | 0x10 : 0o100644 << 16,
                internalAttributes: 0, extra: [])
            var source: ZipWriteItem.Source = .directory
            if !n.isDirectory {
                switch n.content {
                case .zip(let e, let r): source = .raw(e, r)
                case .local(let u): source = .file(u)
                default: source = .file(n.cacheURL!)
                }
            }
            return SnapshotItem(node: n, generation: n.generation, zip: ZipWriteItem(
                path: n.isDirectory ? path + "/" : path, source: source, modDate: n.modDate,
                versionMadeBy: meta.versionMadeBy, externalAttributes: meta.externalAttributes,
                internalAttributes: meta.internalAttributes, extra: meta.extra), la: nil)
        case .libarchive:
            let item: LAWriteItem
            if n.isDirectory {
                item = .directory(path: path, mtime: n.modDate, header: n.laHeader)
            } else if n.hidden, let h = n.laHeader {
                item = .special(path: path, header: h)
            } else {
                var url = n.cacheURL ?? URL(fileURLWithPath: "/dev/null")
                if case .local(let u) = n.content { url = u }
                item = .file(path: path, mtime: n.modDate, header: n.laHeader, data: url)
            }
            return SnapshotItem(node: n, generation: n.generation, zip: nil, la: item)
        }
    }
}
