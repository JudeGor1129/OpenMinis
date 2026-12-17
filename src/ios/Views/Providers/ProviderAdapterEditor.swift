import SwiftUI

/// Embedded in both Add and Edit. The preview is computed only on demand.
struct ProviderAdapterFields: View {
    @Binding var draft: ProviderAdapterDraft
    var lockedOrigin = false
    @State private var preview: CompiledProviderAdapter?
    @State private var validation: String?
    @State private var reset = false

    var body: some View {
        Group {
            Section {
                if lockedOrigin {
                    Text(verbatim: draft.origin).textSelection(.enabled)
                } else {
                    field(AppLocalized("Server origin"), "https://api.example.com", $draft.origin)
                }
                Picker(AppLocalized("API Format"), selection: Binding(
                    get: { draft.responses }, set: { draft.selectProtocol(responses: $0) })) {
                    Text("Chat Completions").tag(false)
                    Text("Responses API").tag(true)
                }
                Picker(AppLocalized("Key header"), selection: $draft.apiKeyHeader) {
                    Text(verbatim: "Authorization · Bearer").tag(false)
                    Text(verbatim: "api-key").tag(true)
                }
            } header: {
                Text(AppLocalized("Custom Adapter"))
            } footer: {
                Text(lockedOrigin ? AppLocalized("To change servers, create a new adapter with its own key.") :
                    AppLocalized("Enter the scheme and host only. Saving makes no network request. Add models manually or refresh from the provider details."))
            }
            Section {
                field(AppLocalized("Base path"), "/v1", $draft.base)
                field(AppLocalized("Inference path"), draft.responses ? "responses" : "chat/completions", $draft.inference)
                field(AppLocalized("Models path"), AppLocalized("Leave blank for manual models"), $draft.models)
                Toggle(AppLocalized("Allow tool calls"), isOn: $draft.allowsTools)
            } footer: {
                Text(AppLocalized("Enter relative paths without a leading slash. With tools off, requests that include tools or tool history are rejected."))
            }
            Section {
                DisclosureGroup(AppLocalized("Advanced request settings")) {
                    if !lockedOrigin {
                        Toggle(AppLocalized("Allow HTTP on loopback only"), isOn: $draft.allowLoopback)
                    }
                    jsonField(AppLocalized("Shared headers (JSON)"), $draft.headers)
                    jsonField(AppLocalized("Body defaults (JSON)"), $draft.defaults)
                    Button(AppLocalized("Reset request options")) { reset = true }
                        .confirmationDialog(AppLocalized("Reset request options?"), isPresented: $reset, titleVisibility: .visible) {
                            Button(AppLocalized("Reset request options"), role: .destructive) { draft.resetOptions() }
                        }
                }
            } footer: {
                Text(AppLocalized("Only enter public values. Keep secrets in the API key field. Header values must be strings."))
            }
            Section {
                Button { validate() } label: {
                    Label(AppLocalized("Preview request locally"), systemImage: "eye")
                }
                if let validation {
                    Label(validation, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                if let preview { summary(preview) }
            }
            .onChange(of: draft) { _ in preview = nil; validation = nil }
        }
    }

    private func validate() {
        do {
            preview = try draft.makeBinding().resolve()
            validation = nil
        } catch {
            preview = nil
            validation = ProviderAdapterDraft.message(error)
        }
    }

    private func field(_ title: String, _ hint: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            TextField(hint, text: text).accessibilityLabel(Text(title)).keyboardType(.URL)
                .textInputAutocapitalization(.never).disableAutocorrection(true)
        }
    }

    private func jsonField(_ title: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.subheadline)
            TextEditor(text: text).accessibilityLabel(Text(title)).frame(minHeight: 88)
                .font(.system(.body, design: .monospaced)).disableAutocorrection(true)
                .textInputAutocapitalization(.never).keyboardType(.asciiCapable)
        }
    }

    private func summary(_ profile: CompiledProviderAdapter) -> some View {
        let auth = profile.authentication == "api-key" ? "api-key" : "Authorization"
        let names = [auth, "Content-Type"] + profile.headers.keys.sorted()
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "POST  " + profile.inferenceURL.absoluteString)
            if let url = profile.modelsURL { Text(verbatim: "GET  " + url.absoluteString) }
            Text(verbatim: names.joined(separator: ", "))
            ForEach(profile.bodyDefaults.keys.sorted(), id: \.self) { key in
                Text(verbatim: key + " · " + (profile.bodyDefaults[key]?.typeLabel ?? ""))
            }
        }.font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
    }
}

