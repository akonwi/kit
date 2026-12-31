import Foundation
import KitClient
import KitConversationUI
import Testing
@testable import Kit

struct SessionPreviewTests {
    @Test func aPendingConfirmationAsksForApproval() {
        var session = SessionTesting.session("a")
        session.pendingInteractions = [SessionTesting.interaction(.value0, title: "git push origin main")]
        #expect(SessionPreview.from(session) == .asking(.approve, title: "git push origin main"))
        #expect(SessionPreview.from(session)?.text(stale: false) == "Approve: git push origin main")
        #expect(SessionPreview.from(session)?.text(stale: true) == "Was asking: git push origin main")
    }

    @Test func otherQuestionsAreQuestions() {
        var session = SessionTesting.session("a")
        session.pendingInteractions = [SessionTesting.interaction(.value2, title: "Keep the old\nCSV export?")]
        #expect(SessionPreview.from(session)?.text(stale: false) == "Question: Keep the old CSV export?")
    }

    @Test func aRunningToolIsTheCurrentStep() {
        var session = SessionTesting.session("a")
        session.activeRunID = "run_1"
        session.messages = [
            TranscriptMessage(id: "u", role: "user", text: "Look", tools: []),
            TranscriptMessage(id: "t", role: "tools", text: "", tools: [
                ToolActivity(id: "1", name: "read", summary: "", output: "x", arguments: #"{"path":"Sources/A.swift"}"#, failed: false, status: "Done"),
                ToolActivity(id: "2", name: "read", summary: "", output: "", arguments: #"{"path":"Client/SessionReplica.swift"}"#, failed: false, status: "Running…"),
            ]),
        ]
        #expect(SessionPreview.from(session) == .working("Reading SessionReplica.swift"))
        #expect(SessionPreview.from(session)?.text(stale: true) == "Was reading SessionReplica.swift")
    }

    @Test func aRunningCommandShowsTheCommand() {
        let tool = ToolActivity(id: "1", name: "bash", summary: "", output: "", arguments: #"{"command":"go test ./..."}"#, failed: false, status: "Running…")
        #expect(SessionPreview.working(tool) == "Running go test ./...")
    }

    @Test func aRunWithoutAToolShowsItsActivity() {
        var session = SessionTesting.session("a")
        session.activeRunID = "run_1"
        session.activity = "Thinking…"
        #expect(SessionPreview.from(session) == .working("Thinking…"))
    }

    @Test func aFinishedSessionShowsTheStartOfItsLastReply() {
        var session = SessionTesting.session("a")
        session.messages = [
            TranscriptMessage(id: "1", role: "assistant", text: "Older", tools: []),
            TranscriptMessage(id: "2", role: "assistant", text: "```swift\nlet a = 1\n```\n\n**Done.** The client\nresumes.", tools: []),
        ]
        #expect(SessionPreview.from(session) == .replied("Done. The client resumes."))
    }

    @Test func anEmptySessionHasNoPreview() {
        #expect(SessionPreview.from(SessionTesting.session("a")) == nil)
    }
}

struct SessionFormatTests {
    let calendar = Calendar(identifier: .gregorian)

    @Test func agesAreShort() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(SessionFormat.age(now.addingTimeInterval(-20), now: now, calendar: calendar) == "now")
        #expect(SessionFormat.age(now.addingTimeInterval(-240), now: now, calendar: calendar) == "4m")
        let morning = calendar.startOfDay(for: now).addingTimeInterval(3600)
        #expect(SessionFormat.age(morning, now: morning.addingTimeInterval(7200), calendar: calendar) == "2h")
        #expect(SessionFormat.age(morning.addingTimeInterval(-86400), now: morning.addingTimeInterval(7200), calendar: calendar) == "Yesterday")
    }

    @Test func homeDirectoriesAreAbbreviated() {
        #expect(SessionFormat.directory("/Users/akonwi/Developer/agent/kit") == "~/Developer/agent/kit")
        #expect(SessionFormat.directory("/home/kit") == "~")
        #expect(SessionFormat.directory("/root/src") == "~/src")
        #expect(SessionFormat.directory("/srv/kit") == "/srv/kit")
    }
}

@MainActor
struct SessionsStoreTests {
    let studio = SavedServer(name: "studio", kind: .url, address: "https://studio.example.ts.net")
    let vps = SavedServer(name: "vps", kind: .url, address: "https://vps.example.ts.net")

    @Test func sessionsFromEveryServerAreMergedLatestFirst() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100), SessionTesting.session("c", at: 300)])
        network.set(vps, sessions: [SessionTesting.session("b", at: 200)])
        let store = SessionTesting.store(network)
        await store.refresh([studio, vps])
        #expect(store.rows.map(\.id) == [
            SessionIdentity(server: "studio", session: "c"),
            SessionIdentity(server: "vps", session: "b"),
            SessionIdentity(server: "studio", session: "a"),
        ])
    }

    /// Sessions that need you come first, the one waiting longest first, then
    /// working ones, then the rest, latest first, merged across servers.
    @Test func sessionsAreMergedInAttentionOrder() async {
        let network = FakeSessionsNetwork()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        network.set(studio, sessions: [SessionTesting.session("idle-new", at: 900), SessionTesting.session("asked-later", at: 500),
                                       SessionTesting.session("working-old", at: 100)],
                    activity: ["asked-later": .awaitingResponse, "working-old": .running],
                    waitingSince: ["asked-later": base.addingTimeInterval(400)])
        network.set(vps, sessions: [SessionTesting.session("asked-first", at: 50), SessionTesting.session("working-new", at: 600),
                                    SessionTesting.session("idle-old", at: 10)],
                    activity: ["asked-first": .awaitingResponse, "working-new": .running],
                    waitingSince: ["asked-first": base.addingTimeInterval(40)])
        let store = SessionTesting.store(network)
        await store.refresh([studio, vps])
        #expect(store.rows.map(\.session.id) == ["asked-first", "asked-later", "working-new", "working-old", "idle-new", "idle-old"])
        #expect(network.activityRequests.isEmpty)
    }

    /// A server that predates the attention order is asked for its activity
    /// besides, and its sessions are ordered here, a waiting one by its last
    /// change.
    @Test func anOlderServersSessionsAreOrderedHere() async {
        let network = FakeSessionsNetwork()
        network.set(vps, sessions: [SessionTesting.session("idle", at: 900), SessionTesting.session("asked", at: 100),
                                    SessionTesting.session("working", at: 200)],
                    activity: ["asked": .awaitingResponse, "working": .running], legacy: true)
        let store = SessionTesting.store(network)
        await store.refresh([vps])
        #expect(store.rows.map(\.session.id) == ["asked", "working", "idle"])
        #expect(network.activityRequests == ["vps"])
    }

    @Test func staleMarksReplaceLiveActivityAndUnseenChangesOnlyEmphasizeIdleTitles() async {
        let network = FakeSessionsNetwork()
        network.set(vps, sessions: [SessionTesting.session("idle", at: 100)])
        let store = SessionTesting.store(network)
        await store.refresh([vps])
        #expect(store.rows.map(\.mark) == [.idle])
        #expect(store.rows.map(\.stands) == [false])
        network.set(vps, sessions: [SessionTesting.session("idle", at: 200), SessionTesting.session("ask"),
                                    SessionTesting.session("run")], activity: ["ask": .awaitingResponse, "run": .running])
        await store.refresh([vps])
        #expect(store.rows.map(\.session.id) == ["ask", "idle", "run"])
        #expect(store.rows.map(\.mark) == [.waiting, .idle, .working])
        #expect(store.rows.map(\.stands) == [true, true, true])
        #expect(store.rows.map(\.statusDescription) == ["Needs you", "Unseen changes", "Working"])
        network.set(studio, sessions: [SessionTesting.session("live")], activity: ["live": .running])
        network.fail(vps, with: URLError(.cannotConnectToHost))
        await store.refresh([vps, studio])
        #expect(store.rows.map(\.mark) == [.working, .stale, .stale, .stale])
        #expect(store.rows.first { $0.session.id == "idle" }?.statusDescription == "Offline, Unseen changes")
    }

    /// An unreachable server's statuses are only as last seen, so its
    /// sessions are ordered as idle among the others.
    @Test func staleSessionsAreOrderedAsIdle() async {
        let network = FakeSessionsNetwork()
        network.set(vps, sessions: [SessionTesting.session("was-asking", at: 100)], activity: ["was-asking": .awaitingResponse],
                    waitingSince: ["was-asking": Date(timeIntervalSince1970: 1_800_000_050)])
        network.set(studio, sessions: [SessionTesting.session("recent", at: 300)])
        let store = SessionTesting.store(network)
        await store.refresh([studio, vps])
        #expect(store.rows.map(\.session.id) == ["was-asking", "recent"])
        network.fail(vps, with: URLError(.cannotConnectToHost))
        await store.refresh([studio, vps])
        #expect(store.rows.map(\.session.id) == ["recent", "was-asking"])
    }

    @Test func sessionsListedTheFirstTimeCountAsSeen() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [false])
        #expect(network.snapshots.isEmpty)

        network.set(studio, sessions: [SessionTesting.session("a", at: 150), SessionTesting.session("new", at: 160)])
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [true, true])
        #expect(Set(network.snapshots) == ["a", "new"])
    }

    @Test func openingASessionMarksItSeen() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        network.set(studio, sessions: [SessionTesting.session("a", at: 150)])
        await store.refresh([studio])
        let id = SessionIdentity(server: "studio", session: "a")
        #expect(store.rows.first?.unseen == true)
        store.markSeen(id)
        #expect(store.rows.first?.unseen == false)
        #expect(store.rows.first?.preview == nil)
    }

    /// A turn moves a session's last activity when it starts, not when its
    /// reply lands, so a session listed working and then idle is marked
    /// finished, as a Mac tab is, and its reply is previewed.
    @Test func aTurnThatEndsOffScreenMarksTheSessionFinished() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)], activity: ["a": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [false])

        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [true])
        #expect(store.rows.map(\.stands) == [true])
        #expect(network.snapshots == ["a", "a"])

        store.markSeen(SessionIdentity(server: "studio", session: "a"))
        #expect(store.rows.map(\.unseen) == [false])
    }

    /// A turn that ends while its session is on screen was seen.
    @Test func aTurnThatEndsOnScreenIsSeen() async {
        let network = FakeSessionsNetwork()
        let id = SessionIdentity(server: "studio", session: "a")
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)], activity: ["a": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        store.onScreen = id
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [false])

        store.markSeen(id, changed: Date(timeIntervalSince1970: 1_800_000_100), working: false)
        store.onScreen = nil
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [false])
    }

    /// A session left while it works, as when a message was sent from this
    /// iPhone, is marked finished once it's listed idle, even if the list
    /// never saw it working.
    @Test func aSessionLeftWorkingIsMarkedFinishedWhenItsTurnEnds() async {
        let network = FakeSessionsNetwork()
        let id = SessionIdentity(server: "studio", session: "a")
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        store.onScreen = id
        store.markSeen(id, changed: Date(timeIntervalSince1970: 1_800_000_150), working: true)
        store.onScreen = nil

        network.set(studio, sessions: [SessionTesting.session("a", at: 150)])
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [true])
    }

    /// A screen that hasn't yet seen the turn the list saw start can't say
    /// the session is idle.
    @Test func aScreenBehindTheListLeavesItWorking() async {
        let network = FakeSessionsNetwork()
        let id = SessionIdentity(server: "studio", session: "a")
        network.set(studio, sessions: [SessionTesting.session("a", at: 150)], activity: ["a": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        store.markSeen(id, changed: Date(timeIntervalSince1970: 1_800_000_100), working: false)

        network.set(studio, sessions: [SessionTesting.session("a", at: 150)])
        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [true])
    }

    /// A screen that hasn't yet seen the turn end that the list saw can't
    /// say the session is working.
    @Test func aScreenBehindTheListLeavesItIdle() async {
        let network = FakeSessionsNetwork()
        let id = SessionIdentity(server: "studio", session: "a")
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)], activity: ["a": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        store.onScreen = id
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        await store.refresh([studio])
        store.markSeen(id, changed: Date(timeIntervalSince1970: 1_800_000_100), working: true)
        store.onScreen = nil

        await store.refresh([studio])
        #expect(store.rows.map(\.unseen) == [false])
    }

    /// A listing that answers after a newer one doesn't replace it.
    @Test func anOlderListingThatAnswersLateIsDropped() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)], activity: ["a": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])

        network.hold(studio)
        let older = Task { await store.refresh([studio]) }
        await network.waitForHeld()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)], activity: ["a": .awaitingResponse])
        await store.refresh([studio])
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        network.release(studio)
        await older.value
        #expect(store.rows.map(\.status) == [.awaitingResponse])
        #expect(store.rows.map(\.unseen) == [false])
    }

    /// Which sessions finished is kept, so it survives the app being closed.
    @Test func finishedSessionsAreRemembered() async {
        let network = FakeSessionsNetwork()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)], activity: ["a": .awaitingResponse])
        await SessionsStore(network: network, seen: SeenSessions(defaults: defaults), drafts: SessionDrafts(defaults: defaults)).refresh([studio])

        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        let reopened = SessionsStore(network: network, seen: SeenSessions(defaults: defaults), drafts: SessionDrafts(defaults: defaults))
        await reopened.refresh([studio])
        #expect(reopened.rows.map(\.unseen) == [true])
        let again = SessionsStore(network: network, seen: SeenSessions(defaults: defaults), drafts: SessionDrafts(defaults: defaults))
        await again.refresh([studio])
        #expect(again.rows.map(\.unseen) == [true])
        #expect(again.rows.map(\.statusDescription) == ["Finished"])
    }

    /// A finished reply probably wants a look, so it comes after sessions
    /// waiting on you and before working ones.
    @Test func finishedRepliesComeBeforeWorkingSessions() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("idle", at: 900), SessionTesting.session("asked", at: 100),
                                       SessionTesting.session("working", at: 300), SessionTesting.session("done", at: 200)],
                    activity: ["asked": .awaitingResponse, "working": .running, "done": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        #expect(store.rows.map(\.session.id) == ["asked", "working", "done", "idle"])

        network.set(studio, sessions: [SessionTesting.session("idle", at: 900), SessionTesting.session("asked", at: 100),
                                       SessionTesting.session("working", at: 300), SessionTesting.session("done", at: 200)],
                    activity: ["asked": .awaitingResponse, "working": .running])
        await store.refresh([studio])
        #expect(store.rows.map(\.session.id) == ["asked", "done", "working", "idle"])

        // Shown, it's idle like the rest.
        store.markSeen(SessionIdentity(server: "studio", session: "done"))
        #expect(store.rows.map(\.session.id) == ["asked", "working", "idle", "done"])
    }

    /// Finished replies are ordered by when they were noticed finishing, the
    /// oldest first, as sessions waiting on you are, not by when their turns
    /// started.
    @Test func theOldestFinishedReplyComesFirst() async {
        let network = FakeSessionsNetwork()
        let clock = Clock()
        let store = SessionsStore(network: network, seen: SeenSessions(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                  drafts: SessionDrafts(defaults: UserDefaults(suiteName: UUID().uuidString)!), now: { clock.now })
        let sessions = [SessionTesting.session("started-first", at: 100), SessionTesting.session("started-later", at: 200)]
        network.set(studio, sessions: sessions, activity: ["started-first": .running, "started-later": .running])
        await store.refresh([studio])

        clock.now = Date(timeIntervalSince1970: 1_800_001_000)
        network.set(studio, sessions: sessions, activity: ["started-first": .running])
        await store.refresh([studio])
        clock.now = Date(timeIntervalSince1970: 1_800_002_000)
        network.set(studio, sessions: sessions)
        await store.refresh([studio])
        #expect(store.rows.map(\.session.id) == ["started-later", "started-first"])
        #expect(store.rows.map(\.unseen) == [true, true])
    }

    /// A finished reply comes before other changes you haven't seen, such as
    /// a session started elsewhere, whatever the server's time says.
    @Test func finishedRepliesComeBeforeOtherChanges() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("done", at: 100)], activity: ["done": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        network.set(studio, sessions: [SessionTesting.session("done", at: 100), SessionTesting.session("elsewhere", at: 900_000)])
        await store.refresh([studio])
        #expect(store.rows.map(\.session.id) == ["done", "elsewhere"])
        #expect(store.rows.map(\.unseen) == [true, true])
        // A new session's server and folder follow the latest activity.
        #expect(store.recentRows.map(\.session.id) == ["elsewhere", "done"])
    }

    /// Sessions marked finished before their times were kept stay marked.
    @Test func finishedMarksKeptBeforeTheirTimesStayMarked() async {
        let network = FakeSessionsNetwork()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(["studio\u{1F}a"], forKey: "sessions.finished")
        defaults.set(["studio"], forKey: "sessions.listedServers")
        defaults.set(["studio\u{1F}a": 1_800_000_100.0, "studio\u{1F}b": 1_800_000_050.0], forKey: "sessions.seen")
        network.set(studio, sessions: [SessionTesting.session("a", at: 100), SessionTesting.session("b", at: 50)])
        let store = SessionsStore(network: network, seen: SeenSessions(defaults: defaults),
                                  drafts: SessionDrafts(defaults: defaults))
        await store.refresh([studio])
        #expect(store.rows.map(\.session.id) == ["a", "b"])
        #expect(store.rows.map(\.unseen) == [true, false])
        #expect(store.rows.first?.finishedAt == nil)
    }

    /// Older marks beside newer ones, as when the app's were moved into the
    /// group, are both kept.
    @Test func olderFinishedMarksJoinNewerOnes() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(["studio\u{1F}a", "studio\u{1F}b"], forKey: "sessions.finished")
        defaults.set(["studio\u{1F}b": 1_800_000_050.0], forKey: "sessions.finishedAt")
        _ = SeenSessions(defaults: defaults)
        #expect(defaults.dictionary(forKey: "sessions.finishedAt") as? [String: Double]
            == ["studio\u{1F}a": 0, "studio\u{1F}b": 1_800_000_050.0])
        #expect(defaults.object(forKey: "sessions.finished") == nil)
    }

    @Test func sessionsThatNeedYouGetPreviewsAndASection() async {
        let network = FakeSessionsNetwork()
        var waiting = SessionTesting.session("w", at: 100)
        waiting.pendingInteractions = [SessionTesting.interaction(.value0, title: "Push?")]
        network.set(studio, sessions: [SessionTesting.session("idle", at: 50), waiting], activity: ["w": .awaitingResponse])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        #expect(store.filterChoices == [.all])
        #expect(store.sections(.all).others.map(\.id.session) == ["idle"])
        #expect(store.sections(.all).waiting.map(\.session.id) == ["w"])
        #expect(store.sections(.all).waiting.first?.preview == .asking(.approve, title: "Push?"))
        #expect(network.snapshots == ["w"])
    }

    @Test func onlyWaitingRowsStayFlatAndAnEmptyServerRemainsSelectable() async {
        let network = FakeSessionsNetwork()
        let parent = SessionTesting.session("parent", at: 1)
        var child = SessionTesting.session("child", at: 2)
        child.parentSessionID = parent.id
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        network.set(studio, sessions: [parent, child], activity: ["parent": .awaitingResponse, "child": .awaitingResponse],
                    waitingSince: ["child": first, "parent": first.addingTimeInterval(10)])
        network.set(vps, sessions: [])
        let store = SessionTesting.store(network)
        await store.refresh([studio, vps])
        #expect(store.filterChoices == [.all, .server("studio"), .server("vps")])
        #expect(store.sections(.server("vps")).isEmpty)
        let all = store.sections(.all)
        #expect(all.waiting.map(\.id.session) == ["child", "parent"])
        #expect(all.others.isEmpty)
    }

    @Test func familiesRankByTheirFirstMemberAndRegroupAfterAnAnswer() async {
        let network = FakeSessionsNetwork()
        let parent = SessionTesting.session("parent", at: 1)
        var child = SessionTesting.session("child", at: 2)
        child.parentSessionID = parent.id
        var grandchild = SessionTesting.session("deep", at: 3)
        grandchild.parentSessionID = child.id
        let recent = SessionTesting.session("recent", at: 100)
        let sessions = [parent, recent, child, grandchild]
        network.set(studio, sessions: sessions, activity: ["parent": .awaitingResponse, "deep": .running])
        network.set(vps, sessions: [parent])
        let store = SessionTesting.store(network)
        await store.refresh([studio, vps])
        #expect(store.filterChoices == [.all, .server("studio"), .server("vps")])
        let all = store.sections(.all)
        #expect(all.waiting.map(\.id.server) == ["studio"])
        #expect(all.others.map(\.id.session) == ["child", "deep", "recent", "parent"])
        #expect(all.others.map(\.parentTitle) == [nil, "Session child", nil, nil])
        network.set(studio, sessions: sessions, activity: ["deep": .running])
        await store.refresh([studio, vps])
        let selected = store.sections(.server("studio"))
        #expect(selected.waiting.isEmpty)
        #expect(selected.others.map(\.id.session) == ["parent", "deep", "child", "recent"])
        #expect(selected.others.map(\.parentTitle) == [nil, "Session child", "Session parent", nil])
        #expect(store.sections(.server("vps")).others.map(\.id.session) == ["parent"])
    }

    @Test func unseenChildMovesItsFamilyAheadOfLiveWorkAndCyclesStayFinite() async {
        let network = FakeSessionsNetwork()
        let parent = SessionTesting.session("parent", at: 1)
        var child = SessionTesting.session("child", at: 2)
        child.parentSessionID = parent.id
        var a = SessionTesting.session("a", at: 4), b = SessionTesting.session("b", at: 3)
        a.parentSessionID = b.id
        b.parentSessionID = a.id
        let sessions = [SessionTesting.session("work", at: 5), parent, a, b]
        network.set(studio, sessions: sessions, activity: ["work": .running])
        let store = SessionTesting.store(network)
        await store.refresh([studio])
        network.set(studio, sessions: sessions + [child], activity: ["work": .running])
        await store.refresh([studio])
        #expect(store.sections(.all).others.map(\.id.session) == ["parent", "child", "work", "b", "a"])
    }

    @Test func anUnreachableServerKeepsItsListAsStale() async {
        let network = FakeSessionsNetwork()
        network.set(vps, sessions: [SessionTesting.session("r", at: 100)], activity: ["r": .running])
        let store = SessionTesting.store(network)
        await store.refresh([vps])
        #expect(store.rows.first?.stale == false)

        network.fail(vps, with: URLError(.cannotConnectToHost))
        await store.refresh([vps])
        #expect(store.rows.map(\.session.id) == ["r"])
        #expect(store.rows.first?.stale == true)
        #expect(store.sections(.all).waiting.isEmpty)
        #expect(store.problems.map(\.server) == ["vps"])
        guard case .unreachable = store.problems.first?.state else {
            Issue.record("Expected unreachable, got \(String(describing: store.problems.first?.state))")
            return
        }
    }

    @Test func retryRestoresTheWaitingRowOnJustTheServerThatRecovered() async throws {
        let scenario = try #require(UITestScenarios.make("session-offline"))
        let store = SessionsStore(network: scenario.network, seen: SeenSessions(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                  drafts: SessionDrafts(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        await store.refresh(scenario.servers)
        let first = try #require(store.sections(.server("ranger")).waiting.first)
        #expect(first.mark == .waiting)
        await store.refresh(scenario.servers)
        #expect(store.problems.map(\.server) == ["ranger"])
        #expect(store.sections(.all).waiting.map(\.server) == ["studio"])
        let stale = try #require(store.sections(.server("ranger")).others.first?.row)
        #expect(stale.mark == .stale)
        #expect(stale.preview?.text(stale: true) == "Was asking: Which theme should ship first?")
        await store.retry("ranger")
        #expect(store.problems.isEmpty)
        #expect(store.sections(.server("ranger")).waiting.first?.mark == .waiting)
    }

    @Test func aRemovedServerLeavesTheList() async {
        let network = FakeSessionsNetwork()
        network.set(studio, sessions: [SessionTesting.session("a", at: 100)])
        network.set(vps, sessions: [SessionTesting.session("b", at: 100)])
        let store = SessionTesting.store(network)
        await store.refresh([studio, vps])
        await store.refresh([studio])
        #expect(store.rows.map(\.server) == ["studio"])
        #expect(store.servers == ["studio"])
    }
}

enum SessionTesting {
    static func session(_ id: String, at seconds: TimeInterval = 0) -> SessionExcerpt {
        let date = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_800_000_000 + seconds))
        return SessionExcerpt(id: id, title: "Session \(id)", sourceTitle: "Kit server", model: "m", thinking: "off",
                              workspace: "kit", cwd: "/Users/me/kit", date: date, lastActivity: date, messages: [])
    }

    static func interaction(_ kind: WireInteractionKind, title: String) -> WireInteractionRequest {
        WireInteractionRequest(id: "i", sessionId: "s", kind: kind, title: title, createdAt: "2026-01-01T00:00:00Z")
    }

    @MainActor static func store(_ network: FakeSessionsNetwork) -> SessionsStore {
        SessionsStore(network: network, seen: SeenSessions(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                      drafts: SessionDrafts(defaults: UserDefaults(suiteName: UUID().uuidString)!))
    }
}

/// A time a test moves on.
final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_500)
}

