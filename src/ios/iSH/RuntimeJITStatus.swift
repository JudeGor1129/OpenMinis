import Foundation

/// Versioned snapshot from the additive iSH API; never infers execution from a switch.
struct RuntimeJITStatus: Equatable {
    enum State: UInt32 { case notStarted, disabled, buildDisabled, permissionDenied, starting, unavailable, ready, environmentDisabled }
    let valid: Bool
    let compiled: Bool
    let requested: Bool
    let permitted: Bool
    let initialized: Bool
    let launchRequested: Bool
    let nextRequested: Bool
    let state: State?
    let generatedSegments: UInt64
    let codeBytes: UInt64

    init(_ values: [String: NSNumber]) {
        func flag(_ name: String) -> Bool? {
            guard let n = values[name], n == 0 || n == 1 else { return nil }
            return n == 1
        }
        let compiled = flag("compiled"), requested = flag("requested")
        let permitted = flag("permitted"), initialized = flag("initialized")
        let launch = flag("launchRequested"), next = flag("nextRequested")
        let rawState = values["state"]
        let state = rawState.flatMap { n -> State? in
            guard n.doubleValue.isFinite, n.int64Value >= 0, n.int64Value <= 7,
                  n == NSNumber(value: n.int64Value) else { return nil }
            return State(rawValue: n.uint32Value)
        }
        func counter(_ name: String) -> UInt64? {
            guard let n = values[name], n.doubleValue.isFinite, n.compare(0) != .orderedAscending,
                  n == NSNumber(value: n.uint64Value) else { return nil }
            return n.uint64Value
        }
        let segments = counter("generatedSegments"), bytes = counter("codeBytes")
        var valid = values["version"] == 1 && compiled != nil && requested != nil && permitted != nil && initialized != nil && launch != nil && next != nil && state != nil
        valid = valid && segments != nil && bytes != nil
        if state == .ready {
            valid = valid && compiled == true && requested == true && permitted == true && initialized == true
        }
        if state == .notStarted { valid = valid && initialized == false }
        else { valid = valid && initialized == true }
        self.valid = valid
        self.compiled = valid && compiled == true
        self.requested = valid && requested == true
        self.permitted = valid && permitted == true
        self.initialized = valid && initialized == true
        self.launchRequested = launch == true
        self.nextRequested = next == true
        self.state = valid ? state : nil
        self.generatedSegments = valid ? (segments ?? 0) : 0
        self.codeBytes = valid ? (bytes ?? 0) : 0
    }

    var restartNeeded: Bool {
        valid && nextRequested != (initialized ? requested : launchRequested)
    }
    var statusKey: String {
        guard valid else { return "Runtime JIT status unavailable" }
        guard compiled else { return "Runtime JIT is not included in this build" }
        switch state {
        case .notStarted: return "Runtime JIT has not initialized"
        case .disabled: return "Runtime JIT is off for this launch"
        case .buildDisabled: return "Runtime JIT is not included in this build"
        case .permissionDenied: return "Runtime JIT permission was not confirmed at startup"
        case .starting: return "Runtime JIT is initializing"
        case .unavailable: return "Runtime JIT initialization failed; fallback retained"
        case .ready: return "Runtime JIT is ready; execution is not verified"
        case .environmentDisabled: return "Runtime JIT is restricted by the launch environment"
        case nil: return "Runtime JIT status unavailable"
        }
    }
}
