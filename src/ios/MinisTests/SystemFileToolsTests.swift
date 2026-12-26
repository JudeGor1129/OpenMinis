import XCTest
@testable import Minis

final class SystemFileToolsTests: XCTestCase {
    func testSystemDiffIsBounded() {
        let old = (0..<30).map { "old\($0)" }.joined(separator: "\n")
        let new = (0..<30).map { "new\($0)" }.joined(separator: "\n")
        let diff = AIChatViewModel.boundedSystemDiff(old: old, new: new)
        XCTAssertLessThanOrEqual(diff.components(separatedBy: .newlines).count, 9)
        XCTAssertTrue(diff.contains("前 8 行"))
    }

    func testDirectHostWritesCannotBypassSystemConfirmation() {
        let denial = AIChatViewModel.hostWriteDenial(for: "/var/jb/var/tmp/test.txt", allowSystem: true)
        XCTAssertNotNil(denial)
        XCTAssertTrue(denial?.contains("system_file_write") == true)
        XCTAssertNil(AIChatViewModel.hostWriteDenial(for: "/var/mobile/Documents/test.txt", allowSystem: false))
    }

    func testIdentityDiagnosticsPreserveSpecificFailureAndIDs() {
        let result = SystemAccessEnvelope(value: [
            "ok": false, "code": "request_open_failed", "stage": "request_validation",
            "uid": 0, "euid": 0, "gid": 0, "egid": 0, "exit_code": 1
        ])
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.diagnosticSummary.contains("request_open_failed"))
        XCTAssertTrue(result.diagnosticSummary.contains("request_validation"))
        XCTAssertTrue(result.diagnosticSummary.contains("uid=0 euid=0 gid=0 egid=0"))
        let missing = SystemAccessEnvelope(value: ["ok": false])
        XCTAssertTrue(missing.diagnosticSummary.contains("uid=未返回"))
    }

    func testModesHaveDistinctChineseLabels() {
        XCTAssertEqual(SystemAccessMode.readonly.title, "只读")
        XCTAssertEqual(SystemAccessMode.limited.title, "有限写入")
        XCTAssertEqual(SystemAccessMode.expert.title, "专家写入")
    }

    @MainActor
    func testChangingBootstrapModeInvalidatesPinnedInFlightContext() {
        let defaults = UserDefaults.standard
        let key = SystemAccessBootstrapMode.preferenceKey
        let generationKey = "system.access.bootstrap_generation"
        let oldMode = defaults.object(forKey: key)
        let oldGeneration = defaults.object(forKey: generationKey)
        defer {
            if let oldMode { defaults.set(oldMode, forKey: key) } else { defaults.removeObject(forKey: key) }
            if let oldGeneration { defaults.set(oldGeneration, forKey: generationKey) } else { defaults.removeObject(forKey: generationKey) }
        }
        defaults.set(SystemAccessBootstrapMode.rootless.rawValue, forKey: key)
        let pinned = SystemAccessBootstrapContext.current
        SystemAccessBootstrapContext.invalidate()
        defaults.set(SystemAccessBootstrapMode.roothide.rawValue, forKey: key)
        XCTAssertNotEqual(pinned, SystemAccessBootstrapContext.current)
        XCTAssertEqual(pinned.mode, .rootless)
        XCTAssertEqual(SystemAccessBootstrapContext.current.mode, .roothide)
    }

    @MainActor
    func testSessionSystemAccessDefaultsOffAndPersistsPerSession() {
        let first = "ui-test-\(UUID().uuidString)"
        let second = "ui-test-\(UUID().uuidString)"
        let store = SessionSystemAccessStore.shared
        store.setMode(.disabled, for: first)
        store.setMode(.disabled, for: second)
        XCTAssertEqual(store.mode(for: first), .disabled)
        XCTAssertEqual(store.mode(for: second), .disabled)
        store.setMode(.readonly, for: first)
        XCTAssertEqual(store.mode(for: first), .readonly)
        XCTAssertEqual(store.mode(for: second), .disabled)
        store.setMode(.disabled, for: first)
        XCTAssertEqual(store.mode(for: first), .disabled)
        XCTAssertEqual(store.mode(for: "__new__draft"), .disabled)
    }
}
