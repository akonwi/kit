import Foundation
import KitConversationUI
import KitPresentation
import Testing
@testable import Kit

@MainActor
struct InteractionFlowTests {
    @Test func guidedQuestionsAnswerAsInTheTUI() {
        let flow = InteractionFlow.planning()
        #expect(flow.guided)
        // A single choice answers when chosen and moves on.
        #expect(flow.choose(1) == false)
        #expect(flow.step == 1)
        #expect(flow.answers[0].choices == ["File workspace"])
        // A multiple choice toggles; Next answers with what is checked.
        #expect(flow.mode == .multiple)
        #expect(flow.choose(0) == false)
        #expect(flow.choose(1) == false)
        #expect(flow.choose(1) == false)
        #expect(flow.step == 1)
        #expect(flow.next() == false)
        #expect(flow.answers[1].choices == ["Unit tests"])
        flow.answers[2].text = "  Keep keyboard support  "
        #expect(flow.next() == false)
        #expect(flow.answers[2].text == "Keep keyboard support")
        // A yes/no question has nothing for Next to send until answered.
        #expect(flow.mode == .confirm)
        #expect(flow.next() == false)
        #expect(flow.step == 3)
        #expect(flow.confirm(false))
        #expect(flow.answers[3].choices == ["false"])
    }

    @Test func backShowsTheEarlierAnswerHighlighted() {
        let flow = InteractionFlow.planning()
        _ = flow.choose(2)
        #expect(flow.cursor == 0)
        flow.back()
        #expect(flow.step == 0)
        #expect(flow.cursor == 2)
        flow.back()
        #expect(flow.step == 0)
    }

    @Test func onlyOptionalQuestionsSkip() {
        let flow = InteractionFlow.planning()
        #expect(flow.skip() == false)
        #expect(flow.step == 0)
        flow.show(2)
        // An empty answer to an optional question skips it.
        #expect(flow.submitText() == false)
        #expect(flow.answers[2].skipped)
        #expect(flow.answered(2) == false)
        flow.back()
        flow.answers[2].text = "Preserve the draft"
        #expect(flow.submitText() == false)
        #expect(flow.answers[2].skipped == false)
        #expect(flow.answered(2))
        #expect(flow.summary.contains("Anything else to keep in mind?\nPreserve the draft"))
    }

    @Test func emptyMultipleChoiceSkipsOnlyWhenOptional() {
        let flow = InteractionFlow.planning()
        flow.show(1)
        #expect(flow.continueMultiple() == false)
        #expect(flow.step == 1)
    }

    @Test func modelConfirmationLeadsWithYesAndAnswersOnce() {
        let flow = InteractionFlow.approval()
        #expect(flow.guided == false)
        #expect(flow.offersChoice == false)
        #expect(flow.detail.contains("go test"))
        #expect(flow.confirm(false))
        #expect(flow.summary.hasSuffix("Deny"))
    }

    @Test func movingTheHighlightStaysWithinTheOptions() {
        let flow = InteractionFlow.planning()
        flow.move(-1)
        #expect(flow.cursor == 0)
        flow.move(5)
        #expect(flow.cursor == 2)
    }

    @Test func requestsThisClientCantPresentCanStillBeCancelled() throws {
        let request = WireInteractionRequest(id: "interaction_empty", sessionId: "s",
            kind: try #require(WireInteractionKind(rawValue: "select")), title: "Pick one",
            options: [], createdAt: "2026-10-12T00:00:00Z")
        let flow = try InteractionFlow(request: request)
        #expect(flow.mode == .unsupported)
        #expect(flow.title == "Pick one")
        #expect(flow.response(cancelled: false) == nil)
        #expect(flow.response(cancelled: true)?.cancelled == true)
    }

