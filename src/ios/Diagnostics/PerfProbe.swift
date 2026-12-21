import Foundation

/// [T-perf-cpu-probe] CPU attribution for sub agent runs and tool calls.
///
/// The question this exists to answer: when several sub agents run at once, is
/// one agent or one KIND of tool call disproportionately responsible for the
/// CPU load that precedes a stall or a resource kill? Crash reports gave a
/// single instantaneous `app_cpu` reading with nothing to attribute it to.
///
/// ## Why this aggregates instead of logging every call
///
/// A line per tool call does not survive contact with the workload it is meant
/// to measure. The sub agent runs that produced the PORT_SPACE kills issued
/// thousands of shell calls across concurrent agents; two lines each would bury
/// the log, and writing them goes through `LoggingManager`'s serialized writer —
/// the diagnostic would become a contributor to the very contention it is
/// watching.
///
/// So per-call data is folded into an in-memory bucket keyed by tool (or by
/// agent), and one summary line per bucket is emitted every 60s:
///
///     [ToolCallPerf] tool=shell_execute caller=LENS#44bb0d4e n=412 cpu_avg=38.2% cpu_max=91.0% dur_avg=1.8s dur_max=44.0s
///     [SubAgentPerf] agent=LENS n=3 ok=2 err=0 cancel=1 cpu_avg=52.1% cpu_max=88.4% dur_avg=31.5s dur_max=62.0s
///
/// That is strictly MORE useful than the raw stream for the stated goal — "find
/// the tool or agent that eats CPU" is a group-by, which this has already done —
/// while costing a bounded number of lines regardless of concurrency.
///
/// Individual events are logged only when they are outliers worth seeing on
/// their own (`cpuOutlierThreshold`, rate-limited), so a single pathological
/// call is still visible without the other 411 being printed.
///
/// ## Cost
///
/// The CPU reading is `BrowserResourceMonitor.currentAppCPUPercent()`, which is
/// cached with a 2s TTL — deliberately, because the underlying walk is
/// MIG-heavy and must not run per call. Recording an event is a lock, a few
/// arithmetic updates on an existing struct, and no allocation in the common
/// case.
enum PerfProbe {
    private static let logger = AppLogger(category: "PerfProbe")

    /// A single event whose CPU reading is high enough to be worth one line of
    /// its own. Rate-limited so a sustained hot loop cannot spam.
    private static let cpuOutlierThreshold: Double = 150.0   // >1.5 cores
    private static let outlierMinInterval: TimeInterval = 10

    private static let flushInterval: TimeInterval = 60

    // MARK: - Buckets

    private struct Bucket {
        var count = 0
        var okCount = 0
        var errCount = 0
        var cancelCount = 0
        var cpuSum: Double = 0
        var cpuSamples = 0
        var cpuMax: Double = 0
        var durSum: TimeInterval = 0
        var durMax: TimeInterval = 0
        var overflowed = false

        mutating func record(cpu: Double, duration: TimeInterval, outcome: String?) {
            if count == Int.max { overflowed = true } else { count += 1 }
            if cpu.isFinite && cpu >= 0 {
                let nextCPU = cpuSum + cpu
                if nextCPU.isFinite { cpuSum = nextCPU } else { cpuSum = Double.greatestFiniteMagnitude; overflowed = true }
                if cpuSamples == Int.max { overflowed = true } else { cpuSamples += 1 }
                cpuMax = max(cpuMax, cpu)
            }
            if duration.isFinite && duration >= 0 {
                let nextDuration = durSum + duration
                if nextDuration.isFinite { durSum = nextDuration } else { durSum = Double.greatestFiniteMagnitude; overflowed = true }
                durMax = max(durMax, duration)
            }
            // [T-perf-cpu-probe] These strings are `AgentJobState.rawValue`,
            // so they must match that enum: `done` / `cancelled` / `failed` /
            // `timeout`. An earlier version matched "ok", which no state ever
            // produces, so every successful run fell through to the error
            // bucket and the first field logs read `ok=0 err=4` for four runs
            // the registry had recorded as `state=done`.
            //
            // `timeout` is counted as an error on purpose: a run cut short by
            // its budget did not deliver a result, and lumping it with `done`
            // would hide exactly the case worth seeing next to a CPU figure.
            switch outcome {
            case "done": if okCount == Int.max { overflowed = true } else { okCount += 1 }
            case "cancelled": if cancelCount == Int.max { overflowed = true } else { cancelCount += 1 }
            case .some: if errCount == Int.max { overflowed = true } else { errCount += 1 }
            case nil: break
            }
        }

