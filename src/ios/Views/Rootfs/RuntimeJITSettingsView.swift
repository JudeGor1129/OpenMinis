import SwiftUI

/// No timers or shell commands: refresh only when visible, returning active, or tapped.
struct RuntimeJITSettingsSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = RuntimeJITStatus([:])
    @State private var requested = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { requested }, set: { value in
                ISHKernel.setRuntimeJITRequested(value)
                refresh()
            })) {
                Label("Runtime JIT on next launch", systemImage: "bolt.circle")
            }
            // Allow a saved request to be switched OFF even in a non-emitting build.
            .disabled(!status.compiled && !requested)
            .accessibilityHint(Text("Runtime JIT changes require restarting Minis after tasks finish."))

            VStack(alignment: .leading, spacing: 6) {
                Text("Current launch").font(.subheadline)
                Text(LocalizedStringKey(status.statusKey))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if status.restartNeeded {
                    Text("Runtime JIT preference saved; finish running tasks before restarting Minis.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)

            if status.valid && status.compiled && status.initialized {
                DisclosureGroup("Runtime JIT diagnostics") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Generated code segments: \(status.generatedSegments)")
                        Text("Code region used: \(status.codeBytes) bytes")
                        Text("These counters describe generated code, not executed code or physical memory.")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button("Refresh Runtime JIT Status") { refresh() }
        } header: {
            Text("Runtime JIT — Experimental")
        } footer: {
            Text("Accelerates supported Shell code only. Off by default. Requires an experimental build and confirmed JIT permission before the first Shell starts. This version does not enable permission itself or assume TrollStore grants it. Unavailable JIT retains the existing AOJIT or interpreter path. Changes take effect on the next App launch; Minis will not restart running tasks.")
        }
        .onAppear { refresh() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { refresh() }
        }
    }

    private func refresh() {
        status = RuntimeJITStatus(ISHKernel.runtimeJITStatus())
        requested = ISHKernel.isRuntimeJITRequested()
    }
}
