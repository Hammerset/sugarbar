import SwiftUI
import SugarbarCore

/// Which LibreLinkUp connection to follow. An empty selection follows the first one.
public struct ConnectionRows: View {
    private let connections: [Connection]
    @Binding private var selectedPatientId: String
    private let isSignedIn: Bool
    private let load: () async throws -> Void
    @State private var error: String?

    public init(
        connections: [Connection],
        selectedPatientId: Binding<String>,
        isSignedIn: Bool,
        load: @escaping () async throws -> Void
    ) {
        self.connections = connections
        _selectedPatientId = selectedPatientId
        self.isSignedIn = isSignedIn
        self.load = load
    }

    public var body: some View {
        Group {
            if connections.count > 1 {
                Picker("Following", selection: $selectedPatientId) {
                    Text("Automatic").tag("")
                    ForEach(connections, id: \.patientId) { connection in
                        Text(connection.displayName).tag(connection.patientId)
                    }
                }
            } else if let only = connections.first {
                LabeledContent("Following", value: only.displayName)
            } else {
                Text(isSignedIn ? "No connections loaded yet." : "Sign in to load sensor connections.")
                    .foregroundStyle(.secondary)
            }
            Button("Reload Connections") { Task { await reload() } }
                .disabled(!isSignedIn)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .task(id: isSignedIn) {
            if isSignedIn, connections.isEmpty { await reload() }
        }
    }

    private func reload() async {
        error = nil
        do {
            try await load()
        } catch {
            logDiagnostic("loadConnections", error)
            self.error = error.sugarbarMessage
        }
    }
}

private extension Connection {
    var displayName: String {
        let name = "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? patientId : name
    }
}
