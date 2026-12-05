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