    @Test func anAuthorizationIsAnsweredOnlyByItsRedirect() throws {
        let json = #"{"id":"interaction_authorize","sessionId":"s","turnId":"t","toolCallId":"c","kind":"authorize","title":"Authorize the docs MCP server","url":"https://auth.example.com/authorize?state=s","redirectUri":"http://127.0.0.1:53173/mcp/callback","createdAt":"2026-10-12T00:00:00Z"}"#
        let request = try JSONDecoder().decode(WireInteractionRequest.self, from: Data(json.utf8))
        let flow = try InteractionFlow(request: request)
        #expect(flow.mode == .authorize)
        #expect(flow.authorizationURL == URL(string: "https://auth.example.com/authorize?state=s"))
        #expect(!flow.next())
        #expect(!flow.holdsRedirect)
        #expect(flow.receiveRedirect(URL(string: "http://127.0.0.1:53173/mcp/callback?code=c&state=s")!))
        // Held until it's on its way, and again if it couldn't be sent.
        #expect(flow.holdsRedirect)
        flow.submitting = true
        #expect(!flow.holdsRedirect)
    }

    @Test func anAuthorizationAnswersWithTheRedirectTheBrowserReceives() throws {
        let json = #"{"id":"interaction_authorize","sessionId":"s","turnId":"t","toolCallId":"c","kind":"authorize","title":"Authorize the docs MCP server","url":"https://auth.example.com/authorize?state=s","redirectUri":"http://127.0.0.1:53173/mcp/callback","createdAt":"2026-10-12T00:00:00Z"}"#
        let request = try JSONDecoder().decode(WireInteractionRequest.self, from: Data(json.utf8))
        let flow = try InteractionFlow(request: request)
        #expect(flow.authorizationRedirect?.callback == URL(string: "http://127.0.0.1:53173/mcp/callback"))
        #expect(!flow.receiveRedirect(URL(string: "http://127.0.0.1:53173/mcp/callback?code=c&state=other")!))
        #expect(flow.receiveRedirect(URL(string: "http://127.0.0.1:53173/mcp/callback?code=c&state=s")!))
        #expect(flow.response(cancelled: false)?.value == "http://127.0.0.1:53173/mcp/callback?code=c&state=s")
    }

    @Test(arguments: [
        ("http://auth.example.com/authorize?state=s", "http://127.0.0.1:53173/mcp/callback"),
        ("https://auth.example.com/authorize?state=s", "https://example.com/callback"),
        ("https://auth.example.com/authorize", "http://127.0.0.1:53173/mcp/callback"),
    ])
    func anAuthorizationKitCannotReceiveCanOnlyBeCancelled(page: String, redirect: String) throws {
        let request = WireInteractionRequest(id: "interaction_authorize", sessionId: "s", turnId: "t", toolCallId: "c",
            kind: .value4, title: "Authorize", url: page, redirectUri: redirect, createdAt: "2026-10-12T00:00:00Z")
        let flow = try InteractionFlow(request: request)
        #expect(flow.mode == .unsupported)
        #expect(flow.response(cancelled: true)?.cancelled == true)
    }

    @Test func aFlowBuiltFromItsOwnFieldsOpensOnlyAnHTTPSAuthorization() {
        let question = InteractionFlow.Question(prompt: "Authorize")
        let insecure = InteractionFlow(title: "Authorize", authorizationURL: URL(string: "http://auth.example.com/authorize?state=s"),
                                       redirectURI: "http://127.0.0.1:53173/mcp/callback", questions: [question])
        #expect(insecure.authorizationURL == nil)
        #expect(insecure.authorizationRedirect == nil)

        let elsewhere = InteractionFlow(title: "Authorize", authorizationURL: URL(string: "https://auth.example.com/authorize?state=s"),
                                        redirectURI: "http://example.com/callback", questions: [question])
        #expect(elsewhere.authorizationURL == nil)
        #expect(elsewhere.authorizationRedirect == nil)

        let flow = InteractionFlow(title: "Authorize", authorizationURL: URL(string: "https://auth.example.com/authorize?state=s"),
                                   redirectURI: "http://127.0.0.1:53173/mcp/callback", questions: [question])
        #expect(flow.authorizationRedirect?.callback == URL(string: "http://127.0.0.1:53173/mcp/callback"))
        #expect(flow.receiveRedirect(URL(string: "http://127.0.0.1:53173/mcp/callback?code=c&state=s")!))
        #expect(flow.answers[0].text == "http://127.0.0.1:53173/mcp/callback?code=c&state=s")
        // Built without a Kit request, it has no response to send.
        #expect(flow.response(cancelled: false) == nil)
    }

