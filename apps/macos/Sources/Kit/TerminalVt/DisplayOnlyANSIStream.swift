import Foundation

/// Streaming byte filter for untrusted task-log output.
///
/// Passes printable UTF-8 (carrying incomplete sequences across chunk
/// boundaries), normalizes bare LF to CRLF (carrying CR across boundaries),
/// and allows only a small set of display-only CSI sequences:
/// - `SGR` (`m`): colors, bold, faint, italic, underline, strikethrough, reverse, hidden, reset
/// - `EL` (`K`): erase in line (progress bar redraws)
/// - `CHA` / `CUF` / `CUB` (`G`, `C`, `D`): horizontal cursor moves within the current line
///
/// Everything else — OSC (clipboard, title, pwd, hyperlinks, notifications),
/// DCS, APC, PM, SOS, 7-bit and 8-bit C1 controls, BEL, NUL, alternate screen
/// switches, DSR/DA queries, and vertical cursor jumps — is dropped before
/// bytes reach the VT parser. Pending sequence state is bounded so truncated
/// input cannot grow memory or stall output indefinitely.
public struct DisplayOnlyANSIStream: Sendable {
    public static let maxSequenceBytes = 256

    private enum State: Sendable {
        case ground
        case escape
        case csi
        /// Swallowing an oversized CSI sequence until its final byte, CAN/SUB, or ESC.
        case csiDiscard
        /// Consuming an OSC/DCS/APC/PM/SOS payload until BEL, CAN/SUB, 8-bit ST, or `ESC \`.
        case string
        case stringEscape
    }

    private var state: State = .ground
    private var afterCR = false
    private var utf8Remaining = 0
    private var pendingLineBreak = false
    private let deferTrailingNewline: Bool
    private var pendingEscape: [UInt8] = []
    private var pendingUTF8: [UInt8] = []

    public init(deferTrailingNewline: Bool = false) {
        self.deferTrailingNewline = deferTrailingNewline
    }

    public mutating func reset() {
        state = .ground
        afterCR = false
        utf8Remaining = 0
        pendingLineBreak = false
        pendingEscape.removeAll(keepingCapacity: true)
        pendingUTF8.removeAll(keepingCapacity: true)
    }

    /// Filters the next chunk of raw server log bytes into display-safe VT bytes.
    public mutating func filter(_ data: Data, complete: Bool = false) -> [UInt8] {
        var input: [UInt8]
        if pendingUTF8.isEmpty {
            input = Array(data)
        } else {
            input = pendingUTF8
            input.append(contentsOf: data)
            pendingUTF8.removeAll(keepingCapacity: true)
        }

        // Hold back a trailing incomplete UTF-8 sequence when in ground state
        // so multi-byte characters split across chunks stay intact.
        if !complete, state == .ground, !input.isEmpty {
            let cut = Self.completeUTF8PrefixLength(input)
            if cut < input.count {
                pendingUTF8 = Array(input[cut...])
                input.removeSubrange(cut..<input.count)
            }
        }

        var output: [UInt8] = []
        output.reserveCapacity(input.count + input.count / 16)

        for byte in input {
            process(byte, into: &output)
        }
        return output
    }

    /// Drops an incomplete leading line when starting from a mid-log byte offset,
    /// returning the slice beginning immediately after the first LF (if any).
    /// Returns `nil` when no LF was found in `data` yet.
    public static func afterFirstNewline(in data: Data) -> Data? {
        guard let index = data.firstIndex(of: 0x0A) else { return nil }
        let next = data.index(after: index)
        return next < data.endIndex ? data[next...] : Data()
    }

