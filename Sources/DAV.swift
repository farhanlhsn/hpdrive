// Minimal WebDAV server on 127.0.0.1 so Finder can mount the phone as a drive.
import Foundation
import Darwin

// MARK: - Connection I/O

final class Conn {
    let fd: Int32
    private var buf = [UInt8](repeating: 0, count: 64 * 1024)
    private var start = 0, end = 0

    init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 300, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func fill() throws -> Bool {
        if start > 0 && start == end { start = 0; end = 0 }
        if end == buf.count {
            if start == 0 { throw FSError.badRequest }
            // Shift the unread bytes down in place. (replaceSubrange with a slice of the same
            // array forces a copy-on-write of the whole buffer on every refill.)
            let (s0, len) = (start, end - start)
            buf.withUnsafeMutableBytes { p in _ = memmove(p.baseAddress!, p.baseAddress! + s0, len) }
            end = len; start = 0
        }
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + end, $0.count - end) }
        if n <= 0 { return false }
        end += n
        return true
    }

    func readLine() throws -> String? {
        while true {
            if let i = buf[start..<end].firstIndex(of: 10) {
                var line = buf[start..<i]
                if line.last == 13 { line = line.dropLast() }
                start = i + 1
                return String(decoding: line, as: UTF8.self)
            }
            if try !fill() { return nil }
        }
    }

    /// Read up to `max` body bytes. 0 = EOF.
    func read(into p: UnsafeMutableRawPointer, max: Int) throws -> Int {
        if start == end { if try !fill() { return 0 } }
        let n = min(max, end - start)
        buf.withUnsafeBytes { p.copyMemory(from: $0.baseAddress! + start, byteCount: n) }
        start += n
        return n
    }

    func write(_ p: UnsafeRawPointer, _ count: Int) throws {
        var off = 0
        while off < count {
            let n = Darwin.write(fd, p + off, count - off)
            if n <= 0 { throw FSError.badRequest }
            off += n
        }
    }
    func write(_ d: Data) throws { try d.withUnsafeBytes { if $0.count > 0 { try write($0.baseAddress!, $0.count) } } }
    func write(_ s: String) throws { try write(Data(s.utf8)) }

    func close() { Darwin.close(fd) }
}

// MARK: - Request bodies

/// Body with a known length (Content-Length, or chunked with X-Expected-Entity-Length).
final class BodySource: ByteSource {
    let conn: Conn
    let size: UInt64
    private var left: UInt64
    private let chunked: Bool
    private var chunkLeft: UInt64 = 0
    private var finished = false

    init(conn: Conn, size: UInt64, chunked: Bool) {
        self.conn = conn; self.size = size; self.left = size; self.chunked = chunked
    }

    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int {
        var got = 0
        while got < max && left > 0 {
            let n = try readRaw(into: buf + got, max: Int(min(UInt64(max - got), left)))
            if n == 0 { break }
            got += n
            left -= UInt64(n)
        }
        return got
    }

    private func readRaw(into p: UnsafeMutableRawPointer, max: Int) throws -> Int {
        if !chunked { return try conn.read(into: p, max: max) }
        if finished { return 0 }
        if chunkLeft == 0 {
            guard let line = try conn.readLine() else { return 0 }
            let hex = line.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let n = UInt64(hex, radix: 16) else { throw FSError.badRequest }
            if n == 0 { _ = try drainTrailers(); finished = true; return 0 }
            chunkLeft = n
        }
        let n = try conn.read(into: p, max: Int(min(UInt64(max), chunkLeft)))
        chunkLeft -= UInt64(n)
        if chunkLeft == 0 { _ = try conn.readLine() } // CRLF after chunk
        return n
    }

    private func drainTrailers() throws -> Bool {
        while let l = try conn.readLine(), !l.isEmpty {}
        return true
    }

    /// Consume whatever is left so the connection can be reused.
    func drain() throws {
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: 65536, alignment: 8)
        defer { scratch.deallocate() }
        if chunked {
            left = UInt64.max
            while try readRaw(into: scratch, max: 65536) > 0 {}
        } else {
            while left > 0 { let n = try read(into: scratch, max: 65536); if n == 0 { break } }
        }
    }
}