        var metrics: String {
            let cpuAvg = cpuSamples > 0 ? String(format: "%.1f%%", cpuSum / Double(cpuSamples)) : "n/a"
            let cpuMaxS = cpuSamples > 0 ? String(format: "%.1f%%", cpuMax) : "n/a"
            let durAvg = count > 0 ? String(format: "%.1fs", durSum / Double(count)) : "n/a"
            return "n=\(count) cpu_avg=\(cpuAvg) cpu_max=\(cpuMaxS) "
                + "dur_avg=\(durAvg) dur_max=\(String(format: "%.1fs", durMax)) overflow=\(overflowed ? 1 : 0)"
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var toolBuckets: [String: Bucket] = [:]
    nonisolated(unsafe) private static var agentBuckets: [String: Bucket] = [:]
    nonisolated(unsafe) private static var lastOutlierLog: TimeInterval = 0
    nonisolated(unsafe) private static var flushTimer: DispatchSourceTimer?
    private static let flushQueue = DispatchQueue(label: "com.openminis.perfprobe", qos: .utility)
    nonisolated(unsafe) private static var didStart = false
    // Fixed cardinality: no session ids, model names, arguments or content.
    nonisolated(unsafe) private static var pipelineBuckets: [PipelinePhase: PipelineBucket] = [:]
    nonisolated(unsafe) private static var engine = EngineSummary()
    nonisolated(unsafe) private static var lastGlobalCounters: [String: UInt64] = [:]

    enum PipelinePhase: String, CaseIterable {
        case fixedEstimate = "fixed_estimate"
        case requestPreparation = "request_preparation"
        case requestOpen = "request_open"
        case requestToFirstEvent = "request_to_first_event"
        case streamToDispatch = "stream_to_dispatch"
        case toolQueue = "tool_queue"
        case toolPreflight = "tool_preflight"
        case toolExecution = "tool_execution"
        case toolPostprocess = "tool_postprocess"
        case toolBatch = "tool_batch"
        case toolCommit = "tool_commit"
        case toolToRequest = "tool_to_request"
    }

    struct PipelineBucket {
        private(set) var count = 0
        private(set) var sum: Double = 0
        private(set) var maximum: Double = 0
        private(set) var overflowed = false

        mutating func record(seconds: Double) {
            guard seconds.isFinite, seconds >= 0 else { return }
            if count == Int.max { overflowed = true } else { count += 1 }
            let next = sum + seconds
            if next.isFinite { sum = next } else { sum = Double.greatestFiniteMagnitude; overflowed = true }
            maximum = max(maximum, seconds)
        }

        var metrics: String {
            let average = count > 0 ? sum / Double(count) : 0
            return "n=\(count) avg_ms=\(String(format: "%.3f", average * 1000)) max_ms=\(String(format: "%.3f", maximum * 1000)) overflow=\(overflowed ? 1 : 0)"
        }
    }

    enum EnginePhase { case startup, commandExecution, cleanup }

    private struct EngineSummary {
        var started = 0
        var completed = 0
        var failed = 0
        var timedOut = 0
        var cancelRequested = 0
        var launchFailed = 0
        var invalidTiming = 0
        var startup = PipelineBucket()
        var commandExecution = PipelineBucket()
        var cleanup = PipelineBucket()
        var overflowed = false

        mutating func increment(_ keyPath: WritableKeyPath<EngineSummary, Int>) {
            let oldValue = self[keyPath: keyPath]
            if oldValue == Int.max { overflowed = true } else { self[keyPath: keyPath] = oldValue + 1 }
        }

        var metrics: String {
            "started=\(started) completed=\(completed) failed=\(failed) timeout=\(timedOut) "
                + "cancel_requested=\(cancelRequested) launch_failed=\(launchFailed) "
                + "invalid_timing=\(invalidTiming) overflow=\(overflowed ? 1 : 0) "
                + "startup[\(startup.metrics)] execution[\(commandExecution.metrics)] cleanup[\(cleanup.metrics)]"
        }
    }

    /// One token per executeExecutable call. Its lock only protects the two
    /// timestamps that can race with the executor's completion callback.
    /// Startup is host call -> PID result; execution is PID result -> callback;
    /// cleanup is output sealing/formatting -> continuation resume.
    final class EngineMeasurement: @unchecked Sendable {
        private let lock = NSLock()
        private let startedAt: UInt64
        private var launchReturnedAt: UInt64?
        private var commandFinishedAt: UInt64?
        private var didRecordExecution = false

        init(startedAt: UInt64 = PerfProbe.pipelineTick()) {
            self.startedAt = startedAt
            PerfProbe.engineStarted()
        }

        func launchReturned(at ended: UInt64 = PerfProbe.pipelineTick()) {
            lock.lock()
            launchReturnedAt = ended
            let completed = commandFinishedAt
            let shouldRecordExecution = completed != nil && !didRecordExecution
            if shouldRecordExecution { didRecordExecution = true }
            lock.unlock()

            PerfProbe.recordEngine(.startup, since: startedAt, until: ended)
            if shouldRecordExecution, let completed {
                PerfProbe.recordEngine(.commandExecution, since: ended, until: completed)
            }
        }

        @discardableResult
        func commandFinished(at ended: UInt64 = PerfProbe.pipelineTick()) -> UInt64 {
            lock.lock()
            commandFinishedAt = ended
            let launched = launchReturnedAt
            let shouldRecordExecution = launched != nil && !didRecordExecution
            if shouldRecordExecution { didRecordExecution = true }
            lock.unlock()

            if shouldRecordExecution, let launched {
                PerfProbe.recordEngine(.commandExecution, since: launched, until: ended)
            }
            return ended
        }

        func cleanupFinished(since started: UInt64, until ended: UInt64 = PerfProbe.pipelineTick()) {
            PerfProbe.recordEngine(.cleanup, since: started, until: ended)
        }
    }

    /// [T-perf-preserve-pipeline] Monotonic, per-invocation start tokens. Never
    /// a global current request (concurrent sessions/subagents may overlap).
    static func pipelineTick() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    static func recordPipeline(_ phase: PipelinePhase, since started: UInt64,
                               until ended: UInt64 = pipelineTick()) {
        guard ended >= started else { return }
        let seconds = Double(ended - started) / 1_000_000_000
        lock.lock()
        var bucket = pipelineBuckets[phase] ?? PipelineBucket()
        bucket.record(seconds: seconds)
        pipelineBuckets[phase] = bucket
        lock.unlock()
    }

    private static func engineStarted() {
        lock.lock(); defer { lock.unlock() }
        engine.increment(\.started)
    }

    static func recordEngine(_ phase: EnginePhase, since started: UInt64, until ended: UInt64 = pipelineTick()) {
        guard ended >= started else {
            lock.lock(); engine.increment(\.invalidTiming); lock.unlock()
            return
        }
        let seconds = Double(ended - started) / 1_000_000_000
        lock.lock(); defer { lock.unlock() }
        switch phase {
        case .startup: engine.startup.record(seconds: seconds)
        case .commandExecution: engine.commandExecution.record(seconds: seconds)
        case .cleanup: engine.cleanup.record(seconds: seconds)
        }
    }

    static func recordEngineOutcome(timedOut: Bool, launchFailed: Bool,
                                    cancelRequested: Bool, exitCode: Int) {
        lock.lock(); defer { lock.unlock() }
        if timedOut { engine.increment(\.timedOut) }
        else if launchFailed { engine.increment(\.launchFailed) }
        else if cancelRequested { engine.increment(\.cancelRequested) }
        else if exitCode == 0 { engine.increment(\.completed) }
        else { engine.increment(\.failed) }
    }

    private static func globalCounter(_ key: String, current: UInt64) -> String {
        lock.lock()
        let previous = lastGlobalCounters[key]
        lastGlobalCounters[key] = current
        lock.unlock()
        guard let previous else { return "baseline:\(current)" }
        guard current >= previous else { return "reset:\(current)" }
        return "+\(current - previous)"
    }

    private static func reportCounter(after marker: String, in report: String) -> UInt64? {
        guard let range = report.range(of: marker) else { return nil }
        let digits = report[range.upperBound...].prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return nil }
        return UInt64(digits)
    }

