import Foundation
import CoreFoundation

struct WorkBuddyCreditAmount: Equatable {
    let total: Decimal
    let used: Decimal
    let remaining: Decimal
    static let zero = WorkBuddyCreditAmount(total: 0, used: 0, remaining: 0)
    func adding(_ other: Self) -> Self {
        .init(total: total + other.total, used: used + other.used, remaining: remaining + other.remaining)
    }
}

struct WorkBuddyCredits: Equatable {
    let plan: WorkBuddyCreditAmount?
    let extra: WorkBuddyCreditAmount?
    let total: WorkBuddyCreditAmount

    /// Verified: /billing/meter/get-user-resource-summary returns Packages with
    /// CycleTotalCapacity/CycleUsedCapacity/CycleRemainCapacity in credits.
    /// Missing fields are not zero. Unknown plan classification stays unknown.
    static func parse(_ response: [String: Any]) throws -> Self {
        guard WorkBuddyAPI.code(in: response) == 0,
              let data = response["data"] as? [String: Any],
              let packages = data["Packages"] as? [[String: Any]] else { throw WorkBuddyDataError.invalidCredits }
        let subscription = data["SubscriptionPackageCode"] as? String ?? ""
        var plan = WorkBuddyCreditAmount.zero
        var extra = WorkBuddyCreditAmount.zero
        var foundPlan = false
        for item in packages {
            guard let code = item["PackageCode"] as? String, !code.isEmpty,
                  let total = WorkBuddyNumber.decimal(item["CycleTotalCapacity"]),
                  let used = WorkBuddyNumber.decimal(item["CycleUsedCapacity"]),
                  let remaining = WorkBuddyNumber.decimal(item["CycleRemainCapacity"]) else { throw WorkBuddyDataError.invalidCredits }
            let amount = WorkBuddyCreditAmount(total: total, used: used, remaining: remaining)
            if !subscription.isEmpty && code == subscription {
                plan = plan.adding(amount)
                foundPlan = true
            } else { extra = extra.adding(amount) }
        }
        let aggregate = plan.adding(extra)
        guard !aggregate.total.isNaN, !aggregate.used.isNaN, !aggregate.remaining.isNaN else { throw WorkBuddyDataError.invalidCredits }
        return .init(plan: foundPlan ? plan : nil, extra: foundPlan ? extra : nil, total: aggregate)
    }
}

struct WorkBuddyCheckInStatus: Equatable {
    let active: Bool
    let checkedIn: Bool
    let credit: Decimal?
    static func parse(_ response: [String: Any]) throws -> Self {
        guard WorkBuddyAPI.code(in: response) == 0,
              let data = response["data"] as? [String: Any],
              let active = bool(data["active"]) else { throw WorkBuddyDataError.invalidCheckIn }
        guard active else { return .init(active: false, checkedIn: false, credit: nil) }
        guard let checked = bool(data["today_checked_in"]) else { throw WorkBuddyDataError.invalidCheckIn }
        return .init(active: true, checkedIn: checked, credit: WorkBuddyNumber.decimal(data["today_credit"]))
    }
    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

/// Read-only compatibility for the China plugin billing endpoints. Prefer the
/// v2 activity status used by the inspected check-in clients; only an explicitly
/// unsupported route may fall back to the v2 legacy status, never an inactive one.
enum WorkBuddyCheckInReader {
    enum Source: Equatable {
        case activity, legacy

        var route: WorkBuddyAPI.Route {
            switch self {
            case .activity: return .checkInActivityStatus
            case .legacy: return .checkInStatus
            }
        }
    }
    struct Reading: Equatable {
        let status: WorkBuddyCheckInStatus
        let source: Source
    }

