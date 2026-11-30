#if MINIS_MANUAL_SCROLL_DIAGNOSTICS
import Foundation

// Fixed compile-time provenance: no session names, IDs or content.
enum HomeScrollExperiment {
    #if MINIS_HOME_SCROLL_TAP_ACTIONS
    static let mode = "tap-actions"
    static let binaryMarker = "MinisHomeScrollMode=tap-actions"
    static let label = "首页点按操作，保留按压效果"
    #elseif MINIS_HOME_SCROLL_NO_CONTEXT_MENU && MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK
    static let mode = "no-interactions"
    static let binaryMarker = "MinisHomeScrollMode=no-interactions"
    static let label = "首页长按菜单与按压效果关闭"
    #elseif MINIS_HOME_SCROLL_NO_CONTEXT_MENU
    static let mode = "no-context"
    static let binaryMarker = "MinisHomeScrollMode=no-context"
    static let label = "首页长按菜单关闭，按压效果保留"
    #elseif MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK
    static let mode = "no-feedback"
    static let binaryMarker = "MinisHomeScrollMode=no-feedback"
    static let label = "首页按压效果关闭，长按菜单保留"
    #else
    static let mode = "baseline"
    static let binaryMarker = "MinisHomeScrollMode=baseline"
    static let label = "原始交互（对照）"
    #endif
}

// Only fixed labels and numeric measurements can enter a report.
enum ScrollProbe: String, Encodable, Sendable {
    case homeSnapshotApply = "HomeSnapshotApply"
    case homeRowLabel = "HomeRowLabel"
    case homeActivityBadgeBody = "HomeActivityBadgeBody"
    case homeRowBody = "HomeRowBody"
    case homePressFeedback = "HomePressFeedback"
    case homeContextMenuBuild = "HomeContextMenuBuild"
    case chatSearchProjection = "ChatSearchProjection"
    case chatToolProjection = "ChatToolProjection"
    case streamTextApply = "StreamTextApply"
    case streamFinalAttributedCache = "StreamFinalAttributedCache"
    case markdownViewUpdate = "MarkdownViewUpdate"
    case markdownIntrinsicSizing = "MarkdownIntrinsicSizing"
    case toolCapsuleLabel = "ToolCapsuleLabel"
    case assistantBlockBody = "AssistantBlockBody"
    case toolCapsuleBody = "ToolCapsuleBody"
    case legacyTranscriptRowBody = "LegacyTranscriptRowBody"
}

enum ScrollCaptureStop: String, Encodable, Sendable {
    case manual
    case timeLimit = "time_limit"
    case appInactive = "app_inactive"
}

enum HomeScrollPhase: String, Encodable, Sendable {
    case idle
    case dragging
    case decelerating
    case settling
}

enum HomeScrollSampleReason: String, Encodable, Sendable {
    case attach
    case frame
    case pan
    case detach
}

struct HomeTaskState: Encodable, Sendable {
    let taskRunning: Bool
    let activeTaskCount: Int32
    let runningSlotCount: Int32
    let suspendedTaskCount: Int32
}

struct ScrollCaptureReport: Encodable, Sendable {
    struct Frame: Encodable, Sendable {
        let atMs: Double
        let callbackIntervalMs: Double?
        let displayTimestampIntervalMs: Double?
        let scheduledIntervalMs: Double?
    }

    struct Interval: Encodable, Sendable {
        let probe: ScrollProbe
        let startMs: Double
        let durationMs: Double
        let chatVisible: Int32
    }

    struct BadgeEvent: Encodable, Sendable {
        let atMs: Double
        let state: Int32
    }

    struct HomeScrollSample: Encodable, Sendable {
        let atMs: Double
        let reason: HomeScrollSampleReason
        let phase: HomeScrollPhase
        let gestureID: UInt64?
        let panState: Int32
        let isDragging: Bool
        let isDecelerating: Bool
        let contentOffsetX: Double
        let contentOffsetY: Double
        let contentSizeWidth: Double
        let contentSizeHeight: Double
        let boundsHeight: Double
        let adjustedInsetTop: Double
        let adjustedInsetBottom: Double
        let task: HomeTaskState
    }

    let formatVersion = 4
    let homeInteractionMode = HomeScrollExperiment.mode
    let clock = "CACurrentMediaTime_ms_since_capture_start"
    let maximumDurationMs: Double
    let frameCapacity: Int
    let intervalCapacity: Int
    let badgeEventCapacity: Int
    let homeScrollCapacity: Int
    let stopReason: ScrollCaptureStop
    let durationMs: Double
    let frames: [Frame]
    let intervals: [Interval]
    let badgeEvents: [BadgeEvent]
    let homeScrollSamples: [HomeScrollSample]
    let homeProbeBound: Bool
    let droppedFrames: Int
    let droppedIntervals: Int
    let droppedBadgeEvents: Int
    let droppedHomeScrollSamples: Int
}

struct ScrollCaptureToken: Sendable {
    fileprivate let captureID: UInt64
    fileprivate let probe: ScrollProbe
    fileprivate let startedAt: Double
    fileprivate let chatVisible: Int32
}

/// Single-capture value type. No observers, IO or timers. The app coordinator
/// mutates it in place on main, and moves a finished snapshot to the exporter.
struct ScrollCaptureBuffer {
    static let maximumSeconds: Double = 60
    let startedAt: Double
    private let captureID: UInt64
    private let frameLimit: Int
    private let intervalLimit: Int
    private let badgeLimit: Int
    private let homeScrollLimit: Int
    private var previousCallback: Double?
    private var previousDisplayTimestamp: Double?
    private var frames: [ScrollCaptureReport.Frame] = []
    private var intervals: [ScrollCaptureReport.Interval] = []
    private var badgeEvents: [ScrollCaptureReport.BadgeEvent] = []
    private var homeScrollSamples: [ScrollCaptureReport.HomeScrollSample] = []
    private var droppedFrames = 0
    private var droppedIntervals = 0
    private var droppedBadgeEvents = 0
    private var droppedHomeScrollSamples = 0

