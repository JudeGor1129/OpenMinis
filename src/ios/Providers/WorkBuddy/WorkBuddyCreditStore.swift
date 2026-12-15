import Foundation
import Combine
import CryptoKit
import UIKit

/// One operation at a time per personal account. A pending claim waits for a
/// read to finish, then rechecks both account identity and the server's status.
@MainActor
final class WorkBuddyCreditStore: ObservableObject {
    static let shared = WorkBuddyCreditStore()
    typealias Binding = WorkBuddyOAuthManager.Binding

    struct Snapshot {
        let binding: Binding
        var credits: WorkBuddyCredits?
        var checkIn: WorkBuddyCheckInStatus?
        var error: String?
    }

    private enum Intent: Equatable { case refresh, manual, automatic }
    private struct Flight {
        let id: UUID
        let binding: Binding
        let intent: Intent
        let task: Task<Void, Never>
    }
    @Published private var snapshots: [String: Snapshot] = [:]
    @Published private var flights: [String: Flight] = [:]
    private var lastAutoRead: [String: TimeInterval] = [:]
    private var lastClaim: [String: TimeInterval] = [:]
    // Cancellation invalidates waiters as well as the already-running flight.
    private var claimGeneration: [String: UInt] = [:]
    private var autoGeneration: [String: UInt] = [:]
    private var foregroundGeneration: UInt = 0
    private var observers: [NSObjectProtocol] = []
    private var activation: Task<Void, Never>?
    private var lockObserver: AnyCancellable?
    private var auth: WorkBuddyOAuthManager { .shared }
    private init() {}

