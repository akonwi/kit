import Testing
@testable import Kit

@MainActor struct ThinkingLinePaceTests {
    @Test func extendsTheCurrentLineInPhrases() {
        var pace = ThinkingLinePace()
        pace.receive("Checking the first candidate.")
        pace.reveal()
        #expect(pace.visible == "Checking the ")
        pace.receive("Checking the first candidate. Then the next.")
        pace.reveal()
        #expect(pace.visible == "Checking the first ")
    }

    @Test func keepsThePreviousLineUntilTheReplacementCanBeRead() {
        var pace = ThinkingLinePace()
        pace.receive("First option. Still queued.")
        pace.reveal()
        #expect(pace.visible == "First option. ")
        pace.receive("Compa")
        pace.reveal()
        #expect(pace.visible == "First option. ")
        pace.receive("Compare the alternatives.")
        pace.reveal()
        #expect(pace.visible == "Compare the ")
    }

    @Test func aQuietLineSettlesItsLastUnpunctuatedWord() {
        var pace = ThinkingLinePace()
        pace.receive("Reviewing")
        for _ in 0..<3 { pace.reveal() }
        #expect(pace.pending)
        pace.reveal()
        #expect(pace.visible == "Reviewing")
        #expect(!pace.pending)
    }

    @Test func frequentShortUpdatesCannotKeepTheSlotStale() {
        var pace = ThinkingLinePace()
        for line in ["Planning", "Inspecting", "Reviewing", "Verifying"] {
            pace.receive(line)
            pace.reveal()
        }
        #expect(pace.visible == "Verifying")
    }

    @Test func longMarkdownRemainsIntact() {
        var pace = ThinkingLinePace()
        let line = "[A short label](https://example.com/" + String(repeating: "a", count: 600) + ")"
        pace.receive(line)
        #expect(pace.visible == line)
        #expect(!pace.pending)
    }
}