    private static func saturatedSum(_ values: [UInt64]) -> (value: UInt64, overflowed: Bool) {
        var total: UInt64 = 0
        var overflowed = false
        for value in values {
            let (next, overflow) = total.addingReportingOverflow(value)
            total = overflow ? UInt64.max : next
            overflowed = overflowed || overflow
        }
        return (total, overflowed)
    }

    /// Read-only snapshots of real C counters. Both runtime JIT and AOJIT values
    /// are process-global cumulative counters; never attribute their deltas to
    /// an overlapping shell command. Empty/unknown reports stay explicitly n/a.
    private static func engineRuntimeDiagnostics() -> String {
        let runtime = RuntimeJITStatus(ISHKernel.runtimeJITStatus())
        let runtimeFields: String
        if runtime.valid, let state = runtime.state {
            let stateName: String
            switch state {
            case .notStarted: stateName = "not_started"
            case .disabled: stateName = "disabled"
            case .buildDisabled: stateName = "build_disabled"
            case .permissionDenied: stateName = "permission_denied"
            case .starting: stateName = "starting"
            case .unavailable: stateName = "unavailable"
            case .ready: stateName = "ready"
            case .environmentDisabled: stateName = "environment_disabled"
            }
            let activity = runtime.generatedSegments > 0 ? "observed" : (state == .ready ? "none_observed" : "not_ready")
            runtimeFields = "jit_state=\(stateName) jit_activity=\(activity) "
                + "jit_segments_global=\(globalCounter("jit_segments", current: runtime.generatedSegments)) "
                + "jit_code_bytes_global=\(globalCounter("jit_code_bytes", current: runtime.codeBytes))"
        } else {
            runtimeFields = "jit_state=unavailable jit_activity=unavailable jit_segments_global=n/a jit_code_bytes_global=n/a"
        }

        let report = ISHKernel.aojitStatusReport()
        guard report.contains("images:") else {
            return runtimeFields + " aojit=unavailable(no_report) aojit_blocks_global=n/a aojit_installs_global=n/a "
                + "aojit_hits_global=n/a cache_reset=unavailable(no_counter) "
                + "compile_time=unavailable(no_per_command_counter) syscall_count=unavailable(no_per_command_counter) "
                + "fakefs_time=unavailable(no_per_command_counter)"
        }

        let parsed = AOJITRuntimeStatus(report: report)
        let blocks = reportCounter(after: "blocks translated or looked up: ", in: report)
        let installs = reportCounter(after: "AOT installs: ", in: report)
        let moved = reportCounter(after: "(moved: ", in: report)
        let hitsSum = saturatedSum(parsed.hits.values.map { UInt64(max(0, $0.hits)) })
        let aotOn = report.contains("\nAOT: on")
        let fallback: String
        if !aotOn { fallback = "aot_off_path_unobserved" }
        else if parsed.accepted.isEmpty && !parsed.rejected.isEmpty { fallback = "all_images_rejected" }
        else if parsed.accepted.isEmpty { fallback = "no_accepted_image_observed" }
        else if hitsSum.value == 0 { fallback = "no_hits_observed" }
        else { fallback = "none_observed" }
        let blocksField = blocks.map { globalCounter("aojit_blocks", current: $0) } ?? "n/a(counter_missing_or_overflow)"
        let installsField = installs.map { globalCounter("aojit_installs", current: $0) } ?? "n/a(counter_missing_or_overflow)"
        let hitsField = globalCounter("aojit_hits", current: hitsSum.value)
        let movedField = moved.map { globalCounter("aojit_moved", current: $0) } ?? "n/a(counter_missing_or_overflow)"
        return runtimeFields + " aojit=\(aotOn ? "on" : "off") aojit_fallback=\(fallback) "
            + "aojit_accepted_images=\(parsed.accepted.count) aojit_rejected_images=\(parsed.rejected.count) "
            + "aojit_blocks_translated_or_looked_up_global=\(blocksField) aojit_installs_global=\(installsField) "
            + "aojit_hits_global=\(hitsField) aojit_moved_global=\(movedField) "
            + "aojit_counter_overflow=\(hitsSum.overflowed ? 1 : 0) cache_reset=unavailable(no_counter) "
            + "compile_time=unavailable(no_per_command_counter) syscall_count=unavailable(no_per_command_counter) "
            + "fakefs_time=unavailable(no_per_command_counter)"
    }

