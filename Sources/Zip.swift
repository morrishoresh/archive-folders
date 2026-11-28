import Foundation
import zlib

enum ArchiveError: LocalizedError {
    case corrupt(String)
    case unsupported(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .corrupt(let s): return "Damaged archive: \(s)"
        case .unsupported(let s): return "Not supported: \(s)"
        case .io(let s): return s
        }
    }
}

private func posixError(_ what: String) -> ArchiveError {
    .io("\(what): \(String(cString: strerror(errno)))")
}

// MARK: - File I/O

final class RandomAccessFile {
    let fd: Int32
    let size: UInt64

    init(url: URL) throws {
        fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw posixError("Cannot open \(url.lastPathComponent)") }
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(fd); throw posixError("Cannot stat \(url.lastPathComponent)") }
        size = UInt64(st.st_size)
    }

    deinit { close(fd) }

    func read(at offset: UInt64, into buffer: UnsafeMutableRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let n = pread(fd, buffer + done, count - done, off_t(offset) + off_t(done))
            if n < 0 { if errno == EINTR { continue }; throw posixError("Read failed") }
            if n == 0 { throw ArchiveError.corrupt("unexpected end of file") }
            done += n
        }
    }

    func read(at offset: UInt64, count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { try read(at: offset, into: $0.baseAddress!, count: count) }
        return bytes
    }
}

final class OutputFile {
    let fd: Int32
    private(set) var offset: UInt64 = 0

    init(url: URL) throws {
        fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw posixError("Cannot create \(url.lastPathComponent)") }
    }

    deinit { close(fd) }

    func write(_ p: UnsafeRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let n = Darwin.write(fd, p + done, count - done)
            if n < 0 { if errno == EINTR { continue }; throw posixError("Write failed") }
            done += n
        }
        offset += UInt64(count)
    }

    func write(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write($0.baseAddress!, count: bytes.count) }
    }

    /// Overwrites bytes at an earlier position without moving the append position.
    func patch(_ bytes: [UInt8], at position: UInt64) throws {
        let n = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!, bytes.count, off_t(position)) }
        guard n == bytes.count else { throw posixError("Write failed") }
    }

    func truncate(to position: UInt64) throws {
        guard ftruncate(fd, off_t(position)) == 0, lseek(fd, off_t(position), SEEK_SET) >= 0 else {
            throw posixError("Write failed")
        }
        offset = position
    }

    func sync() throws {
        guard fsync(fd) == 0 else { throw posixError("Write failed") }
    }
}

// MARK: - Little-endian helpers

extension Array where Element == UInt8 {
    func u16(_ i: Int) -> UInt16 { UInt16(self[i]) | UInt16(self[i + 1]) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i + 4)) << 32 }

    mutating func put16(_ v: UInt16) { append(UInt8(v & 0xff)); append(UInt8(v >> 8)) }
    mutating func put32(_ v: UInt32) { put16(UInt16(v & 0xffff)); put16(UInt16(v >> 16)) }
    mutating func put64(_ v: UInt64) { put32(UInt32(v & 0xffff_ffff)); put32(UInt32(v >> 32)) }
}

/// Splits a zip extra field into (id, payload) records.
func zipExtraRecords(_ extra: [UInt8]) -> [(id: UInt16, data: [UInt8])] {
    var result: [(UInt16, [UInt8])] = []
    var i = 0
    while i + 4 <= extra.count {
        let id = extra.u16(i), len = Int(extra.u16(i + 2))
        guard i + 4 + len <= extra.count else { break }
        result.append((id, Array(extra[(i + 4)..<(i + 4 + len)])))
        i += 4 + len
    }
    return result
}

func zipExtraJoin(_ records: [(id: UInt16, data: [UInt8])]) -> [UInt8] {
    var out: [UInt8] = []
    for r in records { out.put16(r.id); out.put16(UInt16(r.data.count)); out += r.data }
    return out
}

// MARK: - DOS time

