import Foundation

struct HTTPError: Error {}

/// Minimal HTTP/1.1 server on 127.0.0.1, one thread per connection.
final class HTTPServer {
    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private let handler: (HTTPRequest) -> HTTPResponse
    private let lock = NSLock()
    private var connections = Set<Int32>()
    private var stopped = false

    init(handler: @escaping (HTTPRequest) -> HTTPResponse) throws {
        self.handler = handler
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw ArchiveError.io("socket failed") }
        var one: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listenFD, 64) == 0 else { close(listenFD); throw ArchiveError.io("bind failed") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listenFD, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
    }

    func start() {
        let t = Thread { [self] in acceptLoop() }
        t.name = "HTTPServer.accept"
        t.start()
    }

    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let fds = connections
        lock.unlock()
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        for fd in fds { shutdown(fd, SHUT_RDWR) }
    }

    private func acceptLoop() {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            lock.lock()
            if stopped { lock.unlock(); close(fd); return }
            connections.insert(fd)
            lock.unlock()
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let t = Thread { [self] in
                Connection(fd: fd).serve(handler)
                lock.lock(); connections.remove(fd); lock.unlock()
                close(fd)
            }
            t.name = "HTTPServer.connection"
            t.start()
        }
    }
}

final class HTTPRequest {
    let method: String
    let target: String
    let headers: [String: String]
    let body: BodyReader

    init(method: String, target: String, headers: [String: String], body: BodyReader) {
        self.method = method
        self.target = target
        self.headers = headers
        self.body = body
    }

    /// Percent-decoded path without the query string.
    var path: String {
        let raw = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return raw.removingPercentEncoding ?? raw
    }

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

struct HTTPResponse {
    enum Body {
        case data(Data)
        case file(FileHandle, offset: UInt64, length: UInt64)
        case empty(contentLength: UInt64)
    }

    var status: Int
    var headers: [(String, String)] = []
    var body: Body = .data(Data())

    init(status: Int, headers: [(String, String)] = [], body: Body = .data(Data())) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func xml(_ status: Int, _ xml: String, headers: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "application/xml; charset=utf-8")] + headers,
                     body: .data(Data(xml.utf8)))
    }
}

private let reasons: [Int: String] = [
    100: "Continue", 200: "OK", 201: "Created", 204: "No Content", 206: "Partial Content", 207: "Multi-Status",
    400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 409: "Conflict",
    412: "Precondition Failed", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 423: "Locked",
    500: "Internal Server Error", 501: "Not Implemented", 507: "Insufficient Storage",
]