    private static func sharedWindowDiagnostics() -> String {
        var diagnostics = MinisShellObservationDiagnostics()
        MinisShellObservationCopyDiagnostics(&diagnostics)
        return "shared_window_scope=process_global active=\(diagnostics.activeParticipants) "
            + "windows=\(diagnostics.completedWindows) overlap_windows=\(diagnostics.overlappingWindows) "
            + "last_window_peak=\(diagnostics.lastWindowPeakParticipants) overflow_flags=\(diagnostics.overflowFlags)"
    }

    /// Time each real provider attempt, including failures, without changing its
    /// error/return value or adding a task. Kept on the caller's existing actor.
    @MainActor
    static func measureRequestOpen<T>(_ operation: () async throws -> T) async rethrows -> T {
        let started = pipelineTick()
        defer { recordPipeline(.requestOpen, since: started) }
        return try await operation()
    }

    // Shell-only detail stays separate from the 12 stable pipeline phases.
    // Counts and peaks, not a log of commands or user identifiers.
    private struct ShellSummary {
        var before = PipelineBucket()
        var after = PipelineBucket()
        var seal = PipelineBucket()
        var commands = 0
        var clipped = 0
        var sampledPeakBytes: UInt64 = 0
        var samples: UInt64 = 0
        var criticalTicks: UInt64 = 0
        var lastJITState: UInt32 = 0
        var counterOverflowed = false
    }
    nonisolated(unsafe) private static var shell = ShellSummary()
    enum ShellPhase { case beforeScan, afterScan, seal }

