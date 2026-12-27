import Foundation
import Testing
@testable import Kit

@MainActor
@Suite struct RemotePtyTransportTests {
    @Test func buildsWebSocketAttachURLFromHTTPAndHTTPS() {
        let httpURL = RemotePtyTransport.attachURL(
            baseURL: URL(string: "http://127.0.0.1:4242")!,
            sessionID: "sess_1",
            terminalID: "term_abc"
        )
        #expect(httpURL?.absoluteString == "ws://127.0.0.1:4242/v1/sessions/sess_1/terminals/term_abc/attach")

        let httpsURL = RemotePtyTransport.attachURL(
            baseURL: URL(string: "https://kit.example.com/api/")!,
            sessionID: "sess_2",
            terminalID: "term_xyz"
        )
        #expect(httpsURL?.absoluteString == "wss://kit.example.com/api/v1/sessions/sess_2/terminals/term_xyz/attach")
    }

    @Test func encodesAndDecodesWireMessages() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let input = RemoteTerminalClientMessage(type: .input, data: Data("ls\r".utf8))
        let roundTrippedInput = try decoder.decode(RemoteTerminalClientMessage.self, from: encoder.encode(input))
        #expect(roundTrippedInput == input)

        let resize = RemoteTerminalClientMessage(type: .resize, columns: 120, lines: 40)
        let roundTrippedResize = try decoder.decode(RemoteTerminalClientMessage.self, from: encoder.encode(resize))
        #expect(roundTrippedResize == resize)
    }

    @Test func handlesSnapshotOutputMetadataAndExit() {
        let transport = RemotePtyTransport(url: URL(string: "ws://127.0.0.1:4242/attach")!)
        var snapshots: [[UInt8]] = []
        var outputs: [[UInt8]] = []
        var titles: [String] = []
        var exitCode: Int32?

        transport.onSnapshot = { bytes, _ in snapshots.append(bytes) }
        transport.onOutput = { bytes in outputs.append(bytes) }
        transport.onMetadata = { meta in if let title = meta.title { titles.append(title) } }
        transport.onExit = { code in exitCode = code }

        let meta = RemoteTerminalMetadata(
            id: "term_1",
            sessionId: "sess_1",
            title: "vim",
            directory: "/tmp",
            columns: 80,
            lines: 24,
            hasForegroundProcess: true,
            running: true,
            exitStatus: nil,
            createdAt: nil
        )
        transport.handle(RemoteTerminalServerMessage(type: .snapshot, data: Data("INIT".utf8), metadata: meta))
        #expect(snapshots == [Array("INIT".utf8)])
        #expect(transport.hasForegroundProcess)
        #expect(titles == ["vim"])

        transport.handle(RemoteTerminalServerMessage(type: .output, data: Data("LIVE".utf8)))
        #expect(outputs == [Array("LIVE".utf8)])

        let exitMeta = RemoteTerminalMetadata(
            id: "term_1",
            sessionId: "sess_1",
            title: "vim",
            directory: "/tmp",
            columns: 80,
            lines: 24,
            hasForegroundProcess: false,
            running: false,
            exitStatus: 42,
            createdAt: nil
        )
        transport.handle(RemoteTerminalServerMessage(type: .exit, metadata: exitMeta))
        #expect(!transport.isRunning)
        #expect(!transport.hasForegroundProcess)
        #expect(exitCode == 42)
    }
}
