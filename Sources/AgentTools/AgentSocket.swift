import AppCore
import Darwin
import Foundation
import Synchronization

/// The local socket between `pankapture-mcp` and the app (ADR-52): a Unix
/// domain socket in a folder only this user can open, and a peer check on
/// every connection. Nothing listens on the network.
public enum AgentSocket {
    /// `Application Support/Pankapture/Agent`, mode 0700.
    public static var directory: URL {
        AppPaths.applicationSupport.appendingPathComponent("Agent", isDirectory: true)
    }

    public static var path: String { directory.appendingPathComponent("agent.sock").path }

    /// Frames larger than this are refused (a 1280 px contact sheet is a few MB).
    static let maximumFrame = 64 << 20

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { throw AgentError(.failed, "The socket path is too long: \(path)") }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = UInt8(bitPattern: byte) }
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentError(.failed, "socket(): \(String(cString: strerror(errno)))") }
        // A peer that went away must not kill the process with SIGPIPE.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }
}

/// One end of a connection: length-prefixed JSON frames (4-byte big-endian
/// length, then UTF-8 JSON). Blocking; use it off the main thread and off
/// Swift's cooperative pool.
public final class AgentConnection: Sendable {
    private let fd: Int32
    private let writeLock = Mutex(())
    private let isClosed = Mutex(false)

    init(fd: Int32) {
        self.fd = fd
    }

    deinit { close() }

    /// Connects to the app's socket.
    public static func connect(path: String = AgentSocket.path) throws -> AgentConnection {
        let fd = try AgentSocket.makeSocket()
        var address = try AgentSocket.address(path)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw AgentError(.appUnavailable, "Couldn't reach Pankapture: \(reason)")
        }
        return AgentConnection(fd: fd)
    }

    public func send(_ message: AgentMessage) throws {
        let body = message.json.data()
        guard body.count <= AgentSocket.maximumFrame else { throw AgentError(.failed, "The answer is too large to send.") }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        try writeLock.withLock { _ in
            try frame.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw AgentError(.appUnavailable, "The connection closed.") }
                    offset += written
                }
            }
        }
    }

    /// The next message, or `nil` when the other end closed the connection.
    public func receive() throws -> AgentMessage? {
        guard let header = try read(count: 4) else { return nil }
        let length = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard length <= AgentSocket.maximumFrame else { throw AgentError(.failed, "A message was too large.") }
        guard let body = try read(count: length) else { return nil }
        return try AgentMessage(json: JSONValue.parse(body))
    }

    public func close() {
        let wasOpen = isClosed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        if wasOpen { Darwin.close(fd) }
    }

    private func read(count: Int) throws -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress! + offset, count - offset)
            }
            if received < 0, errno == EINTR { continue }
            if received == 0 {
                if offset == 0 { return nil }
                throw AgentError(.failed, "The connection closed mid-message.")
            }
            guard received > 0 else { throw AgentError(.failed, "read(): \(String(cString: strerror(errno)))") }
            offset += received
        }
        return data
    }
}

/// The app's end: accepts connections from processes of the same user and
/// hands each to `handler` on its own thread.
public final class AgentSocketServer: Sendable {
    public let path: String
    private let handler: @Sendable (AgentConnection) -> Void
    private let listener = Mutex<Int32>(-1)

    public init(path: String = AgentSocket.path, handler: @escaping @Sendable (AgentConnection) -> Void) {
        self.path = path
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        // A socket left by a previous run (or a crash) is replaced.
        unlink(path)

        let fd = try AgentSocket.makeSocket()
        var address = try AgentSocket.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw AgentError(.failed, "Couldn't open the agent socket: \(reason)")
        }
        listener.withLock { $0 = fd }

        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "Pankapture agent socket"
        thread.start()
    }

    public func stop() {
        let fd = listener.withLock { fd in
            defer { fd = -1 }
            return fd
        }
        guard fd >= 0 else { return }
        Darwin.close(fd)
        unlink(path)
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return // closed by `stop()`
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard Self.isSameUser(client) else {
                Darwin.close(client)
                continue
            }
            let connection = AgentConnection(fd: client)
            let thread = Thread { [handler] in handler(connection) }
            thread.name = "Pankapture agent call"
            thread.start()
        }
    }

    /// Only processes running as this user may connect (ADR-52).
    static func isSameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }
}
