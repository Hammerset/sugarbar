import SwiftUI
import SugarbarCore
import SugarbarUI

struct SettingsView: View {
    let model: GlucoseModel
    let launchAtLogin: LaunchAtLoginControlling

    @State private var isSignedIn: Bool
    @State private var email: String
    @State private var password: String
    @State private var isGlookoSignedIn: Bool
    @State private var glookoEmail: String
    @State private var glookoPassword: String
    @State private var urgentLow: Double
    @State private var low: Double
    @State private var high: Double
    @State private var urgentHigh: Double
    @State private var cadence: Double
    @State private var selectedPatientId: String
    @State private var launchEnabled: Bool
    @State private var thresholdError: String?
    @State private var didSave = false
    @State private var tab = SettingsTab.glucose

    init(model: GlucoseModel, launchAtLogin: LaunchAtLoginControlling) {
        self.model = model
        self.launchAtLogin = launchAtLogin
        let settings = model.settings
        _isSignedIn = State(initialValue: model.accountEmail != nil)
        _email = State(initialValue: model.accountEmail ?? "")
        _password = State(initialValue: "")
        _isGlookoSignedIn = State(initialValue: model.glookoAccountEmail != nil)
        _glookoEmail = State(initialValue: model.glookoAccountEmail ?? "")
        _glookoPassword = State(initialValue: "")
        _urgentLow = State(initialValue: settings.thresholds.urgentLow)
        _low = State(initialValue: settings.thresholds.low)
        _high = State(initialValue: settings.thresholds.high)
        _urgentHigh = State(initialValue: settings.thresholds.urgentHigh)
        _cadence = State(initialValue: settings.pollCadence)
        _selectedPatientId = State(initialValue: settings.selectedPatientId ?? "")
        _launchEnabled = State(initialValue: launchAtLogin.isEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $tab) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 4)
            Form {
                switch tab {
                case .glucose:
                    accountSection
                    sensorSection
                    referenceRangeSection
                    pollingSection
                    saveSection
                    AlertsSection(model: model)
                case .insulin:
                    TherapySettingsSection(model: model)
                    DosingSettingsSection(model: model)
                case .accounts:
                    glookoSection
                    SyncSection(model: model)
                    generalSection
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 520)
        .frame(minHeight: 420, idealHeight: 760)
    }

    private var accountSection: some View {
        Section("LibreLinkUp Account") {
            if isSignedIn {
                LabeledContent("Signed in", value: email)
                Button("Sign Out", role: .destructive) {
                    model.signOut()
                    isSignedIn = false
                    password = ""
                }
            } else {
                TextField("Email", text: $email)
                    .textContentType(.username)
                SecureField("Password", text: $password)
                    .textContentType(.password)
                Button("Sign In") {
                    model.signIn(Credentials(email: email, password: password))
                    isSignedIn = true
                    password = ""
                }
                .disabled(email.isEmpty || password.isEmpty)
            }
        }
    }

    private var sensorSection: some View {
        Section("Sensor") {
            ConnectionRows(
                connections: model.availableConnections,
                selectedPatientId: $selectedPatientId,
                isSignedIn: isSignedIn,
                load: { try await model.loadConnections() }
            )
        }
    }

    private var glookoSection: some View {
        Section {
            if isGlookoSignedIn {
                LabeledContent("Signed in", value: glookoEmail)
                if let error = model.insulinSyncError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Button("Sign Out", role: .destructive) {
                    model.signOutGlooko()
                    isGlookoSignedIn = false
                    glookoPassword = ""
                }
            } else {
                TextField("Email", text: $glookoEmail)
                    .textContentType(.username)
                SecureField("Password", text: $glookoPassword)
                    .textContentType(.password)
                Button("Sign In") {
                    model.signInGlooko(Credentials(email: glookoEmail, password: glookoPassword))
                    isGlookoSignedIn = true
                    glookoPassword = ""
                }
                .disabled(glookoEmail.isEmpty || glookoPassword.isEmpty)
            }
        } header: {
            Text("Glooko Account (Insulin)")
        } footer: {
            Text("Optional. Shows pen and manually logged doses from Glooko on the history graph.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var referenceRangeSection: some View {
        Section("Reference Range (mmol/L)") {
            thresholdRow("Urgent low", value: $urgentLow)
            thresholdRow("Low", value: $low)
            thresholdRow("High", value: $high)
            thresholdRow("Urgent high", value: $urgentHigh)
            if let thresholdError {
                Text(thresholdError).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var pollingSection: some View {
        Section("Polling") {
            LabeledContent("Interval") {
                HStack {
                    Slider(value: $cadence, in: Settings.cadenceRange, step: 5)
                    Text("\(Int(cadence))s")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
    }

    private var generalSection: some View {
        Section {
            Toggle("Launch at login", isOn: $launchEnabled)
                .disabled(!launchAtLogin.isAvailable)
                .onChange(of: launchEnabled) { _, newValue in
                    do {
                        try launchAtLogin.setEnabled(newValue)
                    } catch {
                        launchEnabled = launchAtLogin.isEnabled
                    }
                }
            if !launchAtLogin.isAvailable {
                Text("Available when running the packaged app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var saveSection: some View {
        Section {
            HStack {
                Button("Save Changes") { saveChanges() }
                    .keyboardShortcut(.defaultAction)
                if didSave {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
    }

    private func thresholdRow(_ label: String, value: Binding<Double>) -> some View {
        LabeledContent(label) {
            HStack {
                TextField(label, value: value, format: .number.precision(.fractionLength(1)))
                    .labelsHidden()
                    .frame(width: 70)
                    .multilineTextAlignment(.trailing)
                Stepper(label, value: value, in: 0...40, step: 0.1)
                    .labelsHidden()
            }
        }
    }

    private func saveChanges() {
        guard let thresholds = Thresholds.validated(
            urgentLow: urgentLow, low: low, high: high, urgentHigh: urgentHigh
        ) else {
            didSave = false
            thresholdError = "Each level must be higher than the one above it."
            return
        }
        thresholdError = nil
        let cadence = cadence
        let patientId = selectedPatientId.isEmpty ? nil : selectedPatientId
        model.updateSettings {
            $0.thresholds = thresholds
            $0.pollCadence = cadence
            $0.selectedPatientId = patientId
        }
        didSave = true
    }
}

private enum SettingsTab: CaseIterable {
    case glucose, insulin, accounts

    var title: String {
        switch self {
        case .glucose: "Glucose & Alerts"
        case .insulin: "Insulin & Meals"
        case .accounts: "Accounts & Sync"
        }
    }
}
