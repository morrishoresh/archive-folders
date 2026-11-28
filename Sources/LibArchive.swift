import Foundation

/// Owns a copy of an archive entry header read from the original archive.
final class LAEntryBox {
    let ptr: OpaquePointer
    init(cloning entry: OpaquePointer) { ptr = archive_entry_clone(entry) }
    deinit { archive_entry_free(ptr) }
}

struct LAItem {
    var path: String
    var isDirectory: Bool
    var isRegular: Bool      // regular file with its own data (not a hard link)
    var size: UInt64
    var modDate: Date
    var header: LAEntryBox
}

struct LAListing {
    var format: Int32
    var formatName: String
    var filters: [Int32]     // index 0 is closest to the format
    var items: [LAItem]
}

enum LAWriteItem {
    case directory(path: String, mtime: Date, header: LAEntryBox?)
    case file(path: String, mtime: Date, header: LAEntryBox?, data: URL)
    case special(path: String, header: LAEntryBox)
}

enum LibArchive {
    private static let ifmt: mode_t = 0o170000
    private static let ifreg: mode_t = 0o100000
    private static let ifdir: mode_t = 0o040000

    private static func error(_ a: OpaquePointer?, _ what: String) -> ArchiveError {
        let msg = a.flatMap { archive_error_string($0) }.map { String(cString: $0) } ?? "unknown error"
        return .io("\(what): \(msg)")
    }

    private static func openReader(_ url: URL) throws -> OpaquePointer {
        guard let a = archive_read_new() else { throw ArchiveError.io("libarchive unavailable") }
        archive_read_support_filter_all(a)
        archive_read_support_format_all(a)
        guard archive_read_open_filename(a, url.path, 64 * 1024) == ARCHIVE_OK else {
            let e = error(a, "Cannot open \(url.lastPathComponent)")
            archive_read_free(a)
            throw e
        }
        return a
    }

    private static func pathname(_ e: OpaquePointer) -> String {
        if let p = archive_entry_pathname_utf8(e) { return String(cString: p) }
        if let p = archive_entry_pathname(e) { return String(cString: p) }
        return ""
    }

