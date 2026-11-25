/// What the bridge service holds that the agent must stay running for (ADR 0014).
public struct BridgeActivity: Equatable, Sendable {
    /// Streams and ports, including ports still being opened.
    public var openStreams: Int
    /// requestPort calls waiting for the user at the popup chooser.
    public var pendingChoosers: Int
    /// Grants that live only in this process's memory (ADR 0009); exiting would lose them.
    public var sessionGrants: Int

    public init(openStreams: Int = 0, pendingChoosers: Int = 0, sessionGrants: Int = 0) {
        self.openStreams = openStreams
        self.pendingChoosers = pendingChoosers
        self.sessionGrants = sessionGrants
    }

    /// Nothing open and nobody waiting on a chooser: the working set is gone, though state may remain.
    public var isQuiescent: Bool { openStreams == 0 && pendingChoosers == 0 }
}

/// When the agent hands freed memory back and when it may exit (ADR 0014). Pure state; the app owns the timer
/// and the exit. Exit needs every condition at once: nothing open, no chooser pending, no session grant, no
/// XPC client connected, nothing else holding the process (`holds`, e.g. an alert on screen).
public struct IdlePolicy: Sendable {
    public private(set) var activity = BridgeActivity()
    public private(set) var clients = 0
    public private(set) var holds = 0

    public init() {}

    /// Whether the exit timer should be running.
    public var canExit: Bool { activity.isQuiescent && activity.sessionGrants == 0 && clients == 0 && holds == 0 }

    /// Returns true when the bridge just went quiescent (last stream closed, last chooser settled): the moment
    /// to return freed heap pages.
    public mutating func update(activity new: BridgeActivity) -> Bool {
        let wentQuiet = !activity.isQuiescent && new.isQuiescent
        activity = new
        return wentQuiet
    }

    /// Returns true when the last XPC client just went away: also a moment to return freed heap pages.
    public mutating func update(clients new: Int) -> Bool {
        let lastLeft = clients > 0 && new == 0
        clients = new
        return lastLeft
    }

    public mutating func hold() { holds += 1 }

    public mutating func release() {
        precondition(holds > 0, "unbalanced idle hold release")
        holds -= 1
    }
}
