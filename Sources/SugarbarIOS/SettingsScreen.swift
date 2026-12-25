import SwiftUI
import SugarbarCore
import SugarbarUI

struct SettingsScreen: View {
    let model: GlucoseViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Glucose & Alerts") {
                    NavigationLink {
                        AlertSettingsView(model: model)
                    } label: {
                        Label("Alerts", systemImage: "bell")
                    }
                    NavigationLink {
                        LiveActivitySettingsView(model: model)
                    } label: {
                        Label("Lock Screen", systemImage: "lock.iphone")
                    }
                }
                Section("Sensor") {
                    ConnectionRows(
                        connections: model.availableConnections,
                        selectedPatientId: Binding(
                            get: { model.settings.selectedPatientId ?? "" },
                            set: { patientId in
                                model.updateSettings { $0.selectedPatientId = patientId.isEmpty ? nil : patientId }
                            }
                        ),
                        isSignedIn: model.isSignedIn,
                        load: { try await model.loadConnections() }
                    )
                }
                Section("Insulin & Meals") {
                    NavigationLink {
                        TherapySettingsView(model: model)
                    } label: {
                        Label("Therapy Settings", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink {
                        DosingSettingsView(model: model)
                    } label: {
                        Label("Dose Settings", systemImage: "syringe")
                    }
                    NavigationLink {
                        PensView(model: model)
                    } label: {
                        Label("Pens", systemImage: "wave.3.right.circle")
                            .badge(penQuestions(in: model.allScannedDoses).count)
                    }
                    NavigationLink {
                        FoodsView(model: model)
                    } label: {
                        Label("Foods", systemImage: "fork.knife")
                    }
                    NavigationLink {
                        ContextNotesView(model: model)
                    } label: {
                        Label("Notes", systemImage: "note.text")
                    }
                }
                Section {
                    NavigationLink {
                        SyncSettingsView(model: model)
                    } label: {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button("Sign Out of LibreLinkUp", role: .destructive) {
                        dismiss()
                        model.signOut()
                    }
                } header: {
                    Text("Accounts & Sync")
                }
                healthSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var healthSection: some View {
        if model.healthAccess != .unavailable {
            Section {
                LabeledContent {
                    Text(healthStatus)
                } label: {
                    Label("Save Meals", systemImage: "heart")
                }
                if model.healthAccess == .notDetermined {
                    Button("Allow Saving to Apple Health") { Task { await model.authorizeHealth() } }
                }
            } header: {
                Text("Apple Health")
            } footer: {
                if model.healthAccess == .denied {
                    Text("Meals stay in Sugarbar but are not saved to Apple Health. Turn on Carbohydrates in the Health app under Sharing › Apps › Sugarbar.")
                }
            }
        }
    }

    private var healthStatus: String {
        switch model.healthAccess {
        case .allowed: "On"
        case .denied: "Off"
        case .notDetermined, .unavailable: "Not set up"
        }
    }
}
