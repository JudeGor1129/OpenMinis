import Foundation
import XCTest
@testable import Minis

final class RecentSessionWindowTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func testMidnightAndExpiry() {
        let now = Date(timeIntervalSince1970: 86_400 + 60)
        let beforeMidnight = now.addingTimeInterval(-90)
        let expiring = now.addingTimeInterval(-43_199)
        let expired = now.addingTimeInterval(-43_200)
        let window = RecentSessionWindow([expired, beforeMidnight, expiring], now: now, calendar: utc)
        XCTAssertTrue(window.contains(beforeMidnight))
        XCTAssertTrue(window.contains(expiring))
        XCTAssertTrue(window.contains(now))
        XCTAssertFalse(window.contains(expired))
        XCTAssertFalse(window.contains(now.addingTimeInterval(1)))
        XCTAssertEqual(window.nextChange, now.addingTimeInterval(1))
        let next = RecentSessionWindow([expiring], now: now.addingTimeInterval(1), calendar: utc)
        XCTAssertFalse(next.contains(expiring))
        XCTAssertEqual(next.nextChange, Date(timeIntervalSince1970: 172_800))
    }

    func testWakeForClockSkewAndMidnight() {
        let now = Date(timeIntervalSince1970: 86_350)
        let future = now.addingTimeInterval(4)
        XCTAssertEqual(RecentSessionWindow([future], now: now, calendar: utc).nextChange, future)
        XCTAssertEqual(RecentSessionWindow([now], now: now, calendar: utc).nextChange, Date(timeIntervalSince1970: 86_400))
    }

    func testOnlyHidePinnedDuringNormalBrowsing() {
        for selecting in [false, true] {
            for searching in [false, true] {
                XCTAssertFalse(RecentSessionWindow.hidePinned(collapsed: false, selecting: selecting, searching: searching))
                XCTAssertEqual(RecentSessionWindow.hidePinned(collapsed: true, selecting: selecting, searching: searching), !selecting && !searching)
            }
        }
    }

    func testNewCategoryIconsAreDistinct() {
        let names = ["bug", "review", "devops", "device", "agent"].map { sessionCategoryIcon(for: $0).systemName }
        XCTAssertEqual(Set(names).count, 5)
        XCTAssertFalse(names.contains(sessionCategoryIcon(for: nil).systemName))
    }
}