/// Spooled body for chunked uploads without a declared size.
final class FileSource: ByteSource {
    let fh: FileHandle
    let size: UInt64
    let url: URL
    init(url: URL) throws {
        self.url = url
        fh = try FileHandle(forReadingFrom: url)
        size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
    }
    // read(2) straight into the caller's buffer. FileHandle.readData returns an autoreleased
    // copy per call, and a whole PUT runs inside one autorelease pool, so memory grew with the upload.
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int {
        var got = 0
        while got < max {
            let n = Darwin.read(fh.fileDescriptor, buf + got, max - got)
            if n < 0 { if errno == EINTR { continue }; throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if n == 0 { break }
            got += n
        }
        return got
    }
    deinit { try? fh.close(); try? FileManager.default.removeItem(at: url) }
}

// MARK: - Server

final class DAVServer {
    let port: UInt16
    let volumeName: String
    let fs: PhoneFS
    private var listenFD: Int32 = -1
    private var stopped = false

    init(port: UInt16, volumeName: String, fs: PhoneFS) {
        self.port = port; self.volumeName = volumeName; self.fs = fs
    }

    var mountURL: URL {
        URL(string: "http://127.0.0.1:\(port)/\(DAVServer.encode(volumeName))/")!
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MTPError.proto("socket failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1") // loopback only: never reachable from the network
        let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard r == 0, listen(fd, 16) == 0 else { Darwin.close(fd); throw MTPError.proto("cannot listen on port \(port): \(String(cString: strerror(errno)))") }
        listenFD = fd
        let t = Thread { [weak self] in self?.acceptLoop(fd) }
        t.stackSize = 128 * 1024
        t.start()
    }

    func stop() {
        stopped = true
        if listenFD >= 0 { shutdown(listenFD, SHUT_RDWR); Darwin.close(listenFD); listenFD = -1 }
    }

    private func acceptLoop(_ lfd: Int32) {
        while !stopped {
            let c = accept(lfd, nil, nil)
            if c < 0 { if stopped || errno == EBADF || errno == EINVAL { return }; continue }
            let t = Thread { [weak self] in
                let conn = Conn(fd: c)
                self?.serve(conn)
                conn.close()
            }
            t.stackSize = 512 * 1024
            t.start()
        }
    }

    // MARK: HTTP

    struct Request {
        var method: String
        var path: [String]          // relative to the volume root
        var rawPath: String
        var headers: [String: String]
        func h(_ k: String) -> String? { headers[k.lowercased()] }
    }

    private func serve(_ conn: Conn) {
        while !stopped {
            let again: Bool = autoreleasepool { serveOne(conn) }
            if !again { return }
        }
    }

    /// Handle one request. Returns false when the connection should close.
    private func serveOne(_ conn: Conn) -> Bool {
        do {
            guard let line = try? conn.readLine() else { return false }
            if line.isEmpty { return true }
            let parts = line.split(separator: " ")
            guard parts.count >= 3 else { return false }
            var headers = [String: String]()
            while let l = try? conn.readLine(), !l.isEmpty {
                if let c = l.firstIndex(of: ":") {
                    headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
                }
            }
            let raw = String(parts[1])
            var req = Request(method: String(parts[0]).uppercased(), path: [], rawPath: raw, headers: headers)
            let keepAlive = req.h("connection")?.lowercased() != "close"
            var body: BodySource? = nil
            let chunked = req.h("transfer-encoding")?.lowercased().contains("chunked") ?? false
            if chunked {
                let expected = req.h("x-expected-entity-length").flatMap { UInt64($0) }
                body = BodySource(conn: conn, size: expected ?? UInt64.max, chunked: true)
            } else if let cl = req.h("content-length").flatMap({ UInt64($0) }), cl > 0 {
                body = BodySource(conn: conn, size: cl, chunked: false)
            }
            if req.h("expect")?.lowercased() == "100-continue" { try? conn.write("HTTP/1.1 100 Continue\r\n\r\n") }

            var closeAfter = !keepAlive
            if debugLog { log("> \(req.method) \(raw) depth=\(req.h("depth") ?? "-") len=\(req.h("content-length") ?? "-") te=\(req.h("transfer-encoding") ?? "-") ua=\(req.h("user-agent") ?? "-")") }
            do {
                guard allowed(req) else { throw FSError.forbidden }
                guard let p = parsePath(raw) else { throw FSError.notFound }
                req.path = p
                closeAfter = try handle(req, body: body, conn: conn) || closeAfter
                if let b = body { try b.drain() }
            } catch {
                let (code, text) = status(for: error)
                if case MTPError.response(0x2009) = error { fs.invalidateAll() }
                if code >= 500 { log("\(req.method) \(raw) -> \(code) \(error)") }
                if body != nil { closeAfter = true }
                try? respond(conn, code, text, headers: closeAfter ? ["Connection": "close"] : [:])
            }
            return !closeAfter
        }
    }

