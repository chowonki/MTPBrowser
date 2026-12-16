import Foundation
import Network
import MTPKit

/// Minimal HTTP/1.1 server on 127.0.0.1 used to expose the phone to Finder via WebDAV.
struct HTTPRequest {
    var method: String
    var rawPath: String
    var headers: [String: String]   // lower-cased keys
    var body = Data()
    var bodyFile: URL?               // PUT bodies are streamed to disk

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

struct HTTPResponse {
    enum Body {
        case none
        case data(Data)
        case file(URL, offset: UInt64, length: UInt64)
    }
    var status: Int
    var headers: [(String, String)] = []
    var body: Body = .none
    /// HEAD: send Content-Length of the would-be body but no body.
    var contentLengthOverride: UInt64?

    static func status(_ s: Int) -> HTTPResponse { HTTPResponse(status: s) }

    static func reason(_ s: Int) -> String {
        switch s {
        case 100: "Continue"
        case 200: "OK"
        case 201: "Created"
        case 204: "No Content"
        case 206: "Partial Content"
        case 207: "Multi-Status"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 412: "Precondition Failed"
        case 416: "Requested Range Not Satisfiable"
        case 423: "Locked"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 502: "Bad Gateway"
        case 507: "Insufficient Storage"
        default: "Status"
        }
    }
}

final class HTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "mtp.http")
    private(set) var port: UInt16 = 0
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private let lock = NSLock()

    init(handler: @escaping Handler) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
        self.handler = handler
    }

    /// Starts listening; returns the bound port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard once.claim() else { return }
                    self.port = self.listener.port?.rawValue ?? 0
                    cont.resume(returning: self.port)
                case .failed(let e):
                    guard once.claim() else { return }
                    cont.resume(throwing: e)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.lock(); let all = connections.values; connections.removeAll(); lock.unlock()
        for c in all { c.close() }
    }

    private func accept(_ nw: NWConnection) {
        MTPLog.log("HTTP connection from \(nw.endpoint)")
        let c = HTTPConnection(nw, handler: handler) { [weak self] conn in
            guard let self else { return }
            self.lock.lock(); self.connections.removeValue(forKey: ObjectIdentifier(conn)); self.lock.unlock()
        }
        lock.lock(); connections[ObjectIdentifier(c)] = c; lock.unlock()
        c.start(queue: queue)
    }
}

final class HTTPConnection: @unchecked Sendable {
    private let nw: NWConnection
    private let handler: HTTPServer.Handler
    private let onClose: (HTTPConnection) -> Void
    private var buffer = Data()

    init(_ nw: NWConnection, handler: @escaping HTTPServer.Handler, onClose: @escaping (HTTPConnection) -> Void) {
        self.nw = nw
        self.handler = handler
        self.onClose = onClose
    }

    func start(queue: DispatchQueue) {
        nw.start(queue: queue)
        Task { await self.loop() }
    }

    func close() { nw.cancel() }

    // MARK: I/O

