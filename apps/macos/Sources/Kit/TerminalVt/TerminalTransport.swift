import Darwin
import Foundation

/// Byte-stream transport connecting an interactive `TerminalVtView` to a PTY
/// process — either a local login shell (`LocalPtyTransport`) or a future
/// remote server PTY stream.
@MainActor protocol TerminalTransport: AnyObject {
    var isRunning: Bool { get }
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
@MainActor final class LocalPtyTransport: TerminalTransport {
    private let directory: String
    private let shell: String
    private let initialInput: String?

    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let readQueue = DispatchQueue(label: "com.akonwi.kit.pty.read", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.akonwi.kit.pty.write", qos: .userInteractive)
    private(set) var isRunning = false

    var onOutput: (([UInt8]) -> Void)?
    var onExit: ((Int32) -> Void)?

    init(directory: String, shell: String? = nil, initialInput: String? = nil) {
        self.directory = directory
        let envShell = ProcessInfo.processInfo.environment["SHELL"]
        self.shell = shell ?? ((envShell?.isEmpty == false) ? envShell! : "/bin/zsh")
        self.initialInput = initialInput
    }

    deinit {
        // Callers should invoke close() on the main actor before releasing.
        if masterFD >= 0 { Darwin.close(masterFD) }
    }

    func start(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) throws {
        guard !isRunning else { return }

        var master: Int32 = -1
        var slave: Int32 = -1
        var ws = winsize(
            ws_row: max(1, lines),
            ws_col: max(1, columns),
            ws_xpixel: widthPx,
            ws_ypixel: heightPx
        )
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            throw LocalPtyError.openPtyFailed(errno)
        }

        // Prevent fd leaks across exec in other child processes.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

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

        // Prepare C strings BEFORE fork so the child does minimal work.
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

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addclose(&fileActions, master)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slave, STDERR_FILENO)
        if slave > STDERR_FILENO {
            posix_spawn_file_actions_addclose(&fileActions, slave)
        }
        if let cCwd {
            posix_spawn_file_actions_addchdir_np(&fileActions, cCwd)
        }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // Start a new session so job control signals target the shell's group.
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID))

        var pid: pid_t = -1
        let spawnStatus = argv.withUnsafeMutableBufferPointer { argvBuf in
            envp.withUnsafeMutableBufferPointer { envBuf in
                posix_spawn(&pid, cShell, &fileActions, &attrs, argvBuf.baseAddress, envBuf.baseAddress)
            }
        }
        guard spawnStatus == 0 else {
            Darwin.close(master)
            Darwin.close(slave)
            throw LocalPtyError.forkFailed(spawnStatus)
        }

        // Parent process.
        Darwin.close(slave)
        masterFD = master
        childPID = pid
        isRunning = true

        // Make master non-blocking for DispatchSource reads.
        let flags = fcntl(master, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }

        let source = Self.makeReadSource(
            fd: master,
            queue: readQueue,
            onData: { [weak self] chunk in
                Task { @MainActor [weak self] in
                    self?.onOutput?(chunk)
                }
            },
            onEOF: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleEOF()
                }
            }
        )
        readSource = source
        source.resume()

        if let initialInput, !initialInput.isEmpty {
            write(Array(initialInput.utf8))
        }
    }

    nonisolated private static func makeReadSource(
        fd: Int32,
        queue: DispatchQueue,
        onData: @escaping @Sendable ([UInt8]) -> Void,
        onEOF: @escaping @Sendable () -> Void
    ) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    Darwin.read(fd, raw.baseAddress, raw.count)
                }
                if count > 0 {
                    onData(Array(buffer[0..<count]))
                } else if count == 0 {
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
                    source.cancel()
                    onEOF()
                    break
                }
            }
        }
        source.setCancelHandler {}
        return source
    }

    func write(_ bytes: [UInt8]) {
        let fd = masterFD
        guard isRunning, fd >= 0, !bytes.isEmpty else { return }
        writeQueue.async {
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && (errno == EINTR) {
                        continue
                    } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        usleep(1000)
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    func resize(columns: UInt16, lines: UInt16, widthPx: UInt16, heightPx: UInt16) {
        guard isRunning, masterFD >= 0 else { return }
        var ws = winsize(
            ws_row: max(1, lines),
            ws_col: max(1, columns),
            ws_xpixel: widthPx,
            ws_ypixel: heightPx
        )
        _ = ioctl(masterFD, UInt(TIOCSWINSZ), &ws)
    }

    func close() {
        let wasRunning = isRunning
        isRunning = false
        onOutput = nil
        onExit = nil

        readSource?.cancel()
        readSource = nil

        let fd = masterFD
        masterFD = -1
        if fd >= 0 {
            Darwin.close(fd)
        }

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

    private func handleEOF() {
        guard isRunning else { return }
        isRunning = false
        readSource = nil

        let fd = masterFD
        masterFD = -1
        if fd >= 0 {
            Darwin.close(fd)
        }

        let pid = childPID
        childPID = -1
        let callback = onExit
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
                _ = self
                callback?(code)
            }
        } else {
            callback?(0)
        }
    }
}
