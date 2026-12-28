import AppKit
import Observation

/// Keeps the members of the Running section current (`RunningTabs`). One for
/// the app: every window and both copies of a window's sidebar show the same
/// rows.
///
/// It polls nothing. It observes the status of each tab, and it sleeps until
/// the next date on which a row can come or go.
@MainActor @Observable
final class RunningTabsMonitor {
    /// The rows, in order. Written only when they change.
    private(set) var entries: [RunningTabs.Entry] = []

    @ObservationIgnored
    private var tabs = RunningTabs()
    @ObservationIgnored
    private var sleep: Task<Void, Never>?
    @ObservationIgnored
    private let observe: @MainActor () -> [RunningTabs.Observation]
    @ObservationIgnored
    private let isPointerBusy: @MainActor () -> Bool
    @ObservationIgnored
    private let now: () -> Date
    /// The sidebar copies that have the pointer over them.
    @ObservationIgnored
    private var sidebarsUnderPointer: Set<UUID> = []

    /// - Parameters:
    ///   - observe: the status of each tab. What it reads is observed.
    ///   - isPointerBusy: whether the user moves the pointer now. It holds the
    ///     rows only while the pointer is over a sidebar.
    init(
        observe: @escaping @MainActor () -> [RunningTabs.Observation],
        isPointerBusy: @escaping @MainActor () -> Bool = { PointerActivity.isRecent },
        now: @escaping () -> Date = Date.init
    ) {
        self.observe = observe
        self.isPointerBusy = isPointerBusy
        self.now = now
    }

    deinit {
        sleep?.cancel()
    }

    /// Start to observe. Each change arms the next observation, so call this
    /// one time.
    func start() {
        let observations = withObservationTracking { observe() } onChange: { [weak self] in
            // This runs before the new value is in place.
            Task { @MainActor in self?.start() }
        }
        update(observations)
    }

    /// Look at the statuses again. The sleep calls it. It must not observe:
    /// each observation that no change used stays armed.
    func refresh() {
        update(observe())
    }

    func setPointer(isOver: Bool, sidebar: UUID) {
        if isOver {
            sidebarsUnderPointer.insert(sidebar)
        } else {
            sidebarsUnderPointer.remove(sidebar)
        }
    }

    private func update(_ observations: [RunningTabs.Observation]) {
        let isHeld = !sidebarsUnderPointer.isEmpty && isPointerBusy()
        let next = tabs.update(observations, now: now(), isHeld: isHeld)
        if entries != tabs.entries { entries = tabs.entries }
        schedule(next)
    }

    private func schedule(_ date: Date?) {
        sleep?.cancel()
        sleep = nil
        guard let date else { return }
        // Past the date, not at it: a sleep that ends early finds nothing due.
        let delay = max(0, date.timeIntervalSince(now())) + 0.05
        sleep = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }
}

/// Whether the user moved, dragged, clicked or scrolled in the last moment.
///
/// A pointer that rests over the sidebar is not enough to hold the rows. A
/// user who clicks a tab and then types leaves the pointer there, and a hold
/// would then hide each new row.
enum PointerActivity {
    static let window: TimeInterval = 2

    static var isRecent: Bool {
        if NSEvent.pressedMouseButtons != 0 { return true }
        let events: [CGEventType] = [.mouseMoved, .scrollWheel, .leftMouseDragged, .leftMouseUp]
        return events.contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < window
        }
    }
}