    static func recordShell(_ phase: ShellPhase, since started: UInt64,
                            until ended: UInt64 = pipelineTick()) {
        guard ended >= started else { return }
        let seconds = Double(ended - started) / 1_000_000_000
        lock.lock(); defer { lock.unlock() }
        switch phase {
        case .beforeScan: shell.before.record(seconds: seconds)
        case .afterScan: shell.after.record(seconds: seconds)
        case .seal: shell.seal.record(seconds: seconds)
        }
    }

    static func endShell(peakBytes: UInt64, samples: UInt64, criticalTicks: UInt64,
                         jitState: UInt32, clipped: Bool) {
        lock.lock(); defer { lock.unlock() }
        if shell.commands == Int.max { shell.counterOverflowed = true } else { shell.commands += 1 }
        if clipped {
            if shell.clipped == Int.max { shell.counterOverflowed = true } else { shell.clipped += 1 }
        }
        shell.sampledPeakBytes = max(shell.sampledPeakBytes, peakBytes)
        let (sampleTotal, samplesOverflow) = shell.samples.addingReportingOverflow(samples)
        shell.samples = samplesOverflow ? UInt64.max : sampleTotal
        let (tickTotal, ticksOverflow) = shell.criticalTicks.addingReportingOverflow(criticalTicks)
        shell.criticalTicks = ticksOverflow ? UInt64.max : tickTotal
        shell.counterOverflowed = shell.counterOverflowed || samplesOverflow || ticksOverflow
        shell.lastJITState = jitState
    }

    /// Begin periodic flushing. Idempotent; safe to call from anywhere.
    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !didStart else { return }
        didStart = true
        let t = DispatchSource.makeTimerSource(queue: flushQueue)
        t.schedule(deadline: .now() + flushInterval, repeating: flushInterval)
        t.setEventHandler { flush() }
        flushTimer = t
        t.resume()
    }

    /// Emit one summary line per non-empty bucket and reset. Nothing is logged
    /// when nothing ran, so an idle app stays silent.
    static func flush() {
        lock.lock()
        let tools = toolBuckets
        let agents = agentBuckets
        let pipeline = pipelineBuckets
        let shellSample = shell
        shell = ShellSummary()
        let engineSample = engine
        engine = EngineSummary()
        toolBuckets.removeAll(keepingCapacity: true)
        agentBuckets.removeAll(keepingCapacity: true)
        pipelineBuckets.removeAll(keepingCapacity: true)
        lock.unlock()

        for (key, b) in tools.sorted(by: { $0.value.cpuMax > $1.value.cpuMax }) {
            // key is "tool|caller" — split so both stay their own log field.
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let tool = parts.first ?? key
            let caller = parts.count > 1 ? parts[1] : "?"
            logger.info("[ToolCallPerf] tool=\(tool) caller=\(caller) \(b.metrics)")
        }
        if shellSample.commands > 0 || shellSample.before.count > 0 || shellSample.after.count > 0 || shellSample.seal.count > 0 {
            let peak = shellSample.samples > 0 ? String(shellSample.sampledPeakBytes) : "n/a"
            let state = shellSample.commands > 0 ? String(shellSample.lastJITState) : "n/a"
            logger.info("[ShellPerf] finished=\(shellSample.commands) clipped=\(shellSample.clipped) last_jit_state=\(state) "
                + "app_peak_sampled_bytes=\(peak) samples=\(shellSample.samples) critical_ticks=\(shellSample.criticalTicks) "
                + "pre[\(shellSample.before.metrics)] post[\(shellSample.after.metrics)] seal[\(shellSample.seal.metrics)]")
        }
        if engineSample.started > 0 {
            logger.info("[ShellEnginePerf] \(engineSample.metrics) \(engineRuntimeDiagnostics()) \(sharedWindowDiagnostics())")
        }
        for phase in PipelinePhase.allCases {
            if let bucket = pipeline[phase] {
                logger.info("[AgentPipelinePerf] phase=\(phase.rawValue) \(bucket.metrics)")
            }
        }
        for (agent, b) in agents.sorted(by: { $0.value.cpuMax > $1.value.cpuMax }) {
            logger.info("[SubAgentPerf] agent=\(agent) \(b.metrics) "
                + "ok=\(b.okCount) err=\(b.errCount) cancel=\(b.cancelCount)")
        }
    }

