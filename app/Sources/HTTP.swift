import Foundation
import Network

/// Requests to Folding@home's servers with the headers that the desktop client sends (cbang's HTTP::Request), in the same
/// order and without a User-Agent. URLSession adds headers of its own, and can only send an empty User-Agent.
enum HTTP {
    struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }

    static func get(_ url: URL, timeout: Double) async throws -> Reply { try await Exchange(url, head(url), nil, timeout).run() }
    static func post(_ url: URL, json: Data, timeout: Double) async throws -> Reply {
        try await Exchange(url, head(url, length: json.count) + json, nil, timeout).run()
    }
    static func post(_ url: URL, jsonFile: URL, timeout: Double) async throws -> Reply {
        let file = try FileHandle(forReadingFrom: jsonFile)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        try file.seek(toOffset: 0)
        return try await Exchange(url, head(url, length: Int(length)), file, timeout).run()
    }

    static func head(_ url: URL, length: Int? = nil) -> Data {
        let path = url.path(percentEncoded: true) + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
        return Data((["\(length == nil ? "GET" : "POST") \(path) HTTP/1.1"] + (length == nil ? [] : ["Content-Type: application/json"])
            + ["Host: \(url.host() ?? "")", "Connection: close", "Accept: */*"] + (length.map { ["Content-Length: \($0)"] } ?? []))
            .joined(separator: "\r\n").utf8) + Data("\r\n\r\n".utf8)
    }

    /// An answer, taken in as it arrives
    struct Reply {
        private(set) var code = 0, body = Data()
        private var rest = Data()                    // not looked at yet
        private var left: Int?                       // of the body, or of its present chunk
        private var chunked = false, inBody = false

        /// Whether it is complete
        mutating func add(_ data: Data) throws -> Bool {
            rest.append(data)
            while !inBody {
                guard let end = rest.range(of: Data("\r\n\r\n".utf8)) else {
                    guard rest.count < 1 << 16 else { throw Failure(text: "not an HTTP answer") }
                    return false
                }
                let lines = String(decoding: rest[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let first = lines[0].split(separator: " ", maxSplits: 2)
                guard first.count > 1, first[0].hasPrefix("HTTP/1."), let c = Int(first[1]) else { throw Failure(text: "not an HTTP answer") }
                rest = Data(rest[end.upperBound...])
                if (100..<200).contains(c) { continue }   // another one follows
                code = c
                for l in lines.dropFirst() {
                    let p = l.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    if p.count == 2, p[0] == "content-length" { left = Int(p[1]) }
                    if p.count == 2, p[0] == "transfer-encoding" { chunked = p[1].contains("chunked") }
                }
                if chunked { left = nil } else if c == 204 || c == 304 { left = 0 }
                inBody = true
            }
            return try chunked ? takeChunks() : takeBody()
        }

        private mutating func takeBody() -> Bool {
            body.append(left.map { rest.prefix($0) } ?? rest)
            left = left.map { max(0, $0 - rest.count) }
            rest = Data()
            return left == 0
        }
        private mutating func takeChunks() throws -> Bool {
            var at = rest.startIndex
            defer { rest = Data(rest[at...]) }
            while true {
                if let n = left {   // a chunk, and the end of its line
                    let part = min(n, rest.endIndex - at)
                    body.append(rest[at..<at + part])
                    at += part
                    left = n - part
                    guard left == 0, rest.endIndex - at >= 2 else { return false }
                    at += 2
                    left = nil
                }
                guard let end = rest[at...].range(of: Data("\r\n".utf8)) else { return false }
                let size = String(decoding: rest[at..<end.lowerBound], as: UTF8.self).split(separator: ";").first.flatMap { Int($0.trimmingCharacters(in: .whitespaces), radix: 16) }
                guard let size, size >= 0 else { throw Failure(text: "not an HTTP answer") }
                at = end.upperBound
                if size == 0 { return true }
                left = size
            }
        }
        /// Whether it is complete when the server has closed the connection
        var endsHere: Bool { inBody && !chunked && left == nil }
    }

    /// One request on a connection of its own
    private final class Exchange: @unchecked Sendable {
        private let connection: NWConnection, host: String, head: Data, file: FileHandle?, timeout: Double
        private let queue = DispatchQueue(label: "http")   // all below is used on it
        private var reply = Reply(), done: CheckedContinuation<Reply, Error>?, last = Date(), notSent: NWError?

        init(_ url: URL, _ head: Data, _ file: FileHandle?, _ timeout: Double) {
            let secure = url.scheme != "http"
            host = url.host() ?? ""
            connection = NWConnection(host: .init(host), port: .init(rawValue: UInt16(url.port ?? (secure ? 443 : 80)))!, using: secure ? .tls : .tcp)
            (self.head, self.file, self.timeout) = (head, file, timeout)
        }

        func run() async throws -> Reply {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    queue.async {
                        self.done = c
                        self.connection.stateUpdateHandler = { s in
                            switch s {
                            case .ready: self.last = Date(); self.send(self.head); self.receive()
                            case .waiting(let e): self.end(Failure(text: "\(self.host) can't be reached: \(Self.text(e))"))   // no network, or no server
                            case .failed(let e): self.end(Failure(text: "the connection to \(self.host) failed: \(Self.text(e))"))
                            default: break
                            }
                        }
                        self.connection.start(queue: self.queue)
                        self.watch()
                    }
                }
            } onCancel: { queue.async { self.end(CancellationError()) } }
        }

        private func end(_ error: Error?) {
            guard let c = done else { return }
            done = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            if let error { c.resume(throwing: error) } else { c.resume(returning: reply) }
        }
        /// Ends it when nothing has moved for `timeout` seconds
        private func watch() {
            queue.asyncAfter(deadline: .now() + max(0.1, timeout + last.timeIntervalSinceNow)) {
                guard self.done != nil else { return }
                if -self.last.timeIntervalSinceNow >= self.timeout { self.end(Failure(text: "\(self.host) didn't answer for \(Int(self.timeout)) s")) } else { self.watch() }
            }
        }
        private func send(_ data: Data) {
            connection.send(content: data, completion: .contentProcessed { e in
                self.last = Date()
                if let e { self.notSent = e; return }   // the server may have answered before it had all of it
                if self.done != nil, let next = try? self.file?.read(upToCount: 1 << 18), !next.isEmpty { self.send(next) }
            })
        }
        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, ended, e in
                self.last = Date()
                do {
                    if let data, try self.reply.add(data) { return self.end(nil) }
                } catch { return self.end(Failure(text: "\(self.host): \(error.localizedDescription)")) }
                if ended || e != nil {
                    if self.reply.endsHere { return self.end(nil) }
                    return self.end(Failure(text: "\(self.host) closed the connection" + ((e ?? self.notSent).map { ": " + Self.text($0) } ?? "")))
                }
                self.receive()
            }
        }
        private static func text(_ e: NWError) -> String {
            switch e {
            case .posix(let c): return String(cString: strerror(c.rawValue))
            case .dns: return "its name wasn't found"
            case .tls: return "no secure connection"
            default: return e.localizedDescription
            }
        }
    }
}
