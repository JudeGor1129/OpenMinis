import XCTest
@testable import Minis

@MainActor
final class ChatToolDisplayTests: XCTestCase {
    func testSingleCallStillHasAnExpansionButtonAfterCompletion() {
        let call = AssistantBlock(kind: .browserTool(action: ""), content: "", toolStatus: .failed(message: ""))
        let message = ChatMessage(role: .assistant, content: "", blocks: [call])
        let turn = ChatToolTurn.shared(for: message)
        XCTAssertEqual(turn.row(for: call.id, active: true).disclosureCount, 0)
        XCTAssertEqual(turn.row(for: call.id, active: false).disclosureCount, 1)
        turn.toggle(active: false)
        XCTAssertTrue(turn.row(for: call.id, active: false).showsCall)
    }

    func testLiveWindowAndCompletion() {
        let message = ChatMessage(role: .assistant, content: "")
        let turn = ChatToolTurn.shared(for: message)
        var calls: [AssistantBlock] = []
        func visible(_ active: Bool) -> [UUID] {
            calls.filter { turn.row(for: $0.id, active: active).showsCall }.map(\.id)
        }
        for kind in [AssistantBlockKind.text, .thinking, .info, .text, .thinking] {
            let call = AssistantBlock(kind: .fileReadTool(path: ""), content: "")
            calls.append(call)
            message.blocks += [call, AssistantBlock(kind: kind, content: "x")]
            XCTAssertEqual(visible(true), calls.suffix(3).map(\.id))
            let counts = calls.map { turn.row(for: $0.id, active: true).disclosureCount }
            XCTAssertEqual(counts.first, max(0, calls.count - 3))
            XCTAssertTrue(counts.dropFirst().allSatisfy { $0 == 0 })
            XCTAssertTrue(visible(false).isEmpty)
        }
        turn.toggle(active: true)
        XCTAssertEqual(visible(true), calls.map(\.id))
        XCTAssertTrue(visible(false).isEmpty)
        XCTAssertEqual(turn.row(for: calls[0].id, active: false).disclosureCount, 5)
        turn.toggle(active: false)
        XCTAssertTrue(ChatToolTurn.shared(for: message) === turn)
        XCTAssertEqual(visible(false), calls.map(\.id))
        let other = ChatMessage(role: .assistant, content: "", blocks: calls)
        XCTAssertFalse(ChatToolTurn.shared(for: other).row(for: calls[0].id, active: false).showsCall)
        turn.toggle(active: false)
        XCTAssertTrue(visible(false).isEmpty)
    }

    func testLiveSummaryDoesNotExposePayloads() {
        let block = AssistantBlock(kind: .shellTool(command: "private"), content: "output")
        block.toolSummary = " \n "
        XCTAssertEqual(ChatToolSummary(block: block).title, AppLocalized("Shell command"))
        block.toolSummary = "  check\n  files "
        block.toolStatus = .streaming(bytes: 42)
        XCTAssertEqual(ChatToolSummary(block: block).title, "check files")
        XCTAssertTrue(ChatToolSummary(block: block).status.contains("42"))
        for (state, label) in [(ToolBlockStatus.running, AppLocalized("Running")),
                               (.failed(message: "private"), AppLocalized("Failed")),
                               (.cancelled, AppLocalized("Cancelled")), (.success, AppLocalized("Completed"))] {
            block.toolStatus = state
            XCTAssertEqual(ChatToolSummary(block: block).status, label)
        }
    }
}
