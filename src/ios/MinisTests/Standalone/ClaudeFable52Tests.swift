// Backport regression harness for Claude Fable 5.2 and Sonnet 5.5 (OpenMinis 1.16).
// Run from this directory with `swift ClaudeFable52Tests.swift`.
import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    if condition { print("PASS: \(label)") } else { print("FAIL: \(label)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func source(_ path: String) -> String {
    (try? String(contentsOfFile: root + path, encoding: .utf8)) ?? ""
}
let types = source("Providers/LLMTypes.swift")
let catalog = source("Providers/ThinkingLevelCatalog.swift")
let provider = source("Providers/Anthropic/AnthropicProvider.swift")
let client = source("Providers/Anthropic/OAuthHTTPClient.swift")
check("production sources readable", !types.isEmpty && !catalog.isEmpty && !provider.isEmpty && !client.isEmpty)
let entry = types.components(separatedBy: "static let claudeFable52 = LLMModel(").dropFirst().first ?? ""
check("model id/name/provider and token caps", entry.contains("id: \"claude-fable-5-2\"") &&
      entry.contains("displayName: \"Claude Fable 5.2\"") && entry.contains("provider: \"Anthropic\"") &&
      entry.contains("contextWindow: 1_000_000") && entry.contains("maxOutputTokens: 128_000"))
let list = types.components(separatedBy: "static let allAnthropic: [LLMModel] = [").dropFirst().first ?? ""
check("model is offered before Fable 5.1", list.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(".claudeFable52, .claudeFable51,"))

func extract(_ text: String, from start: String, through end: String) -> String? {
    guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return nil }
    return String(text[a.lowerBound..<b.upperBound])
}
guard let gates = extract(provider, from: "    static func parseClaudeVersion(", through: "        return .lowEffort\n    }") else {
    print("FAIL: extract production Claude gates"); exit(1)
}
let harness = """
import Foundation
enum ThinkingLevel: String { case off, low, medium, high, xhigh, max, ultra }
\(catalog)
enum Gates {
\(gates)
}
for id in CommandLine.arguments.dropFirst() {
 let v = Gates.parseClaudeVersion(id).map { "\\($0.major).\\($0.minor)" } ?? "nil"
 let off = Gates.offThinking(for: id)
 let xhigh = Gates.supportsXhighEffort(id)
 print("\\(id) ceiling=\\(ThinkingLevelCatalog.declaredMaxLevel(for:id)?.rawValue ?? \"nil\") version=\\(v) noTemp=\\(Gates.modelRejectsTemperature(id)) adaptive=\\(Gates.modelUsesAdaptiveThinking(id)) disabled=\\(Gates.modelAcceptsExplicitThinkingDisabled(id)) xhigh=\\(xhigh) off=\\(off)")
}
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fable52-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift")
try! harness.write(to: main, atomically: true, encoding: .utf8)
let binary = tmp.appendingPathComponent("test").path
let compile = Process(); compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
compile.arguments = ["swiftc", "-o", binary, main.path]
let pipe = Pipe(); compile.standardOutput = pipe; compile.standardError = pipe
try! compile.run(); compile.waitUntilExit()
let compileLog = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
check("production thinking catalog and Claude gates compile", compile.terminationStatus == 0)
if compile.terminationStatus != 0 { print(compileLog); exit(1) }
let run = Process(); run.executableURL = URL(fileURLWithPath: binary)
run.arguments = ["claude-fable-5-2", "claude-fable-5.2", "anthropic/claude-fable-5.2", "claude-fable-5-1",
                 "claude-sonnet-5-5", "claude-sonnet-5.5", "anthropic/claude-sonnet-5.5", "claude-sonnet-5",
                 "claude-opus-5-5", "claude-opus-5", "claude-sonnet-4-7", "claude-sonnet-4-6", "claude-sonnet-4-5"]
let output = Pipe(); run.standardOutput = output; run.standardError = output
try! run.run(); run.waitUntilExit()
let rows = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
func row(_ id: String) -> String { rows.components(separatedBy: "\n").first { $0.hasPrefix(id + " ") } ?? "" }
check("hyphenated Fable 5.2 uses adaptive thinking and max effort",
      row("claude-fable-5-2").contains("version=5.2") && row("claude-fable-5-2").contains("ceiling=max") &&
      row("claude-fable-5-2").contains("noTemp=true") && row("claude-fable-5-2").contains("adaptive=true") &&
      row("claude-fable-5-2").contains("disabled=false"))
check("dotted first-party spelling is recognized", row("claude-fable-5.2").contains("ceiling=max") && row("claude-fable-5.2").contains("version=5.2"))
check("vendor-prefixed relays keep their own thinking ladder", row("anthropic/claude-fable-5.2").contains("ceiling=nil"))
check("Fable 5.1 is not accidentally widened", row("claude-fable-5-1").contains("ceiling=nil"))
check("Sonnet 5.5 maps OFF to betweenTools", row("claude-sonnet-5-5").contains("ceiling=max") && row("claude-sonnet-5-5").contains("off=betweenTools"))
check("dotted and Anthropic-prefixed Sonnet 5.5 are recognized", row("claude-sonnet-5.5").contains("off=betweenTools") && row("anthropic/claude-sonnet-5.5").contains("off=betweenTools"))
check("Sonnet 5 keeps disabled; Opus 5 variants use low effort", row("claude-sonnet-5").contains("off=disabled") && row("claude-opus-5-5").contains("off=lowEffort") && row("claude-opus-5").contains("off=lowEffort"))
check("xhigh is supported on Claude 4.7+, not 4.6", row("claude-sonnet-4-7").contains("xhigh=true") && row("claude-sonnet-4-6").contains("xhigh=false"))
check("legacy Claude 4.5 keeps thinking OFF omitted", row("claude-sonnet-4-5").contains("off=omit"))
check("SDK and Node fingerprint match measured CLI release", client.contains("0.128.0") && client.contains("v26.12.1"))
let betaList = extract(client, from: "let mimicryBetas = [", through: "]") ?? ""
check("measured beta adds token counts but not redacted thinking",
      betaList.contains("thinking-token-count-2026-05-13") && !betaList.contains("redact-thinking-2026-02-12"))
check("measured beta does not opt into mid-conversation system changes",
      !betaList.contains("mid-conversation-system-2026-04-07"))
print(failures == 0 ? "All Claude Fable 5.2 checks passed" : "\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
