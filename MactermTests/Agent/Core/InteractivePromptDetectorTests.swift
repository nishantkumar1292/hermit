import Foundation
@testable import Macterm
import Testing

@MainActor
struct InteractivePromptDetectorTests {
    @Test
    func ansi_stripper_removes_csi_osc_and_resolves_carriage_returns() {
        let raw = "\u{1B}[32mLoading...\r\u{1B}[1;34mDone!\u{1B}[0m\u{1B}]0;Window Title\u{07}\nSecond line"
        let stripped = ANSIStripper.strip(raw)
        #expect(stripped == "Done!\nSecond line")
    }

    @Test
    func detects_password_read_from_line_discipline() {
        let detector = InteractivePromptDetector()
        let obs = PTYObservation(
            viewportText: "sudo password for user:",
            isRawMode: false,
            isReadingPassword: true,
            secondsSinceLastOutput: 0.1
        )
        let detected = detector.detect(in: obs)
        #expect(detected != nil)
        #expect(detected?.reason.lowercased().contains("password") == true)
    }

    @Test
    func detects_oauth_browser_sign_in_prompt() {
        let detector = InteractivePromptDetector()
        let obs = PTYObservation(
            viewportText: "Open this URL in your browser to authenticate:\nhttps://example.com/device\nWaiting for authentication...",
            isRawMode: true,
            isReadingPassword: false,
            secondsSinceLastOutput: 0.2
        )
        let detected = detector.detect(in: obs)
        #expect(detected != nil)
        #expect(detected?.reason.lowercased().contains("authentication") == true)
    }

    @Test
    func detects_yes_no_confirmation_prompt() {
        let detector = InteractivePromptDetector()
        let obs = PTYObservation(
            viewportText: "Apply changes to 3 files? [y/N]",
            isRawMode: false,
            isReadingPassword: false,
            secondsSinceLastOutput: 0.1
        )
        let detected = detector.detect(in: obs)
        #expect(detected != nil)
        #expect(detected?.reason.lowercased().contains("confirmation") == true)
    }

    @Test
    func detects_raw_mode_tui_picker_and_fzf() {
        let detector = InteractivePromptDetector()
        let tuiObs = PTYObservation(
            viewportText: "Select model:\n❯ gpt-5.4\n  gpt-5.3-codex\nUse arrow keys, Enter to select",
            isRawMode: true,
            isReadingPassword: false,
            secondsSinceLastOutput: 0.1
        )
        #expect(detector.detect(in: tuiObs) != nil)

        let fzfObs = PTYObservation(
            viewportText: "12/48\n> main.swift\n  App.swift",
            isRawMode: true,
            isReadingPassword: false,
            secondsSinceLastOutput: 0.1
        )
        #expect(detector.detect(in: fzfObs) != nil)
    }

    @Test
    func suppresses_detection_when_structured_prompt_or_idle_shell_is_active() {
        let detector = InteractivePromptDetector()
        let withStructured = PTYObservation(
            viewportText: "Continue? [y/N]",
            isRawMode: false,
            isReadingPassword: false,
            secondsSinceLastOutput: 2.0,
            hasStructuredPendingPrompt: true
        )
        #expect(detector.detect(in: withStructured) == nil)

        let idleShell = PTYObservation(
            viewportText: "❯ ",
            isRawMode: true,
            isReadingPassword: false,
            secondsSinceLastOutput: 5.0,
            isKnownIdleShell: true
        )
        #expect(detector.detect(in: idleShell) == nil)
    }
}
