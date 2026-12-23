import SwiftUI
import SugarbarCore

/// One section per group of settings changed both here and on the Sync Server, for the user to pick from.
/// Shown under Sync and above the settings themselves.
public struct SettingsConflictSections: View {
    private let model: GlucoseModel
    private let kinds: Set<SyncKind>?
    private let onPick: () -> Void

    /// `kinds` limits it to those a screen is about.
    public init(model: GlucoseModel, kinds: Set<SyncKind>? = nil, onPick: @escaping () -> Void = {}) {
        self.model = model
        self.kinds = kinds
        self.onPick = onPick
    }

    public var body: some View {
        ForEach(model.sync.status.conflicts.filter { kinds?.contains($0.kind) != false }) { conflict in
            SettingsConflictSection(conflict: conflict, differences: conflict.differences(from: model.settings)) { choice in
                model.sync.resolveConflict(conflict.kind, keeping: choice)
                onPick()
            }
        }
    }
}

struct SettingsConflictSection: View {
    let conflict: SettingsConflict
    let differences: [SettingsDifference]?
    let onPick: (SettingsChoice) -> Void

    var body: some View {
        Section {
            if let differences {
                ForEach(differences) { difference in
                    LabeledContent(difference.name) {
                        VStack(alignment: .trailing) {
                            Text("Here \(difference.device)")
                            Text("Server \(difference.server)")
                        }
                    }
                }
                if differences.isEmpty {
                    Text("They differ by less than is shown here.").foregroundStyle(.secondary)
                }
            } else {
                Text("This version of the app cannot read the server's copy. Update the app before you pick.")
            }
            Button("Use This Device's") { onPick(.thisDevice) }
            Button("Use the Server's") { onPick(.server) }
                .disabled(differences == nil)
        } header: {
            Label("\(conflict.name): Pick One", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } footer: {
            Text("Changed on this device and, \(conflict.serverDate.formatted(.relative(presentation: .named))), on another one. Until you pick, this device uses its own values, and your other devices and the server's alerts use the server's.")
                .foregroundStyle(.secondary)
        }
    }
}

/// Where the settings on this device are kept, in one line.
public struct SettingsHomeLine: View {
    private let coordinator: SyncCoordinator

    public init(coordinator: SyncCoordinator) { self.coordinator = coordinator }

    public var body: some View {
        Label {
            Text(settingsHomeText(coordinator.status, isEnabled: coordinator.isEnabled))
        } icon: {
            Image(systemName: coordinator.isEnabled ? "checkmark.icloud" : "iphone.slash").accessibilityHidden(true)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}

func settingsHomeText(_ status: SyncStatus, isEnabled: Bool) -> String {
    guard isEnabled else {
        return "These settings are kept on this device only. Set up Sync to keep them on your server and the same on every device."
    }
    guard status.lastSync != nil else {
        return "This device has not reached your server yet, so these settings may differ from it."
    }
    guard !status.pendingSettings.isEmpty else { return "Kept on your server. This device has a copy for when it is offline." }
    let names = status.pendingSettings.map(\.settingsName).formatted(.list(type: .and))
    return "Changed here and not on your server yet: \(names). In use on this device, and sent when the server can be reached."
}
