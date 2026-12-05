import Foundation
import XCTest
@testable import ProtocolLifetimeFixture

/// Synthetic resources only: no credentials, live sessions or remote servers.
final class ProtocolLoadLifetimeTests: XCTestCase {
    private final class Events {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ value: String) { lock.lock(); defer { lock.unlock() }; values.append(value) }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
        func resources() -> ProtocolLoadLifetime.Resources {
            add("create")
            return .init(resume: { self.add("resume") }, cancel: { self.add("cancel") }, finish: { self.add("finish") })
        }
    }

    func testCancelBeforeStartRejectsLateAuthAndCallbacks() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.stop()
        XCTAssertFalse(gate.start { events.resources() })
        XCTAssertFalse(gate.deliver { events.add("data") })
        gate.complete { events.add("terminal") }
        XCTAssertEqual(events.all, [])
    }

    func testNormalCompletionAndStartAreExactlyOnce() {
        let gate = ProtocolLoadLifetime(), events = Events()
        XCTAssertTrue(gate.start { events.resources() })
        XCTAssertFalse(gate.start { events.resources() })
        XCTAssertTrue(gate.deliver { events.add("data") })
        gate.complete { events.add("terminal") }
        gate.complete { events.add("duplicate") }
        gate.stop()
        XCTAssertFalse(gate.deliver { events.add("late") })
        XCTAssertEqual(events.all, ["create", "resume", "data", "terminal", "finish"])
    }

    func testActiveCancellationDropsAllLateDelegateEvents() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.start { events.resources() }
        gate.stop(); gate.stop()
        for value in ["response", "data", "redirect"] {
            XCTAssertFalse(gate.deliver { events.add(value) })
        }
        gate.complete { events.add("terminal") }
        XCTAssertEqual(events.all, ["create", "resume", "cancel"])
    }

    func testEarlyFailureDoesNotCreateSession() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.complete { events.add("auth-error") }
        XCTAssertFalse(gate.start { events.resources() })
        gate.stop()
        XCTAssertEqual(events.all, ["auth-error"])
    }

    func testReentrantStopDefersCleanupUntilOutermostUnlock() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.start {
            .init(resume: {}, cancel: {
                events.add("cleanup")
                let probe = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { _ = gate.isOpen; probe.signal() }
                XCTAssertEqual(probe.wait(timeout: .now() + 2), .success, "cleanup must be outside the callback lock")
            }, finish: { XCTFail("cancel is not finish") })
        }
        XCTAssertTrue(gate.deliver {
            events.add("callback")
            gate.stop()
            XCTAssertFalse(gate.isOpen)
            XCTAssertFalse(gate.deliver { XCTFail("reentrant late data") })
            XCTAssertEqual(events.all, ["callback"])
            events.add("returning")
        })
        XCTAssertEqual(events.all, ["callback", "returning", "cleanup"])
    }

    func testReentrantTerminalCallbackCannotDeliverOrCancelAgain() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.start { events.resources() }
        gate.complete {
            events.add("terminal")
            gate.stop()
            gate.complete { XCTFail("duplicate terminal") }
            XCTAssertFalse(gate.deliver { XCTFail("nested data after terminal") })
        }
        XCTAssertEqual(events.all, ["create", "resume", "terminal", "finish"])
    }

    func testStopDuringResourceFactoryCancelsWithoutResume() {
        let gate = ProtocolLoadLifetime(), events = Events()
        XCTAssertFalse(gate.start {
            let resource = events.resources()
            gate.stop()
            return resource
        })
        XCTAssertEqual(events.all, ["create", "cancel"])
    }

    func testConcurrentCompletionAndStopHaveOneOwner() {
        for _ in 0..<200 {
            let gate = ProtocolLoadLifetime(), events = Events()
            gate.start { events.resources() }
            DispatchQueue.concurrentPerform(iterations: 3) { index in
                if index == 0 { gate.stop() }
                else if index == 1 { gate.complete { events.add("terminal") } }
                else { gate.deliver { events.add("data") } }
            }
            let result = events.all
            XCTAssertEqual(result.filter { $0 == "cancel" || $0 == "finish" }.count, 1)
            XCTAssertEqual(result.filter { $0 == "terminal" }.count, result.contains("finish") ? 1 : 0)
            if let terminal = result.firstIndex(of: "terminal"), let data = result.firstIndex(of: "data") {
                XCTAssertLessThan(data, terminal)
            }
        }
    }

    func testStopReturnsWhileAdmittedCallbackDrains() {
        let gate = ProtocolLoadLifetime(), events = Events()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        gate.start { events.resources() }
        DispatchQueue.global().async {
            gate.deliver { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            finished.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async { gate.stop(); stopped.signal() }
        // The old assertion expected stop to BLOCK here, which is precisely
        // the reviewed cross-thread wait-cycle defect. Cancellation now closes
        // admission immediately, but must NOT tear down the active callback.
        let cancellation = stopped.wait(timeout: .now() + .milliseconds(200))
        XCTAssertEqual(cancellation, .success)
        if cancellation == .success {
            XCTAssertFalse(gate.isOpen)
            XCTAssertFalse(gate.deliver { events.add("late") })
            XCTAssertEqual(events.all, ["create", "resume"])
        }
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        if cancellation != .success { _ = stopped.wait(timeout: .now() + 2) }
        XCTAssertFalse(gate.isOpen)
        XCTAssertEqual(events.all, ["create", "resume", "cancel"])
    }

    func testIndependentRequestsDoNotShareALock() {
        let first = ProtocolLoadLifetime(), second = ProtocolLoadLifetime()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0), independent = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            first.deliver { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            finished.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async { second.deliver { independent.signal() } }
        XCTAssertEqual(independent.wait(timeout: .now() + 2), .success)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    }
}

extension ProtocolLoadLifetimeTests {
    func testResourceCapturesAreReleasedOnBothTerminalPaths() {
        final class ResourceOwner { func touch() {} }
        for cancel in [false, true] {
            let gate = ProtocolLoadLifetime()
            weak var weakOwner: ResourceOwner?
            gate.start {
                let owner = ResourceOwner()
                weakOwner = owner
                return .init(resume: { owner.touch() }, cancel: { owner.touch() }, finish: { owner.touch() })
            }
            XCTAssertNotNil(weakOwner)
            if cancel { gate.stop() } else { gate.complete {} }
            XCTAssertNil(weakOwner, "lifetime must not retain resources after termination")
        }
    }

    func testReentrantStopDuringResumeCleansExactlyOnce() {
        let gate = ProtocolLoadLifetime()
        var events: [String] = []
        gate.start {
            .init(resume: { events.append("resume"); gate.stop(); events.append("resumed") },
                  cancel: { events.append("cancel") }, finish: { XCTFail("unexpected finish") })
        }
        gate.stop()
        XCTAssertEqual(events, ["resume", "resumed", "cancel"])
    }
}

extension ProtocolLoadLifetimeTests {
    func testCallbackCanWaitForCrossThreadStopWithoutDeadlock() {
        let gate = ProtocolLoadLifetime(), events = Events()
        let stopped = DispatchSemaphore(value: 0)
        gate.start { events.resources() }
        XCTAssertTrue(gate.deliver {
            DispatchQueue.global().async { gate.stop(); stopped.signal() }
            XCTAssertEqual(stopped.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(events.all, ["create", "resume"], "resources must survive the admitted callback")
            events.add("callback-return")
        })
        XCTAssertEqual(events.all, ["create", "resume", "callback-return", "cancel"])
    }

    func testTerminalCanWaitForCrossThreadStopWithoutDeadlock() {
        let gate = ProtocolLoadLifetime(), events = Events()
        let stopped = DispatchSemaphore(value: 0)
        gate.start { events.resources() }
        gate.complete {
            events.add("terminal")
            DispatchQueue.global().async { gate.stop(); stopped.signal() }
            XCTAssertEqual(stopped.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(events.all, ["create", "resume", "terminal"])
        }
        XCTAssertEqual(events.all, ["create", "resume", "terminal", "finish"])
    }

    func testFactoryCanWaitForCrossThreadStopWithoutDeadlock() {
        let gate = ProtocolLoadLifetime(), events = Events()
        let stopped = DispatchSemaphore(value: 0)
        XCTAssertFalse(gate.start {
            let resource = events.resources()
            DispatchQueue.global().async { gate.stop(); stopped.signal() }
            XCTAssertEqual(stopped.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(events.all, ["create"])
            return resource
        })
        XCTAssertEqual(events.all, ["create", "cancel"])
    }

    func testResumeCanWaitForCrossThreadStopWithoutDeadlock() {
        let gate = ProtocolLoadLifetime(), events = Events()
        let stopped = DispatchSemaphore(value: 0)
        XCTAssertTrue(gate.start {
            .init(resume: {
                events.add("resume")
                DispatchQueue.global().async { gate.stop(); stopped.signal() }
                XCTAssertEqual(stopped.wait(timeout: .now() + 2), .success)
                XCTAssertEqual(events.all, ["resume"])
                events.add("resume-return")
            }, cancel: { events.add("cancel") }, finish: { XCTFail("cancel must not finish") })
        })
        XCTAssertEqual(events.all, ["resume", "resume-return", "cancel"])
    }

    func testCompletionDefersTerminalUntilAdmittedCallbackReturns() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.start { events.resources() }
        gate.deliver {
            events.add("data-start")
            gate.complete { events.add("terminal") }
            XCTAssertFalse(gate.isOpen)
            XCTAssertFalse(gate.deliver { XCTFail("data after completion admission") })
            XCTAssertEqual(events.all, ["create", "resume", "data-start"])
            events.add("data-return")
        }
        XCTAssertEqual(events.all, ["create", "resume", "data-start", "data-return", "terminal", "finish"])
    }

    func testStopSuppressesQueuedTerminalBeforeItIsAdmitted() {
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.start { events.resources() }
        gate.deliver {
            gate.complete { XCTFail("queued terminal must be cancelled") }
            gate.stop()
            gate.complete { XCTFail("duplicate completion after stop") }
            XCTAssertEqual(events.all, ["create", "resume"])
            events.add("callback-return")
        }
        XCTAssertEqual(events.all, ["create", "resume", "callback-return", "cancel"])
    }

    func testCompletionDuringFactoryCancelsUnresumedResource() {
        let gate = ProtocolLoadLifetime(), events = Events()
        XCTAssertFalse(gate.start {
            let resource = events.resources()
            gate.complete { events.add("terminal") }
            XCTAssertEqual(events.all, ["create"])
            return resource
        })
        gate.stop()
        XCTAssertEqual(events.all, ["create", "terminal", "cancel"], "never finishTasksAndInvalidate an unresumed task")
    }

    func testCancelledTerminalCaptureIsDestroyedOutsideStateLock() {
        final class Owner {
            let onDestroy: () -> Void
            init(_ action: @escaping () -> Void) { onDestroy = action }
            func touch() {}
            deinit { onDestroy() }
        }
        let gate = ProtocolLoadLifetime(), events = Events()
        gate.start { events.resources() }
        gate.deliver {
            var owner: Owner? = Owner {
                let checked = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { _ = gate.isOpen; checked.signal() }
                XCTAssertEqual(checked.wait(timeout: .now() + 2), .success)
                events.add("destroyed")
            }
            weak var weakOwner = owner
            gate.complete { [captured = owner!] in captured.touch(); XCTFail("cancelled terminal") }
            owner = nil
            XCTAssertNotNil(weakOwner)
            gate.stop()
            XCTAssertNil(weakOwner)
            XCTAssertEqual(events.all, ["create", "resume", "destroyed"])
        }
        XCTAssertEqual(events.all, ["create", "resume", "destroyed", "cancel"])
    }
}

extension ProtocolLoadLifetimeTests {
    func testProductionOAuthDropsDelayedFailureAfterStop() {
        let result = ProtocolAdapterFixture.delayedOAuth(stopBeforeResolution: true)
        XCTAssertEqual(result.fetchCount, 1)
        XCTAssertTrue(result.resolutionReturned)
        XCTAssertTrue(result.duplicateRejected)
        XCTAssertEqual(result.events, [])
    }

    func testProductionOAuthDropsDelayedSuccessAfterStop() {
        let result = ProtocolAdapterFixture.delayedOAuth(stopBeforeResolution: true, success: true)
        XCTAssertEqual(result.fetchCount, 1)
        XCTAssertTrue(result.resolutionReturned)
        XCTAssertTrue(result.duplicateRejected)
        XCTAssertEqual(result.events, [])
    }

    func testProductionOAuthForwardsDelayedFailureExactlyOnce() {
        let result = ProtocolAdapterFixture.delayedOAuth(stopBeforeResolution: false)
        XCTAssertEqual(result.fetchCount, 1)
        XCTAssertTrue(result.resolutionReturned)
        XCTAssertTrue(result.duplicateRejected)
        XCTAssertEqual(result.events, ["error"])
    }

    func testProductionOAuthMissingProviderRespectsTerminalAndCancellation() {
        XCTAssertEqual(ProtocolAdapterFixture.missingOAuthProvider(stopFirst: false), ["error"])
        XCTAssertEqual(ProtocolAdapterFixture.missingOAuthProvider(stopFirst: true), [])
    }

    func testProductionAdaptersRejectAllCallbacksAfterStop() {
        for name in ["oauth", "eager", "dual"] {
            let result = ProtocolAdapterFixture.exercise(name, stopFirst: true)
            XCTAssertEqual(result.events, [], name)
            XCTAssertEqual(result.dispositions, [.cancel], name)
        }
    }
    func testProductionAdaptersForwardOneTerminalEvent() {
        for name in ["oauth", "eager", "dual"] {
            let result = ProtocolAdapterFixture.exercise(name, stopFirst: false)
            XCTAssertEqual(result.events, ["response", "data", "finish"], name)
            XCTAssertEqual(result.dispositions, [.allow], name)
        }
    }
    func testProductionResponseReentrantStopCancelsDisposition() {
        for name in ["oauth", "eager", "dual"] {
            let result = ProtocolAdapterFixture.exercise(name, stopFirst: false, stopOnResponse: true)
            XCTAssertEqual(result.events, ["response"], name)
            XCTAssertEqual(result.dispositions, [.cancel], name)
        }
    }
    func testProductionAdaptersDoNotConvertFailureIntoSuccess() {
        for name in ["oauth", "eager", "dual"] {
            let result = ProtocolAdapterFixture.exercise(name, stopFirst: false, error: true)
            XCTAssertEqual(result.events, ["response", "data", "error"], name)
        }
    }
}
