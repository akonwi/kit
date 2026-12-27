import AppKit
import Foundation

/// Events emitted by an `InteractiveTerminalView` back to its owning tab.
@MainActor protocol InteractiveTerminalOwner: AnyObject {
    func interactiveTerminal(_ view: InteractiveTerminalView, titleChanged title: String)
    func interactiveTerminal(_ view: InteractiveTerminalView, directoryChanged directory: String)
    func interactiveTerminalRangBell(_ view: InteractiveTerminalView)
    func interactiveTerminal(_ view: InteractiveTerminalView, exitedWithStatus status: Int32)
}

/// Interactive terminal view powered by `TerminalVtGrid` (`libghostty-vt`),
/// `TerminalVtView` (Kit-native Core Text / Core Graphics renderer), and any
/// `TerminalTransport` (local PTY today, remote server PTY later).
@MainActor final class InteractiveTerminalView: NSView {
    weak var owner: InteractiveTerminalOwner?
    let grid: TerminalVtGrid
    let vtView: TerminalVtView
    let transport: any TerminalTransport

    private var started = false
    private var themeObserver: Any?
    private var lastColorSchemeDark: Bool

    init(theme: MicaTheme, typography: Typography = .shared, transport: any TerminalTransport) throws {
        self.transport = transport
        self.lastColorSchemeDark = theme.dark
        self.grid = try TerminalVtGrid(
            columns: 80,
            lines: 24,
            palette: TerminalVtView.palette(from: theme)
        )
        self.grid.setColorScheme(dark: theme.dark)
        self.vtView = TerminalVtView(
            theme: theme,
            fontFamily: typography.monoFamily,
            fontSize: typography.monoSize,
            grid: grid
        )
        self.vtView.showsCursor = true
        self.vtView.registerForDraggedTypes([.fileURL, .string])
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        vtView.frame = bounds
        vtView.autoresizingMask = [.width, .height]
        addSubview(vtView)
        wire()
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    func start() throws {
        guard !started else { return }
        started = true
        let scale = window?.backingScaleFactor ?? 2
        let cols = grid.columns
        let rows = grid.lines
        let wPx = UInt16(clamping: Int(round(bounds.width * scale)))
        let hPx = UInt16(clamping: Int(round(bounds.height * scale)))
        try transport.start(columns: cols, lines: rows, widthPx: wPx, heightPx: hPx)
    }

    func update(theme: MicaTheme, fontFamily: String? = nil, fontSize: CGFloat? = nil) {
        let darkChanged = theme.dark != lastColorSchemeDark
        lastColorSchemeDark = theme.dark
        grid.setColorScheme(dark: theme.dark)
        vtView.update(theme: theme, fontFamily: fontFamily, fontSize: fontSize)
        if darkChanged && started && grid.modeEnabled(2031) {
            let report = TerminalVtGrid.encodeColorSchemeReport(dark: theme.dark)
            if !report.isEmpty {
                transport.write(report)
            }
        }
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        if grid.modeEnabled(2004) {
            var payload = Array("\u{1B}[200~".utf8)
            payload.append(contentsOf: text.utf8)
            payload.append(contentsOf: "\u{1B}[201~".utf8)
            transport.write(payload)
        } else {
            let normalized = text.replacingOccurrences(of: "\n", with: "\r")
            transport.write(Array(normalized.utf8))
        }
    }

    func close() {
        grid.disableInteractiveEffects()
        vtView.onTextInput = nil
        vtView.onKeyDown = nil
        vtView.onPaste = nil
        vtView.onFocusChanged = nil
        vtView.onGridResized = nil
        vtView.onDropText = nil
        vtView.onMouseEvent = nil
        transport.close()
        owner = nil
    }

    private func wire() {
        grid.enableInteractiveEffects(
            onWritePty: { [weak transport] bytes in
                transport?.write(bytes)
            },
            onTitleChanged: { [weak self] title in
                guard let self else { return }
                self.owner?.interactiveTerminal(self, titleChanged: title)
            },
            onPwdChanged: { [weak self] pwd in
                guard let self else { return }
                self.owner?.interactiveTerminal(self, directoryChanged: pwd)
            },
            onBell: { [weak self] in
                guard let self else { return }
                self.owner?.interactiveTerminalRangBell(self)
            }
        )

        transport.onOutput = { [weak vtView] bytes in
            vtView?.appendDisplayBytes(bytes)
        }
        if let remote = transport as? RemotePtyTransport {
            remote.onSnapshot = { [weak self] bytes, meta in
                guard let self else { return }
                self.grid.reset()
                if let meta, meta.columns > 0, meta.lines > 0 {
                    let scale = self.window?.backingScaleFactor ?? 2
                    let cellW = UInt32(max(1, Int(round(self.vtView.cellSize.width * scale))))
                    let cellH = UInt32(max(1, Int(round(self.vtView.cellSize.height * scale))))
                    self.grid.resize(columns: meta.columns, lines: meta.lines, cellWidthPx: cellW, cellHeightPx: cellH)
                }
                if !bytes.isEmpty {
                    self.vtView.appendDisplayBytes(bytes)
                } else {
                    self.vtView.refresh()
                }
            }
            remote.onMetadata = { [weak self] meta in
                guard let self else { return }
                if let title = meta.title, !title.isEmpty {
                    self.owner?.interactiveTerminal(self, titleChanged: title)
                }
                if let dir = meta.directory, !dir.isEmpty {
                    self.owner?.interactiveTerminal(self, directoryChanged: dir)
                }
            }
        }
        transport.onExit = { [weak self] code in
            guard let self else { return }
            self.owner?.interactiveTerminal(self, exitedWithStatus: code)
        }

        vtView.onKeyDown = { [weak self] event in
            guard let self else { return false }
            let encoded = Self.encodeKey(event, applicationCursor: self.grid.modeEnabled(1))
            guard !encoded.isEmpty else { return false }
            self.transport.write(encoded)
            return true
        }
        vtView.onTextInput = { [weak transport] text in
            transport?.write(Array(text.utf8))
        }
        vtView.onPaste = { [weak self] in
            guard let self, let text = NSPasteboard.general.terminalText(), !text.isEmpty else { return }
            self.sendText(text)
        }
        vtView.onFocusChanged = { [weak self] focused in
            guard let self, self.grid.modeEnabled(1004) else { return }
            self.transport.write(Array((focused ? "\u{1B}[I" : "\u{1B}[O").utf8))
        }
        vtView.onGridResized = { [weak transport] cols, rows, wPx, hPx in
            transport?.resize(columns: cols, lines: rows, widthPx: wPx, heightPx: hPx)
        }
        vtView.onDropText = { [weak self] text in
            self?.sendText(text)
        }
        vtView.onMouseEvent = { [weak self] event in
            guard let self else { return false }
            let encoded = self.encodeMouse(event)
            guard !encoded.isEmpty else { return false }
            self.transport.write(encoded)
            return true
        }
    }

    // MARK: - Mouse Reporting Encoding

    func encodeMouse(_ event: VtMouseEvent) -> [UInt8] {
        let trackNormal = grid.modeEnabled(1000)
        let trackDrag = grid.modeEnabled(1002)
        let trackAny = grid.modeEnabled(1003)
        let anyTracking = trackNormal || trackDrag || trackAny
        guard anyTracking else { return [] }

        switch event.kind {
        case .press, .release, .scrollUp, .scrollDown:
            break
        case .drag:
            guard trackDrag || trackAny else { return [] }
        case .move:
            guard trackAny else { return [] }
        }

        let sgr = grid.modeEnabled(1006)
        let modBits: Int =
            (event.modifiers.contains(.shift) ? 4 : 0) |
            (event.modifiers.contains(.option) ? 8 : 0) |
            (event.modifiers.contains(.control) ? 16 : 0)

        let baseButton: Int
        switch event.kind {
        case .scrollUp:
            baseButton = 64
        case .scrollDown:
            baseButton = 65
        case .move:
            baseButton = 35
        case .drag:
            baseButton = 32 + Self.mouseButtonCode(event.button)
        case .press:
            baseButton = Self.mouseButtonCode(event.button)
        case .release:
            baseButton = sgr ? Self.mouseButtonCode(event.button) : 3
        }

        let col = event.point.column + 1
        let row = event.point.row + 1
        let code = baseButton | modBits

        if sgr {
            let suffix = (event.kind == .release) ? "m" : "M"
            return Array("\u{1B}[<\(code);\(col);\(row)\(suffix)".utf8)
        }

        // Legacy X10 encoding (clamped to byte limit 223 + 32 = 255).
        guard col >= 1, col <= 223, row >= 1, row <= 223 else { return [] }
        return [0x1B, 0x5B, 0x4D, UInt8(code + 32), UInt8(col + 32), UInt8(row + 32)]
    }

    private static func mouseButtonCode(_ button: VtMouseEvent.Button) -> Int {
        switch button {
        case .left: 0
        case .middle: 1
        case .right: 2
        case .none: 3
        }
    }

    // MARK: - VT Key Encoding

    static func encodeKey(_ event: NSEvent, applicationCursor: Bool) -> [UInt8] {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Let macOS handle Cmd shortcuts (Copy, Select All, Paste, Find, Tab/Window).
        if mods.contains(.command) { return [] }

        switch event.keyCode {
        case 36, 76: // Return / Enter
            return mods.contains(.option) ? [0x1B, 0x0D] : [0x0D]
        case 48: // Tab
            return mods.contains(.shift) ? Array("\u{1B}[Z".utf8) : [0x09]
        case 51: // Backspace / Delete
            return mods.contains(.option) ? [0x1B, 0x7F] : [0x7F]
        case 53: // Escape
            return [0x1B]
        case 117: // Forward Delete
            return Array("\u{1B}[3~".utf8)
        case 126: // Up
            return Array((applicationCursor ? "\u{1B}OA" : "\u{1B}[A").utf8)
        case 125: // Down
            return Array((applicationCursor ? "\u{1B}OB" : "\u{1B}[B").utf8)
        case 124: // Right
            return Array((applicationCursor ? "\u{1B}OC" : "\u{1B}[C").utf8)
        case 123: // Left
            return Array((applicationCursor ? "\u{1B}OD" : "\u{1B}[D").utf8)
        case 115: // Home
            return Array("\u{1B}[H".utf8)
        case 119: // End
            return Array("\u{1B}[F".utf8)
        case 116: // Page Up
            return Array("\u{1B}[5~".utf8)
        case 121: // Page Down
            return Array("\u{1B}[6~".utf8)
        case 122: return Array("\u{1B}OP".utf8)   // F1
        case 120: return Array("\u{1B}OQ".utf8)   // F2
        case 99:  return Array("\u{1B}OR".utf8)   // F3
        case 118: return Array("\u{1B}OS".utf8)   // F4
        case 96:  return Array("\u{1B}[15~".utf8) // F5
        case 97:  return Array("\u{1B}[17~".utf8) // F6
        case 98:  return Array("\u{1B}[18~".utf8) // F7
        case 100: return Array("\u{1B}[19~".utf8) // F8
        case 101: return Array("\u{1B}[20~".utf8) // F9
        case 109: return Array("\u{1B}[21~".utf8) // F10
        case 103: return Array("\u{1B}[23~".utf8) // F11
        case 111: return Array("\u{1B}[24~".utf8) // F12
        default:
            break
        }

        if mods.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased().utf8.first {
            if raw >= 0x61 && raw <= 0x7A { // Ctrl+A...Z
                return [raw - 0x60]
            }
            switch raw {
            case 0x20, 0x32: return [0x00] // Ctrl+Space / Ctrl+2
            case 0x5B: return [0x1B]       // Ctrl+[
            case 0x5C: return [0x1C]       // Ctrl+\
            case 0x5D: return [0x1D]       // Ctrl+]
            case 0x36: return [0x1E]       // Ctrl+6
            case 0x2F, 0x5F: return [0x1F] // Ctrl+/ / Ctrl+_
            default: break
            }
        }

        if let text = event.characters, !text.isEmpty {
            if mods.contains(.option), let unmod = event.charactersIgnoringModifiers, !unmod.isEmpty {
                return [0x1B] + Array(unmod.utf8)
            }
            return Array(text.utf8)
        }
        return []
    }
}

extension NSPasteboard {
    /// Plain text for a terminal: files become shell-quoted paths.
    func terminalText() -> String? {
        if let urls = readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map { Self.shellQuoted($0.path) }.joined(separator: " ")
        }
        return string(forType: .string)
    }

    nonisolated private static func shellQuoted(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+@%:,"))
        if !value.isEmpty, value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