    static func list(_ url: URL) throws -> LAListing {
        let a = try openReader(url)
        defer { archive_read_free(a) }
        var items: [LAItem] = []
        var entry: OpaquePointer?
        while true {
            let rc = archive_read_next_header(a, &entry)
            if rc == ARCHIVE_EOF { break }
            guard rc == ARCHIVE_OK || rc == ARCHIVE_WARN, let e = entry else {
                throw error(a, "Cannot read \(url.lastPathComponent)")
            }
            let type = archive_entry_filetype(e) & ifmt
            let hardlink = archive_entry_hardlink(e) != nil
            items.append(LAItem(
                path: pathname(e),
                isDirectory: type == ifdir,
                isRegular: type == ifreg && !hardlink,
                size: UInt64(max(0, archive_entry_size(e))),
                modDate: Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(e))),
                header: LAEntryBox(cloning: e)))
            archive_read_data_skip(a)
        }
        let format = archive_format(a)
        let name = archive_format_name(a).map { String(cString: $0) } ?? "archive"
        var filters: [Int32] = []
        let count = archive_filter_count(a)
        if count > 1 { for i in 0..<(count - 1) { filters.append(archive_filter_code(a, i)) } }
        if items.isEmpty && format == 0 { throw ArchiveError.unsupported("not a recognised archive") }
        return LAListing(format: format, formatName: name, filters: filters.filter { $0 != 0 }, items: items)
    }

    /// One pass over the archive; `destination(i)` returns where to put regular file `i`, or nil to skip it.
    static func extractAll(_ url: URL, destination: (Int) -> URL?) throws {
        let a = try openReader(url)
        defer { archive_read_free(a) }
        var entry: OpaquePointer?
        var index = 0
        let chunk = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while true {
            let rc = archive_read_next_header(a, &entry)
            if rc == ARCHIVE_EOF { break }
            guard rc == ARCHIVE_OK || rc == ARCHIVE_WARN else { throw error(a, "Cannot read \(url.lastPathComponent)") }
            defer { index += 1 }
            guard let dest = destination(index) else { archive_read_data_skip(a); continue }
            let out = try OutputFile(url: dest)
            while true {
                let n = archive_read_data(a, buf, chunk)
                if n == 0 { break }
                guard n > 0 else { throw error(a, "Cannot extract \(pathname(entry!))") }
                try out.write(buf, count: n)
            }
        }
    }

    /// Format code to write with, or nil when libarchive cannot write this kind of archive.
    static func writeFormat(for format: Int32) -> Int32? {
        switch format & 0xff0000 {
        case 0x30000: return 0x30003            // tar → pax restricted
        case 0x10000: return format == 0x10000 ? 0x10004 : format  // cpio → newc
        case 0xE0000, 0xA0000: return format    // 7-Zip, xar
        default: return nil
        }
    }

    static func canWrite(format: Int32, filters: [Int32]) -> Bool {
        guard let wf = writeFormat(for: format), let a = archive_write_new() else { return false }
        defer { archive_write_free(a) }
        guard archive_write_set_format(a, wf) == ARCHIVE_OK else { return false }
        for f in filters.reversed() where archive_write_add_filter(a, f) != ARCHIVE_OK { return false }
        return true
    }

    static func write(_ items: [LAWriteItem], format: Int32, filters: [Int32], to url: URL) throws {
        guard let wf = writeFormat(for: format), let a = archive_write_new() else {
            throw ArchiveError.unsupported("this archive format is read-only")
        }
        defer { archive_write_free(a) }
        guard archive_write_set_format(a, wf) == ARCHIVE_OK else { throw error(a, "Cannot write") }
        for f in filters.reversed() where archive_write_add_filter(a, f) != ARCHIVE_OK { throw error(a, "Cannot write") }
        guard archive_write_open_filename(a, url.path) == ARCHIVE_OK else { throw error(a, "Cannot write") }

        func makeEntry(_ header: LAEntryBox?) -> OpaquePointer {
            if let h = header { return archive_entry_clone(h.ptr) }
            let e = archive_entry_new()!
            archive_entry_set_uid(e, Int64(getuid()))
            archive_entry_set_gid(e, Int64(getgid()))
            return e
        }

        let chunk = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        for item in items {
            let e: OpaquePointer
            var data: RandomAccessFile?
            switch item {
            case .directory(let path, let mtime, let header):
                e = makeEntry(header)
                archive_entry_update_pathname_utf8(e, path)
                archive_entry_set_filetype(e, UInt32(ifdir))
                if header == nil { archive_entry_set_perm(e, 0o755) }
                archive_entry_set_size(e, 0)
                archive_entry_set_mtime(e, time_t(mtime.timeIntervalSince1970), 0)
            case .file(let path, let mtime, let header, let url):
                let f = try RandomAccessFile(url: url)
                data = f
                e = makeEntry(header)
                archive_entry_update_pathname_utf8(e, path)
                archive_entry_set_filetype(e, UInt32(ifreg))
                if header == nil { archive_entry_set_perm(e, 0o644) }
                archive_entry_set_size(e, Int64(f.size))
                archive_entry_set_mtime(e, time_t(mtime.timeIntervalSince1970), 0)
            case .special(let path, let header):
                e = archive_entry_clone(header.ptr)
                archive_entry_update_pathname_utf8(e, path)
            }
            defer { archive_entry_free(e) }
            let rc = archive_write_header(a, e)
            guard rc == ARCHIVE_OK || rc == ARCHIVE_WARN else { throw error(a, "Cannot write") }
            if let f = data {
                var pos: UInt64 = 0
                while pos < f.size {
                    let n = Int(min(UInt64(chunk), f.size - pos))
                    try f.read(at: pos, into: buf, count: n)
                    guard archive_write_data(a, buf, n) == n else { throw error(a, "Cannot write") }
                    pos += UInt64(n)
                }
            }
            archive_write_finish_entry(a)
        }
        guard archive_write_close(a) == ARCHIVE_OK else { throw error(a, "Cannot write") }
    }
}