struct ProviderAdapterEditor: View {
    let instance: ProviderInstance
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var record: ProviderAdapterBindingStorage.Record?
    @State private var draft = ProviderAdapterDraft()
    @State private var warning: String?
    @State private var saving = false
    @State private var replacement = ""
    @State private var keySaved = false
    @State private var loadedDB: ProviderConfigDB?

    var body: some View {
        Form {
            if let warning {
                Section { Label(warning, systemImage: "exclamationmark.triangle") }
            }
            if let record {
                ProviderAdapterFields(draft: $draft, lockedOrigin: record.binding != nil)
                if record.binding != nil {
                    Section {
                        SecureField(AppLocalized("New API key"), text: $replacement)
                            .textContentType(.oneTimeCode).textInputAutocapitalization(.never).disableAutocorrection(true)
                            .onChange(of: replacement) { _ in if !replacement.isEmpty { keySaved = false } }
                        Button(AppLocalized("Update key on this device")) { submit(keyOnly: true) }
                            .disabled(replacement.isEmpty)
                        if keySaved { Label(AppLocalized("Key updated"), systemImage: "checkmark.circle") }
                    } footer: {
                        Text(AppLocalized("The key is saved separately from the adapter settings."))
                    }
                } else {
                    Section {
                        Text(AppLocalized("This device has no local profile. Save the settings, then reopen the adapter to add a key."))
                    }
                }
                Section {
                    Button(AppLocalized("Save adapter settings")) { submit(keyOnly: false) }
                        .disabled(!replacement.isEmpty)
                }
            } else if warning == nil {
                ProgressView()
            } else {
                Button(AppLocalized("Retry")) { Task { await load() } }
            }
        }
        .disabled(saving)
        .navigationTitle(AppLocalized("Custom Adapter"))
        .navigationBarTitleDisplayMode(.inline)
        .task { if record == nil { await load() } }
    }

    @MainActor private func load() async {
        warning = nil
        do {
            guard let db = store.db, instance.providerType == .customAdapter,
                  instance.credentialType == .apiKey else { throw ProviderAdapterRuntimeError.invalidConfiguration }
            let observed = try await db.adapterBinding(instanceID: instance.id)
            try Task.checkCancellation()
            if let binding = observed.binding { draft = try ProviderAdapterDraft(binding: binding) }
            loadedDB = db
            record = observed
        } catch is CancellationError { return }
        catch { warning = ProviderAdapterDraft.message(error) }
    }

    private func submit(keyOnly: Bool) {
        guard !saving, let record, let db = loadedDB else { return }
        saving = true
        warning = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                guard db === store.db, store.instance(for: instance.id) == instance else {
                    throw ProviderAdapterBindingStorage.Failure.conflict
                }
                if keyOnly {
                    guard record.binding != nil, try await db.adapterBinding(instanceID: instance.id) == record,
                          store.instance(for: instance.id) == instance, store.db === db else {
                        throw ProviderAdapterBindingStorage.Failure.conflict
                    }
                    let value = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                    try ProviderAdapterRuntime.validateCredential(value)
                    guard ProviderKeychainHelper.storeNewAdapterKey(value, instanceId: instance.id, replace: true) else {
                        throw ProviderAdapterRuntimeError.credentialSaveFailed
                    }
                    replacement = ""
                    keySaved = true
                } else {
                    let next = try draft.makeBinding()
                    if let old = record.binding {
                        guard try old.verifiedSnapshot().destination.origin == draft.origin else {
                            throw ProviderAdapterRuntimeError.unsafeEndpoint
                        }
                    } else if ProviderKeychainHelper.adapterKey(instanceId: instance.id) != nil {
                        // Never reuse an orphan key with an unbound destination.
                        throw ProviderAdapterRuntimeError.invalidConfiguration
                    }
                    _ = try await db.saveAdapterBinding(instanceID: instance.id, binding: next, expected: record)
                    store.adapterSettingsChanged()
                    dismiss()
                }
            } catch { warning = ProviderAdapterDraft.message(error) }
        }
    }
}
