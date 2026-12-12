import XCTest
@testable import RuntimeJITFixtures

final class RuntimeJITStatusTests: XCTestCase {
    func snapshot(_ state: UInt32 = 6, compiled: UInt32 = 1, requested: UInt32 = 1,
                  permitted: UInt32 = 1, initialized: UInt32 = 1, launch: UInt32 = 1,
                  next: UInt32 = 1) -> [String: NSNumber] {
        ["version": 1, "compiled": NSNumber(value: compiled), "requested": NSNumber(value: requested),
         "permitted": NSNumber(value: permitted), "initialized": NSNumber(value: initialized),
         "launchRequested": NSNumber(value: launch), "nextRequested": NSNumber(value: next),
         "state": NSNumber(value: state), "generatedSegments": 4, "codeBytes": 192]
    }
    func testReadyIsNotExecutionProof() {
        let s = RuntimeJITStatus(snapshot())
        XCTAssertTrue(s.valid); XCTAssertFalse(s.restartNeeded)
        XCTAssertEqual(s.statusKey, "Runtime JIT is ready; execution is not verified")
        XCTAssertEqual(s.generatedSegments, 4); XCTAssertEqual(s.codeBytes, 192)
    }
    func testToggleOffDoesNotFalsifyCurrentReady() {
        let s = RuntimeJITStatus(snapshot(next: 0))
        XCTAssertTrue(s.restartNeeded); XCTAssertEqual(s.state, .ready)
    }
    func testPendingBeforeFirstShellUsesLaunchSnapshot() {
        let s = RuntimeJITStatus(snapshot(0, requested: 0, permitted: 0, initialized: 0, launch: 0, next: 1))
        XCTAssertTrue(s.valid); XCTAssertTrue(s.restartNeeded); XCTAssertEqual(s.state, .notStarted)
    }
    func testNormalBuildNeverClaimsReady() {
        let s = RuntimeJITStatus(snapshot(2, compiled: 0, requested: 0, permitted: 0, launch: 0, next: 0))
        XCTAssertTrue(s.valid); XCTAssertFalse(s.compiled)
        XCTAssertEqual(s.statusKey, "Runtime JIT is not included in this build")
        XCTAssertFalse(RuntimeJITStatus(snapshot(compiled: 0)).valid)
    }
    func testUnknownMissingAndMalformedFailClosed() {
        XCTAssertFalse(RuntimeJITStatus([:]).valid)
        XCTAssertFalse(RuntimeJITStatus(snapshot(8)).valid)
        XCTAssertFalse(RuntimeJITStatus(snapshot(99)).valid)
        for key in snapshot().keys {
            var values = snapshot(); values.removeValue(forKey: key)
            XCTAssertFalse(RuntimeJITStatus(values).valid, key)
        }
        for key in ["compiled", "requested", "permitted", "initialized", "launchRequested", "nextRequested"] {
            var values = snapshot(); values[key] = 2
            XCTAssertFalse(RuntimeJITStatus(values).valid, key)
        }
        let malformed: [NSNumber] = [-1, 0.5, NSNumber(value: Double.nan), NSNumber(value: Double.infinity),
                                     NSDecimalNumber(string: "18446744073709551616")]
        for key in ["generatedSegments", "codeBytes"] {
            for bad in malformed {
                var values = snapshot(); values[key] = bad
                XCTAssertFalse(RuntimeJITStatus(values).valid, key)
            }
        }
    }
    func testCounterIntegerBoundaries() {
        for key in ["generatedSegments", "codeBytes"] {
            for good in [UInt64(0), UInt64(1), UInt64(Int64.max), UInt64.max] {
                var values = snapshot(); values[key] = NSNumber(value: good)
                let parsed = RuntimeJITStatus(values)
                XCTAssertTrue(parsed.valid, key)
                XCTAssertEqual(key == "generatedSegments" ? parsed.generatedSegments : parsed.codeBytes, good)
            }
            for bad in [NSDecimalNumber(string: "18446744073709551615.5"),
                        NSDecimalNumber(string: "18446744073709551617"),
                        NSDecimalNumber(string: "-18446744073709551616")] {
                var values = snapshot(); values[key] = bad
                XCTAssertFalse(RuntimeJITStatus(values).valid, key)
            }
        }
    }
    func testMalformedVersionAndStateFailClosed() {
        let versions: [NSNumber] = [0, 2, 0.5, NSNumber(value: Double.nan), NSNumber(value: Double.infinity)]
        for bad in versions {
            var values = snapshot(); values["version"] = bad
            XCTAssertFalse(RuntimeJITStatus(values).valid)
        }
        let states: [NSNumber] = [-1, 0.5, 8, NSNumber(value: UInt64.max),
                                   NSNumber(value: Double.nan), NSNumber(value: Double.infinity)]
        for bad in states {
            var values = snapshot(); values["state"] = bad
            XCTAssertFalse(RuntimeJITStatus(values).valid)
        }
    }
    func testReadyRequiresEveryGate() {
        for v in [snapshot(requested: 0), snapshot(permitted: 0), snapshot(initialized: 0)] {
            XCTAssertFalse(RuntimeJITStatus(v).valid)
        }
    }
    func testAllSupportedStatesAreDistinct() {
        let rows = [snapshot(0, requested:0, permitted:0, initialized:0),
                    snapshot(1,requested:0,permitted:0), snapshot(2,compiled:0),
                    snapshot(3,permitted:0), snapshot(4), snapshot(5), snapshot(6), snapshot(7)]
        let parsed = rows.map(RuntimeJITStatus.init)
        XCTAssertTrue(parsed.allSatisfy(\.valid)); XCTAssertEqual(Set(parsed.map(\.statusKey)).count, 8)
    }
}
