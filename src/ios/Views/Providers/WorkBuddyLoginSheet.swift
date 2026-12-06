import SwiftUI
import SafariServices

/// User-initiated browser authorization. No token/cookie copy-paste or JavaScript
/// injection. Covering this sheet with Safari must not cancel the server poll.
@MainActor
struct WorkBuddyLoginSheet: View {
    let instanceId: String
    var providerType: ProviderType = .workBuddy
    var onFinish: (Bool) -> Void
    private var isGlobal: Bool { providerType == .workBuddyGlobal }
    @Environment(\.dismiss) private var dismiss
    @State private var loginTask: Task<Void, Never>?
    @State private var attemptID: UUID?
    @State private var authorizationURL: URL?
    @State private var showBrowser = false
    @State private var running = false
    @State private var success = false
    @State private var finished = false
    @State private var errorText: String?

    var body: some View {
        MinisNavigationContainer {
            Form {
                Section {
                    Label(isGlobal ? "WorkBuddy AI" : "WorkBuddy",
                          systemImage: "person.crop.circle.badge.checkmark")
                        .font(.headline)
                    Text(isGlobal
                         ? "This is an unofficial WorkBuddy AI integration. Sign in only on the official website. Provider restrictions and verification requirements still apply."
                         : "This is an unofficial WorkBuddy integration. Sign in only on the official website. Provider restrictions and verification requirements still apply.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(isGlobal
                         ? "WorkBuddy AI credentials stay in this device's Keychain and are not included in backups or provider exports."
                         : "WorkBuddy credentials stay in this device's Keychain and are not included in backups or provider exports.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if running {
                        HStack {
                            ProgressView()
                            Text(AppLocalized(authorizationURL == nil
                                              ? (isGlobal ? "Connecting to WorkBuddy AI…" : "Connecting to WorkBuddy…")
                                              : "Waiting for authorization…"))
                        }
                        if authorizationURL != nil {
                            Button("Open verification page") { showBrowser = true }
                        }
                    } else {
                        Button(AppLocalized(errorText == nil
                                            ? (isGlobal ? "Sign in with WorkBuddy AI" : "Sign in with WorkBuddy")
                                            : "Try Again")) { start() }
                    }
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundStyle(.orange)
                    }
                } footer: {
                    if isGlobal {
                        Text("WorkBuddy AI credits and check-in are not enabled in this build.")
                    } else {
                        Text("Automatic check-in is off by default. You can enable it after signing in.")
                    }
                }
            }
            .navigationTitle(isGlobal ? "WorkBuddy AI Login" : "WorkBuddy Login")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { finish(false) }
                }
            }
        }
        .interactiveDismissDisabled(running || success)
        .sheet(isPresented: $showBrowser, onDismiss: browserDidClose) {
            if let url = authorizationURL {
                WorkBuddyAuthorizationBrowser(url: url) { showBrowser = false }
            }
        }
        // Do not cancel in onDisappear: Safari temporarily covers this view.
        // Real exits are explicit while polling, and always cancel the task.
    }

    private func start() {
        loginTask?.cancel()
        cancelLogin()
        let attempt = UUID()
        attemptID = attempt
        errorText = nil
        authorizationURL = nil
        success = false
        running = true
        loginTask = Task { @MainActor in
            do {
                guard attemptID == attempt, !Task.isCancelled, !finished else { return }
                let present: (URL) -> Void = { url in
                    guard attemptID == attempt, !finished else { return }
                    authorizationURL = url
                    showBrowser = true
                }
                if isGlobal {
                    try await WorkBuddyGlobalOAuthManager.shared.login(instanceId: instanceId, present: present)
                } else {
                    try await WorkBuddyOAuthManager.shared.login(instanceId: instanceId, present: present)
                }
                try Task.checkCancellation()
                guard attemptID == attempt, !finished else { return }
                success = true
                running = false
                if showBrowser { showBrowser = false } else { finish(true) }
            } catch is CancellationError {
                guard attemptID == attempt, !finished else { return }
                running = false
            } catch {
                guard attemptID == attempt, !Task.isCancelled, !finished else { return }
                running = false
                errorText = error.localizedDescription
                showBrowser = false
            }
        }
    }

    private func browserDidClose() {
        if success { finish(true); return }
        guard running else { return }
        attemptID = nil
        loginTask?.cancel()
        cancelLogin()
        authorizationURL = nil
        running = false
    }

    private func cancelLogin() {
        if isGlobal {
            WorkBuddyGlobalOAuthManager.shared.cancelLogin(instanceId: instanceId)
        } else {
            WorkBuddyOAuthManager.shared.cancelLogin(instanceId: instanceId)
        }
    }

    private func finish(_ authenticated: Bool) {
        guard !finished else { return }
        finished = true
        attemptID = nil
        loginTask?.cancel()
        loginTask = nil
        showBrowser = false
        authorizationURL = nil
        if !authenticated { cancelLogin() }
        onFinish(authenticated)
        dismiss()
    }
}

private struct WorkBuddyAuthorizationBrowser: UIViewControllerRepresentable {
    let url: URL
    var onDone: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onDone) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {
        context.coordinator.onDone = onDone
    }
    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        var onDone: () -> Void
        init(_ onDone: @escaping () -> Void) { self.onDone = onDone }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { onDone() }
    }
}
