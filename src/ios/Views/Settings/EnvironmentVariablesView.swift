import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct EnvironmentVariablesView: View {
    // Legacy settings links open the list only, not a prefilled write flow.
    var acceptsDeepLinkPrefill = true
    @StateObject private var store = EnvVarStore.shared
    @StateObject private var privacy = EnvVarPrivacyStore.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @State private var searchText = ""
    @State private var showingAddSheet = false
    @State private var editingEntry: EnvVarEntry?
    @State private var revealedKeys: Set<String> = []
    @State private var copiedId: String?
    @State private var prefillKey = ""
    @State private var prefillValue = ""
    @State private var prefillNote = ""
    @State private var overwriteConfirm: OverwriteRequest?

    private struct OverwriteRequest: Identifiable {
        let id = UUID()
        let entryId: String
        let key: String
        let newValue: String
    }

    private var filteredEntries: [EnvVarEntry] {
        if searchText.isEmpty {
            return store.entries
        }
        return store.entries.filter { $0.key.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            Section {
                NavigationLink { MinisEnvironmentExchange() } label: {
                    Label(AppLocalized("Import or export JSON"), systemImage: "arrow.up.arrow.down")
                }
            }
            Section {
                Toggle("Privacy Mode", isOn: $privacy.enabled)
            } footer: {
                Text("When enabled, any environment variable value that appears in shell-execute output is replaced with a masked form (e.g. `sk-1********ajhks`) before reaching the model. Values shorter than 8 characters become all `*`. The user-visible output in chat is unchanged.")
            }

            if store.entries.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No Environment Variables")
                            .font(.headline)
                        Text("Add variables like API keys or tokens that will be available in the shell environment.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                ForEach(filteredEntries) { entry in
                    envVarRow(entry)
                }
                .onDelete(perform: deleteEntries)
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "Filter by name")
        .navigationTitle("Environment Variables")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showingAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            EnvVarFormSheet(mode: .add, initialKey: prefillKey, initialValue: prefillValue, initialNote: prefillNote) { key, value, note in
                store.add(key: key, value: value, note: note)
            }
            .onDisappear {
                prefillKey = ""
                prefillValue = ""
                prefillNote = ""
            }
        }
        .onAppear {
            if acceptsDeepLinkPrefill, let pending = deepLink.pendingEnvVarCreate {
                let normalizedKey = pending.key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                deepLink.pendingEnvVarCreate = nil
                if let existing = store.entries.first(where: { $0.key == normalizedKey }) {
                    let currentValue = store.value(forKey: existing.key) ?? ""
                    if !currentValue.isEmpty && currentValue != pending.value {
                        overwriteConfirm = OverwriteRequest(
                            entryId: existing.id,
                            key: existing.key,
                            newValue: pending.value
                        )
                    } else if currentValue.isEmpty {
                        store.update(id: existing.id, key: existing.key, value: pending.value)
                    }
                } else {
                    prefillKey = pending.key
                    prefillValue = pending.value
                    prefillNote = pending.note
                    showingAddSheet = true
                }
            }
        }
        .alert(
            AppLocalized("Replace existing value?"),
            isPresented: Binding(
                get: { overwriteConfirm != nil },
                set: { if !$0 { overwriteConfirm = nil } }
            ),
            presenting: overwriteConfirm
        ) { request in
            Button(AppLocalized("Replace"), role: .destructive) {
                store.update(id: request.entryId, key: request.key, value: request.newValue)
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: { request in
            Text(AppLocalized("\"\(request.key)\" already has a value. Replace it with \"\(request.newValue)\"?"))
        }
        .sheet(item: $editingEntry) { entry in
            EnvVarFormSheet(
                mode: .edit,
                initialKey: entry.key,
                initialValue: store.value(forKey: entry.key) ?? "",
                initialNote: entry.note,
                onSave: { key, value, note in
                    store.update(id: entry.id, key: key, value: value, note: note)
                },
                onDelete: {
                    store.delete(id: entry.id)
                }
            )
        }
    }

    @ViewBuilder
    private func envVarRow(_ entry: EnvVarEntry) -> some View {
        let isRevealed = revealedKeys.contains(entry.id)
        let currentValue = store.value(forKey: entry.key) ?? ""

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.key)
                    .font(.system(.body, design: .monospaced))
                    .fontWeight(.medium)
                Text(isRevealed ? currentValue : String(repeating: "\u{2022}", count: min(currentValue.count, 20)))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                if !entry.note.isEmpty {
                    Text(entry.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                Button {
                    if isRevealed {
                        revealedKeys.remove(entry.id)
                    } else {
                        revealedKeys.insert(entry.id)
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = "\(entry.key)=\(currentValue)"
                    withAnimation(MinisMotion.feedback) { copiedId = entry.id }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation(MinisMotion.feedback) { if copiedId == entry.id { copiedId = nil } }
                    }
                } label: {
                    Image(systemName: copiedId == entry.id ? "checkmark" : "doc.on.clipboard")
                        .font(.system(size: 13))
                        .foregroundStyle(copiedId == entry.id ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            editingEntry = entry
        }
    }

    private func deleteEntries(at offsets: IndexSet) {
        let entriesToDelete = offsets.map { filteredEntries[$0] }
        for entry in entriesToDelete {
            store.delete(id: entry.id)
        }
    }
}

// MARK: - Form Sheet

private struct EnvVarFormSheet: View {
    enum Mode { case add, edit }

    let mode: Mode
    var initialKey: String = ""
    var initialValue: String = ""
    var initialNote: String = ""
    let onSave: (String, String, String) -> Void
    var onDelete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var value = ""
    @State private var note = ""
    @State private var showingDeleteConfirm = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case key, value, note }

    private var isValid: Bool {
        EnvVarStore.isValidKey(key)
    }

    var body: some View {
        MinisNavigationContainer {
            Form {
                Section {
                    TextField("NAME", text: Binding(
                        get: { key },
                        set: { key = $0.uppercased() }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .disableAutocorrection(true)
                    .focused($focusedField, equals: .key)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .value }
                } header: {
                    Text("Name")
                } footer: {
                    if !key.isEmpty && !isValid {
                        Text("Must start with a letter and contain only letters, digits, and underscores.")
                            .foregroundStyle(.red)
                    }
                }

                Section("Value") {
                    TextField("Value", text: $value)
                        .font(.system(.body, design: .monospaced))
                        .disableAutocorrection(true)
                        .focused($focusedField, equals: .value)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .note }
                }

                Section("Note") {
                    ZStack(alignment: .topLeading) {
                        if note.isEmpty {
                            Text("Describe what this variable is for (optional)")
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $note)
                            .frame(minHeight: 80)
                            .focused($focusedField, equals: .note)
                            .minisScrollBackgroundHidden()
                    }
                }

                if mode == .edit, onDelete != nil {
                    Section {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Label {
                                Text("Delete Variable")
                            } icon: {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(.red, in: Circle())
                            }
                        }
                    }
                }
            }
            .navigationTitle(mode == .add ? "Add Variable" : "Edit Variable")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .add ? "Add" : "Save") {
                        onSave(key, value, note.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .minisResizableSheet()
        .alert(
            AppLocalized("Delete this variable?"),
            isPresented: $showingDeleteConfirm
        ) {
            Button(AppLocalized("Delete"), role: .destructive) {
                onDelete?()
                dismiss()
            }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        }
        .onAppear {
            key = initialKey
            value = initialValue
            note = initialNote
        }
        // Use .task instead of onAppear+DispatchQueue: the wait is cancellable
        // (sheet dismissed mid-animation cancels cleanly) and we can resign any
        // existing first responder in the parent view tree first — otherwise
        // the chat input / iSH terminal can keep firstResponder and iOS
        // suppresses the sheet's keyboard intermittently.
        .task {
            // Resign any first responder owned by the presenting view tree so
            // UIKit doesn't hand the keyboard back to it when the sheet's
            // TextField asks for focus.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil
            )
            // Wait for the sheet's present/detent animation to settle before
            // requesting focus. 0.45s covers both .medium and .large detents
            // on slower devices; if the sheet is dismissed sooner, .task is
            // cancelled and focus is never set.
            try? await Task.sleep(nanoseconds: 450_000_000)
            if mode == .add {
                focusedField = .key
            }
        }
    }
}


private struct MinisEnvironmentFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= 1_048_576
        else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct MinisEnvironmentExchange: View {
    private struct Item: Codable { let key, value, note: String }
    private struct Payload: Codable { let version: Int; let items: [Item] }
    @ObservedObject private var store = EnvVarStore.shared
    @State private var importing = false
    @State private var exporting = false
    @State private var confirmExport = false
    @State private var file: MinisEnvironmentFile?
    @State private var pending: [Item] = []
    @State private var selected = Set<String>()
    @State private var failed = false
    @State private var finished = false

    var body: some View {
        List {
            Section {
                Button(AppLocalized("Import JSON")) { pending = []; importing = true }
                if !pending.isEmpty {
                    ForEach(pending, id: \.key) { item in Text(item.key) }
                    Button(AppLocalized("Add listed variables")) {
                        var anyFailed = false
                        for item in pending where !store.entries.contains(where: { $0.key == item.key }) {
                            store.add(key: item.key, value: item.value, note: item.note)
                            if !store.entries.contains(where: { $0.key == item.key }) { anyFailed = true }
                        }
                        pending = []
                        if anyFailed { failed = true } else { finished = true }
                    }
                    Button("Cancel", role: .cancel) { pending = [] }
                }
            } footer: { Text(AppLocalized("Existing keys are skipped. Import only files you trust.")) }
            Section {
                ForEach(store.entries) { item in
                    Button {
                        if !selected.insert(item.id).inserted { selected.remove(item.id) }
                    } label: {
                        Label(item.key, systemImage: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    }
                }
                Button(AppLocalized("Export selected variables")) { confirmExport = true }
                    .disabled(selected.isEmpty)
            } footer: { Text(AppLocalized("This JSON file includes unencrypted values. Save it in a private location.")) }
        }
        .navigationTitle(AppLocalized("Import or export JSON"))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case let .success(url) = result else { return }
            Task {
                do {
                    let payload = try await Task.detached(priority: .userInitiated) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard attrs.isRegularFile == true, (attrs.fileSize ?? Int.max) <= 1_048_576 else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        guard let data = try handle.read(upToCount: 1_048_577), data.count <= 1_048_576 else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        return try JSONDecoder().decode(Payload.self, from: data)
                    }.value
                    var seen = Set<String>()
                    guard payload.version == 1, payload.items.count <= 256, payload.items.allSatisfy({
                        EnvVarStore.isValidKey($0.key) && $0.key == $0.key.uppercased() && $0.key.utf8.count <= 256 &&
                        seen.insert($0.key).inserted && $0.note.utf8.count <= 4096 && $0.value.utf8.count <= 65536 &&
                        $0.value.utf8.allSatisfy { byte in byte == 9 || (32...126).contains(byte) }
                    }) else { throw CocoaError(.fileReadCorruptFile) }
                    let existing = Set(store.entries.map(\.key))
                    pending = payload.items.filter { !existing.contains($0.key) }
                    if pending.isEmpty { finished = true }
                } catch { failed = true }
            }
        }
        .fileExporter(isPresented: $exporting, document: file, contentType: .json, defaultFilename: "MinisVariables") { result in
            file = nil
            if case .failure = result { failed = true }
        }
        .confirmationDialog(AppLocalized("This JSON file includes unencrypted values. Save it in a private location."),
                            isPresented: $confirmExport, titleVisibility: .visible) {
            Button(AppLocalized("Export selected variables"), role: .destructive) {
                do {
                    let items = try store.entries.filter { selected.contains($0.id) }.map { item -> Item in
                        guard let value = store.value(forKey: item.key), value.utf8.count <= 65536,
                              item.key.utf8.count <= 256, item.note.utf8.count <= 4096 else { throw CocoaError(.fileReadUnknown) }
                        return Item(key: item.key, value: value, note: item.note)
                    }
                    let data = try JSONEncoder().encode(Payload(version: 1, items: items))
                    guard !items.isEmpty, items.count <= 256, data.count <= 1_048_576 else { throw CocoaError(.fileWriteUnknown) }
                    file = MinisEnvironmentFile(data: data); exporting = true
                } catch { failed = true }
            }
        }
        .alert("Operation Failed", isPresented: $failed) { Button("OK") {} }
        .alert("Done", isPresented: $finished) { Button("OK") {} }
    }
}
