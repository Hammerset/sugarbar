import SwiftUI
import SugarbarCore

public struct SyncSettingsRows: View {
    private let coordinator: SyncCoordinator
    private let store: SyncSettingsStore
    @State private var serverURL: String
    @State private var token = ""
    @State private var isEnabled: Bool
    @State private var hasToken: Bool
    @State private var saveError: String?

    public init(coordinator: SyncCoordinator, store: SyncSettingsStore) {
        self.coordinator = coordinator
        self.store = store
        _serverURL = State(initialValue: store.serverURLText)
        _isEnabled = State(initialValue: store.isEnabled)
        _hasToken = State(initialValue: store.hasToken)
    }

    public static let footer = "Your Meals, Doses, Readings, Foods, notes and settings go to the server you configure, whose settings are the ones that count. The access token stays in this device's Keychain; sign-ins, the sensor followed and the poll interval stay on this device. Insulin and readings from Glooko arrive through the server, which holds the Glooko sign-in."

    public var body: some View {
        Toggle("Sync with a server", isOn: $isEnabled)
            .onChange(of: isEnabled) { _, isOn in
                if isOn, canSave, store.configuration() == nil {
                    save()
                } else {
                    store.setEnabled(isOn)
                    coordinator.configurationChanged()
                }
            }
        if let missingSetup {
            Text(missingSetup).font(.caption).foregroundStyle(.orange)
        }
        TextField("Server URL (https://…)", text: $serverURL)
            .autocorrectionDisabled()
            #if os(iOS)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            #endif
        SecureField(hasToken ? "Access token (saved)" : "Access token", text: $token)
            .textContentType(.password)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
        Button("Save") { save() }
            .disabled(!canSave)
        if let saveError {
            Text(saveError).font(.caption).foregroundStyle(.red)
        }
        if !isEnabled {
            Label("Settings, Foods and notes are kept on this device only and can differ from your other devices.", systemImage: "exclamationmark.icloud")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if isEnabled, hasToken, SyncConfiguration.serverURL(from: store.serverURLText) != nil {
            HStack {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(syncStatusLine(coordinator.status, isSyncing: coordinator.isSyncing, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Sync Now") { coordinator.syncNow() }
                    .disabled(coordinator.isSyncing)
            }
            if let error = coordinator.status.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if coordinator.status.serverLacksPens {
                Text("The Sync Server is too old for pen scans. They count on this device, and are sent once the server is updated.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            SettingsHomeLine(coordinator: coordinator)
            GlookoBridgeRows(coordinator: coordinator)
        }
    }

    private var missingSetup: String? {
        guard isEnabled else { return nil }
        let hasURL = SyncConfiguration.serverURL(from: store.serverURLText) != nil
        switch (hasURL, hasToken) {
        case (true, true): return nil
        case (false, false): return "Not syncing yet: enter the server URL and access token, then tap Save."
        case (false, true): return "Not syncing yet: enter the server URL, then tap Save."
        case (true, false): return "Not syncing yet: enter the access token, then tap Save."
        }
    }

    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSave: Bool {
        SyncConfiguration.serverURL(from: serverURL) != nil && (hasToken || !trimmedToken.isEmpty)
    }

    private func save() {
        guard let url = SyncConfiguration.serverURL(from: serverURL) else { return }
        do {
            try store.save(serverURL: url, token: trimmedToken.isEmpty ? nil : trimmedToken)
            token = ""
            serverURL = url.absoluteString
            hasToken = store.hasToken
            isEnabled = true
            saveError = nil
            coordinator.configurationChanged()
        } catch {
            saveError = "Could not save the token to the Keychain."
        }
    }
}
