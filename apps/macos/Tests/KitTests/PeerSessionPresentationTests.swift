import AppKit
import KitPresentation
import KitTranscript
import SwiftUI
import Testing
@testable import Kit

struct PeerSessionPresentationTests {
    private let id = "session_0123456789abcdef0123456789abcdef"
    private func tool(_ action: String, _ output: String, failed: Bool = false, status: String? = nil) -> ToolActivity {
        .init(id: "peer", name: "peer_session", summary: "peer_session", output: output,
              arguments: """
              {"action":"\(action)","sessionId":"\(id)","message":"What is the **API contract**?"}
              """, failed: failed, status: status)
    }
    @Test func discoveryShowsNamesDirectoriesAndAvailability() {
        let value = PeerSessionPresentation(tool("discover", """
        {"action":"discover","sessions":[{"id":"\(id)","name":"API design","cwd":"/tmp/api","availability":"available"}]}
        """))
        #expect(value.title == "Find sessions")
        #expect(value.status == "1 session")
        #expect(value.sessions.map(\.title) == ["API design"])
        #expect(value.sessions.map(\.cwd) == ["/tmp/api"])
        #expect(value.sessions.map(\.availability) == ["available"])
        #expect(PeerSessionPresentation(tool("discover", #"{"action":"discover"}"#)).status == "No peer sessions available")
    }
    @Test func sendPresentsTheDeliveredMessageAndItsRecipient() {
        for (delivery, status) in [("started", "Delivered"), ("pending", "Delivered · busy")] {
            let sent = tool("send", """
            {"action":"send","message":{"id":"peermsg_1","recipientSessionId":"\(id)","delivery":"\(delivery)"}}
            """)
            let value = PeerSessionPresentation(sent)
            #expect(!value.isQuery)
            #expect(value.title == "Message session")
            #expect(value.recipientID == id)
            #expect(value.question == "What is the **API contract**?")
            #expect(value.reply == nil)
            #expect(value.error == nil)
            #expect(value.status == status)
            let row = ToolPresentation(sent)
            #expect(row.title == "Message session")
            // The client titles the recipient the chip links to.
            #expect(row.chip == nil)
            #expect(row.link == .session(id))
            #expect(row.facts == [ToolFact(text: status, monospaced: false)])
        }
        let unknown = tool("send", """
        {"action":"send","message":{"id":"peermsg_1","recipientSessionId":"\(id)","delivery":"failed"}}
        """)
        #expect(PeerSessionPresentation(unknown).status == "Peer result unavailable")
        #expect(ToolPresentation(unknown).facts == [ToolFact(text: "Peer result unavailable", monospaced: false)])
        let refused = tool("send", #"{"action":"send","error":"peer session is archived"}"#, failed: true)
        #expect(PeerSessionPresentation(refused).error == "peer session is archived")
        #expect(PeerSessionPresentation(refused).status == "Failed")
        #expect(ToolPresentation(refused).title == "Message session")
        #expect(ToolPresentation(refused).link == .session(id))
        #expect(ToolPresentation(refused).facts == [])
        let unnamed = ToolActivity(id: "peer", name: "peer_session", summary: "peer_session",
                                   output: #"{"action":"send","error":"invalid peer message: sessionId is required"}"#,
                                   arguments: #"{"action":"send","sessionId":"nobody","message":"Hi"}"#, failed: true)
        #expect(ToolPresentation(unnamed).chip == "nobody")
        #expect(ToolPresentation(unnamed).link == nil)
    }
    @Test func earlierServersQuestionsKeepTheirPresentation() {
        let asked = tool("send", """
        {"action":"send","request":{"recipientSessionId":"\(id)","state":"completed","result":"Use the v2 endpoint."}}
        """)
        #expect(PeerSessionPresentation(asked).isQuery)
        #expect(PeerSessionPresentation(asked).title == "Ask session")
        #expect(ToolPresentation(asked).title == "Ask session")
        #expect(ToolPresentation(asked).chip == "What is the **API contract**?")
        #expect(ToolPresentation(asked).facts == [])
        #expect(ToolPresentation(tool("wait", "")).title == "Wait for peer query")
        #expect(ToolPresentation(tool("inspect", "")).title == "Inspect peer query")
    }
    @Test func sendInspectAndWaitPresentRecordedRequest() {
        for action in ["send", "inspect", "wait"] {
            let value = PeerSessionPresentation(tool(action, """
            {"action":"\(action)","request":{"recipientSessionId":"\(id)","state":"completed","result":"Use the v2 endpoint."}}
            """))
            #expect(value.recipientID == id)
            #expect(value.status == "Completed")
            #expect(value.reply == "Use the v2 endpoint.")
            #expect(value.question == (action == "send" ? "What is the **API contract**?" : nil))
        }
        let waiting = PeerSessionPresentation(tool("wait", """
        {"action":"wait","request":{"recipientSessionId":"\(id)","state":"processing"},"timedOut":true}
        """))
        #expect(waiting.status == "Wait timed out · Processing")
        #expect(waiting.error == nil)
    }
    @Test func errorsPendingAndMalformedResultsRemainReadable() {
        #expect(PeerSessionPresentation(tool("send", #"{"error":"Recipient unavailable"}"#, failed: true)).error == "Recipient unavailable")
        #expect(PeerSessionPresentation(tool("send", "", status: "Running…")).status == "Message session…")
        #expect(PeerSessionPresentation(tool("inspect", "{broken")).status == "Peer result unavailable")
        #expect(PeerSessionPresentation(tool("inspect", "{broken", failed: true)).error == "Peer request failed.")
        #expect(!PeerSessionPresentation.validSessionID("session_partial"))
        for (state, label) in [("queued", "Queued"), ("failed", "Failed"), ("aborted", "Aborted"), ("interrupted", "Interrupted"), ("recipient_archived", "Recipient archived"), ("recipient_unavailable", "Recipient unavailable")] {
            #expect(PeerSessionPresentation.stateLabel(state) == label)
        }
    }
    @MainActor @Test func rendersPeerDetailsInBothThemes() async throws {
        for dark in [false, true] {
            let theme = ThemeConfiguration.decode("").theme(dark: dark)
            let discover = ToolActivity(id: "discovery", name: "peer_session", summary: "", output: """
            {"action":"discover","sessions":[{"id":"\(id)","name":"API design","cwd":"/tmp/api","availability":"available"}]}
            """, arguments: #"{"action":"discover"}"#, failed: false)
            let response = tool("send", """
            {"action":"send","request":{"recipientSessionId":"\(id)","state":"completed","result":"Use the **v2 endpoint** with an ordered event cursor."}}
            """)
            let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 16) {
                ToolCallDetail(tool: discover, workspace: WorkspaceState())
                ToolCallDetail(tool: response, workspace: WorkspaceState())
            }.padding(20).frame(width: 700, height: 430, alignment: .topLeading).environment(\.mica, theme)
                .environment(\.transcriptSessionLink, TranscriptSessionLink(serverID: "test", open: { _ in }))
                .environment(\.colorScheme, dark ? .dark : .light).foregroundStyle(theme.text).background(theme.surface))
            // Keep the snapshot viewport fixed while SwiftUI resolves child sizes.
            host.sizingOptions = []
            let window = NSWindow(testContentRect: NSRect(x: 0, y: 0, width: 700, height: 430))
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            try #require(host.bounds.size == NSSize(width: 700, height: 430))
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            // Sample the outer padding in viewport coordinates on either backing scale.
            let actual = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 70, y: bitmap.pixelsHigh / 43)?.usingColorSpace(.deviceRGB))
            let expected = try #require(NSColor(theme.surface).usingColorSpace(.deviceRGB))
            #expect(abs(actual.redComponent - expected.redComponent) < 0.02)
            #expect(abs(actual.greenComponent - expected.greenComponent) < 0.02)
            #expect(abs(actual.blueComponent - expected.blueComponent) < 0.02)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/kit-peer-\(dark ? "dark" : "light").png"))
        }
    }
}
