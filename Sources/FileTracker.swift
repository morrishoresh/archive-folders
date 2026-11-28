import Foundation

/// Follows a file by identity rather than by path, the way Finder follows an open folder: after the file is
/// renamed or moved (including to the Trash), `url` returns its new location. Once the file is deleted
/// permanently (its last link is removed), `isDeleted` becomes true and `onDelete` is called.
final class FileTracker {
    /// Called on the main queue after the file was renamed or moved.
    var onMove: (() -> Void)?
    /// Called on the main queue once, when the file is deleted permanently.
    var onDelete: (() -> Void)?

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    /// Incremented whenever `source` is replaced, so events from a cancelled source are ignored.
    private var generation = 0
    private var lastPath: String
    private var deleted = false

    init(url: URL) throws {
        lastPath = url.path
        lock.lock(); defer { lock.unlock() }
        try watchLocked(url.path)
    }

    deinit {
        lock.lock()
        stopLocked()
        lock.unlock()
    }

    /// The file's current location (its last known location once it is deleted).
    var url: URL {
        lock.lock(); defer { lock.unlock() }
        return URL(fileURLWithPath: currentPathLocked())
    }

    var isDeleted: Bool {
        lock.lock(); defer { lock.unlock() }
        return deleted
    }

    /// True if `url` refers to the tracked file, wherever it is now.
    func isSameFile(as url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var a = stat(), b = stat()
        guard !deleted, fd >= 0, fstat(fd, &a) == 0, stat(url.path, &b) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Renames `newFile` over the tracked file at its current location and tracks the replacement.
    /// `newFile` must be on the same volume.
    func replace(with newFile: URL) throws {
        lock.lock(); defer { lock.unlock() }
        let path = currentPathLocked()
        guard !deleted else { throw ArchiveError.io("\((path as NSString).lastPathComponent) was deleted.") }
        guard rename(newFile.path, path) == 0 else {
            throw ArchiveError.io("Cannot replace \((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
        stopLocked()
        // If the new file cannot be watched, `url` keeps returning `path`.
        try? watchLocked(path)
    }

    private func currentPathLocked() -> String {
        guard !deleted, fd >= 0 else { return lastPath }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(fd, F_GETPATH, &buf) != -1 { lastPath = String(cString: buf) }
        return lastPath
    }

    private func watchLocked(_ path: String) throws {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else {
            throw ArchiveError.io("Cannot open \((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
        self.fd = fd
        generation += 1
        let gen = generation
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.handleEvent(generation: gen) }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    /// Cancels the source; its cancel handler closes the descriptor.
    private func stopLocked() {
        source?.cancel()
        source = nil
        fd = -1
    }

    private func handleEvent(generation gen: Int) {
        lock.lock()
        guard gen == generation, !deleted, fd >= 0 else { lock.unlock(); return }
        var st = stat()
        let gone = fstat(fd, &st) != 0 || st.st_nlink == 0
        if gone {
            deleted = true
            stopLocked()
        } else {
            _ = currentPathLocked()
        }
        lock.unlock()
        if gone { onDelete?() } else { onMove?() }
    }
}
