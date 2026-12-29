import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentRequestTests {
    @Test
    func twoQuestionsKeepTheirOwnDetailsUntilAnswered() {
        let pane = Pane(projectPath: "/", projectID: UUID())
        let question = MactermProtocol.ProgramRecord(id: "1", state: .blocked, kind: .question, msg: "Which file?")
        let permission = MactermProtocol.ProgramRecord(id: "2", state: .blocked, kind: .permission, title: "Read tests?")
        pane.applyProgramStatus([question, .init(state: .working), permission])
        #expect(pane.inputRequests.map(\.detail) == ["Which file?", "Read tests?"])
        #expect(pane.inputRequests.map(\.label) == ["Question", "Permission"])
        pane.clearAwaitingInput()
        #expect(pane.inputRequests.count == 2)
        pane.applyProgramStatus([permission])
        #expect(pane.inputRequests.map(\.kind) == [.permission])
        pane.markCommandFinished()
        #expect(pane.inputRequests.isEmpty)
    }

    @Test
    func untrustedDisplayTextAndFeedbackStayOnOneLine() {
        let request = AgentRequest(kind: nil, detail: "\u{1B}Hello\u{202e}\n")
        #expect(request.detail == "Hello")
        #expect(AgentFeedback.singleLine("a\r\nb\u{001B}\u{0000}c\u{2028}d") == "a b c d")
    }
}
