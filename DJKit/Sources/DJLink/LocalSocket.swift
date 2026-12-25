import Foundation

/// One JSON request and one JSON reply per connection, over a socket file only this user can open.
public enum LocalSocket {
    public static var defaultPath: String {
        ProcessInfo.processInfo.environment["DJMAC_SOCKET"]
            ?? URL.applicationSupportDirectory.appending(path: "DJMac/agent.sock").path
    }

    private static let longestMessage = 1 << 20

    /// Sends a request and waits for the reply. Blocks.
    public static func request(_ data: Data, path: String) throws -> Data {
        let socket = try open()
        defer { close(socket) }
        guard withAddress(path, { connect(socket, $0, $1) }) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try write(data, to: socket)
        shutdown(socket, SHUT_WR)
        return try read(from: socket)
    }

    /// Listens until the process ends.
    public static func listen(path: String, reply: @escaping @Sendable (Data) async -> Data) throws {
        // Another running copy of the app keeps its socket. A file left by a crash is replaced.
        if let probe = try? open() {
            defer { close(probe) }
            if withAddress(path, { connect(probe, $0, $1) }) == 0 { throw POSIXError(.EADDRINUSE) }
            if errno == ECONNREFUSED { unlink(path) }
        }
        let server = try open()
        guard withAddress(path, { bind(server, $0, $1) }) == 0, chmod(path, 0o600) == 0, Darwin.listen(server, 8) == 0 else {
            let code = errno
            close(server)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        Thread.detachNewThread {
            while true {
                let client = accept(server, nil, nil)
                guard client >= 0 else {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                prepare(client)
                DispatchQueue.global().async {
                    guard let request = try? read(from: client) else { return _ = close(client) }
                    Task {
                        let answer = await reply(request)
                        try? write(answer, to: client)
                        close(client)
                    }
                }
            }
        }
    }

    private static func open() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        prepare(descriptor)
        return descriptor
    }

    private static func prepare(_ descriptor: Int32) {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            errno = ENAMETOOLONG
            return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    private static func write(_ data: Data, to descriptor: Int32) throws {
        var rest = data[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            rest = rest.dropFirst(count)
        }
    }

    /// Reads until the other side stops sending.
    private static func read(from descriptor: Int32) throws -> Data {
        var data = Data(), chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            if count == 0 { return data }
            data.append(contentsOf: chunk[..<count])
            guard data.count <= longestMessage else { throw POSIXError(.EMSGSIZE) }
        }
    }
}

public struct AgentRequest: Codable, Sendable {
    /// Curve of one mixer control, as pairs of beat and value.
    public struct Move: Codable, Sendable {
        public var control: String
        public var points: [[Double]]

        public init(control: String, points: [[Double]]) { (self.control, self.points) = (control, points) }
    }

    /// An effect that ends at a moment of the track.
    public struct Effect: Codable, Sendable {
        public var effect: String
        public var into: Double
        public var beats: Double?
        public var amount: Double?

        public init(effect: String, into: Double, beats: Double? = nil, amount: Double? = nil) {
            (self.effect, self.into, self.beats, self.amount) = (effect, into, beats, amount)
        }
    }

    public struct Arguments: Codable, Sendable {
        public var query: String?
        public var min_bpm: Double?
        public var max_bpm: Double?
        public var min_energy: Int?, max_energy: Int?
        public var compatible_with: Int64?
        public var exclude_explicit: Bool?
        public var limit: Int?
        public var track_id: Int64?
        public var style: String?
        public var beats: Int?
        public var start_at: Double?
        public var entry_at: Double?
        public var leave_at: Double?
        public var land_at: Double?
        public var play_seconds: Double?
        public var seconds: Double?
        public var from_track_id: Int64?
        public var handover: Double?
        public var moves: [Move]?
        public var loops: [[Double]]?
        public var effects: [Effect]?
        public var queue_id: Int?
        public var effect: String?
        public var into: Double?
        public var amount: Double?

        public init() {}
    }

    public var tool: String
    public var arguments: Arguments

    public init(tool: String, arguments: Arguments) { (self.tool, self.arguments) = (tool, arguments) }
}

public struct AgentReply: Codable, Sendable {
    /// JSON for the agent, or an explanation if `isError`.
    public var text: String
    public var isError: Bool

    public init(_ text: String, isError: Bool = false) { (self.text, self.isError) = (text, isError) }
}
