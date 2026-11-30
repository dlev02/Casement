import Foundation

/// One HTTP/1.1 request as the agent endpoint sees it.
nonisolated struct HTTPRequest: Sendable, Equatable {
    var method: String
    /// The request target as sent ("/mcp", "/mcp?x=1").
    var target: String
    /// Header names lowercased, in the order sent.
    var headers: [(name: String, value: String)]
    var body: Data

    init(method: String, target: String, headers: [(name: String, value: String)], body: Data = Data()) {
        self.method = method
        self.target = target
        self.headers = headers.map { ($0.name.lowercased(), $0.value) }
        self.body = body
    }

    static func == (a: HTTPRequest, b: HTTPRequest) -> Bool {
        a.method == b.method && a.target == b.target && a.body == b.body
            && a.headers.map(\.name) == b.headers.map(\.name) && a.headers.map(\.value) == b.headers.map(\.value)
    }

    /// The first value of a header, by case-insensitive name.
    func header(_ name: String) -> String? {
        let name = name.lowercased()
        return headers.first { $0.name == name }?.value
    }

    /// The target without its query.
    var path: String { String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }

    /// HTTP/1.1 keeps the connection unless the client says `Connection: close`.
    var keepsAlive: Bool { header("connection")?.lowercased().contains("close") != true }
}

/// An answer to write back.
nonisolated struct HTTPResponse: Sendable, Equatable {
    var status: Int
    var headers: [(name: String, value: String)]
    var body: Data

    init(status: Int, headers: [(name: String, value: String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func == (a: HTTPResponse, b: HTTPResponse) -> Bool {
        a.status == b.status && a.body == b.body
            && a.headers.map(\.name) == b.headers.map(\.name) && a.headers.map(\.value) == b.headers.map(\.value)
    }

    static func json(_ status: Int, _ value: JSONValue, headers: [(name: String, value: String)] = []) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "application/json")] + headers, body: value.encoded())
    }

    func header(_ name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }

    /// The bytes on the wire. Never any CORS headers: a browser gets nothing it may read.
    func serialized(keepAlive: Bool) -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Content-Length: \(body.count)\r\n"
        text += "Cache-Control: no-store\r\n"
        text += keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n"
        text += "\r\n"
        var data = Data(text.utf8)
        data.append(body)
        return data
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 421: "Misdirected Request"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        default: "Status"
        }
    }
}

/// Reads requests off a byte stream as they arrive: headers, then a `Content-Length` or chunked
/// body. Several requests in one read (pipelining) come out in order.
nonisolated struct HTTPRequestParser: Sendable {
    enum Failure: Error, Equatable {
        case malformed(String)
        case headersTooLarge
        case bodyTooLarge
        case unsupported(String)

        /// What to answer before closing.
        var status: Int {
            switch self {
            case .malformed: 400
            case .headersTooLarge: 431
            case .bodyTooLarge: 413
            case .unsupported: 501
            }
        }
    }

    static let maxHeaderBytes = 16 * 1024
    static let maxBodyBytes = 1024 * 1024

    private var buffer = Data()

    /// Bytes held that aren't a whole request yet (a request still arriving).
    var hasPartialRequest: Bool { !buffer.isEmpty }

    mutating func append(_ data: Data) throws -> [HTTPRequest] {
        buffer.append(data)
        var requests: [HTTPRequest] = []
        while let request = try next() { requests.append(request) }
        return requests
    }

    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let lineEnd = Data("\r\n".utf8)

    private mutating func next() throws -> HTTPRequest? {
        guard let end = buffer.range(of: Self.headerEnd) else {
            if buffer.count > Self.maxHeaderBytes { throw Failure.headersTooLarge }
            return nil
        }
        let headerCount = end.lowerBound - buffer.startIndex
        guard headerCount <= Self.maxHeaderBytes else { throw Failure.headersTooLarge }
        guard let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else {
            throw Failure.malformed("headers aren't UTF-8")
        }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { throw Failure.malformed("bad request line") }
        var headers: [(String, String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw Failure.malformed("bad header line") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else { throw Failure.malformed("bad header name") }
            headers.append((name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        var request = HTTPRequest(method: String(requestLine[0]), target: String(requestLine[1]), headers: headers)
        let bodyStart = end.upperBound
        if let encoding = request.header("transfer-encoding")?.lowercased() {
            guard encoding == "chunked" else { throw Failure.unsupported("transfer-encoding \(encoding)") }
            guard let (body, consumed) = try Self.dechunk(buffer[bodyStart...]) else { return nil }
            request.body = body
            buffer.removeSubrange(buffer.startIndex..<consumed)
        } else {
            let lengthText = request.header("content-length") ?? "0"
            guard let length = Int(lengthText), length >= 0 else { throw Failure.malformed("bad content-length") }
            guard length <= Self.maxBodyBytes else { throw Failure.bodyTooLarge }
            guard buffer.endIndex - bodyStart >= length else { return nil }
            request.body = Data(buffer[bodyStart..<(bodyStart + length)])
            buffer.removeSubrange(buffer.startIndex..<(bodyStart + length))
        }
        buffer = Data(buffer) // reindex from zero
        return request
    }

    /// A whole chunked body and the index just past it, or nil while it's still arriving.
    private static func dechunk(_ data: Data) throws -> (Data, Data.Index)? {
        var body = Data()
        var index = data.startIndex
        while true {
            guard let lineEnd = data[index...].range(of: lineEnd) else {
                if data.endIndex - index > 64 { throw Failure.malformed("bad chunk size") }
                return nil
            }
            guard let sizeLine = String(data: data[index..<lineEnd.lowerBound], encoding: .ascii),
                  let size = Int(sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "", radix: 16),
                  size >= 0 else { throw Failure.malformed("bad chunk size") }
            index = lineEnd.upperBound
            if size == 0 {
                // Trailers (none expected) end with an empty line.
                guard let trailerEnd = data[index...].range(of: Self.lineEnd) else { return nil }
                if trailerEnd.lowerBound != index {
                    guard let end = data[index...].range(of: headerEnd) else { return nil }
                    return (body, end.upperBound)
                }
                return (body, trailerEnd.upperBound)
            }
            guard body.count + size <= maxBodyBytes else { throw Failure.bodyTooLarge }
            guard data.endIndex - index >= size + 2 else { return nil }
            body.append(data[index..<(index + size)])
            index += size
            guard data[index..<(index + 2)] == Self.lineEnd else { throw Failure.malformed("chunk without CRLF") }
            index += 2
        }
    }
}
