import SwiftUI

@MainActor
struct HandoffReleaseReceiveView: View {
    let packageURL: URL
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var lock = SessionLockStore.shared
    @State private var password = ""
    @State private var preview: HandoffReleaseStore.Preview?
    @State private var choices: [String: HandoffReleaseStore.Choice] = [:]
    @State private var busy = false
    @State private var status = ""
    @State private var confirmImport = false
    @State private var confirmUndo = false
    @State private var imported = false
    @State private var generation = UUID()

    private var count: Int { choices.values.filter { $0 != .skip }.count }
    var body: some View {
        MinisNavigationContainer {
            Form {
                Section(header: Text("Authenticated document import")) {
                    Text("Opening this file changes nothing. Verify its encryption and contents, then explicitly choose each action. Only trust memory instructions from sources you recognise.")
                    if preview == nil && !imported {
                        SecureField("Handoff passphrase", text: $password)
                        Button("Verify package") { verify() }
                        Text("This file screen accepts passphrase packages. Device-key and wrapped-key packages require the authenticated caller API, not a plaintext key field.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
                if let preview = preview {
                    Section {
                        Text("Verified source label: \(preview.opened.sourceName)")
                        Text("The MAC authenticates this package with its key, not the real-world identity of the sender.").font(.footnote)
                    }
                    ForEach(preview.rows) { row in
                        Section(header: Text(row.document.name)) {
                            if row.identical {
                                Text("Identical — no change")
                            } else if row.localHash == nil {
                                Text("New document")
                            } else {
                                Text("Conflict — local content differs")
                            }
                            Text("SHA-256: \(row.document.item.contentHash)").font(.caption).textSelection(.enabled)
                            if !row.identical {
                                Picker("Action", selection: Binding(get: { choices[row.id] ?? .skip }, set: { choices[row.id] = $0 })) {
                                    Text("Keep local / skip").tag(HandoffReleaseStore.Choice.skip)
                                    if row.localHash == nil {
                                        Text("Import new").tag(HandoffReleaseStore.Choice.importNew)
                                    } else {
                                        Text("Replace local (undo available)").tag(HandoffReleaseStore.Choice.replace)
                                    }
                                }
                            }
                            DisclosureGroup("Preview incoming text") {
                                Text(String((String(data: row.document.data, encoding: .utf8) ?? "").prefix(12000)))
                                    .font(.caption).textSelection(.enabled)
                                if row.document.data.count > 12000 { Text("Preview limited to 12,000 characters. Review the original document before trusting it.").font(.footnote) }
                            }
                        }
                    }
                    Button("Import \(count) selected document(s)") { confirmImport = true }.disabled(count == 0)
                    Button("Verify again / refresh conflicts") { self.preview = nil; choices = [:] }
                }
                if imported { Button("Undo this Handoff", role: .destructive) { confirmUndo = true } }
                if busy { ProgressView("Working…") }
                if !status.isEmpty { Section { Text(status).textSelection(.enabled) } }
            }
            .disabled(busy || lock.appIsLocked)
            .navigationTitle("Receive Handoff")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .alert("Import the selected documents?", isPresented: $confirmImport) {
                Button("Cancel", role: .cancel) { }
                Button("Import", role: .destructive) { apply() }
            } message: { Text("Only your explicit choices are applied. Existing documents marked Replace are overwritten; before-images are retained for up to 7 days. Close editors and running agents that may write memory before importing.") }
            .alert("Undo this Handoff?", isPresented: $confirmUndo) {
                Button("Cancel", role: .cancel) { }
                Button("Undo", role: .destructive) { undo() }
            } message: { Text("Later local edits are not overwritten. Recovery data remains available if undo cannot safely complete.") }
            .onChange(of: lock.appIsLocked) { locked in
                if locked { password = ""; preview = nil; choices = [:]; generation = UUID() }
            }
            .onDisappear { password = ""; preview = nil; choices = [:]; generation = UUID() }
        }
    }
    private func verify() {
        guard !busy, !lock.appIsLocked else { return }
        busy = true; status = ""; preview = nil; choices = [:]
        let secret = password, url = packageURL, ticket = generation
        password = ""
        Task {
            defer { busy = false }
            do {
                let opened = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try HandoffReleaseReceiver.open(url, password: secret)
                }.value
                let checked = try await HandoffReleaseStore.shared.preview(opened)
                guard ticket == generation, !lock.appIsLocked else { return }
                preview = checked
                status = AppLocalized("Encryption, manifest MAC, exact package scope and every document hash verified. All actions default to Skip.")
            } catch {
                guard ticket == generation else { return }
                status = (error as? LocalizedError)?.errorDescription ?? AppLocalized("Could not verify this Handoff. Nothing was imported.")
            }
        }
    }
    private func apply() {
        guard !busy, !lock.appIsLocked, let checked = preview else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let n = try await HandoffReleaseStore.shared.apply(checked, choices: choices)
                status = AppLocalized("Imported \(n) document(s). Undo is available for up to 7 days.")
                imported = true; preview = nil; choices = [:]
            } catch {
                status = (error as? LocalizedError)?.errorDescription ?? AppLocalized("Import failed. Use the Handoff recovery screen if a receipt was created.")
                imported = (try? await HandoffReleaseStore.shared.canUndo()) ?? false
                preview = nil; choices = [:]
            }
        }
    }
    private func undo() {
        guard !busy, !lock.appIsLocked else { return }
        busy = true
        Task {
            defer { busy = false }
            do { let n = try await HandoffReleaseStore.shared.undo(); status = AppLocalized("Undid \(n) document(s)."); imported = false }
            catch { status = (error as? LocalizedError)?.errorDescription ?? AppLocalized("Undo failed. The recovery receipt was retained.") }
        }
    }
}