/// Lists sessions as a server would. By default it's a server that orders
/// them by attention; `legacy` makes it one that predates the order, which
/// lists them unordered and reports their activity separately.
final class FakeSessionsNetwork: SessionsNetwork, @unchecked Sendable {
    private struct Listing {
        var sessions: [SessionExcerpt]
        var activity: [String: SessionTabStatus]
        var waitingSince: [String: Date]
        var legacy: Bool
    }

    private let lock = NSLock()
    private var lists: [String: Result<Listing, any Error>] = [:]
    private var _snapshots: [String] = []
    private var _activityRequests: [String] = []

    var snapshots: [String] { lock.withLock { _snapshots } }
    /// The servers asked for their activity separately, in order.
    var activityRequests: [String] { lock.withLock { _activityRequests } }

    func set(_ server: SavedServer, sessions: [SessionExcerpt], activity: [String: SessionTabStatus] = [:],
             waitingSince: [String: Date] = [:], legacy: Bool = false) {
        lock.withLock { lists[server.name] = .success(Listing(sessions: sessions, activity: activity, waitingSince: waitingSince, legacy: legacy)) }
    }

    func fail(_ server: SavedServer, with error: any Error) {
        lock.withLock { lists[server.name] = .failure(error) }
    }

    private func list(_ server: SavedServer) throws -> Listing {
        try lock.withLock { try lists[server.name]?.get() ?? Listing(sessions: [], activity: [:], waitingSince: [:], legacy: false) }
    }

