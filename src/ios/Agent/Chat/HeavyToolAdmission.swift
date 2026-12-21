//
// HeavyToolAdmission.swift
// Shared, pressure-aware admission for resource-intensive agent tools.
//
// This gate is deliberately separate from the per-turn tool fan-out limit:
// light tools never acquire a permit, and queued heavy work does not block the
// main actor. One process-wide instance is shared by all chat sessions.

import Foundation
import Dispatch

final class HeavyToolAdmission: @unchecked Sendable {
    enum MemoryPressure: Equatable { case normal, warning, critical }
    enum ThermalLevel: Equatable { case nominal, elevated, critical }
    enum AdmissionError: Error, Equatable { case timedOut }

    static let shared = HeavyToolAdmission()

    private let maximumConcurrentHeavy: Int
    private let waitTimeoutNanoseconds: UInt64
    private let lock = NSLock()
    private var activeCount = 0
    private var memoryPressure: MemoryPressure = .normal
    private var thermalLevel: ThermalLevel = .nominal
    private var waiters: [Waiter] = []

    #if os(iOS)
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var thermalObserver: NSObjectProtocol?
    #endif

    init(maxConcurrentHeavy: Int = 2,
         waitTimeoutSeconds: TimeInterval = 180,
         observeSystemSignals: Bool = true) {
        maximumConcurrentHeavy = max(0, maxConcurrentHeavy)
        let boundedTimeout = max(0.001, min(waitTimeoutSeconds, 86_400))
        waitTimeoutNanoseconds = UInt64(boundedTimeout * 1_000_000_000)

        #if os(iOS)
        if observeSystemSignals {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical],
                queue: DispatchQueue.global(qos: .utility))
            memoryPressureSource = source
            source.setEventHandler { [weak self] in
                guard let self, let event = self.memoryPressureSource?.data else { return }
                let level: MemoryPressure = event.contains(.critical) ? .critical
                    : event.contains(.warning) ? .warning : .normal
                self.updateMemoryPressure(level)
            }
            source.activate()

