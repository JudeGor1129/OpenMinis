import Foundation
import XCTest
@testable import Minis

final class ProviderSnapshotPersistenceTests: XCTestCase {
    @MainActor
    func testFailedCommitCannotPublishMirrorBaselineOrDirty() async {
        let queue = ProviderSnapshotPersistence()
        var events: [String] = []
        queue.enqueue(commit: { events.append("commit-failed"); return false },
                      afterCommit: { events.append("published") },
                      onFailure: { events.append("failure") })
        await queue.drain()
        XCTAssertEqual(events, ["commit-failed", "failure"])
    }

    @MainActor
    func testAllPhasesRemainFIFOAcrossActorSuspensions() async {
        let queue = ProviderSnapshotPersistence()
        var events: [String] = []
        for value in 1...3 {
            queue.enqueue(commit: {
                events.append("commit-\(value)")
                await Task.yield()
                return true
            }, afterCommit: {
                events.append("mirror-\(value)")
                await Task.yield()
                events.append("dirty-\(value)")
            }, onFailure: { events.append("unexpected-failure") })
        }
        await queue.drain()
        XCTAssertEqual(events, ["commit-1", "mirror-1", "dirty-1", "commit-2", "mirror-2", "dirty-2", "commit-3", "mirror-3", "dirty-3"])
    }

    @MainActor
    func testFailedSnapshotDoesNotBlockNextSaveOrAdvanceBaseline() async {
        let queue = ProviderSnapshotPersistence()
        var baseline = 0
        var diffs: [Int] = []
        queue.enqueue(commit: { false }, afterCommit: { baseline = 1 }, onFailure: {})
        queue.enqueue(commit: { true }, afterCommit: {
            diffs.append(baseline)
            baseline = 2
        }, onFailure: {})
        await queue.drain()
        XCTAssertEqual(baseline, 2)
        XCTAssertEqual(diffs, [0])
    }

    @MainActor
    func testRepeatedDrainAndReusingQueueAfterCompletion() async {
        let queue = ProviderSnapshotPersistence()
        await queue.drain()
        var count = 0
        for _ in 0..<2 {
            queue.enqueue(commit: { true }, afterCommit: { count += 1 }, onFailure: {})
            await queue.drain()
            await queue.drain()
        }
        XCTAssertEqual(count, 2)
    }
}
