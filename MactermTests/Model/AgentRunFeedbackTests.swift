import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentRunFeedbackTests {
    @Test
    func a_tool_call_is_not_a_reply_or_a_completion_signal() {
        var turn = AgentHistory.Turn(id: 0, prompt: "Compare the builds")
        func status(_ execution: TerminalExecutionState, failed: Bool = false) -> AgentRunFeedback? {
            AgentRunFeedback.status(for: turn, execution: execution, failed: failed)
        }
        #expect(status(.running) == .working)
        turn.appendTool("read_file")
        #expect(status(.running) == .working)
        #expect(status(.done) == .noReply)
        #expect(status(.done, failed: true) == .failed)
        #expect(status(.idle, failed: true) == .failed)
        #expect(status(.idle) == .noReply)
        turn.appendText("Both builds passed.")
        #expect(status(.running) == .working)
        #expect(status(.done) == nil)
        #expect(status(.idle) == nil)
        turn.durationMS = 3100
        #expect(status(.running) == nil)
    }

    @Test
    func only_the_initial_instruction_for_this_handoff_gets_a_title() {
        let file = "/tmp/HermitHandoffs/example.txt"
        let prompt = "Read the handoff in \(file) and follow the next step. If you cannot read it, tell me."
        for target in ResumableAgentKind.allCases {
            #expect(target.handoffCommand.contains(prompt.replacingOccurrences(of: file, with: "$HERMIT_HANDOFF")))
            let step = AgentTaskStep(source: target == .claude ? .codex : .claude, target: target, text: "Private")
            func title(_ first: String, partial: Bool = false, path: String? = file) -> String? {
                let transcript = AgentHistory.Transcript(
                    source: .init(kind: target, path: "example.jsonl"),
                    turns: [.init(id: 0, prompt: first), .init(id: 1, prompt: prompt)], partial: partial, project: ""
                )
                return AgentRunFeedback.handoffTitle(for: transcript, step: step, path: path)
            }
            #expect(title(prompt) == step.title)
            #expect(title(prompt, partial: true) == nil)
            #expect(title(prompt, path: nil) == nil)
            #expect(title(prompt, path: "/tmp/other.txt") == nil)
            #expect(title("I pasted this: " + prompt) == nil)
        }
    }
}