            thermalObserver = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.updateThermalLevel(Self.mapThermalState(ProcessInfo.processInfo.thermalState))
            }
            // Register before sampling to avoid missing a transition between the
            // initial read and observer installation.
            updateThermalLevel(Self.mapThermalState(ProcessInfo.processInfo.thermalState))
        }
        #endif
    }

    deinit {
        #if os(iOS)
        memoryPressureSource?.cancel()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        #endif
    }

    /// Acquires one of the shared heavy-work permits without blocking a thread.
    /// Cancellation removes a queued request; the timeout is a final safeguard
    /// for calls that cannot be cancelled by their owner.
    func acquire() async throws -> Permit {
        let request = WaitRequest()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Permit, Error>) in
                enqueue(request, continuation: continuation)
            }
        }, onCancel: {
            request.markCancelled()
            self.cancel(request)
        })
    }

    /// A permit is idempotently released, including when a caller exits early.
    final class Permit: @unchecked Sendable {
        private weak var owner: HeavyToolAdmission?
        private let lock = NSLock()
        private var isReleased = false

        fileprivate init(owner: HeavyToolAdmission) { self.owner = owner }

        func release() {
            lock.lock()
            let shouldRelease = !isReleased
            isReleased = true
            lock.unlock()
            if shouldRelease { owner?.releasePermit() }
        }

        deinit { release() }
    }

    private final class WaitRequest: @unchecked Sendable {
        let id = UUID()
        private let lock = NSLock()
        private var cancelled = false

        func markCancelled() {
            lock.lock(); cancelled = true; lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    private struct Waiter {
        let request: WaitRequest
        let continuation: CheckedContinuation<Permit, Error>
        let timeoutTask: Task<Void, Never>
    }

    private enum Completion {
        case granted(Waiter)
        case cancelled(Waiter)
    }

    private func enqueue(_ request: WaitRequest,
                         continuation: CheckedContinuation<Permit, Error>) {
        var immediatePermit: Permit?
        var immediateError: Error?

        lock.lock()
        if request.isCancelled {
            immediateError = CancellationError()
        } else if waiters.isEmpty && activeCount < effectiveCapacityLocked() {
            activeCount += 1
            immediatePermit = Permit(owner: self)
        } else {
            let timeoutTask = Task { [weak self, weak request] in
                guard let self, let request else { return }
                do { try await Task.sleep(nanoseconds: self.waitTimeoutNanoseconds) }
                catch { return }
                self.timeout(request)
            }
            waiters.append(Waiter(request: request,
                                  continuation: continuation,
                                  timeoutTask: timeoutTask))
        }
        lock.unlock()

        if let immediatePermit { continuation.resume(returning: immediatePermit) }
        else if let immediateError { continuation.resume(throwing: immediateError) }
    }

    private func cancel(_ request: WaitRequest) {
        var completions: [Completion] = []
        lock.lock()
        if let index = waiters.firstIndex(where: { $0.request.id == request.id }) {
            completions.append(.cancelled(waiters.remove(at: index)))
        }
        completions.append(contentsOf: drainLocked())
        lock.unlock()
        resume(completions)
    }

    private func timeout(_ request: WaitRequest) {
        var timedOut: Waiter?
        var completions: [Completion] = []
        lock.lock()
        if let index = waiters.firstIndex(where: { $0.request.id == request.id }) {
            timedOut = waiters.remove(at: index)
            completions.append(contentsOf: drainLocked())
        }
        lock.unlock()

        if let timedOut {
            timedOut.timeoutTask.cancel()
            timedOut.continuation.resume(throwing: AdmissionError.timedOut)
        }
        resume(completions)
    }

    private func releasePermit() {
        var completions: [Completion] = []
        lock.lock()
        if activeCount > 0 { activeCount -= 1 }
        completions = drainLocked()
        lock.unlock()
        resume(completions)
    }

    /// Caller holds `lock`. Waiters are granted in queue order.
    private func drainLocked() -> [Completion] {
        var completions: [Completion] = []
        while let first = waiters.first {
            if first.request.isCancelled {
                waiters.removeFirst()
                completions.append(.cancelled(first))
                continue
            }
            guard activeCount < effectiveCapacityLocked() else { break }
            waiters.removeFirst()
            activeCount += 1
            completions.append(.granted(first))
        }
        return completions
    }

    private func resume(_ completions: [Completion]) {
        for completion in completions {
            switch completion {
            case .granted(let waiter):
                waiter.timeoutTask.cancel()
                waiter.continuation.resume(returning: Permit(owner: self))
            case .cancelled(let waiter):
                waiter.timeoutTask.cancel()
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func effectiveCapacityLocked() -> Int {
        if memoryPressure == .critical || thermalLevel == .critical { return 0 }
        if memoryPressure == .warning || thermalLevel == .elevated {
            return min(maximumConcurrentHeavy, 1)
        }
        return maximumConcurrentHeavy
    }

    func updateMemoryPressure(_ level: MemoryPressure) {
        var completions: [Completion] = []
        lock.lock()
        memoryPressure = level
        completions = drainLocked()
        lock.unlock()
        resume(completions)
    }

    func updateThermalLevel(_ level: ThermalLevel) {
        var completions: [Completion] = []
        lock.lock()
        thermalLevel = level
        completions = drainLocked()
        lock.unlock()
        resume(completions)
    }

    // Internal snapshots are intentionally narrow, for the Foundation-only
    // regression harness. Production scheduling never polls these properties.
    var activeCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return activeCount
    }

    var waitingCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return waiters.count
    }

    #if os(iOS)
    private static func mapThermalState(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: return .nominal
        case .fair, .serious: return .elevated
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }
    #endif

    /// Classifies by explicit tool capability or by a small command grammar.
    /// Shell, Python, and Git are not inherently heavy; command text is never
    /// retained or logged by this gate.
    static func isHeavy(toolName: String, arguments: [String: Any]) -> Bool {
        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let explicitHeavyTools: Set<String> = [
            "build_project", "run_tests", "run_toolchain_fixtures", "verify_artifact",
            "compile", "compiler", "archive", "create_archive", "extract_archive",
            "compress_archive", "transcode_video", "video_transcode", "run_benchmark",
            "train_model", "heavy_compute", "image_render"
        ]
        if explicitHeavyTools.contains(name) || name.hasPrefix("video_") { return true }

        guard ["shell_execute", "shell", "run_shell", "run_command", "terminal_exec"].contains(name),
              let command = (arguments["command"] as? String)
                ?? (arguments["cmd"] as? String)
                ?? (arguments["script"] as? String) else { return false }
        return commandContainsHeavyWork(command)
    }

    private static func commandContainsHeavyWork(_ command: String) -> Bool {
        let normalized = command.lowercased()
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: "||", with: "\n")
        let segments = normalized.components(separatedBy: CharacterSet(charactersIn: "\n;|"))
        let heavyExecutables: Set<String> = [
            "xcodebuild", "swiftc", "clang", "clang++", "gcc", "g++", "cc", "c++", "rustc", "cargo",
            "cmake", "ninja", "gradle", "javac", "dotnet", "msbuild", "ffmpeg", "avconvert",
            "tar", "zip", "unzip", "7z", "7za", "rar", "gzip", "bzip2", "xz"
        ]
        let wrappers: Set<String> = ["sudo", "env", "time", "nice", "nohup", "command"]
        let computeMarkers = [
            "numpy", "scipy", "pandas", "polars", "tensorflow", "pytorch", "torch",
            "jax", "opencv", "cv2", "multiprocessing", "benchmark", "monte_carlo",
            "monte-carlo", "simulation", "simulate", "training", "train.py", "render"
        ]

        for segment in segments {
            let words = segment.split(whereSeparator: { $0.isWhitespace })
                .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\\\"'`(){}")) }
                .filter { !$0.isEmpty }
            guard !words.isEmpty else { continue }
            var commandIndex = 0
            while commandIndex < words.count {
                let token = words[commandIndex]
                if token.contains("=") && !token.contains("/") { commandIndex += 1; continue }
                let executable = token.split(separator: "/").last.map(String.init) ?? token
                if wrappers.contains(executable) || executable == "sh" || executable == "bash" || executable == "zsh" {
                    commandIndex += 1
                    if commandIndex < words.count && words[commandIndex] == "-c" { commandIndex += 1 }
                    continue
                }

                if heavyExecutables.contains(executable) { return true }
                if executable == "swift", words.dropFirst(commandIndex + 1).contains(where: { $0 == "build" || $0 == "test" || $0 == "run" }) {
                    return true
                }
                if executable == "make" || executable == "gmake" { return true }
                if executable == "go", words.dropFirst(commandIndex + 1).contains(where: { $0 == "build" || $0 == "test" }) {
                    return true
                }
                if executable == "git", words.dropFirst(commandIndex + 1).contains(where: {
                    ["gc", "repack", "filter-repo"].contains($0)
                }) { return true }
                if executable.hasPrefix("python") || executable == "pypy" {
                    let scriptAndArgs = words.dropFirst(commandIndex + 1).joined(separator: " ")
                    if computeMarkers.contains(where: { scriptAndArgs.contains($0) }) { return true }
                }
                break
            }
        }
        return false
    }
}
