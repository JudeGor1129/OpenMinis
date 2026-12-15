import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// iOS 15 modal root. Opening a file never imports it. The user must verify,
/// choose actions, then confirm a second time before any local write.
@MainActor
struct HandoffReleaseView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var lock = SessionLockStore.shared
    @State private var names: [String] = []
    @State private var selected = Set<String>()
    @State private var password = ""
    @State private var repeatPassword = ""
    @State private var busy = false
    @State private var status = ""
    @State private var showPicker = false
    @State private var incoming: Incoming?
    @State private var outgoing: Incoming?
    @State private var hasUndo = false
    @State private var confirmUndo = false
    @State private var confirmDiscard = false
    private struct Incoming: Identifiable { let id = UUID(); let url: URL }

    var body: some View {
        MinisNavigationContainer {
            Form {
                Section(header: Text("Release scope")) {
                    Text("Transfer GLOBAL.md and dated memory Markdown. Chats, skills, SOUL, settings and credentials are not supported. All packages must be encrypted. Names and sizes remain visible in the manifest.")
                    Text("Memory text can contain sensitive information or instructions. Review what you share and only import documents you trust.").foregroundColor(.secondary)
                }
                Section(header: Text("Receive")) {
                    Button("Choose Handoff file") { showPicker = true }
                    Text("Verification and per-document conflict choices come before import.").font(.footnote)
                }
                Section(header: Text("Export selected documents")) {
                    if names.isEmpty { Text("No eligible memory documents.").foregroundColor(.secondary) }
                    ForEach(names, id: \.self) { name in
                        Toggle(name, isOn: Binding(get: { selected.contains(name) }, set: { value in
                            if value { selected.insert(name) } else { selected.remove(name) }
                        }))
                    }
                    SecureField("Passphrase (at least 12 characters)", text: $password)
                    SecureField("Repeat passphrase", text: $repeatPassword)
                    Button("Create encrypted copy") { export() }
                        .disabled(selected.isEmpty || password.count < 12 || password != repeatPassword)
                    Text("No originals are removed. Protect the passphrase separately; this app does not save it.").font(.footnote)
                }
                Section(header: Text("Recovery")) {
                    Button("Undo last Handoff") { confirmUndo = true }.disabled(!hasUndo)
                    Button("Discard undo receipt", role: .destructive) { confirmDiscard = true }.disabled(!hasUndo)
                    Text("One durable undo receipt is retained for up to 7 days. A new import requires undoing or explicitly discarding it first. Undo refuses files edited since import.").font(.footnote)
                }
                if busy { ProgressView() }
                if !status.isEmpty { Section { Text(status).textSelection(.enabled) } }
            }
            .disabled(busy || lock.appIsLocked)
            .navigationTitle("Secure Handoff")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .task { await refresh() }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [UTType(filenameExtension: "minisbak") ?? .data]) { result in
                do { incoming = Incoming(url: try result.get()) } catch { status = AppLocalized("File selection failed.") }
            }
            .sheet(item: $incoming, onDismiss: { Task { await refresh() } }) { value in
                HandoffReleaseReceiveView(packageURL: value.url)
            }
            .sheet(item: $outgoing, onDismiss: { cleanupExport() }) { value in
                HandoffReleaseShareSheet(url: value.url)
            }
            .alert("Undo imported documents?", isPresented: $confirmUndo) {
                Button("Cancel", role: .cancel) { }
                Button("Undo", role: .destructive) { undo() }
            } message: { Text("Restores the saved before-images, or removes newly imported files, only if they have not changed since import.") }
            .alert("Permanently discard recovery?", isPresented: $confirmDiscard) {
                Button("Cancel", role: .cancel) { }
                Button("Discard", role: .destructive) {
                    Task {
                        guard !lock.appIsLocked else { return }
                        do { try await HandoffReleaseStore.shared.discardUndo(); await refresh() }
                        catch { status = AppLocalized("Could not discard the receipt.") }
                    }
                }
            } message: { Text("Imported documents stay in place. This removes the only Handoff undo receipt.") }
            .onChange(of: lock.appIsLocked) { locked in if locked { password = ""; repeatPassword = ""; incoming = nil; outgoing = nil } }
            .onDisappear { password = ""; repeatPassword = "" }
        }
    }
    @State private var exportedURL: URL?
    private func cleanupExport() {
        if let url = exportedURL { try? FileManager.default.removeItem(at: url) }
        exportedURL = nil
    }
    @MainActor private func refresh() async {
        do {
            names = try await HandoffReleaseStore.shared.availableNames()
            hasUndo = try await HandoffReleaseStore.shared.canUndo()
        } catch { status = AppLocalized("Could not read Handoff documents or recovery state.") }
    }
    private func export() {
        guard !busy, !lock.appIsLocked else { return }
        busy = true; status = ""
        let secret = password; password = ""; repeatPassword = ""
        Task {
            defer { busy = false }
            do {
                let url = try await HandoffReleaseExporter.export(names: selected, protection: .passphrase(secret))
                guard !lock.appIsLocked else { try? FileManager.default.removeItem(at: url); return }
                cleanupExport(); exportedURL = url; outgoing = Incoming(url: url)
                status = AppLocalized("Encrypted package created and read-back verified.")
            } catch { status = (error as? LocalizedError)?.errorDescription ?? AppLocalized("Export failed; no package was shared.") }
        }
    }
    private func undo() {
        guard !busy, !lock.appIsLocked else { return }
        busy = true
        Task {
            defer { busy = false }
            do { let count = try await HandoffReleaseStore.shared.undo(); status = AppLocalized("Undid \(count) document(s)."); await refresh() }
            catch { status = (error as? LocalizedError)?.errorDescription ?? AppLocalized("Undo failed. The receipt was retained.") }
        }
    }
}

private struct HandoffReleaseShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}