    /// Only the local WebDAV client may talk to us: browsers (Origin header) and
    /// DNS-rebinding attempts (foreign Host header) are refused.
    private func allowed(_ r: Request) -> Bool {
        if r.h("origin") != nil { return false }
        guard let host = r.h("host")?.lowercased() else { return false }
        return host == "127.0.0.1:\(port)" || host == "localhost:\(port)"
    }

    private func status(for e: Error) -> (Int, String) {
        switch e {
        case FSError.notFound: return (404, "Not Found")
        case FSError.exists: return (405, "Method Not Allowed")
        case FSError.notDir: return (409, "Conflict")
        case FSError.isDir: return (405, "Method Not Allowed")
        case FSError.forbidden: return (403, "Forbidden")
        case FSError.badRequest: return (400, "Bad Request")
        case FSError.unsupported: return (502, "Bad Gateway")
        case MTPError.disconnected: return (503, "Service Unavailable")
        case MTPError.response(0x2009): return (404, "Not Found")
        case MTPError.response(0x200C): return (507, "Insufficient Storage")
        case MTPError.response(0x200D), MTPError.response(0x200E): return (403, "Forbidden")
        default: return (500, "Internal Server Error")
        }
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func parsePath(_ raw: String) -> [String]? {
        var p = raw
        if let q = p.firstIndex(of: "?") { p = String(p[..<q]) }
        if p.hasPrefix("http://") || p.hasPrefix("https://") { p = URLComponents(string: p)?.percentEncodedPath ?? "/" }
        // Android (Linux) names are NFC; macOS may send decomposed (NFD) accents.
        // Store new names as NFC. Lookups match either form: Swift compares strings canonically.
        var segs = p.split(separator: "/").map { (String($0).removingPercentEncoding ?? String($0)).precomposedStringWithCanonicalMapping }
        if segs.isEmpty { return [] }
        guard segs.first == volumeName else { return nil }
        segs.removeFirst()
        if segs.contains("..") || segs.contains(".") { return nil }
        return segs
    }

    private func href(_ path: [String], dir: Bool) -> String {
        var s = "/" + DAVServer.encode(volumeName) + "/" + path.map(DAVServer.encode).joined(separator: "/")
        if dir && !path.isEmpty { s += "/" }
        return s
    }

    private func respond(_ c: Conn, _ code: Int, _ text: String, headers: [String: String] = [:], body: Data = Data(), head: Bool = false) throws {
        var h = "HTTP/1.1 \(code) \(text)\r\nServer: hpdrive\r\nContent-Length: \(body.count)\r\n"
        for (k, v) in headers { h += "\(k): \(v)\r\n" }
        try c.write(h + "\r\n")
        if !head { try c.write(body) }
    }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()
    private static let isoDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f
    }()

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: Method dispatch. Returns true when the connection must close.