    @Test func optionListLettersAndOverflowFollowTheTUI() {
        #expect(DockOptionList.marker(0) == "A")
        #expect(DockOptionList.marker(25) == "Z")
        #expect(DockOptionList.marker(26) == "AA")
        #expect(DockOptionList.marker(27) == "AB")
        #expect(DockOptionList.index(forKey: "a", count: 3) == 0)
        #expect(DockOptionList.index(forKey: "C", count: 3) == 2)
        #expect(DockOptionList.index(forKey: "d", count: 3) == nil)
        #expect(DockOptionList.index(forKey: "1", count: 3) == nil)
        // Rows of 30, 50, 40, 30, and 50 points with 2 between: an option is hidden
        // once its middle leaves the viewport.
        let frames: [ClosedRange<CGFloat>] = [0...30, 32...82, 84...124, 126...156, 158...208]
        #expect(DockOptionList.hidden(frames: frames, offset: 0, viewport: 0) == (0, 0))
        #expect(DockOptionList.hidden(frames: frames, offset: 0, viewport: 208) == (0, 0))
        #expect(DockOptionList.hidden(frames: frames, offset: 0, viewport: 100) == (0, 3))
        #expect(DockOptionList.hidden(frames: frames, offset: 60, viewport: 100) == (2, 1))
        #expect(DockOptionList.hidden(frames: frames, offset: 108, viewport: 100) == (3, 0))
    }

    @Test func answeredRequestsStayDockedUntilTheHoldEnds() async throws {
        let hold = InteractionHold(), flow = InteractionFlow.approval()
        var released = 0
        hold.hold(flow, for: .milliseconds(20)) { released += 1 }
        #expect(hold.flow === flow)
        // The main actor is shared with other tests, so wait for the timer.
        try await eventually { hold.flow == nil }
        #expect(hold.flow == nil)
        #expect(released == 1)
    }

