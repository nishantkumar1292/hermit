import Foundation

/// Lifecycle status of a subagent or Swarm worker.
enum AgentSubagentStatus: String, Codable, Hashable {
    case running
    case waiting
    case done
    case failed

    /// Parses status tokens emitted by Antigravity, Claude, and Codex.
    init(harnessStatus: String) {
        switch harnessStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running",
             "working",
             "in_progress",
             "active",
             "started":
            self = .running
        case "waiting",
             "idle",
             "paused",
             "pending",
             "awaiting_input":
            self = .waiting
        case "done",
             "completed",
             "complete",
             "succeeded",
             "stopped":
            self = .done
        case "failed",
             "error",
             "killed",
             "cancelled",
             "canceled":
            self = .failed
        default:
            self = .running
        }
    }
}

/// Live observable subagent node inside an agent session hierarchy.
@MainActor @Observable
final class AgentSubagent: Identifiable {
    let id: String
    var parentID: String?
    var name: String
    var role: String?
    var modelName: String?
    var harnessKind: AgentHarnessKind
    var status: AgentSubagentStatus
    var currentActivity: String?
    var stepCount: Int
    var transcriptPath: String?
    var conversationID: String?
    var nestedSession: AgentSessionState?
    var updatedAt: Date

    init(
        id: String,
        parentID: String? = nil,
        name: String,
        role: String? = nil,
        modelName: String? = nil,
        harnessKind: AgentHarnessKind,
        status: AgentSubagentStatus = .running,
        currentActivity: String? = nil,
        stepCount: Int = 0,
        transcriptPath: String? = nil,
        conversationID: String? = nil,
        nestedSession: AgentSessionState? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.role = role
        self.modelName = modelName
        self.harnessKind = harnessKind
        self.status = status
        self.currentActivity = currentActivity
        self.stepCount = stepCount
        self.transcriptPath = transcriptPath
        self.conversationID = conversationID
        self.nestedSession = nestedSession
        self.updatedAt = updatedAt
    }

    /// Value-type summary suitable for snapshots, sidebar badges, and tests.
    var summary: AgentSubagentSummary {
        AgentSubagentSummary(
            id: id,
            parentID: parentID,
            name: name,
            role: role,
            modelName: modelName,
            harnessKind: harnessKind,
            status: status,
            currentActivity: currentActivity,
            stepCount: stepCount,
            transcriptPath: transcriptPath,
            conversationID: conversationID
        )
    }

    /// Inline timeline reference pointing to this subagent.
    var reference: AgentSubagentRef {
        AgentSubagentRef(
            subagentID: id,
            name: name,
            role: role,
            modelName: modelName,
            harnessKind: harnessKind,
            status: status,
            currentActivity: currentActivity,
            stepCount: stepCount,
            conversationID: conversationID
        )
    }
}

/// Value-type snapshot of a subagent node.
struct AgentSubagentSummary: Identifiable, Codable, Hashable {
    var id: String
    var parentID: String?
    var name: String
    var role: String?
    var modelName: String?
    var harnessKind: AgentHarnessKind
    var status: AgentSubagentStatus
    var currentActivity: String?
    var stepCount: Int
    var transcriptPath: String?
    var conversationID: String?

    init(
        id: String,
        parentID: String? = nil,
        name: String,
        role: String? = nil,
        modelName: String? = nil,
        harnessKind: AgentHarnessKind,
        status: AgentSubagentStatus = .running,
        currentActivity: String? = nil,
        stepCount: Int = 0,
        transcriptPath: String? = nil,
        conversationID: String? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.role = role
        self.modelName = modelName
        self.harnessKind = harnessKind
        self.status = status
        self.currentActivity = currentActivity
        self.stepCount = stepCount
        self.transcriptPath = transcriptPath
        self.conversationID = conversationID
    }
}

/// Workstream thread inside a multi-agent Swarm plan.
struct AgentSwarmThread: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var goal: String
    var memberNames: [String]

    init(id: String, title: String, goal: String, memberNames: [String] = []) {
        self.id = id
        self.title = title
        self.goal = goal
        self.memberNames = memberNames
    }
}

/// Individual worker participating in an active Swarm.
struct AgentSwarmMember: Identifiable, Codable, Hashable {
    var id: String { name }
    var name: String
    var model: String?
    var status: AgentSubagentStatus
    var role: String?
    var lastPost: String?
    var conversationID: String?
    var transcriptPath: String?

    init(
        name: String,
        model: String? = nil,
        status: AgentSubagentStatus = .running,
        role: String? = nil,
        lastPost: String? = nil,
        conversationID: String? = nil,
        transcriptPath: String? = nil
    ) {
        self.name = name
        self.model = model
        self.status = status
        self.role = role
        self.lastPost = lastPost
        self.conversationID = conversationID
        self.transcriptPath = transcriptPath
    }
}

/// One message posted on the shared Swarm board.
struct AgentSwarmMessage: Identifiable, Codable, Hashable {
    var id: Int { seq }
    var seq: Int
    var agent: String
    var text: String
    var timestamp: String?
    var kind: String?

    init(seq: Int, agent: String, text: String, timestamp: String? = nil, kind: String? = nil) {
        self.seq = seq
        self.agent = agent
        self.text = text
        self.timestamp = timestamp
        self.kind = kind
    }
}

/// Snapshot of an active multi-agent Swarm attached to a session.
struct AgentSwarmState: Codable, Hashable {
    var title: String
    var goal: String
    var threads: [AgentSwarmThread]
    var members: [AgentSwarmMember]
    var boardMessages: [AgentSwarmMessage]
    var planPath: String?
    var boardPath: String?

    init(
        title: String,
        goal: String,
        threads: [AgentSwarmThread] = [],
        members: [AgentSwarmMember] = [],
        boardMessages: [AgentSwarmMessage] = [],
        planPath: String? = nil,
        boardPath: String? = nil
    ) {
        self.title = title
        self.goal = goal
        self.threads = threads
        self.members = members
        self.boardMessages = boardMessages
        self.planPath = planPath
        self.boardPath = boardPath
    }

    /// Number of workers currently running.
    var activeMemberCount: Int {
        members.count(where: { $0.status == .running })
    }
}
