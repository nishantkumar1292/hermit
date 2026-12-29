import Foundation

/// The program owns the decision. A request is only a route back to its pane.
struct AgentRequest: Equatable {
    let kind: MactermProtocol.ProgramNeed?
    let detail: String?

    init(kind: MactermProtocol.ProgramNeed?, detail: String?) {
        self.kind = kind
        let cleaned = detail?.prefix(512).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        let text = cleaned.map { String(String.UnicodeScalarView($0)).trimmingCharacters(in: .whitespaces) }
        self.detail = text?.isEmpty == false ? text : nil
    }

    init?(record: MactermProtocol.ProgramRecord) {
        guard record.state == .blocked else { return nil }
        self.init(kind: record.kind, detail: record.msg ?? record.title)
    }

    var label: String {
        switch kind {
        case .permission: String(localized: "Permission")
        case .question: String(localized: "Question")
        case .auth: String(localized: "Sign In")
        case .unknown,
             nil: String(localized: "Needs You")
        }
    }
}
