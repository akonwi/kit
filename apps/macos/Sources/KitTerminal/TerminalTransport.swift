import Darwin
import Foundation

/// Byte-stream transport connecting an interactive `TerminalVtView` to a PTY
/// process — either a local login shell (`LocalPtyTransport`) or a future
/// remote server PTY stream.
@MainActor public protocol TerminalTransport: AnyObject {
    var isRunning: Bool { get }
    /// Whether a foreground command other than the login shell itself is active.
    var hasForegroundProcess: Bool { get }
    var onOutput: (([UInt8]) -> Void)? { get set }
    var onExit: ((Int32) -> Void)? { get set }

    func start(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) throws
    func write(_ bytes: [UInt8])
    func resize(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16)
    func close()
}

/// Errors thrown while starting a local PTY shell.
enum LocalPtyError: LocalizedError {
    case openPtyFailed(Int32)
    case forkFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .openPtyFailed(let code):
            "Couldn’t open a pseudo-terminal (\(String(cString: strerror(code))))."
        case .forkFailed(let code):
            "Couldn’t start the shell process (\(String(cString: strerror(code))))."
        }
    }
}

/// Runs the user's login shell attached to a local POSIX pseudo-terminal.
@MainActor public final class LocalPtyTransport: TerminalTransport {
    private let directory: String
    private let shell: String
    private let initialInput: String?

    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let readQueue = DispatchQueue(label: "com.akonwi.kit.pty.read", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.akonwi.kit.pty.write", qos: .userInteractive)
    private var descriptor: PtyDescriptor?
    private var generation = UUID()
    public private(set) var isRunning = false

    public var hasForegroundProcess: Bool {
        guard isRunning, let descriptor, childPID > 0 else { return false }
        return descriptor.withOpenDescriptor { fd in
            var fgGroup: pid_t = 0
            guard ioctl(fd, TIOCGPGRP, &fgGroup) == 0 else { return false }
            return fgGroup > 0 && fgGroup != childPID
        } ?? false
    }

    public var onOutput: (([UInt8]) -> Void)?
    public var onExit: ((Int32) -> Void)?

    public init(directory: String, shell: String? = nil, initialInput: String? = nil) {
        self.directory = directory
        let envShell = ProcessInfo.processInfo.environment["SHELL"]
        self.shell = shell ?? ((envShell?.isEmpty == false) ? envShell! : "/bin/zsh")
        self.initialInput = initialInput
    }

    deinit {
        // Callers should invoke close() on the main actor before releasing.
        descriptor?.cancel()
        readSource?.cancel()
    }

    public func start(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) throws {
        guard !isRunning else { return }

        var master: Int32 = -1
        var ws = winsize(
            ws_row: max(1, lines),
            ws_col: max(1, columns),
            ws_xpixel: widthPx,
            ws_ypixel: heightPx
        )

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Kit"
        if env["LANG"]?.isEmpty != false {
            env["LANG"] = "en_US.UTF-8"
        }

        let shellPath = shell
        let shellName = "-" + (shellPath as NSString).lastPathComponent
        let cwd = directory

        // Prepare C strings BEFORE forkpty so the child performs only async-signal-safe calls.
        let cShell = strdup(shellPath)
        let cArg0 = strdup(shellName)
        let cCwd = strdup(cwd)
        let cEnvStrings = env.map { strdup("\($0.key)=\($0.value)") }
        defer {
            free(cShell)
            free(cArg0)
            free(cCwd)
            for ptr in cEnvStrings { free(ptr) }
        }

        var argv: [UnsafeMutablePointer<CChar>?] = [cArg0, nil]
        var envp: [UnsafeMutablePointer<CChar>?] = cEnvStrings + [nil]

        // forkpty sets up a new session, attaches the slave PTY as the controlling
        // terminal (TIOCSCTTY), and dups stdin/stdout/stderr so job control, /dev/tty,
        // and TIOCGPGRP all work natively.
        let pid: pid_t = argv.withUnsafeMutableBufferPointer { argvBuf in
            envp.withUnsafeMutableBufferPointer { envBuf in
                let forked = forkpty(&master, nil, nil, &ws)
                if forked == 0 {
                    if let cCwd { _ = chdir(cCwd) }
                    if let cShell {
                        execve(cShell, argvBuf.baseAddress, envBuf.baseAddress)
                    }
                    _exit(127)
                }
                return forked
            }
        }
        guard pid > 0 else {
            throw LocalPtyError.forkFailed(errno)
        }

        // Prevent fd leaks across exec in other child processes.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        // Parent process.
        childPID = pid
        isRunning = true

        // Make master non-blocking for DispatchSource reads.
        let flags = fcntl(master, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }

        let descriptor = PtyDescriptor(fd: master)
        self.descriptor = descriptor
        let generation = UUID()
        self.generation = generation
        let source = Self.makeReadSource(
            descriptor: descriptor,
            queue: readQueue,
            writeQueue: writeQueue,
            onData: { [weak self] chunk in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation, self.isRunning else { return }
                    self.onOutput?(chunk)
                }
            },
            onEOF: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.handleEOF()
                }
            }
        )
        readSource = source
        source.resume()

        if let initialInput, !initialInput.isEmpty {
            write(Array(initialInput.utf8))
        }
    }

    nonisolated static func makeReadSource(
        descriptor: PtyDescriptor,
        queue: DispatchQueue,
        writeQueue: DispatchQueue,
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onEOF: @escaping @Sendable () -> Void
    ) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor.fd, queue: queue)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while !descriptor.isCancelled {
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    Darwin.read(descriptor.fd, raw.baseAddress, raw.count)
                }
                if count > 0 {
                    onData(Array(buffer[0..<count]))
                } else if count == 0 {
                    descriptor.cancel()
                    source.cancel()
                    onEOF()
                    break
                } else {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK {
                        break
                    }
                    if err == EINTR {
                        continue
                    }
                    descriptor.cancel()
                    source.cancel()
                    onEOF()
                    break
                }
            }
        }
        // Dispatch guarantees this runs after the last read handler. Drain the
        // separate write queue too before closing: reads must remain independent
        // of a backpressured write to avoid full-duplex PTY deadlocks.
        source.setCancelHandler {
            descriptor.cancel()
            writeQueue.async { descriptor.closeAfterCancellation() }
        }
        return source
    }

    public func write(_ bytes: [UInt8]) {
        guard isRunning, let descriptor, !bytes.isEmpty else { return }
        writeQueue.async {
            descriptor.write(bytes)
        }
    }

    public func resize(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) {
        guard isRunning, let descriptor else { return }
        var ws = winsize(
            ws_row: max(1, lines),
            ws_col: max(1, columns),
            ws_xpixel: widthPx,
            ws_ypixel: heightPx
        )
        _ = descriptor.withOpenDescriptor { ioctl($0, UInt(TIOCSWINSZ), &ws) }
    }

    public func close() {
        generation = UUID()
        let wasRunning = isRunning
        isRunning = false
        onOutput = nil
        onExit = nil

        cancelIO()

        let pid = childPID
        childPID = -1
        if pid > 0 && wasRunning {
            kill(-pid, SIGHUP)
            kill(pid, SIGHUP)
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                _ = waitpid(pid, &status, 0)
            }
        }
    }

    private func cancelIO() {
        descriptor?.cancel()
        readSource?.cancel()
        readSource = nil
        descriptor = nil
    }

    private func handleEOF() {
        guard isRunning else { return }
        isRunning = false
        cancelIO()

        let pid = childPID
        childPID = -1
        let callback = onExit
        let generation = generation
        onExit = nil
        onOutput = nil

        if pid > 0 {
            Task { @MainActor [weak self] in
                let code: Int32 = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        var status: Int32 = 0
                        let waited = waitpid(pid, &status, 0)
                        let result: Int32 = (waited == pid) ? ((status >> 8) & 0xFF) : -1
                        continuation.resume(returning: result)
                    }
                }
                guard let self, self.generation == generation else { return }
                callback?(code)
            }
        } else {
            callback?(0)
        }
    }
}

/// The source owns the descriptor until its cancellation handler runs. A tiny
/// locked stop flag lets close interrupt a backpressured write without waiting
/// on the write queue. Close runs only after both I/O queues have drained.
final class PtyDescriptor: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var cancelled = false
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func closeAfterCancellation() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    func withOpenDescriptor<T>(_ operation: (Int32) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !closed else { return nil }
        return operation(fd)
    }

    func write(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count && !isCancelled {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    usleep(1000)
                } else {
                    break
                }
            }
        }
    }
}