    private func handle(_ r: Request, body: BodySource?, conn: Conn) throws -> Bool {
        switch r.method {
        case "OPTIONS":
            try respond(conn, 200, "OK", headers: [
                "DAV": "1, 2", "MS-Author-Via": "DAV",
                "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, MOVE, COPY, LOCK, UNLOCK"])
        case "PROPFIND": try propfind(r, conn)
        case "GET", "HEAD": return try get(r, conn)
        case "PUT": try put(r, body, conn)
        case "DELETE": try delete(r, conn)
        case "MKCOL":
            if let b = body, b.size > 0 { throw FSError.unsupported }
            try mkcol(r, conn)
        case "MOVE", "COPY": try moveCopy(r, conn, isMove: r.method == "MOVE")
        case "LOCK": try lock(r, conn)
        case "UNLOCK": try respond(conn, 204, "No Content")
        case "PROPPATCH":
            let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>\(xmlEscape(href(r.path, dir: false)))</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
            try respond(conn, 207, "Multi-Status", headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(xml.utf8))
        default:
            try respond(conn, 405, "Method Not Allowed")
        }
        return false
    }

    private func split(_ path: [String]) throws -> (parent: Entry, name: String) {
        guard let name = path.last else { throw FSError.forbidden }
        guard let parent = try fs.resolve(Array(path.dropLast())) else { throw FSError.notDir }
        guard parent.isDir else { throw FSError.notDir }
        return (parent, name)
    }

    private func lookup(_ path: [String]) throws -> Entry? {
        // Tell Spotlight not to index the phone (it would crawl every folder over USB).
        if path == [".metadata_never_index"] {
            return Entry(name: path[0], storage: 0, handle: 0, isDir: false, size: 0, modified: Date(timeIntervalSince1970: 0), junk: true)
        }
        if let last = path.last, isJunkName(last) {
            guard let d = fs.overlayGet(path) else { return nil }
            return Entry(name: last, storage: 0, handle: 0, isDir: false, size: UInt64(d.count), modified: Date(), junk: true)
        }
        return try fs.resolve(path)
    }

    private func propXML(_ e: Entry, path: [String]) -> String {
        let mod = e.modified ?? Date(timeIntervalSince1970: 0)
        var p = "<D:response><D:href>\(xmlEscape(href(path, dir: e.isDir)))</D:href><D:propstat><D:prop>"
        p += "<D:displayname>\(xmlEscape(path.last ?? volumeName))</D:displayname>"
        p += e.isDir ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
        p += "<D:getlastmodified>\(DAVServer.httpDate.string(from: mod))</D:getlastmodified>"
        p += "<D:creationdate>\(DAVServer.isoDate.string(from: mod))</D:creationdate>"
        if !e.isDir {
            p += "<D:getcontentlength>\(e.size)</D:getcontentlength><D:getcontenttype>application/octet-stream</D:getcontenttype>"
        }
        p += "<D:getetag>\"\(e.handle)-\(e.size)-\(Int(mod.timeIntervalSince1970))\"</D:getetag>"
        p += "<D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>"
        if path.isEmpty || (e.handle == kRootParent) {
            let st = e.storage == 0 ? fs.storages : fs.storages.filter { $0.id == e.storage }
            let free = st.reduce(0) { $0 + $1.free }, cap = st.reduce(0) { $0 + $1.capacity }
            p += "<D:quota-available-bytes>\(free)</D:quota-available-bytes><D:quota-used-bytes>\(cap &- free)</D:quota-used-bytes>"
        }
        p += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        return p
    }

    private func propfind(_ r: Request, _ c: Conn) throws {
        guard let e = try lookup(r.path) else { throw FSError.notFound }
        if r.path.isEmpty { fs.refreshStorageInfo() }
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        xml += propXML(e, path: r.path)
        if e.isDir && r.h("depth") != "0" {
            for child in try fs.list(e, path: r.path) {
                xml += propXML(child, path: r.path + [child.name])
            }
        }
        xml += "</D:multistatus>"
        try respond(c, 207, "Multi-Status", headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(xml.utf8))
    }

