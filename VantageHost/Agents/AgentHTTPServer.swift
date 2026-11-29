import Foundation
import Network
import Synchronization
import os

/// The agent endpoint's listener: HTTP/1.1 on 127.0.0.1 only (its own `NWListener`, never the
/// tailnet listener), each connection checked to come from this Mac and looked up once for the
/// program behind it, requests answered in order, a call cancelled when its connection closes.
/// Limits: 16 KB of headers, 1 MB of body (`HTTPRequestParser`), 32 connections, 10 s to send a
/// whole request, 120 s idle between requests.
nonisolated final class AgentHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let endpoint: MCPEndpoint
    private let queue = DispatchQueue(label: "vantage.agents.http")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")
    static let maxConnections = 32

    /// Called on the server's queue when the listener can't run (the port is taken).
    var onFailure: (@Sendable (String) -> Void)?

    init(port: UInt16, endpoint: MCPEndpoint) {
        self.port = port
        self.endpoint = endpoint
    }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.log.info("agent endpoint listening on 127.0.0.1:\(self.port)")
            case .failed(let error):
                self.log.error("agent endpoint failed on 127.0.0.1:\(self.port): \(error.localizedDescription, privacy: .public)")
                self.onFailure?(Self.describe(error, port: self.port))
            default:
                break
            }
        }
        queue.sync { self.listener = listener }
        listener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.close() }
            connections.removeAll()
        }
    }

    private static func describe(_ error: NWError, port: UInt16) -> String {
        if case .posix(let code) = error, code == .EADDRINUSE { return "Port \(port) is in use by another program." }
        return error.localizedDescription
    }

    private func accept(_ nw: NWConnection) {
        // Loopback only: the listener is bound to 127.0.0.1, and this checks again.
        guard case .hostPort(let host, let remotePort) = nw.endpoint, case .ipv4(let address) = host, address == .loopback else {
            log.error("refused an agent connection from \(String(describing: nw.endpoint), privacy: .public)")
            nw.cancel()
            return
        }
        guard connections.count < Self.maxConnections else {
            log.error("refused an agent connection: \(Self.maxConnections) are open")
            nw.cancel()
            return
        }
        let connection = Connection(nw, remotePort: remotePort.rawValue, localPort: port, endpoint: endpoint, queue: queue) { [weak self] closed in
            self?.connections[ObjectIdentifier(closed)] = nil
        }
        connections[ObjectIdentifier(connection)] = connection
        connection.start()
    }

    /// One client connection: bytes in, requests out in order, answers back.
    private final class Connection: @unchecked Sendable {
        private let nw: NWConnection
        private let remotePort: UInt16
        private let localPort: UInt16
        private let endpoint: MCPEndpoint
        private let queue: DispatchQueue
        private let onClose: (Connection) -> Void
        private var parser = HTTPRequestParser()
        /// The requests waiting, answered one at a time.
        private var waiting: [HTTPRequest] = []
        private var current: Task<Void, Never>?
        private var deadline: DispatchWorkItem?
        private var closed = false
        private var peer: AgentPeer?

        init(_ nw: NWConnection, remotePort: UInt16, localPort: UInt16, endpoint: MCPEndpoint, queue: DispatchQueue,
             onClose: @escaping (Connection) -> Void) {
            self.nw = nw
            self.remotePort = remotePort
            self.localPort = localPort
            self.endpoint = endpoint
            self.queue = queue
            self.onClose = onClose
        }

        func start() {
            nw.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.close()
                default: break
                }
            }
            nw.start(queue: queue)
            arm(seconds: 10)
            receive()
        }

        /// The request must be in within 10 s; between requests the connection may idle 120 s.
        private func arm(seconds: Double) {
            deadline?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.close() }
            deadline = item
            queue.asyncAfter(deadline: .now() + seconds, execute: item)
        }

        private func receive() {
            nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    do {
                        let requests = try self.parser.append(data)
                        if self.parser.hasPartialRequest { self.arm(seconds: 10) }
                        self.waiting.append(contentsOf: requests)
                        self.next()
                    } catch let failure as HTTPRequestParser.Failure {
                        self.write(HTTPResponse.json(failure.status, ["jsonrpc": "2.0", "id": .null,
                                                                      "error": ["code": .number(Double(JSONRPCError.invalidRequest)), "message": "Bad request."]]),
                                   keepAlive: false)
                        return
                    } catch {
                        self.close()
                        return
                    }
                }
                if isComplete || error != nil {
                    // The client went away: whatever it was waiting for stops.
                    self.close()
                    return
                }
                self.receive()
            }
        }

        private func next() {
            guard current == nil, !waiting.isEmpty else { return }
            deadline?.cancel()
            let request = waiting.removeFirst()
            let endpoint = self.endpoint, remotePort = self.remotePort, localPort = self.localPort
            let known = peer
            current = Task { [weak self] in
                let found = Mutex<AgentPeer?>(known)
                let response = await endpoint.handle(request) {
                    if let cached = found.withLock({ $0 }) { return cached }
                    let looked = AgentPeerLookup.peer(remotePort: remotePort, localPort: localPort)
                    found.withLock { $0 = looked }
                    return looked
                }
                let peer = found.withLock { $0 }
                guard let connection = self else { return }
                connection.queue.async { [weak connection] in
                    guard let self = connection, !self.closed else { return }
                    self.peer = peer
                    self.current = nil
                    self.write(response, keepAlive: request.keepsAlive)
                    if request.keepsAlive {
                        self.arm(seconds: self.waiting.isEmpty ? 120 : 10)
                        self.next()
                    }
                }
            }
        }

        private func write(_ response: HTTPResponse, keepAlive: Bool) {
            let queue = self.queue
            nw.send(content: response.serialized(keepAlive: keepAlive), completion: .contentProcessed { [weak self] _ in
                guard !keepAlive, let connection = self else { return }
                queue.async { [weak connection] in connection?.close() }
            })
        }

        func close() {
            guard !closed else { return }
            closed = true
            deadline?.cancel()
            current?.cancel()
            current = nil
            nw.cancel()
            onClose(self)
        }
    }
}