    init(captureID: UInt64, startedAt: Double, frameLimit: Int = 8192,
         intervalLimit: Int = 32768, badgeLimit: Int = 1024, homeScrollLimit: Int = 8192) {
        self.captureID = captureID
        self.startedAt = startedAt
        self.frameLimit = frameLimit
        self.intervalLimit = intervalLimit
        self.badgeLimit = badgeLimit
        self.homeScrollLimit = homeScrollLimit
        frames.reserveCapacity(frameLimit)
        intervals.reserveCapacity(intervalLimit)
        badgeEvents.reserveCapacity(badgeLimit)
        homeScrollSamples.reserveCapacity(homeScrollLimit)
    }

    func hasExpired(at now: Double) -> Bool { now - startedAt >= Self.maximumSeconds }

    private static func positiveMilliseconds(_ value: Double) -> Double? {
        let ms = value * 1000
        return ms.isFinite && ms > 0 ? ms : nil
    }

    mutating func appendFrame(at now: Double, timestamp: Double, target: Double) {
        guard now.isFinite, now >= startedAt else { return }
        guard frames.count < frameLimit else { droppedFrames += 1; return }
        frames.append(.init(
            atMs: (now - startedAt) * 1000,
            callbackIntervalMs: previousCallback.flatMap { Self.positiveMilliseconds(now - $0) },
            displayTimestampIntervalMs: previousDisplayTimestamp.flatMap { Self.positiveMilliseconds(timestamp - $0) },
            scheduledIntervalMs: Self.positiveMilliseconds(target - timestamp)
        ))
        previousCallback = now
        previousDisplayTimestamp = timestamp.isFinite && timestamp > 0 ? timestamp : nil
    }

    func begin(_ probe: ScrollProbe, at now: Double, visibility: Int32) -> ScrollCaptureToken? {
        guard now.isFinite, now >= startedAt else { return nil }
        return ScrollCaptureToken(captureID: captureID, probe: probe, startedAt: now,
                                  chatVisible: visibility == 0 || visibility == 1 ? visibility : -1)
    }

    mutating func end(_ token: ScrollCaptureToken, at now: Double) {
        guard token.captureID == captureID, now.isFinite, now >= token.startedAt else { return }
        guard intervals.count < intervalLimit else { droppedIntervals += 1; return }
        intervals.append(.init(probe: token.probe, startMs: (token.startedAt - startedAt) * 1000,
                               durationMs: (now - token.startedAt) * 1000, chatVisible: token.chatVisible))
    }

    mutating func recordBadgeChange(state: Int32, at now: Double) {
        guard (0...2).contains(state), now.isFinite, now >= startedAt else { return }
        guard badgeEvents.count < badgeLimit else { droppedBadgeEvents += 1; return }
        badgeEvents.append(.init(atMs: (now - startedAt) * 1000, state: state))
    }

    mutating func recordHomeScroll(at now: Double, reason: HomeScrollSampleReason,
                                   phase: HomeScrollPhase, gestureID: UInt64?, panState: Int32,
                                   isDragging: Bool, isDecelerating: Bool,
                                   contentOffset: CGPoint, contentSize: CGSize, boundsHeight: CGFloat,
                                   adjustedInsetTop: CGFloat, adjustedInsetBottom: CGFloat,
                                   task: HomeTaskState) {
        guard now.isFinite, now >= startedAt,
              contentOffset.x.isFinite, contentOffset.y.isFinite,
              contentSize.width.isFinite, contentSize.height.isFinite,
              boundsHeight.isFinite, adjustedInsetTop.isFinite, adjustedInsetBottom.isFinite else { return }
        guard homeScrollSamples.count < homeScrollLimit else { droppedHomeScrollSamples += 1; return }
        homeScrollSamples.append(.init(
            atMs: (now - startedAt) * 1000, reason: reason, phase: phase, gestureID: gestureID,
            panState: panState, isDragging: isDragging, isDecelerating: isDecelerating,
            contentOffsetX: Double(contentOffset.x), contentOffsetY: Double(contentOffset.y),
            contentSizeWidth: Double(contentSize.width), contentSizeHeight: Double(contentSize.height),
            boundsHeight: Double(boundsHeight), adjustedInsetTop: Double(adjustedInsetTop),
            adjustedInsetBottom: Double(adjustedInsetBottom), task: task))
    }

    func finish(at now: Double, reason: ScrollCaptureStop, homeProbeBound: Bool = false) -> ScrollCaptureReport {
        ScrollCaptureReport(maximumDurationMs: Self.maximumSeconds * 1000,
                            frameCapacity: frameLimit, intervalCapacity: intervalLimit,
                            badgeEventCapacity: badgeLimit, homeScrollCapacity: homeScrollLimit,
                            stopReason: reason, durationMs: max(0, now - startedAt) * 1000,
                            frames: frames, intervals: intervals, badgeEvents: badgeEvents,
                            homeScrollSamples: homeScrollSamples, homeProbeBound: homeProbeBound,
                            droppedFrames: droppedFrames, droppedIntervals: droppedIntervals,
                            droppedBadgeEvents: droppedBadgeEvents,
                            droppedHomeScrollSamples: droppedHomeScrollSamples)
    }
}
#endif