func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
    let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let year = Swift.min(Swift.max(c.year ?? 1980, 1980), 2107)
    let time = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2)
    let day = UInt16((year - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
    return (time, day)
}

func dateFromDOS(time: UInt16, date: UInt16) -> Date {
    var c = DateComponents()
    c.year = Int(date >> 9) + 1980
    c.month = Swift.max(1, Int((date >> 5) & 0xf))
    c.day = Swift.max(1, Int(date & 0x1f))
    c.hour = Int(time >> 11)
    c.minute = Int((time >> 5) & 0x3f)
    c.second = Int(time & 0x1f) * 2
    return Calendar.current.date(from: c) ?? Date(timeIntervalSince1970: 0)
}

private let cp437High: [UInt16] = [
    0xC7, 0xFC, 0xE9, 0xE2, 0xE4, 0xE0, 0xE5, 0xE7, 0xEA, 0xEB, 0xE8, 0xEF, 0xEE, 0xEC, 0xC4, 0xC5,
    0xC9, 0xE6, 0xC6, 0xF4, 0xF6, 0xF2, 0xFB, 0xF9, 0xFF, 0xD6, 0xDC, 0xA2, 0xA3, 0xA5, 0x20A7, 0x192,
    0xE1, 0xED, 0xF3, 0xFA, 0xF1, 0xD1, 0xAA, 0xBA, 0xBF, 0x2310, 0xAC, 0xBD, 0xBC, 0xA1, 0xAB, 0xBB,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
    0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x255E, 0x255F, 0x255A, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256C, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256B, 0x256A, 0x2518, 0x250C, 0x2588, 0x2584, 0x258C, 0x2590, 0x2580,
    0x3B1, 0xDF, 0x393, 0x3C0, 0x3A3, 0x3C3, 0xB5, 0x3C4, 0x3A6, 0x398, 0x3A9, 0x3B4, 0x221E, 0x3C6, 0x3B5, 0x2229,
    0x2261, 0xB1, 0x2265, 0x2264, 0x2320, 0x2321, 0xF7, 0x2248, 0xB0, 0x2219, 0xB7, 0x221A, 0x207F, 0xB2, 0x25A0, 0xA0,
]

private func decodeCP437(_ bytes: [UInt8]) -> String {
    String(String.UnicodeScalarView(bytes.map { b in
        b < 0x80 ? Unicode.Scalar(b) : Unicode.Scalar(cp437High[Int(b) - 0x80])!
    }))
}

// MARK: - Reader

struct ZipEntry {
    var name: String
    var versionMadeBy: UInt16
    var versionNeeded: UInt16
    var flags: UInt16
    var method: UInt16
    var dosTime: UInt16
    var dosDate: UInt16
    var crc32: UInt32
    var compressedSize: UInt64
    var uncompressedSize: UInt64
    var localHeaderOffset: UInt64
    var internalAttributes: UInt16
    var externalAttributes: UInt32
    var extra: [UInt8]
    var modDate: Date

    var isDirectory: Bool { name.hasSuffix("/") }
    var isEncrypted: Bool { flags & 1 != 0 }
    var unixMode: UInt32? { versionMadeBy >> 8 == 3 ? externalAttributes >> 16 : nil }
    var isSymlink: Bool { (unixMode ?? 0) & 0o170000 == 0o120000 }
}

final class ZipReader {
    let file: RandomAccessFile
    let entries: [ZipEntry]
    let comment: [UInt8]

    init(url: URL) throws {
        file = try RandomAccessFile(url: url)
        let size = file.size
        guard size >= 22 else { throw ArchiveError.corrupt("too small to be a zip file") }
        let tailLen = Int(Swift.min(size, 22 + 65535 + 20))
        let tailStart = size - UInt64(tailLen)
        let tail = try file.read(at: tailStart, count: tailLen)
        var eocd = -1
        var i = tailLen - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4b, tail[i + 2] == 5, tail[i + 3] == 6 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ArchiveError.corrupt("end of central directory not found") }
        var count = UInt64(tail.u16(eocd + 10))
        var cdSize = UInt64(tail.u32(eocd + 12))
        var cdOffset = UInt64(tail.u32(eocd + 16))
        let commentLen = Int(tail.u16(eocd + 20))
        comment = Array(tail[(eocd + 22)..<Swift.min(tailLen, eocd + 22 + commentLen)])

        // Zip64 end of central directory locator sits right before the EOCD.
        if eocd >= 20, tail.u32(eocd - 20) == 0x0706_4b50 {
            let z64Offset = tail.u64(eocd - 20 + 8)
            let rec = try file.read(at: z64Offset, count: 56)
            guard rec.u32(0) == 0x0606_4b50 else { throw ArchiveError.corrupt("bad zip64 record") }
            count = rec.u64(32)
            cdSize = rec.u64(40)
            cdOffset = rec.u64(48)
        }

        // Prepended data (e.g. self-extracting stubs) shifts all offsets.
        let eocdAbsolute = tailStart + UInt64(eocd)
        var shift: Int64 = 0
        if cdOffset + cdSize < eocdAbsolute, count > 0 {
            let probe = try? file.read(at: cdOffset, count: 4)
            if probe.map({ $0.u32(0) }) != 0x0201_4b50 {
                shift = Int64(eocdAbsolute) - Int64(cdOffset + cdSize)
                if eocd >= 20, tail.u32(eocd - 20) == 0x0706_4b50 { shift -= 56 + 20 }
            }
        }
        guard cdSize < 1 << 31 else { throw ArchiveError.unsupported("central directory too large") }
        let cd = try file.read(at: UInt64(Int64(cdOffset) + shift), count: Int(cdSize))
        var result: [ZipEntry] = []
        result.reserveCapacity(Int(Swift.min(count, 1_000_000)))
        var p = 0
        while p + 46 <= cd.count, cd.u32(p) == 0x0201_4b50 {
            let nameLen = Int(cd.u16(p + 28)), extraLen = Int(cd.u16(p + 30)), commentLen = Int(cd.u16(p + 32))
            guard p + 46 + nameLen + extraLen + commentLen <= cd.count else { break }
            let nameBytes = Array(cd[(p + 46)..<(p + 46 + nameLen)])
            let extra = Array(cd[(p + 46 + nameLen)..<(p + 46 + nameLen + extraLen)])
            let flags = cd.u16(p + 8)
            var usize = UInt64(cd.u32(p + 24)), csize = UInt64(cd.u32(p + 20)), offset = UInt64(cd.u32(p + 42))
            var mtime: Date?
            var unicodeName: String?
            for rec in zipExtraRecords(extra) {
                switch rec.id {
                case 0x0001:
                    var q = 0
                    if usize == 0xffff_ffff, q + 8 <= rec.data.count { usize = rec.data.u64(q); q += 8 }
                    if csize == 0xffff_ffff, q + 8 <= rec.data.count { csize = rec.data.u64(q); q += 8 }
                    if offset == 0xffff_ffff, q + 8 <= rec.data.count { offset = rec.data.u64(q); q += 8 }
                case 0x5455:
                    if rec.data.count >= 5, rec.data[0] & 1 != 0 {
                        mtime = Date(timeIntervalSince1970: TimeInterval(Int32(bitPattern: rec.data.u32(1))))
                    }
                case 0x7075:
                    if rec.data.count > 5 { unicodeName = String(bytes: rec.data[5...], encoding: .utf8) }
                default: break
                }
            }
            let name: String
            if flags & 0x800 != 0, let s = String(bytes: nameBytes, encoding: .utf8) { name = s }
            else if let s = unicodeName { name = s }
            else if let s = String(bytes: nameBytes, encoding: .utf8) { name = s }
            else { name = decodeCP437(nameBytes) }
            let dosTime = cd.u16(p + 12), dosDate = cd.u16(p + 14)
            result.append(ZipEntry(
                name: name, versionMadeBy: cd.u16(p + 4), versionNeeded: cd.u16(p + 6), flags: flags,
                method: cd.u16(p + 10), dosTime: dosTime, dosDate: dosDate, crc32: cd.u32(p + 16),
                compressedSize: csize, uncompressedSize: usize,
                localHeaderOffset: UInt64(Int64(offset) + shift),
                internalAttributes: cd.u16(p + 36), externalAttributes: cd.u32(p + 38), extra: extra,
                modDate: mtime ?? dateFromDOS(time: dosTime, date: dosDate)))
            p += 46 + nameLen + extraLen + commentLen
        }
        entries = result
    }

    func dataOffset(of e: ZipEntry) throws -> UInt64 {
        let h = try file.read(at: e.localHeaderOffset, count: 30)
        guard h.u32(0) == 0x0403_4b50 else { throw ArchiveError.corrupt("bad local header for \(e.name)") }
        return e.localHeaderOffset + 30 + UInt64(h.u16(26)) + UInt64(h.u16(28))
    }

    /// Decompresses an entry into a new file at `url`.
    func extract(_ e: ZipEntry, to url: URL) throws {
        if e.isEncrypted { throw ArchiveError.unsupported("\(e.name) is encrypted") }
        guard e.method == 0 || e.method == 8 else {
            throw ArchiveError.unsupported("\(e.name) uses compression method \(e.method)")
        }
        let out = try OutputFile(url: url)
        let chunk = 256 * 1024
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { inBuf.deallocate(); outBuf.deallocate() }
        var offset = try dataOffset(of: e)
        var remaining = e.compressedSize
        var crc: UInt = crc32(0, nil, 0)
        var total: UInt64 = 0

        if e.method == 0 {
            while remaining > 0 {
                let n = Int(Swift.min(UInt64(chunk), remaining))
                try file.read(at: offset, into: inBuf, count: n)
                crc = crc32(crc, inBuf, uInt(n))
                try out.write(inBuf, count: n)
                offset += UInt64(n); remaining -= UInt64(n); total += UInt64(n)
            }
        } else {
            var strm = z_stream()
            guard inflateInit2_(&strm, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw ArchiveError.io("zlib init failed")
            }
            defer { inflateEnd(&strm) }
            var status: Int32 = Z_OK
            repeat {
                if strm.avail_in == 0 {
                    guard remaining > 0 else { throw ArchiveError.corrupt("\(e.name) is truncated") }
                    let n = Int(Swift.min(UInt64(chunk), remaining))
                    try file.read(at: offset, into: inBuf, count: n)
                    offset += UInt64(n); remaining -= UInt64(n)
                    strm.next_in = inBuf
                    strm.avail_in = uInt(n)
                }
                strm.next_out = outBuf
                strm.avail_out = uInt(chunk)
                status = inflate(&strm, Z_NO_FLUSH)
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw ArchiveError.corrupt("\(e.name) cannot be decompressed")
                }
                let produced = chunk - Int(strm.avail_out)
                if produced > 0 {
                    crc = crc32(crc, outBuf, uInt(produced))
                    try out.write(outBuf, count: produced)
                    total += UInt64(produced)
                }
            } while status != Z_STREAM_END
        }
        guard total == e.uncompressedSize, UInt32(crc) == e.crc32 else {
            throw ArchiveError.corrupt("\(e.name) failed its checksum")
        }
    }
}

