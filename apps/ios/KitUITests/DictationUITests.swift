import XCTest

/// Dictation in the composer and the comment box, with the app's scripted
/// microphone, on the paired server of an isolated Kit home: a tap sends
/// once ↑ is tapped; in the split style a hold sends when let go and sliding
/// left cancels, and in the hold style a hold opens the menu; refused
/// access offers Settings, silence says so, a comment fills with the words,
/// and a recording keeps going on the session's other screens and waits in
/// its draft when the session is left. Run by script/test_dictation.sh, which
/// names a session whose folder is a git repository with uncommitted changes.
final class DictationUITests: XCTestCase {
    static let heard = "Run the reconnect test 20 times in a row"

    override func setUp() {
        continueAfterFailure = false
    }

    /// Leaves no drafts behind for other suites when running against a live server.
    override class func tearDown() {
        if let session = ProcessInfo.processInfo.environment["KIT_DICTATION_SESSION"], !session.isEmpty {
            // XCTest tears down on the main thread.
            MainActor.assumeIsolated {
                let app = XCUIApplication()
                app.launchEnvironment["KIT_FORGET_DRAFTS"] = "1"
                app.launch()
                app.terminate()
            }
        }
        super.tearDown()
    }

    private func session() -> (title: String, useScenario: Bool) {
        if let title = ProcessInfo.processInfo.environment["KIT_DICTATION_SESSION"], !title.isEmpty {
            return (title, false)
        }
        return ("Changes flow", true)
    }

