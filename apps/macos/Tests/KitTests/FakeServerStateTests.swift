import Foundation
import Synchronization
import Testing

/// A fake server's waiting replies run once, when a change makes them
/// ready, and not after their request stops.
struct FakeServerStateTests {
    private final class Replies: Sendable {
        let made = Mutex<[String]>([])
        func record(_ reply: String) { made.withLock { $0.append(reply) } }
        var all: [String] { made.withLock { $0 } }
    }

    @Test func aReplyWaitsForItsConditionAndRunsOnce() {
        let state = FakeServerState(0)
        let replies = Replies()
        let owner = NSObject()
        state.when({ $0 >= 2 }, for: owner) { replies.record("ready") }
        state.withLock { $0 = 1 }
        #expect(replies.all == [])
        state.withLock { $0 = 2 }
        #expect(replies.all == ["ready"])
        state.withLock { $0 = 3 }
        #expect(replies.all == ["ready"])
    }

    @Test func aReplyAlreadyReadyRunsAtOnce() {
        let state = FakeServerState(2)
        let replies = Replies()
        state.when({ $0 >= 2 }, for: NSObject()) { replies.record("ready") }
        #expect(replies.all == ["ready"])
    }

    @Test func aStoppedRequestsRepliesNeverRun() {
        let state = FakeServerState(0)
        let replies = Replies()
        let stopped = NSObject(), going = NSObject()
        state.when({ $0 >= 1 }, for: stopped) { replies.record("stopped") }
        state.when({ $0 >= 1 }, for: going) { replies.record("going") }
        state.cancel(stopped)
        state.withLock { $0 = 1 }
        #expect(replies.all == ["going"])
    }

    @Test func aReplyCanChangeTheStateAndReadyAnother() {
        let state = FakeServerState(0)
        let replies = Replies()
        let owner = NSObject()
        state.when({ $0 >= 2 }, for: owner) { replies.record("second") }
        state.when({ $0 >= 1 }, for: owner) {
            replies.record("first")
            state.withLock { $0 = 2 }
        }
        state.withLock { $0 = 1 }
        #expect(replies.all == ["first", "second"])
    }

    @Test func aReplyRegisteredWhileTheStateChangesRunsExactlyOnce() {
        for _ in 0..<500 {
            let state = FakeServerState(0)
            let replies = Replies()
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    state.when({ $0 >= 1 }, for: replies) { replies.record("ready") }
                } else {
                    state.withLock { $0 = 1 }
                }
            }
            #expect(replies.all == ["ready"])
        }
    }
}

/// A fake response starts no reply once its loading stops, including when
/// the client stops it from inside a reply, and says so.
struct FakeURLProtocolTests {
    private final class Replies: Sendable {
        let made = Mutex<[String]>([])
        func record(_ reply: String) { made.withLock { $0.append(reply) } }
        var all: [String] { made.withLock { $0 } }
    }

    private func makeResponse() -> FakeURLProtocol {
        FakeURLProtocol(request: URLRequest(url: URL(string: "http://127.0.0.1:1/")!), cachedResponse: nil, client: nil)
    }

    @Test func aStoppedResponseDeliversNothing() {
        let response = makeResponse()
        let replies = Replies()
        #expect(response.deliver { replies.record("before") })
        response.stopLoading()
        #expect(!response.deliver { replies.record("after") })
        #expect(replies.all == ["before"])
    }

    @Test func aReplyCanStopItsResponse() {
        let response = makeResponse()
        let replies = Replies()
        response.deliver {
            response.stopLoading()
            replies.record("stopping")
        }
        response.deliver { replies.record("after") }
        #expect(replies.all == ["stopping"])
    }

    @Test func noReplyStartsOnceStoppingReturns() {
        for _ in 0..<500 {
            let response = makeResponse()
            let replies = Replies()
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    response.deliver { replies.record("racing") }
                } else {
                    response.stopLoading()
                }
            }
            #expect(!response.deliver { replies.record("after") })
            #expect(replies.all == [] || replies.all == ["racing"])
        }
    }
}