    private mutating func process(_ byte: UInt8, into output: inout [UInt8]) {
        switch state {
        case .ground:
            if utf8Remaining > 0 {
                if (0x80...0xBF).contains(byte) {
                    output.append(byte)
                    utf8Remaining -= 1
                    afterCR = false
                    return
                }
                // Invalid continuation byte: abandon incomplete UTF-8 sequence
                // and re-process this byte normally.
                utf8Remaining = 0
            }

            switch byte {
            case 0x1B: // ESC
                afterCR = false
                pendingEscape = [byte]
                state = .escape
            case 0x0A: // LF -> CRLF when not preceded by CR
                if deferTrailingNewline {
                    if pendingLineBreak {
                        output.append(0x0D)
                        output.append(0x0A)
                    }
                    pendingLineBreak = true
                } else {
                    if !afterCR { output.append(0x0D) }
                    output.append(0x0A)
                }
                afterCR = false
            case 0x0D: // CR
                if pendingLineBreak {
                    output.append(0x0D)
                    output.append(0x0A)
                    pendingLineBreak = false
                }
                output.append(0x0D)
                afterCR = true
            case 0x08, 0x09: // BS, HT
                flushPendingLineBreak(into: &output)
                output.append(byte)
                afterCR = false
            case 0x00...0x07, 0x0B...0x0C, 0x0E...0x1A, 0x1C...0x1F, 0x7F:
                // Drop C0 controls (including BEL, NUL, VT, FF) and DEL.
                break
            case 0x9B: // 8-bit C1 CSI
                afterCR = false
                pendingEscape = [0x1B, 0x5B]
                state = .csi
            case 0x90, 0x98, 0x9D, 0x9E, 0x9F: // 8-bit C1 DCS/SOS/OSC/PM/APC
                afterCR = false
                state = .string
            case 0x80...0x8F, 0x91...0x97, 0x99...0x9A, 0x9C, 0xA0...0xBF:
                // Drop standalone C1 controls and unexpected continuation bytes.
                break
            case 0xC0...0xDF:
                flushPendingLineBreak(into: &output)
                utf8Remaining = 1
                output.append(byte)
                afterCR = false
            case 0xE0...0xEF:
                flushPendingLineBreak(into: &output)
                utf8Remaining = 2
                output.append(byte)
                afterCR = false
            case 0xF0...0xF7:
                flushPendingLineBreak(into: &output)
                utf8Remaining = 3
                output.append(byte)
                afterCR = false
            case 0xF8...0xFF:
                // Invalid UTF-8 lead bytes.
                break
            default:
                flushPendingLineBreak(into: &output)
                output.append(byte)
                afterCR = false
            }

        case .escape:
            utf8Remaining = 0
            switch byte {
            case 0x5B: // '[' -> CSI
                pendingEscape.append(byte)
                state = .csi
            case 0x5D, 0x50, 0x58, 0x5E, 0x5F: // ], P, X, ^, _ -> OSC/DCS/SOS/PM/APC
                pendingEscape.removeAll(keepingCapacity: true)
                state = .string
            case 0x1B:
                // Restart escape sequence on nested ESC.
                pendingEscape = [byte]
                state = .escape
            case 0x40...0x5A, 0x5C, 0x60...0x7E:
                // Drop all other 2-byte ESC sequences (RIS, IND, RI, DECSC, etc.).
                pendingEscape.removeAll(keepingCapacity: true)
                state = .ground
            default:
                // Drop malformed / intermediate ESC sequence and return to ground.
                pendingEscape.removeAll(keepingCapacity: true)
                state = .ground
            }

        case .csi:
            utf8Remaining = 0
            if byte == 0x1B {
                pendingEscape = [byte]
                state = .escape
                return
            }
            if byte == 0x18 || byte == 0x1A { // CAN / SUB cancels CSI
                pendingEscape.removeAll(keepingCapacity: true)
                state = .ground
                return
            }
            if (0x40...0x7E).contains(byte) {
                pendingEscape.append(byte)
                if Self.isAllowedCSI(pendingEscape) {
                    flushPendingLineBreak(into: &output)
                    output.append(contentsOf: pendingEscape)
                }
                pendingEscape.removeAll(keepingCapacity: true)
                state = .ground
            } else if (0x20...0x3F).contains(byte) {
                if pendingEscape.count < Self.maxSequenceBytes {
                    pendingEscape.append(byte)
                } else {
                    pendingEscape.removeAll(keepingCapacity: true)
                    state = .csiDiscard
                }
            } else {
                // Invalid byte: discard.
                pendingEscape.removeAll(keepingCapacity: true)
                state = .ground
            }

        case .csiDiscard:
            utf8Remaining = 0
            if byte == 0x1B {
                pendingEscape = [byte]
                state = .escape
            } else if byte == 0x18 || byte == 0x1A || (0x40...0x7E).contains(byte) {
                state = .ground
            }

        case .string:
            if utf8Remaining > 0 {
                if (0x80...0xBF).contains(byte) {
                    // Valid UTF-8 continuation byte inside string payload (e.g. 'Ü' = 0xC3 0x9C).
                    utf8Remaining -= 1
                    return
                }
                utf8Remaining = 0
            }

            switch byte {
            case 0x07, 0x18, 0x1A: // BEL or CAN/SUB ends OSC/string
                state = .ground
            case 0x1B:
                state = .stringEscape
            case 0x9C: // standalone 8-bit ST
                state = .ground
            case 0xC0...0xDF:
                utf8Remaining = 1
            case 0xE0...0xEF:
                utf8Remaining = 2
            case 0xF0...0xF7:
                utf8Remaining = 3
            default:
                break
            }

        case .stringEscape:
            utf8Remaining = 0
            if byte == 0x5C { // ESC \ (ST)
                state = .ground
            } else if byte == 0x1B {
                state = .stringEscape
            } else {
                state = .string
            }
        }
    }

    private mutating func flushPendingLineBreak(into output: inout [UInt8]) {
        if pendingLineBreak {
            output.append(0x0D)
            output.append(0x0A)
            pendingLineBreak = false
        }
    }

    private static func isAllowedCSI(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 3, bytes[0] == 0x1B, bytes[1] == 0x5B, let final = bytes.last else {
            return false
        }
        // Only allow standard parameter bytes (digits, ';', ':').
        // Reject private prefixes like '?' (e.g. alt screen 1049, DSR, cursor hide),
        // '>', '<', '=', and intermediate bytes.
        let params = bytes[2..<(bytes.count - 1)]
        guard params.allSatisfy({ (0x30...0x3B).contains($0) }) else {
            return false
        }
        switch final {
        case 0x6D: // 'm' — SGR styling
            return true
        case 0x4B: // 'K' — erase in line
            return true
        case 0x47, 0x43, 0x44: // 'G', 'C', 'D' — horizontal cursor move
            return true
        default:
            return false
        }
    }

    private static func completeUTF8PrefixLength(_ bytes: [UInt8]) -> Int {
        let count = bytes.count
        var index = count - 1
        let lowerBound = max(0, count - 4)
        while index >= lowerBound {
            let byte = bytes[index]
            if byte < 0x80 {
                return count
            }
            if byte >= 0xC0 {
                let expected: Int
                if byte < 0xE0 { expected = 2 }
                else if byte < 0xF0 { expected = 3 }
                else if byte < 0xF8 { expected = 4 }
                else { return count }
                let available = count - index
                return available >= expected ? count : index
            }
            index -= 1
        }
        return count
    }
}
