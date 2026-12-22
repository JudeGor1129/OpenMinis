import Foundation

/// Exercise the production verifier with a controlled shell transcript. No
/// inspection of device files, native code execution or installation.
@main
@MainActor
struct DebVerifierContracts {
    static func record(_ key: String, _ value: String) -> String {
        key + "=" + Data(value.utf8).base64EncodedString() + "\n"
    }

    static func check(_ arch: String, _ paths: [String], extra: String = "",
                      complete: Bool = true, unsupported: Bool = false,
                      count: Int? = nil) async -> ArtifactVerificationResult {
        var output = record("EXISTS", "1") + record("SIZE", "256")
        output += record("SHA256", String(repeating: "e", count: 64))
        output += record("CONTROL", "Package: minis.sample\nArchitecture: \(arch)\n" + extra)
        output += record("ENTRY_COUNT", String(count ?? paths.count))
        for path in paths { output += record("ENTRY", path) }
        if complete { output += record("DEB_LIST_COMPLETE", "1") }
        if unsupported { output += record("UNSUPPORTED_ENTRY", "1") }
        let transcript = output
        return await ArtifactVerifier.verify(path: "fixture.deb", requestedKind: .deb) { _, _ in
            BuildShellResult(output: transcript, exitCode: 0)
        }
    }

    static func main() async {
        let rootless = "iphoneos-arm64", roothide = "iphoneos-arm64e"
        let relative = "Library/Application Support/Sample/pref.plist"
        let classic = await check(rootless, ["./", "./var/", "./var/jb/", "./var/jb/" + relative])
        precondition(classic.state == .available && classic.rootlessPaths == true && classic.architectures.isEmpty)
        let hidden = await check(roothide, ["Library/", relative], extra: "Description: Sample\n continuation")
        precondition(hidden.state == .available && hidden.rootlessPaths == nil && hidden.architectures.isEmpty)
        precondition(hidden.capabilities.contains { $0.name == "roothide_layout" && $0.state == .verified })
        for paths in [[String](), ["Library/"], ["var/jb/" + relative], ["Library/.jbroot/file"],
                      ["usr/../tmp/file"], ["/usr/lib/file"], [relative, "./" + relative]] {
            let invalid = await check(roothide, paths)
            precondition(invalid.state == .invalid)
        }
        let swapped = await check(rootless, [relative])
        let double = await check(roothide, [relative], extra: "ArChiTECTure: iphoneos-arm64\n")
        let cut = await check(roothide, [relative], complete: false)
        let link = await check(roothide, [relative], unsupported: true)
        let excessive = await check(roothide, [relative], count: 501)
        let unknown = await check("unknown", [relative])
        for invalid in [swapped, double, cut, link, excessive, unknown] {
            precondition(invalid.state == .invalid && !invalid.errors.isEmpty)
        }
        let machoTags = record("EXISTS", "1") + record("SIZE", "2048") +
            record("SHA256", String(repeating: "a", count: 64)) + record("FILE_INFO", "Mach-O universal arm64 arm64e")
        let macho = await ArtifactVerifier.verify(path: "fixture.dylib", requestedKind: .macho) { _, _ in
            BuildShellResult(output: machoTags, exitCode: 0)
        }
        precondition(macho.state == .available && Set(macho.architectures) == Set(["arm64", "arm64e"]))
        print("PASS: production verifier: both layouts, malformed/truncated DEBs and independent Mach-O architecture evidence")
    }
}