// MARK: - Writer

struct ZipWriteItem {
    enum Source {
        case directory
        case raw(ZipEntry, ZipReader)
        case file(URL)
    }

    var path: String            // directories end with "/"
    var source: Source
    var modDate: Date
    var versionMadeBy: UInt16
    var externalAttributes: UInt32
    var internalAttributes: UInt16
    var extra: [UInt8]          // extra records to keep (zip64 and unicode-path records are regenerated/dropped)
}

private let storedExtensions: Set<String> = [
    "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst", "lz4", "jpg", "jpeg", "png", "gif", "heic", "heif",
    "webp", "avif", "mp3", "m4a", "aac", "ogg", "opus", "flac", "mp4", "m4v", "mov", "mkv", "webm", "avi",
    "docx", "xlsx", "pptx", "pages", "numbers", "key", "jar", "apk", "ipa", "epub", "dmg", "pdf",
]

enum ZipWriter {
    private struct Written {
        var name: [UInt8]
        var versionMadeBy, versionNeeded, flags, method, dosTime, dosDate, internalAttributes: UInt16
        var crc: UInt32
        var csize, usize, offset: UInt64
        var externalAttributes: UInt32
        var extra: [UInt8]
    }

    static func write(items: [ZipWriteItem], comment: [UInt8], to url: URL) throws {
        let out = try OutputFile(url: url)
        var written: [Written] = []
        written.reserveCapacity(items.count)
        let chunk = 256 * 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        let buf2 = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk + 1024)
        defer { buf.deallocate(); buf2.deallocate() }

