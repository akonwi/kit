import Foundation
import KitConversationUI

/// Receives an authorization's redirect at its loopback address, as the MCP
/// client registered it. It listens only while the sign-in page is open, on
/// this device alone, and takes the one redirect that carries the
/// authorization's state.
///
/// It uses a socket of its own because `NWListener` shares its port: another
/// app could listen beside it, or already be there, unnoticed.
@MainActor
final class AuthorizationCallbackListener {
    enum Event {
        /// The address is being listened on, so the page can open.
        case ready
        /// The authorization's redirect. Nothing is received after it.
        case received(URL)
        /// The address can't be listened on.
        case failed
    }

    /// Where the browser goes once its redirect is received. The system's
    /// sign-in sheet closes at this scheme; it carries nothing.
    nonisolated static let returnScheme = "kit-authorized"
    /// Room for the longest answer the server takes, and a browser's headers.
    private static let headLimit = 80 << 10
    private static let connectionLimit = 8

    private let redirect: AuthorizationRedirect
    private let handler: (Event) -> Void
    private var listening: (any DispatchSourceRead)?
    private var connections: [Int32: Connection] = [:]
    private var opened = false
    private var retry: Task<Void, Never>?

    private struct Connection {
        let id = UUID()
        let source: any DispatchSourceRead
        var head = Data()
    }

    init(redirect: AuthorizationRedirect, handler: @escaping (Event) -> Void) {
        self.redirect = redirect
        self.handler = handler
    }

    isolated deinit { stop() }

    /// Listens again after the app was away, if the system took the socket of
    /// a suspended app. One that still works keeps the address, so it's only
    /// replaced when the address is free.
    func resume() {
        guard listening != nil, let descriptor = Self.bound(to: redirect.callback) else { return }
        listening?.cancel()
        listen(on: descriptor)
    }

    /// Listens at the address, then says so, or says it can't.
    func start() {
        stop()
        // The socket just closed can hold the address for a moment.
        retry = Task { [weak self] in
            for _ in 0..<20 {
                guard !Task.isCancelled, let self else { return }
                if self.listen() {
                    if !self.opened {
                        self.opened = true
                        self.handler(.ready)
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if !Task.isCancelled { self?.handler(.failed) }
        }
    }

    func stop() {
        retry?.cancel()
        retry = nil
        listening?.cancel()
        listening = nil
        for connection in connections.values { connection.source.cancel() }
        connections = [:]
    }

    private func listen() -> Bool {
        guard let descriptor = Self.bound(to: redirect.callback) else { return false }
        listen(on: descriptor)
        return true
    }

    private func listen(on descriptor: Int32) {
        listening = watch(descriptor) { [weak self] in self?.accept(from: descriptor) }
    }

    /// Runs `ready` whenever `descriptor` can be read, and closes it once the
    /// source is cancelled.
    private func watch(_ descriptor: Int32, ready: @escaping @MainActor () -> Void) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { ready() } }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        return source
    }

    private func accept(from listener: Int32) {
        let descriptor = Darwin.accept(listener, nil, nil)
        guard descriptor >= 0 else {
            // A socket the system took away never works again.
            if ![EAGAIN, EINTR, ECONNABORTED].contains(errno) { start() }
            return
        }
        guard connections.count < Self.connectionLimit, Self.prepare(descriptor) else { close(descriptor); return }
        let connection = Connection(source: watch(descriptor) { [weak self] in self?.read(descriptor) })
        connections[descriptor] = connection
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if self?.connections[descriptor]?.id == connection.id { self?.drop(descriptor) }
        }
    }

    private func drop(_ descriptor: Int32) {
        connections.removeValue(forKey: descriptor)?.source.cancel()
    }

    private func read(_ descriptor: Int32) {
        guard connections[descriptor] != nil else { return }
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else { return drop(descriptor) }
        connections[descriptor]?.head.append(contentsOf: buffer[..<count])
        guard let head = connections[descriptor]?.head, head.count <= Self.headLimit else { return drop(descriptor) }
        guard let end = head.range(of: Data("\r\n\r\n".utf8)) else { return }
        guard let url = Self.requested(head[..<end.lowerBound], at: redirect.callback), redirect.matches(url) else {
            reply("404 Not Found", to: descriptor)
            return drop(descriptor)
        }
        reply("302 Found", location: Self.returnScheme + "://done", to: descriptor)
        stop()
        handler(.received(url))
    }

    /// Sends a reply short enough for the socket to take whole.
    private func reply(_ status: String, location: String? = nil, to descriptor: Int32) {
        let reply = ["HTTP/1.1 " + status, location.map { "Location: " + $0 }, "Cache-Control: no-store",
                     "Referrer-Policy: no-referrer", "Content-Length: 0", "Connection: close", "", ""]
            .compactMap(\.self).joined(separator: "\r\n")
        _ = reply.withCString { send(descriptor, $0, strlen($0), 0) }
    }

    /// A socket listening at `callback` alone. Reusing the address only skips
    /// the wait after an earlier connection; one in use is still refused.
    private static func bound(to callback: URL) -> Int32? {
        let host = callback.host()?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased() ?? ""
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host == "localhost" ? "127.0.0.1" : host, String(callback.port ?? 80), &hints, &found) == 0,
              let address = found?.pointee else { return nil }
        defer { freeaddrinfo(found) }
        let descriptor = socket(address.ai_family, address.ai_socktype, address.ai_protocol)
        guard descriptor >= 0 else { return nil }
        var on: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              prepare(descriptor), bind(descriptor, address.ai_addr, address.ai_addrlen) == 0,
              Darwin.listen(descriptor, 8) == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// Never blocks, and never ends the app over a browser that hung up.
    private static func prepare(_ descriptor: Int32) -> Bool {
        var on: Int32 = 1
        return fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
            && setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// The address a request's head asks for, when it is a GET of the host
    /// and port of `callback`.
    nonisolated static func requested(_ head: Data, at callback: URL) -> URL? {
        guard let text = String(data: head, encoding: .utf8), let base = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              let scheme = base.scheme, let host = base.encodedHost else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[0] == "GET", request[1].hasPrefix("/"), request[2].hasPrefix("HTTP/1.") else { return nil }
        let authority = base.port.map { "\(host):\($0)" } ?? host
        let hosts = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "host" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard hosts == [authority.lowercased()] else { return nil }
        return URL(string: "\(scheme)://\(authority)\(request[1])")
    }
}