    @Test func aNextRequestTakesTheDockWithoutReturningToTheComposer() async throws {
        let hold = InteractionHold()
        var released = 0
        hold.hold(InteractionFlow.approval(), for: .milliseconds(20)) { released += 1 }
        hold.clear()
        try await Task.sleep(for: .milliseconds(80))
        #expect(hold.flow == nil)
        #expect(released == 0)
        // Holding again replaces the earlier hold and its timer.
        let second = InteractionFlow.planning()
        hold.hold(InteractionFlow.approval(), for: .milliseconds(20)) { released += 1 }
        hold.hold(second, for: .seconds(5)) { released += 10 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(hold.flow === second)
        #expect(released == 0)
        hold.release()
        #expect(released == 10)
    }

    // MARK: Kit's wire responses

    /// The response a flow sends, as the JSON the server receives.
    private func payload(_ flow: InteractionFlow, cancelled: Bool = false) throws -> String {
        let response = try #require(flow.response(cancelled: cancelled))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(response), as: UTF8.self)
    }

    private func flow(_ json: String) throws -> InteractionFlow {
        let request = try JSONDecoder().decode(WireInteractionRequest.self, from: Data(json.utf8))
        return try InteractionFlow(request: request)
    }

    @Test func eachKindOfRequestAnswersWithItsWireResponse() throws {
        let base = #""sessionId":"s","createdAt":"2026-10-12T00:00:00Z""#
        let confirm = try flow(#"{"id":"interaction_c","kind":"confirm","title":"Run it?",\#(base)}"#)
        #expect(confirm.confirm(false))
        #expect(try payload(confirm) == #"{"confirmed":false,"requestId":"interaction_c"}"#)

        let plugin = try flow(#"{"id":"interaction_p","kind":"confirm","title":"Deploy?","plugin":{"pluginId":"demo","instance":"host:1"},"defaultValue":true,\#(base)}"#)
        #expect(plugin.confirm(plugin.confirming))
        #expect(try payload(plugin) == #"{"confirmed":true,"requestId":"interaction_p"}"#)

        let input = try flow(#"{"id":"interaction_i","kind":"input","title":"Branch?","initialValue":"main",\#(base)}"#)
        #expect(input.submitText())
        #expect(try payload(input) == #"{"requestId":"interaction_i","value":"main"}"#)

        let select = try flow(#"{"id":"interaction_s","kind":"select","title":"Where?","options":[{"id":"a","label":"Here"},{"id":"b","label":"There"}],\#(base)}"#)
        #expect(select.choose(1))
        #expect(try payload(select) == #"{"requestId":"interaction_s","selectedOptionId":"b"}"#)

        let authorize = try flow(#"{"id":"interaction_a","kind":"authorize","title":"Authorize","url":"https://auth.example.com/authorize?state=s","redirectUri":"http://127.0.0.1:53173/mcp/callback",\#(base)}"#)
        #expect(authorize.receiveRedirect(URL(string: "http://127.0.0.1:53173/mcp/callback?code=c&state=s")!))
        #expect(try payload(authorize) == #"{"requestId":"interaction_a","value":"http://127.0.0.1:53173/mcp/callback?code=c&state=s"}"#)

        for answered in [confirm, plugin, input, select, authorize] {
            #expect(try payload(answered, cancelled: true) == #"{"cancelled":true,"requestId":""# + (answered.requestID ?? "") + #""}"#)
        }
    }

    @Test func guidedQuestionsAnswerByTheirIdentifiers() throws {
        let guided = try flow(#"""
            {"id":"interaction_g","kind":"guided","title":"Plan","sessionId":"s","createdAt":"2026-10-12T00:00:00Z","questions":[
              {"id":"q_text","prompt":"Name?","kind":"text","required":true},
              {"id":"q_bool","prompt":"Isolated?","kind":"boolean","required":true},
              {"id":"q_multi","prompt":"Checks?","kind":"multiselect","required":true,"options":[{"id":"unit","label":"Unit"},{"id":"ui","label":"UI"},{"id":"lint","label":"Lint"}]},
              {"id":"q_select","prompt":"Where?","kind":"select","required":false,"options":[{"id":"a","label":"Here"}]}]}
            """#)
        guided.answers[0].text = "  tidy  "
        #expect(guided.submitText() == false)
        #expect(guided.confirm(true) == false)
        #expect(guided.choose(2) == false)
        #expect(guided.choose(0) == false)
        #expect(guided.continueMultiple() == false)
        #expect(guided.skip())
        #expect(try payload(guided) == #"{"answers":{"q_bool":{"boolean":true},"q_multi":{"optionIds":["unit","lint"]},"q_select":{"skipped":true},"q_text":{"text":"tidy"}},"requestId":"interaction_g"}"#)
        #expect(try payload(guided, cancelled: true) == #"{"cancelled":true,"requestId":"interaction_g"}"#)
    }

    @Test func aRequestThisClientCantPresentSendsOnlyItsCancellation() throws {
        let unsupported = try flow(#"{"id":"interaction_u","kind":"authorize","title":"Authorize","url":"http://auth.example.com/authorize","sessionId":"s","plugin":{"pluginId":"demo","instance":"host:1"},"createdAt":"2026-10-12T00:00:00Z"}"#)
        #expect(unsupported.mode == .unsupported)
        #expect(unsupported.requestID == "interaction_u")
        #expect(unsupported.source == "demo")
        #expect(unsupported.authorizationURL == nil)
        #expect(unsupported.response(cancelled: false) == nil)
        #expect(try payload(unsupported, cancelled: true) == #"{"cancelled":true,"requestId":"interaction_u"}"#)
    }
}
