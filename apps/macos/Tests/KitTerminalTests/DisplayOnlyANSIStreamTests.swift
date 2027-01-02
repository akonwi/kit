import Foundation
import Testing
@testable import KitTerminal

struct DisplayOnlyANSIStreamTests {
    @Test func normalizesBareLFAndPreservesCRLFAcrossEverySplit() {
        let raw = Array("a\nb\r\nc\nd".utf8)
        let expected = Array("a\r\nb\r\nc\r\nd".utf8)

        for split in 0...raw.count {
            var stream = DisplayOnlyANSIStream()
            let first = stream.filter(Data(raw[..<split]), complete: false)
            let second = stream.filter(Data(raw[split...]), complete: true)
            #expect(first + second == expected, "split \(split)")
        }
    }

    @Test func preservesSplitUTF8AndAllowedSGRAcrossEverySplit() {
        let raw = Array("ok \u{1B}[1;32m✓\u{1B}[0m café\n".utf8)
        let expected = Array("ok \u{1B}[1;32m✓\u{1B}[0m café\r\n".utf8)

        for split in 0...raw.count {
            var stream = DisplayOnlyANSIStream()
            let first = stream.filter(Data(raw[..<split]), complete: false)
            let second = stream.filter(Data(raw[split...]), complete: true)
            #expect(first + second == expected, "split \(split)")
        }
    }

    @Test func allowsProgressBarRedrawControls() {
        var stream = DisplayOnlyANSIStream()
        let raw = "0%\r\u{1B}[2K42%\u{1B}[1G\u{1B}[3C\u{1B}[1D\t!\u{08}?\n"
        let out = String(decoding: stream.filter(Data(raw.utf8), complete: true), as: UTF8.self)
        #expect(out == "0%\r\u{1B}[2K42%\u{1B}[1G\u{1B}[3C\u{1B}[1D\t!\u{08}?\r\n")
    }

    @Test func stripsUnsafeControlSequences() {
        var stream = DisplayOnlyANSIStream()
        let raw = [
            "\u{1B}]0;evil title\u{07}",
            "\u{1B}]52;c;ZXZpbA==\u{1B}\\",
            "\u{1B}]52;c;?\u{07}",
            "\u{1B}]8;;https://evil.example\u{07}link\u{1B}]8;;\u{07}",
            "\u{1B}]7;file:///tmp\u{07}",
            "\u{1B}]9;fake notification\u{07}",
            "\u{1B}P+q\u{1B}\\",
            "\u{1B}_Gi=1\u{1B}\\",
            "\u{1B}[?1049h",
            "\u{1B}[6n",
            "\u{1B}[10;5H",
            "\u{1B}c",
            "\u{00}\u{07}",
            "clean\n"
        ].joined()

        let out = String(decoding: stream.filter(Data(raw.utf8), complete: true), as: UTF8.self)
        #expect(out == "linkclean\r\n")
    }

    @Test func stripsEightBitC1AndPreservesUTF8Containing0x9CInOSC() {
        var stream = DisplayOnlyANSIStream()
        let raw: [UInt8] = [
            0x9B, 0x3F, 0x31, 0x30, 0x34, 0x39, 0x68,             // 8-bit CSI ?1049h
            0x9B, 0x36, 0x6E,                                     // 8-bit CSI 6n
            0x9D, 0x35, 0x32, 0x3B, 0x63, 0x3B, 0xC3, 0x9C, 0x07, // 8-bit OSC with 'Ü' (0xC3 0x9C)
            0x90, 0x2B, 0x71, 0x9C,                               // 8-bit DCS +q ST
            0x6F, 0x6B, 0x0A                                      // "ok\n"
        ]
        let out = String(decoding: stream.filter(Data(raw), complete: true), as: UTF8.self)
        #expect(out == "ok\r\n")

        // Standalone ESC ] OSC containing 'Ü' (0xC3 0x9C) followed by hidden text and BEL.
        var stream2 = DisplayOnlyANSIStream()
        let oscUTF8: [UInt8] = [
            0x1B, 0x5D, 0x30, 0x3B, 0xC3, 0x9C, 0x68, 0x69, 0x64, 0x65, 0x07,
            0x73, 0x68, 0x6F, 0x77, 0x0A
        ]
        let out2 = String(decoding: stream2.filter(Data(oscUTF8), complete: true), as: UTF8.self)
        #expect(out2 == "show\r\n")
    }

    @Test func discardsOversizedCSISequenceWithoutStalling() {
        var stream = DisplayOnlyANSIStream()
        let huge = "\u{1B}[" + String(repeating: "1;", count: 200) + "m" + "after\n"
        let out = String(decoding: stream.filter(Data(huge.utf8), complete: true), as: UTF8.self)
        #expect(out == "after\r\n")
    }

    @Test func afterFirstNewlineSkipsPartialLeadingLine() {
        let slice = DisplayOnlyANSIStream.afterFirstNewline(in: Data("partial\nfirst\nsecond".utf8))
        #expect(slice.map { String(decoding: $0, as: UTF8.self) } == "first\nsecond")
        #expect(DisplayOnlyANSIStream.afterFirstNewline(in: Data("no newline yet".utf8)) == nil)
    }

    @Test func deferTrailingNewlineOmitsFinalBlankCursorRow() {
        var stream = DisplayOnlyANSIStream(deferTrailingNewline: true)
        let first = String(decoding: stream.filter(Data("line 1\n".utf8)), as: UTF8.self)
        let second = String(decoding: stream.filter(Data("line 2\n".utf8), complete: true), as: UTF8.self)
        #expect(first == "line 1")
        #expect(second == "\r\nline 2")
    }
}
