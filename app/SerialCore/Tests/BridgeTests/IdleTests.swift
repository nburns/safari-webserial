import Foundation
import Testing
@testable import Bridge

// ADR 0014: what the service reports as keeping the agent alive, and when the agent may exit.

private final class ActivityLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [BridgeActivity] = []

    func append(_ a: BridgeActivity) { lock.withLock { entries.append(a) } }
    var all: [BridgeActivity] { lock.withLock { entries } }
    var last: BridgeActivity? { all.last }
}

@Suite struct IdleActivity {
    @Test func streamsChoosersAndSessionGrantsAreReportedAsTheyComeAndGo() async {
        let log = ActivityLog()
        let h = Harness(user: .picks(.session), devices: [usbDevice("/dev/cu.idle", registryID: 1)], activityChanged: log.append)

        #expect(await h.send("loopback.open", ["stream": hexID("a")]).errorName == nil)
        #expect(log.last == BridgeActivity(openStreams: 1))
        #expect(await h.send("stream.close", ["stream": hexID("a")]).errorName == nil)
        #expect(log.last == BridgeActivity())

        let port = granted(await h.requestPort())
        #expect(port != nil)
        #expect(log.all.contains(BridgeActivity(pendingChoosers: 1)), "a waiting chooser keeps the agent")
        #expect(log.last == BridgeActivity(sessionGrants: 1), "a session grant lives only in this process")

        await h.service.endSession()
        #expect(log.last == BridgeActivity())
        let published = log.all
        #expect(zip(published, published.dropFirst()).allSatisfy { $0 != $1 }, "only changes are reported")
    }

    @Test func rememberedGrantsDoNotKeepTheAgentAndAbandonedChoosersEnd() async {
        let log = ActivityLog()
        var limits = Harness.limits()
        limits.chooserAbandonAfter = .milliseconds(150)
        let remembered = Harness(user: .picks(.persistent), devices: [usbDevice("/dev/cu.idle", registryID: 1)], activityChanged: log.append)
        #expect(granted(await remembered.requestPort()) != nil)
        #expect(log.last == BridgeActivity(), "remembered grants are on disk; exiting loses nothing")

        let abandoned = ActivityLog()
        let h = Harness(user: .ignores, limits: limits, activityChanged: abandoned.append)
        #expect(await h.requestPort(waitMs: 0).body?["status"] as? String == "pending")
        #expect(abandoned.last == BridgeActivity(pendingChoosers: 1))
        try? await Task.sleep(for: .milliseconds(600))
        #expect(abandoned.last == BridgeActivity(), "the abandonment sweep reports the chooser gone without a request")
    }
}

@Suite struct IdleExitPolicy {
    @Test func exitNeedsEveryConditionAtOnce() {
        var p = IdlePolicy()
        #expect(p.canExit, "a fresh agent nobody connects to may go")
        _ = p.update(clients: 1)
        #expect(!p.canExit)
        _ = p.update(clients: 0)
        #expect(p.canExit)
        for blocking in [BridgeActivity(openStreams: 1), BridgeActivity(pendingChoosers: 1), BridgeActivity(sessionGrants: 1)] {
            _ = p.update(activity: blocking)
            #expect(!p.canExit, "\(blocking)")
        }
        _ = p.update(activity: BridgeActivity())
        p.hold()
        #expect(!p.canExit)
        p.release()
        #expect(p.canExit)
    }

    @Test func memoryGoesBackWhenTheWorkingSetEndsNotOnEveryUpdate() {
        var p = IdlePolicy()
        let activity: [(BridgeActivity, Bool, Comment)] = [
            (BridgeActivity(), false, "nothing was in use"),
            (BridgeActivity(openStreams: 2), false, "opening"),
            (BridgeActivity(openStreams: 1), false, "one of two closed"),
            (BridgeActivity(sessionGrants: 1), true, "last stream closed"),
            (BridgeActivity(), false, "a session grant ending frees nothing worth a pass"),
        ]
        for (next, relieves, why) in activity {
            let relieved = p.update(activity: next)
            #expect(relieved == relieves, why)
        }
        let clients: [(Int, Bool)] = [(2, false), (1, false), (0, true), (0, false)]
        for (next, relieves) in clients {
            let relieved = p.update(clients: next)
            #expect(relieved == relieves, "clients -> \(next)")
        }
    }
}