final class Connection {
    let fd: Int32
    private var buf: [UInt8] = []
    private var pos = 0
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)

    init(fd: Int32) {
        self.fd = fd
        var tv = timeval(tv_sec: 600, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Reads more bytes into the buffer; false on EOF or error.
    fileprivate func fill() -> Bool {
        if pos > 0 && pos == buf.count { buf.removeAll(keepingCapacity: true); pos = 0 }
        else if pos > 256 * 1024 { buf.removeFirst(pos); pos = 0 }
        while true {
            let n = scratch.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            buf.append(contentsOf: scratch[0..<n])
            return true
        }
    }

    fileprivate var available: Int { buf.count - pos }

    fileprivate func take(_ n: Int) -> ArraySlice<UInt8> {
        let s = buf[pos..<(pos + n)]
        pos += n
        return s
    }

    fileprivate func readLine(limit: Int = 64 * 1024) -> String? {
        while true {
            if let i = buf[pos...].firstIndex(of: 0x0a) {
                var line = buf[pos..<i]
                if line.last == 0x0d { line = line.dropLast() }
                pos = i + 1
                return String(decoding: line, as: UTF8.self)
            }
            if available > limit || !fill() { return nil }
        }
    }

    func send(_ p: UnsafeRawPointer, _ count: Int) -> Bool {
        var done = 0
        while done < count {
            let n = Darwin.send(fd, p + done, count - done, 0)
            if n < 0 { if errno == EINTR { continue }; return false }
            done += n
        }
        return true
    }

    func send(_ data: Data) -> Bool {
        data.isEmpty || data.withUnsafeBytes { send($0.baseAddress!, data.count) }
    }

    func serve(_ handler: (HTTPRequest) -> HTTPResponse) {
        while true {
            guard var requestLine = readLine() else { return }
            while requestLine.isEmpty { guard let l = readLine() else { return }; requestLine = l }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 3 else { return }
            var headers: [String: String] = [:]
            while let line = readLine(), !line.isEmpty {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = headers[name].map { "\($0), \(value)" } ?? value
            }
            let http10 = parts[2] == "HTTP/1.0"
            let keepAlive = http10 ? headers["connection"]?.lowercased() == "keep-alive"
                                   : headers["connection"]?.lowercased() != "close"
            let body: BodyReader
            if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                body = BodyReader(conn: self, chunked: true, length: 0)
            } else {
                body = BodyReader(conn: self, chunked: false, length: UInt64(headers["content-length"] ?? "0") ?? 0)
            }
            if headers["expect"]?.lowercased() == "100-continue" {
                _ = send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }
            let request = HTTPRequest(method: String(parts[0]), target: String(parts[1]), headers: headers, body: body)
            var response = handler(request)
            let bodyOK = body.drain()
            let close = !keepAlive || !bodyOK
            guard write(response: &response, head: request.method == "HEAD", close: close), !close else { return }
        }
    }

    private func write(response r: inout HTTPResponse, head: Bool, close: Bool) -> Bool {
        var length: UInt64
        switch r.body {
        case .data(let d): length = UInt64(d.count)
        case .file(_, _, let len): length = len
        case .empty(let len): length = len
        }
        var text = "HTTP/1.1 \(r.status) \(reasons[r.status] ?? "Status")\r\n"
        for (k, v) in r.headers { text += "\(k): \(v)\r\n" }
        if r.status != 204 && r.status != 304 { text += "Content-Length: \(length)\r\n" } else { length = 0 }
        text += close ? "Connection: close\r\n" : "Connection: keep-alive\r\n"
        text += "\r\n"
        guard send(Data(text.utf8)) else { return false }
        if head || length == 0 { return true }
        switch r.body {
        case .data(let d):
            return send(d)
        case .file(let h, let offset, let len):
            defer { try? h.close() }
            var remaining = len
            var off = offset
            let chunk = 256 * 1024
            let p = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
            defer { p.deallocate() }
            while remaining > 0 {
                let n = pread(h.fileDescriptor, p, Int(min(UInt64(chunk), remaining)), off_t(off))
                if n <= 0 { return false }
                guard send(p, n) else { return false }
                remaining -= UInt64(n)
                off += UInt64(n)
            }
            return true
        case .empty:
            return true
        }
    }
}

final class BodyReader {
    private let conn: Connection
    private let chunked: Bool
    private var remaining: UInt64          // in the current chunk, or overall for Content-Length
    private var finished = false
    private var failed = false

    fileprivate init(conn: Connection, chunked: Bool, length: UInt64) {
        self.conn = conn
        self.chunked = chunked
        remaining = length
        if !chunked && length == 0 { finished = true }
    }

    var isEmpty: Bool { finished && !chunked }

    /// Next piece of the body, or nil at the end.
    func next() throws -> ArraySlice<UInt8>? {
        if finished { return nil }
        if failed { throw HTTPError() }
        if chunked && remaining == 0 {
            guard let line = conn.readLine(), let size = UInt64(line.split(separator: ";").first ?? "", radix: 16) else {
                failed = true; throw HTTPError()
            }
            if size == 0 {
                while let trailer = conn.readLine(), !trailer.isEmpty {}
                finished = true
                return nil
            }
            remaining = size
        }
        if conn.available == 0 && !conn.fill() { failed = true; throw HTTPError() }
        let n = Int(min(UInt64(conn.available), remaining))
        let piece = conn.take(n)
        remaining -= UInt64(n)
        if remaining == 0 {
            if chunked { _ = conn.readLine() } else { finished = true }
        }
        return piece
    }

    func readAll(limit: Int = 1 << 20) throws -> Data {
        var d = Data()
        while let p = try next() {
            d.append(contentsOf: p)
            if d.count > limit { throw HTTPError() }
        }
        return d
    }

    func write(to url: URL) throws {
        let out = try OutputFile(url: url)
        while let p = try next() {
            try p.withUnsafeBytes { try out.write($0.baseAddress!, count: p.count) }
        }
    }

    /// Consumes whatever the handler did not read. False if the connection is unusable.
    func drain() -> Bool {
        do { while try next() != nil {} ; return true } catch { return false }
    }
}
