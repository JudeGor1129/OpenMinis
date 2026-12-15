import Foundation
func parse(_ text: String) -> [BlockNode] {
    MarkdownContent(prepareMarkdownForRender(text)).blocks
}
func tables(_ blocks: [BlockNode]) -> [([RawTableColumnAlignment], [RawTableRow])] {
    blocks.flatMap { block -> [([RawTableColumnAlignment], [RawTableRow])] in
        if case .table(let alignments, let rows) = block { return [(alignments, rows)] }
        return tables(block.children)
    }
}
func plain(_ nodes: [InlineNode]) -> String {
    nodes.map { node in
        switch node {
        case .text(let text), .code(let text): return text
        case .softBreak, .lineBreak: return "\n"
        default: return plain(node.children)
        }
    }.joined()
}
let screenshot = """
2026-12-15 签到结果：

| 站点 | 结果 | 获得 | 余额 |
|---|---|---|---|
| api456.me | ✅ | 14,245（限时额度） | 2,343,578 |
| napi.kid1412.qz.io | ✅ | 6,508,223 | 260,434,421 |
| factory.pub | ✅ | 26,778 | 1,026,033 |
| api.chengmo.cc.cd | ✅ | 344,183 | 18,839,344 |
| echoapi.net | ✅ | 50,000 | 1,400,000 |
| api.12zx.net | 今天已签到 | 61 积分 | 460,000,000 |
"""
let rendered = tables(parse(screenshot))
precondition(rendered.count == 1)
precondition(rendered[0].0.count == 4 && rendered[0].1.count == 7)
precondition(rendered[0].1.allSatisfy { $0.cells.count == 4 })
precondition(plain(rendered[0].1[0].cells[0].content) == "站点")
precondition(plain(rendered[0].1[6].cells[2].content) == "61 积分")
print("PASS: screenshot fixture produces a 4-column/7-row table")
let aligned = tables(parse("| 左 | 中 | 右 |\n| :--- | :---: | ---: |\n| **粗体** | [链接](https://example.com) | `code` |"))
precondition(aligned.count == 1 && aligned[0].0 == [.left, .center, .right])
if case .strong = aligned[0].1[1].cells[0].content[0] {} else { preconditionFailure("bold lost") }
if case .link = aligned[0].1[1].cells[1].content[0] {} else { preconditionFailure("link lost") }
if case .code = aligned[0].1[1].cells[2].content[0] {} else { preconditionFailure("code lost") }
precondition(tables(parse("A | B\n--- | ---\nx | y")).count == 1)
precondition(tables(parse("| A | B |\r\n|---|---|\r\n| x | y |")).count == 1)
let escaped = tables(parse("| A | B |\n|---|---|\n| a\\|b | value |"))
precondition(plain(escaped[0].1[1].cells[0].content) == "a|b")
print("PASS: alignment, CJK, inline styles, optional pipes, CRLF, escaped pipes")
precondition(tables(parse("```md\n" + screenshot + "\n```")).isEmpty)
precondition(tables(parse("普通 a|b 正文\n第二行")).isEmpty)
precondition(tables(parse("| incomplete | row |")).isEmpty)
let followed = parse(screenshot + "\n后续说明不是表格行。")
precondition(tables(followed)[0].1.count == 7)
if case .paragraph(let content) = followed.last! {
    precondition(plain(content).contains("后续说明"))
} else { preconditionFailure("post-table prose swallowed") }
print("PASS: code fences, ordinary pipes, incomplete tables and following prose")
let stream = screenshot + "\n| 正在生成 |"
let tail = splitStreamingTableTail(stream)
precondition(tail.plainSuffix == "| 正在生成 |")
precondition(tables(parse(tail.prefix))[0].1.count == 7)
let complete = splitStreamingTableTail(stream + "\n")
precondition(complete.plainSuffix.isEmpty)
precondition(tables(parse(complete.prefix))[0].1.count == 8)
precondition(tables(parse(stream))[0].1.count == 8)
precondition(splitStreamingTableTail("普通 a|b 正文").plainSuffix.isEmpty)
print("PASS: streaming partial row and final row without trailing newline")
