import Foundation

@main
struct HeavyToolAdmissionChecks {
    static func main() async throws {
        checkClassification()
        try await checkCapacityAndFIFO()
        try await checkPressureRecovery()
        try await checkCancellationAndTimeout()
        print("HeavyToolAdmission Foundation checks passed")
    }

    private static func checkClassification() {
        let heavyShell: [String: Any] = ["command": "swift build"]
        let lightShell: [String: Any] = ["command": "echo hello"]
        let lightPython: [String: Any] = ["command": "python3 -c 'print(2 + 2)' "]
        let heavyPython: [String: Any] = ["command": "python3 -c 'import numpy; run_simulation()'"]
        let lightGit: [String: Any] = ["command": "git status --short"]
        let heavyGit: [String: Any] = ["command": "git gc --aggressive"]

        expect(HeavyToolAdmission.isHeavy(toolName: "shell_execute", arguments: heavyShell), "compiler work")
        expect(!HeavyToolAdmission.isHeavy(toolName: "shell_execute", arguments: lightShell), "ordinary shell")
        expect(!HeavyToolAdmission.isHeavy(toolName: "shell_execute", arguments: lightPython), "ordinary Python")
        expect(HeavyToolAdmission.isHeavy(toolName: "shell_execute", arguments: heavyPython), "explicit compute Python")
        expect(!HeavyToolAdmission.isHeavy(toolName: "shell_execute", arguments: lightGit), "ordinary Git")
        expect(HeavyToolAdmission.isHeavy(toolName: "shell_execute", arguments: heavyGit), "Git maintenance")
        expect(HeavyToolAdmission.isHeavy(toolName: "transcode_video", arguments: [:]), "video tool")
        expect(HeavyToolAdmission.isHeavy(toolName: "extract_archive", arguments: [:]), "archive tool")
    }

    private static func checkCapacityAndFIFO() async throws {
        let gate = HeavyToolAdmission(maxConcurrentHeavy: 2, waitTimeoutSeconds: 2, observeSystemSignals: false)
        let firstPermit = try await gate.acquire()
        let secondPermit = try await gate.acquire()
        let firstWaiter = Task { try await gate.acquire() }
        expect(await awaitEventually { gate.waitingCountForTesting == 1 }, "first waiter queued")
        let secondWaiter = Task { try await gate.acquire() }
        expect(await awaitEventually { gate.waitingCountForTesting == 2 }, "second waiter queued")

        firstPermit.release()
        let thirdPermit = try await firstWaiter.value
        expect(gate.activeCountForTesting == 2, "cap remains two")
        thirdPermit.release()
        let fourthPermit = try await secondWaiter.value
        expect(gate.activeCountForTesting == 2, "FIFO successor granted")
        fourthPermit.release()
        secondPermit.release()
        expect(gate.activeCountForTesting == 0, "all permits released")
    }

    private static func checkPressureRecovery() async throws {
        let gate = HeavyToolAdmission(maxConcurrentHeavy: 2, waitTimeoutSeconds: 2, observeSystemSignals: false)
        gate.updateMemoryPressure(.warning)
        let first = try await gate.acquire()
        let warningWaiter = Task { try await gate.acquire() }
        expect(await awaitEventually { gate.waitingCountForTesting == 1 }, "warning reduces capacity")
        first.release()
        let second = try await warningWaiter.value

        gate.updateMemoryPressure(.critical)
        let criticalWaiter = Task { try await gate.acquire() }
        expect(await awaitEventually { gate.waitingCountForTesting == 1 }, "critical pauses admission")
        second.release()
        expect(gate.activeCountForTesting == 0, "critical holds next task")
        gate.updateMemoryPressure(.normal)
        let third = try await criticalWaiter.value
        third.release()

        gate.updateThermalLevel(.elevated)
        let hotFirst = try await gate.acquire()
        let hotWaiter = Task { try await gate.acquire() }
        expect(await awaitEventually { gate.waitingCountForTesting == 1 }, "thermal state reduces capacity")
        hotFirst.release()
        let hotSecond = try await hotWaiter.value
        hotSecond.release()
        gate.updateThermalLevel(.nominal)
    }

    private static func checkCancellationAndTimeout() async throws {
        let gate = HeavyToolAdmission(maxConcurrentHeavy: 1, waitTimeoutSeconds: 2, observeSystemSignals: false)
        let held = try await gate.acquire()
        let cancelledWaiter = Task { try await gate.acquire() }
        expect(await awaitEventually { gate.waitingCountForTesting == 1 }, "cancel test queued")
        cancelledWaiter.cancel()
        do {
            let unexpected = try await cancelledWaiter.value
            unexpected.release()
            fatalError("cancelled waiter unexpectedly acquired")
        } catch is CancellationError { }
        expect(await awaitEventually { gate.waitingCountForTesting == 0 }, "cancel removes waiter")
        held.release()
        let afterCancel = try await gate.acquire()
        afterCancel.release()

        let timedGate = HeavyToolAdmission(maxConcurrentHeavy: 0, waitTimeoutSeconds: 0.03, observeSystemSignals: false)
        do {
            let unexpected = try await timedGate.acquire()
            unexpected.release()
            fatalError("timed-out waiter unexpectedly acquired")
        } catch HeavyToolAdmission.AdmissionError.timedOut { }
        expect(timedGate.waitingCountForTesting == 0, "timeout removes waiter")
        expect(timedGate.activeCountForTesting == 0, "timeout leaks no permit")
    }

    private static func awaitEventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return condition()
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition { fatalError("FAILED: \(message)") }
    }
}
