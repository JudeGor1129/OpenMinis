import Foundation

@main
struct ScrollCaptureBufferTests {
    static func requireNear(_ value: Double?, _ expected: Double) {
        guard let value else { fatalError("Missing measurement") }
        precondition(abs(value - expected) < 0.0001, "Expected \(expected), got \(value)")
    }

    static func main() throws {
        var buffer = ScrollCaptureBuffer(captureID: 1, startedAt: 1000,
                                         frameLimit: 3, intervalLimit: 2, badgeLimit: 1)
        precondition(!buffer.hasExpired(at: 1059.99))
        precondition(buffer.hasExpired(at: 1060))
        buffer.appendFrame(at: 999, timestamp: 0, target: 0)
        buffer.appendFrame(at: 1000.020, timestamp: 1000.016, target: 1000.024)
        let outer = buffer.begin(.homeSnapshotApply, at: 1000.022, visibility: -1)!
        let inner = buffer.begin(.markdownViewUpdate, at: 1000.025, visibility: 0)!
        buffer.end(inner, at: 1000.030)
        buffer.end(outer, at: 1000.060)
        buffer.end(outer, at: 1000.061)
        buffer.appendFrame(at: 1000.068, timestamp: 1000.064, target: 1000.072)
        buffer.appendFrame(at: 1000.080, timestamp: .nan, target: 1000.088)
        buffer.appendFrame(at: 1000.096, timestamp: 1000.092, target: 1000.104)
        buffer.recordBadgeChange(state: 7, at: 1000.020)
        buffer.recordBadgeChange(state: 1, at: 1000.031)
        buffer.recordBadgeChange(state: 0, at: 1000.032)
        buffer.recordHomeScroll(at: 1000.040, reason: .pan, phase: .dragging, gestureID: 7,
                                panState: 2, isDragging: true, isDecelerating: false,
                                contentOffset: CGPoint(x: 1, y: 22), contentSize: CGSize(width: 300, height: 900),
                                boundsHeight: 500, adjustedInsetTop: 59, adjustedInsetBottom: 20,
                                task: HomeTaskState(taskRunning: true, activeTaskCount: 1, runningSlotCount: 1, suspendedTaskCount: 0))

        let report = buffer.finish(at: 1000.110, reason: .manual, homeProbeBound: true)
        precondition(report.frames.count == 3 && report.droppedFrames == 1)
        precondition(report.frames[0].callbackIntervalMs == nil)
        precondition(report.frames[0].displayTimestampIntervalMs == nil)
        requireNear(report.frames[0].atMs, 20)
        requireNear(report.frames[1].callbackIntervalMs, 48)
        requireNear(report.frames[1].displayTimestampIntervalMs, 48)
        requireNear(report.frames[1].scheduledIntervalMs, 8)
        precondition(report.frames[2].scheduledIntervalMs == nil && report.frames[2].displayTimestampIntervalMs == nil)
        precondition(report.intervals.count == 2 && report.droppedIntervals == 1)
        precondition(report.intervals[0].probe == .markdownViewUpdate && report.intervals[0].chatVisible == 0)
        requireNear(report.intervals[0].durationMs, 5)
        requireNear(report.intervals[1].startMs, 22)
        requireNear(report.intervals[1].durationMs, 38)
        precondition(report.badgeEvents.count == 1 && report.badgeEvents[0].state == 1 && report.droppedBadgeEvents == 1)
        precondition(report.homeScrollSamples.count == 1 && report.homeScrollSamples[0].phase == .dragging)
        precondition(report.homeScrollSamples[0].gestureID == 7 && report.homeScrollSamples[0].task.taskRunning)
        requireNear(report.durationMs, 110)

        var next = ScrollCaptureBuffer(captureID: 2, startedAt: 1001)
        next.end(outer, at: 1001.02)
        precondition(next.begin(.homeRowLabel, at: .nan, visibility: 0) == nil)
        next.appendFrame(at: 1001.016, timestamp: 1001.013, target: 1001.020)
        let restarted = next.finish(at: 1001.020, reason: .appInactive)
        precondition(restarted.intervals.isEmpty && restarted.frames[0].callbackIntervalMs == nil)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as! [String: Any]
        precondition(Set(json.keys) == Set(["formatVersion", "homeInteractionMode", "clock", "maximumDurationMs", "frameCapacity", "intervalCapacity", "badgeEventCapacity", "homeScrollCapacity", "stopReason", "durationMs",
                                         "frames", "intervals", "badgeEvents", "homeScrollSamples", "homeProbeBound", "droppedFrames", "droppedIntervals", "droppedBadgeEvents", "droppedHomeScrollSamples"]))
        precondition(json["formatVersion"] as? Int == 4 && json["stopReason"] as? String == "manual")
        #if MINIS_HOME_SCROLL_TAP_ACTIONS
        let expectedMode = "tap-actions"
        #elseif MINIS_HOME_SCROLL_NO_CONTEXT_MENU && MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK
        let expectedMode = "no-interactions"
        #elseif MINIS_HOME_SCROLL_NO_CONTEXT_MENU
        let expectedMode = "no-context"
        #elseif MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK
        let expectedMode = "no-feedback"
        #else
        let expectedMode = "baseline"
        #endif
        precondition(json["homeInteractionMode"] as? String == expectedMode)
        precondition(json["homeProbeBound"] as? Bool == true)
        precondition(json["clock"] as? String == "CACurrentMediaTime_ms_since_capture_start")
        precondition(json["frameCapacity"] as? Int == 3 && json["intervalCapacity"] as? Int == 2)
        precondition(json["badgeEventCapacity"] as? Int == 1 && json["homeScrollCapacity"] as? Int == 8192)
        precondition(json["maximumDurationMs"] as? Double == 60_000)
        print("PASS: cadence, relative timing, nested probes, caps, invalid values, stale tokens and JSON schema")
    }
}