    func snapshot(instanceId: String) -> Snapshot? {
        guard let value = snapshots[instanceId], auth.isCurrent(value.binding) else { return nil }
        return value
    }
    func isBusy(instanceId: String) -> Bool {
        guard let binding = auth.binding(instanceId: instanceId) else { return false }
        return flights[binding.uid] != nil
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func key(_ instanceId: String) -> String { "workbuddy.autoCheckIn." + digest(instanceId) }

    func automaticEnabled(instanceId: String) -> Bool {
        guard let binding = auth.binding(instanceId: instanceId) else { return false }
        return UserDefaults.standard.string(forKey: key(instanceId)) == digest(binding.uid)
    }
    func setAutomatic(_ enabled: Bool, instanceId: String) {
        guard let binding = auth.binding(instanceId: instanceId), instanceEnabled(binding) else { return }
        objectWillChange.send()
        if enabled { UserDefaults.standard.set(digest(binding.uid), forKey: key(instanceId)) }
        else {
            UserDefaults.standard.removeObject(forKey: key(instanceId))
            cancelClaims(instanceId: instanceId, automaticOnly: true)
        }
        // Enabling never performs a write now; the next foreground visit may.
    }
    func cancelClaims(instanceId: String, automaticOnly: Bool = false) {
        if automaticOnly { autoGeneration[instanceId, default: 0] &+= 1 }
        else { claimGeneration[instanceId, default: 0] &+= 1 }
        for flight in flights.values where flight.binding.instanceID == instanceId {
            if automaticOnly ? flight.intent == .automatic : flight.intent != .refresh { flight.task.cancel() }
        }
    }
    func clear(instanceId: String, forgetOptIn: Bool = false) {
        cancelClaims(instanceId: instanceId)
        for flight in flights.values where flight.binding.instanceID == instanceId { flight.task.cancel() }
        snapshots.removeValue(forKey: instanceId)
        if forgetOptIn { UserDefaults.standard.removeObject(forKey: key(instanceId)) }
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in WorkBuddyCreditStore.shared.foreground() }
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in WorkBuddyCreditStore.shared.suspendClaims() }
            },
        ]
        lockObserver = SessionLockStore.shared.$appIsLocked.removeDuplicates().dropFirst().sink { locked in
            Task { @MainActor in
                if locked { WorkBuddyCreditStore.shared.suspendClaims() }
                else { WorkBuddyCreditStore.shared.foreground() }
            }
        }
        foreground()
    }

    private var mayInteract: Bool {
        UIApplication.shared.applicationState == .active && !SessionLockStore.shared.appIsLocked
            && !SessionLockStore.shared.showPrivacyScreen
    }

    private func suspendClaims() {
        foregroundGeneration &+= 1
        activation?.cancel()
        activation = nil
        for flight in flights.values where flight.intent != .refresh { flight.task.cancel() }
    }
    private func foreground() {
        guard mayInteract else { return }
        activation?.cancel()
        activation = Task {
            for instance in ProviderConfigStore.shared.instances where instance.providerType == .workBuddy {
                guard !Task.isCancelled, mayInteract else { break }
                guard instance.isEnabled, automaticEnabled(instanceId: instance.id) else { continue }
                await enqueue(instance.id, .automatic)
            }
        }
    }

    func refresh(instanceId: String) async { await enqueue(instanceId, .refresh) }
    func checkIn(instanceId: String) async { await enqueue(instanceId, .manual) }

    private func instanceEnabled(_ bound: Binding) -> Bool {
        guard let instance = ProviderConfigStore.shared.instance(for: bound.instanceID), instance.providerType == .workBuddy else { return false }
        return instance.isEnabled
    }
    private func permitted(_ binding: Binding, _ intent: Intent) -> Bool {
        guard !Task.isCancelled, mayInteract, auth.isCurrent(binding),
              ProviderConfigStore.shared.instance(for: binding.instanceID)?.providerType == .workBuddy else { return false }
        if intent == .refresh { return true }
        return instanceEnabled(binding) && (intent != .automatic || automaticEnabled(instanceId: binding.instanceID))
    }

    private func enqueue(_ instanceId: String, _ intent: Intent) async {
        await NetworkSessionFactory.withProvider(instanceId) {
            await enqueueRouted(instanceId, intent)
        }
    }

    private func enqueueRouted(_ instanceId: String, _ intent: Intent) async {
        guard let binding = auth.binding(instanceId: instanceId) else { return }
        let claimEpoch = claimGeneration[instanceId] ?? 0
        let autoEpoch = autoGeneration[instanceId] ?? 0
        let foregroundEpoch = foregroundGeneration
        func stillPermitted() -> Bool {
            guard self.permitted(binding, intent) else { return false }
            if intent == .refresh { return true }
            return foregroundEpoch == self.foregroundGeneration
                && claimEpoch == self.claimGeneration[instanceId, default: 0]
                && (intent != .automatic || autoEpoch == self.autoGeneration[instanceId, default: 0])
        }
        // Do not drop a claim just because a read-only refresh is in progress.
        while let prior = flights[binding.uid] {
            guard stillPermitted() else { return }
            await prior.task.value
            if intent == .refresh && prior.binding == binding { return }
        }
        guard stillPermitted() else { return }
        if intent == .automatic {
            let now = ProcessInfo.processInfo.systemUptime
            if let last = lastAutoRead[binding.uid], now - last < 60 { return }
            lastAutoRead[binding.uid] = now
        }
        let id = UUID()
        let task = Task {
            defer { if flights[binding.uid]?.id == id { flights[binding.uid] = nil } }
            await run(binding, intent, stillPermitted: stillPermitted)
        }
        flights[binding.uid] = .init(id: id, binding: binding, intent: intent, task: task)
        await task.value
    }

    private func run(_ bound: Binding, _ intent: Intent, stillPermitted: @escaping () -> Bool) async {
        guard stillPermitted() else { return }
        let id = bound.instanceID
        var value = snapshot(instanceId: id) ?? Snapshot(binding: bound)
        value.error = nil
        func requirePermission() throws {
            guard stillPermitted() else { throw CancellationError() }
        }
        func status(_ headers: [String: String], source: WorkBuddyCheckInReader.Source? = nil) async throws -> WorkBuddyCheckInReader.Reading {
            let reading = try await WorkBuddyCheckInReader.read(source: source) { route in
                try requirePermission()
                return try await WorkBuddyAPI.reply(route, headers: headers, beforeSend: requirePermission)
            }
            try requirePermission()
            return reading
        }
        do {
            let headers = try await auth.authorizedHeaders(for: bound)
            let reading = try await status(headers)
            let statusSource = reading.source
            var current = reading.status
            if intent != .refresh && current.active && !current.checkedIn {
                let fresh = try await auth.authorizedHeaders(for: bound)
                let now = ProcessInfo.processInfo.systemUptime
                if lastClaim[bound.uid].map({ now - $0 >= 60 }) ?? true {
                    // Recheck AFTER fresh credentials resolve, in the last
                    // synchronous step before POST. Never retry an unknown result.
                    let result = try await WorkBuddyAPI.reply(.claim, headers: fresh, beforeSend: {
                        try requirePermission()
                        self.lastClaim[bound.uid] = ProcessInfo.processInfo.systemUptime
                    })
                    _ = try result.payload()
                    current = try await status(fresh, source: statusSource).status
                    guard current.checkedIn else { throw WorkBuddyDataError.checkInFailed }
                } else if intent == .manual {
                    value.error = WorkBuddyDataError.checkInFailed.localizedDescription
                }
            }
            value.checkIn = current
        } catch is CancellationError { return }
        catch {
            value.checkIn = nil
            value.error = error.localizedDescription
        }
        // A disabled activity, or an unavailable check-in endpoint, need not
        // suppress a valid balance. Both operations still use the same binding.
        do {
            try requirePermission()
            let headers = try await auth.authorizedHeaders(for: bound)
            let reply = try await WorkBuddyAPI.reply(.credits, headers: headers, beforeSend: requirePermission)
            value.credits = try WorkBuddyCredits.parse(reply.success())
        } catch is CancellationError { return }
        catch {
            value.error = value.error ?? error.localizedDescription
            // Do not present a stale number as the result of this refresh.
            value.credits = nil
        }
        guard stillPermitted() else { return }
        snapshots[id] = value
    }
}
