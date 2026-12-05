import SwiftUI

@MainActor
struct WorkBuddyCreditsSection: View {
    let instance: ProviderInstance
    @ObservedObject private var store = WorkBuddyCreditStore.shared
    @ObservedObject private var auth = WorkBuddyOAuthManager.shared

    var body: some View {
        if let binding = auth.binding(instanceId: instance.id) {
            let state = store.snapshot(instanceId: instance.id)
            let busy = store.isBusy(instanceId: instance.id)
            Section {
                if let credits = state?.credits {
                    if let plan = credits.plan { amountRow("Plan credits", amount: plan) }
                    if let extra = credits.extra { amountRow("Extra credits", amount: extra) }
                    HStack {
                        Text("Remaining credits")
                        Spacer()
                        Text(WorkBuddyNumber.display(credits.total.remaining)).fontWeight(.semibold)
                    }
                    if credits.plan == nil {
                        Text("The provider did not identify the plan breakdown; only the reported total is shown.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Credits not loaded").foregroundStyle(.secondary)
                }
                Button("Daily check-in") {
                    Task { await store.checkIn(instanceId: instance.id) }
                }
                .disabled(busy || !instance.isEnabled)
                Toggle("Automatic check-in", isOn: Binding(
                    get: { store.automaticEnabled(instanceId: instance.id) },
                    set: { store.setAutomatic($0, instanceId: instance.id) }
                ))
                .disabled(!instance.isEnabled)
            } header: {
                HStack {
                    Text("WorkBuddy credits")
                    Spacer()
                    if busy { ProgressView() }
                    else {
                        Button { Task { await store.refresh(instanceId: instance.id) } } label: {
                            Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Refresh credits"))
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Checks in when Minis is opened and the provider says today's check-in is available. Does not run after Minis is closed.")
                    if let checkIn = state?.checkIn {
                        if !checkIn.active { Text("Check-in is not currently available for this account.") }
                        else if checkIn.checkedIn {
                            if let credit = checkIn.credit {
                                Text(String(format: AppLocalized("Checked in today (+%@ credits)"), WorkBuddyNumber.display(credit)))
                            } else { Text("Checked in today") }
                        } else { Text("Not checked in today") }
                    }
                    if let message = state?.error { Text(message).foregroundStyle(.orange) }
                }
            }
            .task(id: binding.sessionID) {
                await store.refresh(instanceId: instance.id)
            }
            .onDisappear { store.cancelClaims(instanceId: instance.id) }
        }
    }
    private func amountRow(_ title: LocalizedStringKey, amount: WorkBuddyCreditAmount) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(String(format: AppLocalized("Used %@ / %@"), WorkBuddyNumber.display(amount.used), WorkBuddyNumber.display(amount.total)))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
