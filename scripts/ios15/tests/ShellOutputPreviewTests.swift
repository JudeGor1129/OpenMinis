import Foundation

// Synthetic values only. The fixture runner extracts the production formatter,
// terminal cleanup and redaction algorithm, never the settings/keychain loader.
@main
struct ShellOutputPreviewTests {
    static func main() {
        let none = NSRange(location: 0, length: 0)
        let marker = "\n\n[... output omitted ...]\n\n"
        let value = "SYNTHETIC-PROBE"
        let padding = String(repeating: "·", count: 64)
        let head = "开始🧪" + marker + "literal text " + padding + "SYNTHETIC-"
        let tail = "-PROBE" + padding + " done"
        let gap = NSRange(location: head.utf16.count, length: marker.utf16.count)
        let combined = head + marker + tail
        let clipped = ShellOutputPreview.format(stdout: combined, stdoutGap: gap,
            stderr: "diagnostic", stderrGap: none, protecting: [value])
        precondition(clipped.hasPrefix("开始🧪" + marker + "literal text"))
        precondition(clipped.hasSuffix(" done\ndiagnostic"))
        precondition(!clipped.contains("SYNTHETIC-") && !clipped.contains("-PROBE"))
        precondition(clipped.contains("privacy margins omitted"))
        let reverse = ShellOutputPreview.format(stdout: "short", stdoutGap: none,
            stderr: combined, stderrGap: gap, protecting: [value])
        precondition(reverse.hasPrefix("short\n开始🧪") && reverse.hasSuffix(" done"))
        precondition(!reverse.contains("SYNTHETIC-") && !reverse.contains("-PROBE"))
        let intact = ShellOutputPreview.format(stdout: "\u{1B}[31m" + value + "\u{1B}[0m", stdoutGap: none,
            stderr: "failed", stderrGap: none, protecting: [value])
        precondition(intact.contains("failed") && !intact.contains(value) && intact.contains("Privacy mode"))
        let unprotected = ShellOutputPreview.format(stdout: combined, stdoutGap: gap,
            stderr: "", stderrGap: none, protecting: [])
        precondition(unprotected == combined)
        let invalid = ShellOutputPreview.format(stdout: "unsafe", stdoutGap: NSRange(location: 200, length: 3),
            stderr: "unaffected", stderrGap: none, protecting: [value])
        precondition(!invalid.contains("unsafe") && invalid.hasSuffix("unaffected"))
        print("PASS: preview gaps, literal marker, UTF-16, margins, masking and independent stderr")
    }
}