    @MainActor
    private func open(_ target: (title: String, useScenario: Bool), transcript: String = heard, access: String? = nil,
                      keepingDrafts: Bool = false, control: String = "hold") -> XCUIApplication {
        let app = target.useScenario ? XCUIApplication.withScenario("changes") : XCUIApplication()
        app.composerControl(control)
        // Drafts are kept between launches; each test starts without them unless keepingDrafts is set.
        if keepingDrafts {
            app.launchEnvironment["KIT_KEEP_DRAFTS"] = "1"
        } else {
            app.launchEnvironment["KIT_FORGET_DRAFTS"] = "1"
        }
        app.launchEnvironment["KIT_DICTATION_TRANSCRIPT"] = transcript
        app.launchEnvironment["KIT_DICTATION_DELAY"] = "1.5"
        if let access { app.launchEnvironment["KIT_DICTATION_ACCESS"] = access }
        app.launch()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 15))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", target.title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(target.title)")
        row.tap()
        return app
    }

    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.textFields["composer"].exists ? app.textFields["composer"] : app.textViews["composer"]
    }

    @MainActor
    func testATapSendsWhenSendIsTapped() throws {
        let heard = "Run the reconnect test \(Int(Date().timeIntervalSince1970) % 100_000) times"
        let app = open(session(), transcript: heard)
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        XCTAssertEqual(mic.label, "Dictate")
        XCTAssertFalse(app.buttons["composer-action"].exists, "The mic takes Send's slot in an empty composer")
        attach(app, "Idle")

        mic.tap()
        let strip = app.descendants(matching: .any)["dictation-strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor(mic, label: "Send dictation", timeout: 5))
        XCTAssertTrue(strip.staticTexts["Tap ↑ to send"].exists)
        XCTAssertFalse(composer(app).exists, "The strip takes the field's place")
        sleep(2)
        attach(app, "Tapped")

        mic.tap()
        XCTAssertTrue(app.staticTexts["dictation-transcribing"].waitForExistence(timeout: 5))
        attach(app, "Transcribing")

        let sent = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", heard)).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 15), "Expected the dictated message in the transcript")
        XCTAssertTrue(composer(app).waitForExistence(timeout: 10))
        XCTAssertTrue(isEmpty(composer(app)), "The draft is clear once it's sent")
        attach(app, "Sent")
    }

    @MainActor
    func testSlidingLeftCancelsAHold() throws {
        let app = open(session(), control: "split")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        let start = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 2, thenDragTo: start.withOffset(CGVector(dx: -150, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 2)
        XCTAssertTrue(composer(app).waitForExistence(timeout: 5))
        XCTAssertEqual(mic.label, "Dictate")
        XCTAssertTrue(isEmpty(composer(app)), "Nothing goes in the draft")
        XCTAssertFalse(app.staticTexts["dictation-transcribing"].exists)
    }

    @MainActor
    func testAHoldSendsWhenLetGo() throws {
        let heard = "Check the reconnect path \(Int(Date().timeIntervalSince1970) % 100_000)"
        let app = open(session(), transcript: heard, control: "split")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        mic.press(forDuration: 3)
        XCTAssertTrue(app.staticTexts["dictation-transcribing"].waitForExistence(timeout: 5))
        let sent = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", heard)).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 15), "Expected the dictated message in the transcript")
        attach(app, "Sent")
    }

    /// In the hold style, pressing and holding the mic opens the menu
    /// instead of recording.
    @MainActor
    func testHoldingTheMicOpensTheMenu() throws {
        let app = open(session())
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["composer-more"].exists, "The hold style has one button")
        mic.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Choose File"].exists)
        XCTAssertTrue(app.buttons["Commands"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["dictation-strip"].exists, "A hold doesn't record")
        attach(app, "Hold menu")
    }

    /// In the split style, the chevron opens the menu, and the mic still
    /// takes a tap or a hold.
    @MainActor
    func testTheSplitChevronOpensTheMenu() throws {
        let app = open(session(), control: "split")
        let more = app.buttons["composer-more"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["dictate"].exists)
        attach(app, "Split")
        more.tap()
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Commands"].exists)
        attach(app, "Split menu")
    }

    @MainActor
    func testRefusedAccessOffersSettings() throws {
        let app = open(session(), access: "denied")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        mic.tap()
        let problem = app.descendants(matching: .any)["dictation-problem"]
        XCTAssertTrue(problem.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Kit can’t use the microphone or speech recognition."].exists)
        XCTAssertTrue(app.buttons["Settings"].exists)
        XCTAssertTrue(mic.exists, "The mic stays, so it can be tried again")
        attach(app, "Not allowed")
    }

    @MainActor
    func testSilenceSaysNothingWasHeard() throws {
        let app = open(session(), transcript: " ")
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        mic.tap()
        XCTAssertTrue(waitFor(mic, label: "Send dictation", timeout: 5))
        mic.tap()
        XCTAssertTrue(app.staticTexts["Didn’t catch that."].waitForExistence(timeout: 10))
        XCTAssertTrue(isEmpty(composer(app)))
        attach(app, "Nothing heard")
        app.buttons["Dismiss"].tap()
        XCTAssertTrue(waitForAbsence(app.staticTexts["Didn’t catch that."], timeout: 5))
    }

    @MainActor
    func testACommentCanBeDictated() throws {
        let app = open(session(), transcript: "Does this need a test?")
        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        changes.tap()
        let lines = app.descendants(matching: .any)["diff-lines"].firstMatch
        XCTAssertTrue(lines.waitForExistence(timeout: 15))
        lines.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 14, dy: 50)).tap()
        let field = app.descendants(matching: .any)["diff-comment-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let mic = app.buttons["dictate-field"]
        XCTAssertTrue(mic.exists)
        attach(app, "Comment")

        mic.tap()
        let done = app.buttons["dictation-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["diff-comment-save"].isEnabled, "Comment waits for the words")
        sleep(2)
        attach(app, "Comment listening")
        done.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "Does this need a test?")
        XCTAssertTrue(app.buttons["diff-comment-save"].isEnabled)
        attach(app, "Comment filled")
        app.buttons["diff-comment-cancel"].tap()
    }

    /// A tapped recording keeps going on the session's scratchpad, where a
    /// pill shows it: tapping the pill goes back to the composer, and ✓ puts
    /// the words in the draft.
    @MainActor
    func testARecordingKeepsGoingOverTheSession() throws {
        let heard = "Look at the scratchpad \(Int(Date().timeIntervalSince1970) % 100_000)"
        let app = open(session(), transcript: heard)
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        mic.tap()
        XCTAssertTrue(waitFor(mic, label: "Send dictation", timeout: 5))

        openScratchpad(app)
        let pill = app.buttons["recording-pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["dictation-timer"].exists == false, "The composer's strip isn't on the scratchpad")
        attach(app, "Pill on the scratchpad")

        pill.tap()
        XCTAssertTrue(app.descendants(matching: .any)["dictation-strip"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor(mic, label: "Send dictation", timeout: 5), "Still recording, as a tapped one")
        XCTAssertTrue(waitForAbsence(pill, timeout: 5))
        attach(app, "Back at the composer")

        // Changes has the session's composer, so it shows the recording there.
        let menu = app.buttons["session-menu"]
        menu.tap()
        let changes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Changes")).firstMatch
        XCTAssertTrue(changes.waitForExistence(timeout: 5))
        changes.tap()
        XCTAssertTrue(app.descendants(matching: .any)["changes-summary"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["dictation-strip"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor(app.buttons["dictate"], label: "Send dictation", timeout: 5))
        XCTAssertFalse(pill.exists, "The composer on Changes shows the recording")
        attach(app, "Recording on Changes")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(waitFor(mic, label: "Send dictation", timeout: 5))

        openScratchpad(app)
        let draft = app.buttons["recording-pill-draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        draft.tap()
        XCTAssertTrue(waitForAbsence(pill, timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(composer(app).waitForExistence(timeout: 10))
        XCTAssertEqual(composer(app).value as? String, heard)
        attach(app, "Words in the draft")
    }

    /// Going back to the list ends a recording, and its words wait in the
    /// session's draft.
    @MainActor
    func testLeavingTheSessionKeepsTheWordsInItsDraft() throws {
        let target = session()
        let heard = "Keep these words \(Int(Date().timeIntervalSince1970) % 100_000)"
        let app = open(target, transcript: heard)
        let mic = app.buttons["dictate"]
        XCTAssertTrue(mic.waitForExistence(timeout: 15))
        mic.tap()
        XCTAssertTrue(waitFor(mic, label: "Send dictation", timeout: 5))

        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 5))
        sleep(3)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", target.title)).firstMatch.tap()
        XCTAssertTrue(composer(app).waitForExistence(timeout: 10))
        XCTAssertEqual(composer(app).value as? String, heard)
        attach(app, "Words waited in the draft")
    }

    /// A typed draft is there when the session opens again, even after the
    /// app is closed.
    @MainActor
    func testATypedDraftIsKept() throws {
        let target = session()
        let typed = "Half a thought \(Int(Date().timeIntervalSince1970) % 100_000)"
        var app = open(target)
        let field = composer(app)
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText(typed)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 5))
        app.terminate()

        app = open(target, keepingDrafts: true)
        XCTAssertTrue(composer(app).waitForExistence(timeout: 15))
        XCTAssertEqual(composer(app).value as? String, typed)
        attach(app, "Draft kept")
    }

    @MainActor
    private func openScratchpad(_ app: XCUIApplication) {
        let menu = app.buttons["session-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        let item = app.buttons["scratchpad"].exists ? app.buttons["scratchpad"] : app.buttons["Scratchpad"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
        XCTAssertTrue(app.textViews["scratchpad-editor"].waitForExistence(timeout: 10))
    }

    /// An empty field reads as its placeholder.
    private func isEmpty(_ field: XCUIElement) -> Bool {
        let value = field.value as? String ?? ""
        return value.isEmpty || value == "Ask Kit…"
    }

    private func waitFor(_ element: XCUIElement, label: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func waitForAbsence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