    // MARK: - Recording

    private static func record(
        into buckets: inout [String: Bucket],
        key: String, cpu: Double, duration: TimeInterval, outcome: String?
    ) {
        var b = buckets[key] ?? Bucket()
        b.record(cpu: cpu, duration: duration, outcome: outcome)
        buckets[key] = b
    }

    /// Log one line for a single event that stands out, at most once per
    /// `outlierMinInterval`. Caller must NOT hold `lock`.
    private static func noteOutlierIfNeeded(_ line: @autoclosure () -> String, cpu: Double) {
        guard cpu >= cpuOutlierThreshold else { return }
        let now = Date().timeIntervalSince1970
        lock.lock()
        guard now - lastOutlierLog >= outlierMinInterval else { lock.unlock(); return }
        lastOutlierLog = now
        lock.unlock()
        logger.warning("[PerfProbe][HIGH-CPU] \(line())")
    }

    // MARK: - Sub agent lifecycle

    /// A sub agent run is starting. Returns the start time to hand back to
    /// `subAgentEnd`, so no shared state is needed to compute duration.
    ///
    /// Deliberately silent: the start of a run carries no measurement, and the
    /// end event records both the duration and the CPU that matters.
    static func subAgentStart(job: String, agent: String?) -> Date { Date() }

    /// A sub agent run ended. `outcome` separates completion from failure and
    /// cancellation — a cancelled run's CPU profile means something different
    /// from a completed one's, and merging them would hide the case most worth
    /// finding: an agent killed BECAUSE it was pegging the CPU.
    static func subAgentEnd(job: String, agent: String?, outcome: String, started: Date?) {
        let cpu = BrowserResourceMonitor.currentAppCPUPercent()
        let duration = started.map { Date().timeIntervalSince($0) } ?? 0
        let name = agent ?? "builtin"

        lock.lock()
        record(into: &agentBuckets, key: name, cpu: cpu, duration: duration, outcome: outcome)
        lock.unlock()

        noteOutlierIfNeeded(
            "job=\(job) agent=\(name) outcome=\(outcome) cpu=\(String(format: "%.1f%%", cpu)) "
            + "duration=\(String(format: "%.1fs", duration))",
            cpu: cpu)
    }

    // MARK: - Tool calls

    static func toolBefore(tool: String, job: String) -> Date { Date() }

    static func toolAfter(tool: String, job: String, started: Date) {
        let cpu = BrowserResourceMonitor.currentAppCPUPercent()
        let duration = Date().timeIntervalSince(started)

        // [T-perf-cpu-probe] Bucket per (tool, caller), not per tool.
        //
        // The first field logs showed `tool=browser_use cpu_avg=123%` with no
        // way to tell whether that was one agent spinning or load spread across
        // several — which is the actual question under concurrency. Keying by
        // caller as well answers it directly, and the per-tool total is still
        // recoverable by summing the rows.
        //
        // Cardinality is bounded in practice: at most a handful of live jobs
        // times the tools they use, and buckets are cleared on every flush, so
        // a long session cannot accumulate them.
        lock.lock()
        record(into: &toolBuckets, key: "\(tool)|\(job)", cpu: cpu, duration: duration, outcome: nil)
        lock.unlock()

        noteOutlierIfNeeded(
            "tool=\(tool) caller=\(job) cpu=\(String(format: "%.1f%%", cpu)) "
            + "duration=\(String(format: "%.1fs", duration))",
            cpu: cpu)
    }
}