    private func get(_ r: Request, _ c: Conn) throws -> Bool {
        let head = r.method == "HEAD"
        guard let e = try lookup(r.path) else { throw FSError.notFound }
        let lm = DAVServer.httpDate.string(from: e.modified ?? Date(timeIntervalSince1970: 0))
        if e.isDir {
            try respond(c, 200, "OK", headers: ["Content-Type": "text/plain"], head: head)
            return false
        }
        if e.junk {
            try respond(c, 200, "OK", headers: ["Last-Modified": lm], body: fs.overlayGet(r.path) ?? Data(), head: head)
            return false
        }
        // Range support
        var from: UInt64 = 0, to: UInt64 = e.size == 0 ? 0 : e.size - 1
        var partial = false
        if let range = r.h("range"), range.hasPrefix("bytes="), e.size > 0 {
            let spec = range.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let ab = spec.split(separator: "-", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
            if ab.count == 2 {
                if ab[0].isEmpty, let n = UInt64(ab[1]) { from = e.size - min(n, e.size) }
                else if let a = UInt64(ab[0]) { from = a; if let b = UInt64(ab[1]) { to = min(b, e.size - 1) } }
                if from > to || from >= e.size {
                    try respond(c, 416, "Range Not Satisfiable", headers: ["Content-Range": "bytes */\(e.size)"])
                    return false
                }
                partial = true
            }
        }
        let length = e.size == 0 ? 0 : to - from + 1
        var h = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nServer: hpdrive\r\nContent-Length: \(length)\r\n"
        h += "Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nLast-Modified: \(lm)\r\n"
        h += "ETag: \"\(e.handle)-\(e.size)-\(Int((e.modified ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970))\"\r\n"
        if partial { h += "Content-Range: bytes \(from)-\(to)/\(e.size)\r\n" }
        try c.write(h + "\r\n")
        if head || length == 0 { return false }

        // Stream from the phone. Once headers are out, any failure must close the connection.
        do {
            let dev = fs.dev
            if dev.supportsPartial64 || (dev.supportsPartial && to < 0xFFFF_FFFF) {
                let piece: UInt64 = 16 << 20 // measured: 4 MB 32.5, 8 MB 36.4, 16 MB 39.6 MB/s (USB 2)
                var off = from
                while off <= to {
                    let n = UInt32(min(piece, to - off + 1))
                    var got: UInt64 = 0
                    try dev.readPartial(e.handle, offset: off, length: n) { b in
                        try c.write(b.baseAddress!, b.count)
                        got += UInt64(b.count)
                    }
                    if got == 0 { throw MTPError.proto("empty read") }
                    off += got
                }
            } else {
                var pos: UInt64 = 0
                try dev.readWhole(e.handle) { b in
                    let s = pos, en = pos + UInt64(b.count)
                    pos = en
                    let lo = max(s, from), hi = min(en, to + 1)
                    if lo < hi { try c.write(b.baseAddress! + Int(lo - s), Int(hi - lo)) }
                }
            }
        } catch {
            log("GET \(r.rawPath) aborted: \(error)")
            return true
        }
        return false
    }

    private func put(_ r: Request, _ body: BodySource?, _ c: Conn) throws {
        let (parent, name) = try split(r.path)
        if isJunkName(name) {
            var d = Data()
            if let b = body {
                let tmp = UnsafeMutableRawPointer.allocate(byteCount: 65536, alignment: 8)
                defer { tmp.deallocate() }
                while true {
                    let n = try b.read(into: tmp, max: 65536)
                    if n == 0 { break }
                    if d.count < 1 << 20 { d.append(tmp.assumingMemoryBound(to: UInt8.self), count: n) }
                }
            }
            let existed = fs.overlayGet(r.path) != nil
            fs.overlayPut(r.path, d)
            try respond(c, existed ? 204 : 201, existed ? "No Content" : "Created")
            return
        }
        let existing = try fs.list(parent, path: Array(r.path.dropLast())).first { $0.name == name && !$0.junk }
        var source: ByteSource = DataSource(Data())
        if let b = body {
            if b.size == UInt64.max {
                // chunked without a declared size: spool to a temp file first
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("hpdrive-\(UUID().uuidString)")
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                let fh = try FileHandle(forWritingTo: url)
                let tmp = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 8)
                defer { tmp.deallocate() }
                while true {
                    let n = try b.read(into: tmp, max: 1 << 20)
                    if n == 0 { break }
                    fh.write(Data(bytesNoCopy: tmp, count: n, deallocator: .none))
                }
                try fh.close()
                source = try FileSource(url: url)
            } else {
                source = b
            }
        }
        try fs.write(dir: parent, name: name, existing: existing, source: source)
        try respond(c, existing == nil ? 201 : 204, existing == nil ? "Created" : "No Content")
    }