        for item in items {
            let nameBytes = Array(item.path.utf8)
            let offset = out.offset
            let (dosTime, dosDate) = dosDateTime(item.modDate)
            var keep = zipExtraRecords(item.extra).filter { ![0x0001, 0x7075, 0x6375].contains($0.id) }

            switch item.source {
            case .directory:
                keep = keep.filter { $0.id != 0x5455 } + [timestampRecord(item.modDate)]
                let extra = zipExtraJoin(keep)
                var w = Written(name: nameBytes, versionMadeBy: item.versionMadeBy, versionNeeded: 20, flags: 0x800,
                                method: 0, dosTime: dosTime, dosDate: dosDate, internalAttributes: 0, crc: 0,
                                csize: 0, usize: 0, offset: offset, externalAttributes: item.externalAttributes, extra: extra)
                try out.write(localHeader(&w, zip64: false))
                written.append(w)

            case .raw(let e, let reader):
                let descriptor = e.flags & 0x8 != 0 && e.isEncrypted
                let zip64 = e.compressedSize >= 0xffff_ffff || e.uncompressedSize >= 0xffff_ffff
                var flags = (e.flags | 0x800)
                if !descriptor { flags &= ~0x8 }
                var w = Written(name: nameBytes, versionMadeBy: item.versionMadeBy,
                                versionNeeded: Swift.max(e.versionNeeded, zip64 ? 45 : 20), flags: flags,
                                method: e.method, dosTime: e.dosTime, dosDate: e.dosDate,
                                internalAttributes: item.internalAttributes, crc: e.crc32,
                                csize: e.compressedSize, usize: e.uncompressedSize, offset: offset,
                                externalAttributes: item.externalAttributes, extra: zipExtraJoin(keep))
                try out.write(localHeader(&w, zip64: zip64, zeroSizes: descriptor))
                var src = try reader.dataOffset(of: e)
                var remaining = e.compressedSize
                while remaining > 0 {
                    let n = Int(Swift.min(UInt64(chunk), remaining))
                    try reader.file.read(at: src, into: buf, count: n)
                    try out.write(buf, count: n)
                    src += UInt64(n); remaining -= UInt64(n)
                }
                if descriptor {
                    var d: [UInt8] = []
                    d.put32(0x0807_4b50); d.put32(e.crc32)
                    if zip64 { d.put64(e.compressedSize); d.put64(e.uncompressedSize) }
                    else { d.put32(UInt32(e.compressedSize)); d.put32(UInt32(e.uncompressedSize)) }
                    try out.write(d)
                }
                written.append(w)

            case .file(let fileURL):
                let input = try RandomAccessFile(url: fileURL)
                let usize = input.size
                let zip64 = usize >= 0xffff_0000
                keep = keep.filter { $0.id != 0x5455 && $0.id != 0x000a } + [timestampRecord(item.modDate)]
                let ext = (item.path as NSString).pathExtension.lowercased()
                var method: UInt16 = (usize < 64 || storedExtensions.contains(ext)) ? 0 : 8
                var w = Written(name: nameBytes, versionMadeBy: item.versionMadeBy, versionNeeded: zip64 ? 45 : 20,
                                flags: 0x800, method: method, dosTime: dosTime, dosDate: dosDate,
                                internalAttributes: item.internalAttributes, crc: 0, csize: 0, usize: usize,
                                offset: offset, externalAttributes: item.externalAttributes, extra: zipExtraJoin(keep))
                try out.write(localHeader(&w, zip64: zip64))
                let dataStart = out.offset
                var crc: UInt = crc32(0, nil, 0)
                if method == 8 {
                    crc = try deflateCopy(input, to: out, inBuf: buf, outBuf: buf2, chunk: chunk)
                    if out.offset - dataStart >= usize {
                        // Incompressible: rewrite as stored.
                        try out.truncate(to: dataStart)
                        method = 0
                    }
                }
                if method == 0 {
                    crc = crc32(0, nil, 0)
                    var pos: UInt64 = 0
                    while pos < usize {
                        let n = Int(Swift.min(UInt64(chunk), usize - pos))
                        try input.read(at: pos, into: buf, count: n)
                        crc = crc32(crc, buf, uInt(n))
                        try out.write(buf, count: n)
                        pos += UInt64(n)
                    }
                }
                w.method = method
                w.crc = UInt32(crc)
                w.csize = out.offset - dataStart
                var tmp = w
                try out.patch(localHeader(&tmp, zip64: zip64), at: offset)
                written.append(w)
            }
        }

