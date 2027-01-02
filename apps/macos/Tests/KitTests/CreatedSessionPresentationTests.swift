import Foundation
import KitPresentation
import KitTranscript
import Testing
@testable import Kit

struct CreatedSessionPresentationTests {
    private let id = "session_0123456789abcdef0123456789abcdef"
    private func tool(output: String, failed: Bool = false, status: String? = nil) -> ToolActivity {
        .init(id: "create", name: "create_session", summary: "create_session", output: output,
              arguments: #"{"name":"Investigate API","cwd":"/tmp/project","prompt":"Inspect the API and report findings."}"#,
              failed: failed, status: status)
    }
    @Test func successUsesAuthoritativeNameAndLinksOnlyCanonicalIdentity() {
        let recorded = tool(output: """
        {"session":{"id":"\(id)","cwd":"/private/tmp/project","name":"API investigation","model":"provider/model","thinkingLevel":"off","runId":"turn_test"}}
        """)
        let value = CreatedSessionPresentation(recorded)
        #expect(ToolPresentation(recorded).title == "Create session")
        #expect(value.summary == "API investigation · /private/tmp/project")
        #expect(value.prompt == "Inspect the API and report findings.")
        #expect(value.result == "Session created · Initial prompt started")
        #expect(value.sessionID == id)
    }
    @Test func failuresAndIncompleteResultsHaveUsefulTextWithoutNavigation() {
        let failed = CreatedSessionPresentation(tool(output: #"{"error":"Directory does not exist"}"#, failed: true))
        #expect(failed.result == "Directory does not exist")
        #expect(failed.summary == "Investigate API · /tmp/project")
        #expect(failed.sessionID == nil)
        let malformed = CreatedSessionPresentation(tool(output: #"{"session":{"id":"session_partial"}}"#))
        #expect(malformed.result == "Creation result unavailable")
        #expect(malformed.sessionID == nil)
        let running = CreatedSessionPresentation(tool(output: "", status: "Running…"))
        #expect(running.result == "Creating session…")
        #expect(running.sessionID == nil)
    }
    @Test func createdSessionWithoutInitialRunRemainsNavigable() {
        let value = CreatedSessionPresentation(tool(output: """
        {"session":{"id":"\(id)","cwd":"/tmp/project"}}
        """))
        #expect(value.result == "Session created")
        #expect(value.sessionID == id)
    }
}
