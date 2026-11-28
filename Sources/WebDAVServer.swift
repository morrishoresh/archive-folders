import Foundation

/// Serves one archive as a WebDAV share at http://127.0.0.1:<port>/<token>/<volume name>/.
final class WebDAVServer {
    let session: ArchiveSession
    let volumeName: String
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var http: HTTPServer!
    private let log = ProcessInfo.processInfo.environment["ARCHIVE_FOLDERS_LOG"] != nil

    private static let rfc1123: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()
    private static let iso8601 = ISO8601DateFormatter()

    init(session: ArchiveSession) throws {
        self.session = session
        volumeName = session.displayName
        http = try HTTPServer { [unowned self] in self.handle($0) }
        http.start()
    }

    func stop() { http.stop() }

    var url: URL {
        URL(string: "http://127.0.0.1:\(http.port)\(encodedPrefix)/")!
    }

    private var encodedPrefix: String { "/\(token)/\(encode(volumeName))" }

    private func encode(_ component: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }

    private func href(_ path: [String], isDirectory: Bool) -> String {
        let p = encodedPrefix + path.map { "/" + encode($0) }.joined()
        return isDirectory ? p + "/" : p
    }

    /// Archive path for a request path, or nil if it is outside the share.
    private func archivePath(_ decodedPath: String) -> [String]? {
        let prefix = "/\(token)/\(volumeName)"
        guard decodedPath.hasPrefix(prefix) else { return nil }
        let rest = decodedPath.dropFirst(prefix.count)
        guard rest.isEmpty || rest.hasPrefix("/") else { return nil }
        return rest.split(separator: "/").map(String.init)
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Dispatch

    private func handle(_ r: HTTPRequest) -> HTTPResponse {
        let response: HTTPResponse
        if r.method == "OPTIONS" {
            response = HTTPResponse(status: 200, headers: [
                ("DAV", "1, 2"), ("MS-Author-Via", "DAV"),
                ("Allow", "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, COPY, MOVE, PROPFIND, PROPPATCH, LOCK, UNLOCK"),
            ])
        } else if let path = archivePath(r.path) {
            do {
                response = try dispatch(r, path)
            } catch let e as DAVError {
                response = errorResponse(e)
            } catch {
                response = HTTPResponse(status: 500)
            }
        } else {
            response = HTTPResponse(status: 404)
        }
        if log { FileHandle.standardError.write(Data("\(r.method) \(r.path) → \(response.status)\n".utf8)) }
        return response
    }

    private func errorResponse(_ e: DAVError) -> HTTPResponse {
        switch e {
        case .notFound: return HTTPResponse(status: 404)
        case .conflict: return HTTPResponse(status: 409)
        case .exists, .isDirectory: return HTTPResponse(status: 405)
        case .forbidden, .readOnly: return HTTPResponse(status: 403)
        case .preconditionFailed: return HTTPResponse(status: 412)
        case .failed(let msg):
            NSLog("ArchiveFolders: %@", msg)
            return HTTPResponse(status: 500)
        }
    }

    private func dispatch(_ r: HTTPRequest, _ path: [String]) throws -> HTTPResponse {
        switch r.method {
        case "PROPFIND": return try propfind(r, path)
        case "GET", "HEAD": return try get(r, path)
        case "PUT": return try put(r, path)
        case "MKCOL":
            guard r.body.isEmpty else { return HTTPResponse(status: 415) }
            try session.makeDirectory(path)
            return HTTPResponse(status: 201)
        case "DELETE":
            try session.delete(path)
            return HTTPResponse(status: 204)
        case "MOVE", "COPY":
            guard let destHeader = r.header("Destination"),
                  let comps = URLComponents(string: destHeader),
                  let decoded = comps.percentEncodedPath.removingPercentEncoding,
                  let dest = archivePath(decoded) else { return HTTPResponse(status: 400) }
            let overwrite = r.header("Overwrite")?.uppercased() != "F"
            let created = try session.transfer(path, to: dest, overwrite: overwrite, copy: r.method == "COPY")
            return HTTPResponse(status: created ? 201 : 204)
        case "LOCK": return try lock(r, path)
        case "UNLOCK": return HTTPResponse(status: 204)
        case "PROPPATCH":
            guard let info = session.info(path) else { throw DAVError.notFound }
            return .xml(207, """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:"><D:response><D:href>\(xmlEscape(href(path, isDirectory: info.isDirectory)))</D:href>\
                <D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
                """)
        default:
            return HTTPResponse(status: 501)
        }
    }

    // MARK: Methods

    private func propfind(_ r: HTTPRequest, _ path: [String]) throws -> HTTPResponse {
        guard let (selfInfo, children) = session.list(path) else { throw DAVError.notFound }
        let depth = r.header("Depth") ?? "infinity"
        // No quota properties: macOS's WebDAV client hangs mounting a browsable volume that reports them.
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n"
        func add(_ info: NodeInfo, _ p: [String]) {
            xml += "<D:response><D:href>\(xmlEscape(href(p, isDirectory: info.isDirectory)))</D:href><D:propstat><D:prop>"
            xml += "<D:displayname>\(xmlEscape(p.last ?? volumeName))</D:displayname>"
            xml += "<D:getlastmodified>\(Self.rfc1123.string(from: info.modDate))</D:getlastmodified>"
            xml += "<D:creationdate>\(Self.iso8601.string(from: info.createDate))</D:creationdate>"
            xml += "<D:getetag>\(xmlEscape(info.etag))</D:getetag>"
            if info.isDirectory {
                xml += "<D:resourcetype><D:collection/></D:resourcetype>"
            } else {
                xml += "<D:resourcetype/><D:getcontentlength>\(info.size)</D:getcontentlength>"
                xml += "<D:getcontenttype>application/octet-stream</D:getcontenttype>"
            }
            xml += "<D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>"
            xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\n"
        }
        add(selfInfo, path)
        if depth != "0" {
            for c in children.sorted(by: { $0.name < $1.name }) { add(c, path + [c.name]) }
        }
        xml += "</D:multistatus>\n"
        return .xml(207, xml)
    }

    private func get(_ r: HTTPRequest, _ path: [String]) throws -> HTTPResponse {
        guard let info = session.info(path) else { throw DAVError.notFound }
        if info.isDirectory {
            let names = session.list(path)?.1.map { $0.isDirectory ? $0.name + "/" : $0.name }.sorted() ?? []
            let html = "<html><body><ul>" + names.map { "<li>\(xmlEscape($0))</li>" }.joined() + "</ul></body></html>"
            return HTTPResponse(status: 200, headers: [("Content-Type", "text/html; charset=utf-8")], body: .data(Data(html.utf8)))
        }
        var headers: [(String, String)] = [
            ("Content-Type", "application/octet-stream"), ("Accept-Ranges", "bytes"),
            ("Last-Modified", Self.rfc1123.string(from: info.modDate)), ("ETag", info.etag),
        ]
        var start: UInt64 = 0, length = info.size, status = 200
        if let range = r.header("Range"), range.hasPrefix("bytes="), !range.contains(",") {
            let spec = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if spec.count == 2 {
                let a = UInt64(spec[0]), b = UInt64(spec[1])
                var first: UInt64?, last: UInt64?
                if let a { first = a; last = min(b ?? info.size - 1, info.size &- 1) }
                else if let b, b > 0 { first = info.size > b ? info.size - b : 0; last = info.size &- 1 }
                guard let f = first, let l = last, info.size > 0, f < info.size, f <= l else {
                    return HTTPResponse(status: 416, headers: [("Content-Range", "bytes */\(info.size)")])
                }
                start = f
                length = l - f + 1
                status = 206
                headers.append(("Content-Range", "bytes \(f)-\(l)/\(info.size)"))
            }
        }
        if r.method == "HEAD" { return HTTPResponse(status: status, headers: headers, body: .empty(contentLength: length)) }
        let (handle, _) = try session.openContent(path)
        return HTTPResponse(status: status, headers: headers, body: .file(handle, offset: start, length: length))
    }

    private func put(_ r: HTTPRequest, _ path: [String]) throws -> HTTPResponse {
        guard !session.readOnly else { throw DAVError.readOnly }
        if let info = session.info(path), info.isDirectory { throw DAVError.isDirectory }
        let tmp = session.newUploadURL()
        do { try r.body.write(to: tmp) } catch {
            try? FileManager.default.removeItem(at: tmp)
            return HTTPResponse(status: 400)
        }
        do {
            return HTTPResponse(status: try session.putFile(path, from: tmp) ? 201 : 204)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    private func lock(_ r: HTTPRequest, _ path: [String]) throws -> HTTPResponse {
        guard !session.readOnly else { throw DAVError.readOnly }
        let body = (try? r.body.readAll()) ?? Data()
        var token = "opaquelocktoken:\(UUID().uuidString.lowercased())"
        var status = 200
        if body.isEmpty, let ifHeader = r.header("If"),
           let s = ifHeader.range(of: "<opaquelocktoken:"), let e = ifHeader[s.upperBound...].firstIndex(of: ">") {
            token = String(ifHeader[ifHeader.index(after: s.lowerBound)..<e])
        } else if try session.createEmptyIfMissing(path) {
            status = 201
        }
        let isDir = session.info(path)?.isDirectory ?? false
        let timeout = "Second-3600"
        return .xml(status, """
            <?xml version="1.0" encoding="utf-8"?>
            <D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>\
            <D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>\
            <D:depth>\(r.header("Depth") ?? "0")</D:depth><D:timeout>\(timeout)</D:timeout>\
            <D:locktoken><D:href>\(token)</D:href></D:locktoken>\
            <D:lockroot><D:href>\(xmlEscape(href(path, isDirectory: isDir)))</D:href></D:lockroot>\
            </D:activelock></D:lockdiscovery></D:prop>
            """, headers: [("Lock-Token", "<\(token)>")])
    }
}