    @MainActor
    static func read(source: Source? = nil,
                     fetch: @MainActor (WorkBuddyAPI.Route) async throws -> WorkBuddyAPI.Reply) async throws -> Reading {
        try Task.checkCancellation()
        let selected = source ?? .activity
        let response = try await fetch(selected.route)
        try Task.checkCancellation()
        // Fallback is deployment compatibility only. Never search the alternate
        // endpoint for a more permissive result after inactive/401/403/429,
        // malformed data, network errors, or a business rejection.
        if source == nil && response.isUnsupportedRoute {
            let alternate = try await fetch(Source.legacy.route)
            try Task.checkCancellation()
            return Reading(status: try WorkBuddyCheckInStatus.parse(alternate.success()), source: .legacy)
        }
        return Reading(status: try WorkBuddyCheckInStatus.parse(response.success()), source: selected)
    }
}

/// Pure UI projection of the existing domestic check-in contract. It never
/// refreshes, claims, or infers eligibility from the balance or reward amount.
struct WorkBuddyCheckInPresentation {
    enum State: Equatable {
        case querying, unknown, failed, inactive, checkedIn, providerDisabled, available
    }

    let state: State
    private let credit: Decimal?
    var canClaim: Bool { state == .available }
    // A disabled provider or invalid status must not block the read-only recovery path.
    var canRefresh: Bool { state != .querying }

    init(status: WorkBuddyCheckInStatus?, isBusy: Bool, isEnabled: Bool, error: String?) {
        credit = status?.credit
        if isBusy { state = .querying }
        else if status?.checkedIn == true { state = .checkedIn }
        else if let status = status, !status.active { state = .inactive }
        // Snapshot.error is shared with credit reads. Only this known local
        // check-in error invalidates an otherwise valid, unclaimed status (cooldown).
        // Arbitrary credit refresh errors must not become check-in failures.
        else if error == WorkBuddyDataError.checkInFailed.localizedDescription { state = .failed }
        else if status == nil { state = error == nil ? .unknown : .failed }
        else if !isEnabled { state = .providerDisabled }
        else { state = .available }
    }

    var buttonTitle: String {
        switch state {
        case .querying: return AppLocalized("Checking check-in status…")
        case .unknown: return AppLocalized("Check-in status unknown")
        case .failed: return AppLocalized("Check-in not confirmed")
        case .inactive: return AppLocalized("Check-in unavailable")
        case .checkedIn: return AppLocalized("Checked in today")
        case .providerDisabled: return AppLocalized("Enable provider to check in")
        case .available: return AppLocalized("Daily check-in")
        }
    }

    var message: String {
        switch state {
        case .querying:
            return AppLocalized("Checking today's check-in status. Please wait.")
        case .unknown:
            return AppLocalized("Refresh to check today's check-in status.")
        case .failed:
            // The shared store does not tell us whether a claim was dispatched.
            // Do not assert that a request was sent, failed, or is safe to retry.
            return AppLocalized("Could not confirm the check-in status or result. Refresh the status before trying again.")
        case .inactive:
            return AppLocalized("The provider reports that check-in is inactive. No claim will be sent while it is inactive. Refresh later to check again.")
        case .checkedIn:
            if let credit = credit {
                return String(format: AppLocalized("Checked in today (+%@ credits)"), WorkBuddyNumber.display(credit))
            }
            return AppLocalized("Checked in today")
        case .providerDisabled:
            return AppLocalized("This provider is disabled. Refresh is still available; enable it before checking in.")
        case .available:
            return AppLocalized("Not checked in today")
        }
    }
}

enum WorkBuddyNumber {
    static func decimal(_ value: Any?) -> Decimal? {
        let text: String
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            text = number.stringValue
        } else if let string = value as? String { text = string } else { return nil }
        guard text.range(of: "\\A[0-9]+(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\\z", options: .regularExpression) != nil,
              let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              !number.isNaN, number >= 0 else { return nil }
        return number
    }
    static func display(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 8
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "—"
    }
}

enum WorkBuddyDataError: LocalizedError {
    case invalidCredits, invalidCheckIn, checkInFailed
    var errorDescription: String? {
        switch self {
        case .invalidCredits: return AppLocalized("WorkBuddy did not return valid credits. No balance was estimated.")
        case .invalidCheckIn: return AppLocalized("WorkBuddy check-in status is unavailable. Try refreshing later.")
        case .checkInFailed: return AppLocalized("WorkBuddy did not confirm check-in. Refresh the status before trying again.")
        }
    }
}