    private var holding: Set<String> = []
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private var heldWaiter: CheckedContinuation<Void, Never>?

    /// Holds the server's next listing until `release`; it answers with
    /// the sessions set by then.
    func hold(_ server: SavedServer) {
        lock.withLock { _ = holding.insert(server.name) }
    }

    /// Waits until a held listing has been asked for.
    func waitForHeld() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if held.isEmpty { heldWaiter = continuation } else { continuation.resume() }
            }
        }
    }

    func release(_ server: SavedServer) {
        lock.withLock { held.removeValue(forKey: server.name) }?.resume()
    }

    func sessionsByAttention(on server: SavedServer) async throws -> AttentionListing {
        if lock.withLock({ holding.remove(server.name) != nil }) {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    held[server.name] = continuation
                    heldWaiter?.resume()
                    heldWaiter = nil
                }
            }
        }
        let listing = try list(server)
        if listing.legacy { return .unordered(listing.sessions) }
        let listed = listing.sessions.map { session in
            let status = listing.activity[session.id] ?? .idle
            return ListedSession(session: session, status: status,
                                 waitingSince: status == .awaitingResponse ? listing.waitingSince[session.id] : nil)
        }
        return .ordered(listed.sorted {
            AttentionOrder.precedes(
                .init(status: $0.status, waitingSince: $0.waitingSince, updated: SessionFormat.date($0.session.lastActivity ?? $0.session.date), id: $0.session.id),
                .init(status: $1.status, waitingSince: $1.waitingSince, updated: SessionFormat.date($1.session.lastActivity ?? $1.session.date), id: $1.session.id))
        })
    }

    func activity(on server: SavedServer) async throws -> [String: SessionTabStatus] {
        lock.withLock { _activityRequests.append(server.name) }
        return try list(server).activity
    }

    func snapshot(_ id: String, on server: SavedServer) async throws -> SessionExcerpt {
        lock.withLock { _snapshots.append(id) }
        guard let session = try list(server).sessions.first(where: { $0.id == id }) else { throw ClientError.missingSession }
        return session
    }

    func client(for server: SavedServer) -> any SessionService {
        ServerClient(serverID: server.name, connector: .url(server.address, credential: DeviceCredential(home: "test", name: server.name)),
                     tokens: MemoryTokens())
    }

    private var _deletions: [String: any SessionDeletionWatchingClient] = [:]

    /// Answers the server's deletion watch with `client`.
    func watchDeletions(on server: SavedServer, with client: any SessionDeletionWatchingClient) {
        lock.withLock { _deletions[server.name] = client }
    }

    func deletions(on server: SavedServer) -> any SessionDeletionWatchingClient {
        lock.withLock { _deletions[server.name] } ?? client(for: server)
    }
}