    private func delete(_ r: Request, _ c: Conn) throws {
        guard let name = r.path.last else { throw FSError.forbidden }
        if isJunkName(name) {
            guard fs.overlayGet(r.path) != nil else { throw FSError.notFound }
            fs.overlayRemove(prefix: r.path)
        } else {
            let (parent, _) = try split(r.path)
            guard let e = try fs.resolve(r.path) else { throw FSError.notFound }
            try fs.delete(e, parent: parent)
            fs.overlayRemove(prefix: r.path)
        }
        try respond(c, 204, "No Content")
    }

    private func mkcol(_ r: Request, _ c: Conn) throws {
        let (parent, name) = try split(r.path)
        if name.hasPrefix(".") && (name == ".Trashes" || name == ".Spotlight-V100" || name == ".fseventsd" || name == ".TemporaryItems") {
            throw FSError.forbidden
        }
        if try fs.resolve(r.path) != nil { throw FSError.exists }
        try fs.mkdir(dir: parent, name: name)
        try respond(c, 201, "Created")
    }

    private func moveCopy(_ r: Request, _ c: Conn, isMove: Bool) throws {
        guard let dest = r.h("destination"), let dpath = parsePath(dest) else { throw FSError.badRequest }
        let overwrite = r.h("overwrite")?.uppercased() != "F"
        guard let name = r.path.last, let dname = dpath.last else { throw FSError.forbidden }

        if isJunkName(name) {
            guard let d = fs.overlayGet(r.path) else { throw FSError.notFound }
            if isJunkName(dname) {
                fs.overlayPut(dpath, d)
                if isMove { fs.overlayRemove(prefix: r.path) }
                try respond(c, 201, "Created")
                return
            }
            throw FSError.forbidden
        }

        let (srcParent, _) = try split(r.path)
        guard let e = try fs.resolve(r.path) else { throw FSError.notFound }
        let (dstParent, _) = try split(dpath)
        var existed = false
        if let target = try fs.resolve(dpath) {
            if target.handle == e.handle { try respond(c, 204, "No Content"); return }
            guard overwrite else { try respond(c, 412, "Precondition Failed"); return }
            try fs.delete(target, parent: dstParent)
            existed = true
        }
        if isMove {
            try fs.move(e, from: srcParent, to: dstParent, name: dname)
            fs.overlayMove(r.path, dpath)
        } else {
            try fs.copy(e, to: dstParent, name: dname)
        }
        if e.isDir { fs.invalidateAll() }
        try respond(c, existed ? 204 : 201, existed ? "No Content" : "Created")
    }

    private func lock(_ r: Request, _ c: Conn) throws {
        let token = "opaquelocktoken:\(UUID().uuidString.lowercased())"
        let xml = """
        <?xml version="1.0" encoding="utf-8"?><D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>\
        <D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth>\
        <D:timeout>Second-3600</D:timeout><D:locktoken><D:href>\(token)</D:href></D:locktoken>\
        <D:lockroot><D:href>\(xmlEscape(href(r.path, dir: false)))</D:href></D:lockroot>\
        </D:activelock></D:lockdiscovery></D:prop>
        """
        try respond(c, 200, "OK", headers: ["Lock-Token": "<\(token)>", "Content-Type": "application/xml; charset=utf-8"], body: Data(xml.utf8))
    }
}

let debugLog = ProcessInfo.processInfo.environment["HPDRIVE_DEBUG"] != nil

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    FileHandle.standardError.write(Data("\(f.string(from: Date())) \(s)\n".utf8))
}