        // Central directory
        let cdStart = out.offset
        for w in written {
            let needZip64 = w.usize >= 0xffff_ffff || w.csize >= 0xffff_ffff || w.offset >= 0xffff_ffff
            var z64: [UInt8] = []
            if w.usize >= 0xffff_ffff { z64.put64(w.usize) }
            if w.csize >= 0xffff_ffff { z64.put64(w.csize) }
            if w.offset >= 0xffff_ffff { z64.put64(w.offset) }
            var extra = w.extra
            if needZip64 { extra = zipExtraJoin([(0x0001, z64)]) + extra }
            var h: [UInt8] = []
            h.put32(0x0201_4b50)
            h.put16(w.versionMadeBy)
            h.put16(needZip64 ? Swift.max(w.versionNeeded, 45) : w.versionNeeded)
            h.put16(w.flags); h.put16(w.method); h.put16(w.dosTime); h.put16(w.dosDate); h.put32(w.crc)
            h.put32(UInt32(Swift.min(w.csize, 0xffff_ffff)))
            h.put32(UInt32(Swift.min(w.usize, 0xffff_ffff)))
            h.put16(UInt16(w.name.count)); h.put16(UInt16(extra.count)); h.put16(0); h.put16(0)
            h.put16(w.internalAttributes); h.put32(w.externalAttributes)
            h.put32(UInt32(Swift.min(w.offset, 0xffff_ffff)))
            h += w.name
            h += extra
            try out.write(h)
        }
        let cdSize = out.offset - cdStart
        let count = UInt64(written.count)
        var end: [UInt8] = []
        if count >= 0xffff || cdSize >= 0xffff_ffff || cdStart >= 0xffff_ffff {
            let z64Start = out.offset
            end.put32(0x0606_4b50); end.put64(44); end.put16(0x031e); end.put16(45)
            end.put32(0); end.put32(0); end.put64(count); end.put64(count); end.put64(cdSize); end.put64(cdStart)
            end.put32(0x0706_4b50); end.put32(0); end.put64(z64Start); end.put32(1)
        }
        end.put32(0x0605_4b50); end.put16(0); end.put16(0)
        end.put16(UInt16(Swift.min(count, 0xffff))); end.put16(UInt16(Swift.min(count, 0xffff)))
        end.put32(UInt32(Swift.min(cdSize, 0xffff_ffff))); end.put32(UInt32(Swift.min(cdStart, 0xffff_ffff)))
        let c = Array(comment.prefix(0xffff))
        end.put16(UInt16(c.count)); end += c
        try out.write(end)
        try out.sync()
    }

    private static func timestampRecord(_ date: Date) -> (id: UInt16, data: [UInt8]) {
        var d: [UInt8] = [1]
        d.put32(UInt32(bitPattern: Int32(clamping: Int64(date.timeIntervalSince1970))))
        return (0x5455, d)
    }

    private static func localHeader(_ w: inout Written, zip64: Bool, zeroSizes: Bool = false) -> [UInt8] {
        var extra = w.extra
        if zip64 {
            var z: [UInt8] = []
            z.put64(zeroSizes ? 0 : w.usize); z.put64(zeroSizes ? 0 : w.csize)
            extra = zipExtraJoin([(0x0001, z)]) + extra
        }
        var h: [UInt8] = []
        h.put32(0x0403_4b50)
        h.put16(w.versionNeeded); h.put16(w.flags); h.put16(w.method); h.put16(w.dosTime); h.put16(w.dosDate)
        h.put32(zeroSizes ? 0 : w.crc)
        h.put32(zip64 ? 0xffff_ffff : (zeroSizes ? 0 : UInt32(w.csize)))
        h.put32(zip64 ? 0xffff_ffff : (zeroSizes ? 0 : UInt32(w.usize)))
        h.put16(UInt16(w.name.count)); h.put16(UInt16(extra.count))
        h += w.name
        h += extra
        return h
    }

    private static func deflateCopy(_ input: RandomAccessFile, to out: OutputFile,
                                    inBuf: UnsafeMutablePointer<UInt8>, outBuf: UnsafeMutablePointer<UInt8>,
                                    chunk: Int) throws -> UInt {
        var strm = z_stream()
        guard deflateInit2_(&strm, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ArchiveError.io("zlib init failed")
        }
        defer { deflateEnd(&strm) }
        var crc: UInt = crc32(0, nil, 0)
        var pos: UInt64 = 0
        let outCap = chunk + 1024
        var flush = Z_NO_FLUSH
        repeat {
            let n = Int(Swift.min(UInt64(chunk), input.size - pos))
            if n > 0 { try input.read(at: pos, into: inBuf, count: n) }
            crc = crc32(crc, inBuf, uInt(n))
            pos += UInt64(n)
            flush = pos >= input.size ? Z_FINISH : Z_NO_FLUSH
            strm.next_in = inBuf
            strm.avail_in = uInt(n)
            repeat {
                strm.next_out = outBuf
                strm.avail_out = uInt(outCap)
                let rc = deflate(&strm, flush)
                guard rc != Z_STREAM_ERROR else { throw ArchiveError.io("compression failed") }
                let produced = outCap - Int(strm.avail_out)
                if produced > 0 { try out.write(outBuf, count: produced) }
            } while strm.avail_out == 0
        } while flush != Z_FINISH
        return crc
    }
}