    private func receiveMore() async -> Bool {
        await withCheckedContinuation { cont in
            nw.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    cont.resume(returning: true)
                } else if error != nil || complete {
                    cont.resume(returning: false)
                } else {
                    cont.resume(returning: true)
                }
            }
        }
    }

    private func send(_ d: Data) async -> Bool {
        await withCheckedContinuation { cont in
            nw.send(content: d, completion: .contentProcessed { e in cont.resume(returning: e == nil) })
        }
    }

    private static let crlf = Data("\r\n".utf8)
    private static let headEnd = Data("\r\n\r\n".utf8)

    /// Ensures at least `n` bytes are buffered.
    private func fill(_ n: Int) async -> Bool {
        while buffer.count < n { if !(await receiveMore()) { return false } }
        return true
    }

    private func readLine() async -> String? {
        while true {
            if let r = buffer.range(of: Self.crlf) {
                let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return line
            }
            if buffer.count > 65536 { return nil }
            if !(await receiveMore()) { return nil }
        }
    }

    // MARK: Request loop

    private func loop() async {
        defer { nw.cancel(); onClose(self) }
        while true {
            // Head
            var headRange: Range<Data.Index>?
            while true {
                headRange = buffer.range(of: Self.headEnd)
                if headRange != nil { break }
                if buffer.count > 128 * 1024 { return }
                if !(await receiveMore()) { return }
            }
            let head = String(decoding: buffer[buffer.startIndex..<headRange!.lowerBound], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex..<headRange!.upperBound)
            var lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.removeFirst().split(separator: " ", maxSplits: 2).map(String.init)
            guard requestLine.count >= 2 else { return }
            var headers: [String: String] = [:]
            for l in lines {
                guard let c = l.firstIndex(of: ":") else { continue }
                headers[l[..<c].trimmingCharacters(in: .whitespaces).lowercased()] =
                    l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            }
            var req = HTTPRequest(method: requestLine[0].uppercased(), rawPath: requestLine[1], headers: headers)
            MTPLog.log("HTTP ← \(req.method) \(req.rawPath) headers=\(headers.filter { ["content-length","transfer-encoding","depth","expect","connection","range","destination"].contains($0.key) })")

            if req.header("expect")?.lowercased() == "100-continue" {
                _ = await send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }

            // Body
            let chunked = req.header("transfer-encoding")?.lowercased().contains("chunked") == true
            let length = Int(req.header("content-length") ?? "") ?? 0
            let toFile = req.method == "PUT"
            var fileHandle: FileHandle?
            var spoolFailed = false      // e.g. the Mac's disk is full: never upload a truncated file
            defer { if let f = req.bodyFile { try? FileManager.default.removeItem(at: f) } }
            if toFile {
                let u = FileManager.default.temporaryDirectory
                    .appendingPathComponent("MTPBrowser-put-\(UUID().uuidString)")
                FileManager.default.createFile(atPath: u.path, contents: nil)
                fileHandle = try? FileHandle(forWritingTo: u)
                spoolFailed = fileHandle == nil
                req.bodyFile = u
            }
            func consume(_ n: Int) {
                let piece = buffer.prefix(n)
                if toFile {
                    if !spoolFailed {
                        do { try autoreleasepool { try fileHandle?.write(contentsOf: piece) } } catch {
                            MTPLog.log("PUT spool failed: \(error)")
                            spoolFailed = true
                        }
                    }
                } else { req.body.append(piece) }
                // removeFirst only moves the start index: the storage would keep growing with every
                // append until it held the whole body. Start over with a fresh buffer instead.
                if n == buffer.count { buffer = Data() } else { buffer.removeFirst(n) }
            }
            if chunked {
                while true {
                    guard let sizeLine = await readLine() else { return }
                    let hex = sizeLine.split(separator: ";").first.map(String.init) ?? "0"
                    let size = Int(hex.trimmingCharacters(in: .whitespaces), radix: 16) ?? 0
                    if size == 0 {
                        // trailers until empty line
                        while let t = await readLine(), !t.isEmpty {}
                        break
                    }
                    var left = size
                    while left > 0 {
                        if buffer.isEmpty, !(await receiveMore()) { return }
                        let n = min(left, buffer.count)
                        consume(n); left -= n
                    }
                    guard await fill(2) else { return }
                    buffer = Data(buffer.dropFirst(2))
                }
            } else if length > 0 {
                var left = length
                while left > 0 {
                    if buffer.isEmpty, !(await receiveMore()) { return }
                    let n = min(left, buffer.count)
                    consume(n); left -= n
                }
            }
            try? fileHandle?.close()

            let resp = spoolFailed ? .status(507) : await handler(req)
            MTPLog.log("HTTP \(req.method) \(req.rawPath) depth=\(req.header("depth") ?? "-") → \(resp.status)")
            guard await write(resp, isHead: req.method == "HEAD") else { return }
            if req.header("connection")?.lowercased() == "close" { return }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    static func httpDate(_ d: Date) -> String { dateFormatter.string(from: d) }

    private func write(_ r: HTTPResponse, isHead: Bool) async -> Bool {
        var length: UInt64
        switch r.body {
        case .none: length = 0
        case .data(let d): length = UInt64(d.count)
        case .file(_, _, let len): length = len
        }
        if let o = r.contentLengthOverride { length = o }
        var head = "HTTP/1.1 \(r.status) \(HTTPResponse.reason(r.status))\r\n"
        head += "Date: \(Self.httpDate(Date()))\r\nServer: MTPBrowser\r\n"
        for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(length)\r\nConnection: keep-alive\r\n\r\n"
        guard await send(Data(head.utf8)) else { return false }
        if isHead { return true }
        switch r.body {
        case .none: return true
        case .data(let d): return d.isEmpty ? true : await send(d)
        case let .file(url, offset, len):
            guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? fh.close() }
            try? fh.seek(toOffset: offset)
            var left = len
            while left > 0 {
                let n = Int(min(left, 1 << 20))
                guard let d = try? fh.read(upToCount: n), !d.isEmpty else { return false }
                guard await send(d) else { return false }
                left -= UInt64(d.count)
            }
            return true
        }
    }
}

/// Thread-safe "only the first caller wins" flag.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
