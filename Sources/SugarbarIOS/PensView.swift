import SwiftUI
import SugarbarCore
import SugarbarUI

/// The pens sugarbar has read, and a read that changes nothing.
struct PensView: View {
    let model: GlucoseViewModel
    @State private var isTesting = false
    @State private var asked: Set<String> = []

    private var defaultKind: Binding<InsulinKind?> {
        Binding(
            get: { model.defaultPenInsulin?.kind },
            // Another kind is another insulin, so its name goes too.
            set: { kind in
                guard kind != model.defaultPenInsulin?.kind else { return }
                model.defaultPenInsulin = kind.map { PenInsulin(kind: $0, name: nil) }
            }
        )
    }

    private var defaultName: Binding<String> {
        Binding(
            get: { model.defaultPenInsulin?.name ?? "" },
            set: { model.defaultPenInsulin?.name = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        )
    }

    var body: some View {
        List {
            PenQuestionsSection(doses: model.allScannedDoses, asked: $asked) { model.setLeftOut($1, scannedDoseId: $0) }
            if !model.pens.isEmpty {
                Section {
                    ForEach(model.pens) { pen in
                        NavigationLink {
                            PenDetailView(model: model, pen: pen)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pen.name)
                                Text("\(pen.kind.label) · read \(pen.lastReadAt.formatted(.relative(presentation: .named)))\(pen.lastReadWasIncomplete ? ", not completely" : "")")
                                    .font(.caption)
                                    .foregroundStyle(pen.lastReadWasIncomplete ? .orange : .secondary)
                            }
                        }
                    }
                }
            }
            Section {
                Picker("Insulin type", selection: defaultKind) {
                    Text("Ask each time").tag(InsulinKind?.none)
                    Text("Bolus (rapid-acting)").tag(InsulinKind?.some(.bolus))
                    Text("Basal (long-acting)").tag(InsulinKind?.some(.basal))
                }
                if let insulin = model.defaultPenInsulin {
                    LabeledContent("Insulin") {
                        TextField("Insulin", text: defaultName, prompt: Text(model.defaultInsulinName(for: insulin.kind).map { "e.g. \($0)" } ?? "Optional"))
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("Default for new pens")
            } footer: {
                Text(model.defaultPenInsulin == nil
                    ? "Choose one, and Scan Pen reads, imports and syncs a new pen without asking which insulin it holds."
                    : "Scan Pen sets a new pen up with this insulin and imports its last \(Pen.defaultImportDays) days at once. It asks only if something looks wrong. If a pen holds another insulin, change it here under that pen.")
            }
            Section {
                Button("Test Read", systemImage: "wave.3.right.circle") { isTesting = true }
                    .disabled(!model.penScanner.isAvailable)
            } footer: {
                Text(model.penScanner.isAvailable
                    ? "Shows what a NovoPen 6 or NovoPen Echo Plus holds without saving or sending anything. To import, use Scan Pen on the main screen."
                    : "This device cannot read pens over NFC.")
            }
        }
        .navigationTitle("Pens")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isTesting) { PenScanView(model: model, purpose: .test) }
    }
}

struct PenDetailView: View {
    let model: GlucoseViewModel
    let pen: Pen
    @Environment(\.dismiss) private var dismiss
    @State private var setup: PenSetup
    @State private var asksAboutDoses = false
    @State private var asked: Set<String> = []

    init(model: GlucoseViewModel, pen: Pen) {
        self.model = model
        self.pen = pen
        var setup = PenSetup(insulin: PenInsulin(kind: pen.kind, name: pen.insulinName))
        setup.name = pen.name
        _setup = State(initialValue: setup)
    }

    private var stored: Pen { model.pens.first { $0.serial == pen.serial } ?? pen }
    private var doses: [InsulinDose] { model.scannedDoses(serial: pen.serial, since: model.now.addingTimeInterval(-30 * 86400)) }
    private var insulinChanged: Bool { setup.kind != stored.kind || setup.trimmedInsulin != stored.insulinName }
    private var isChanged: Bool { insulinChanged || setup.trimmedName != stored.name }

    var body: some View {
        Form {
            Section {
                PenFields(setup: $setup, insulinPrompt: nil)
            } footer: {
                Text("Serial \(pen.serial)")
            }
            PenQuestionsSection(doses: model.scannedDoses(serial: pen.serial, since: .distantPast), asked: $asked) { model.setLeftOut($1, scannedDoseId: $0) }
            Section {
                ForEach(doses.filter { !asked.contains($0.id) && $0.pen?.awaitsAnswer != true }) { dose in
                    PenDoseRow(dose: dose) { model.setLeftOut($1, scannedDoseId: $0) }
                }
            } header: {
                Text("Last 30 days")
            } footer: {
                Text(doses.isEmpty ? "No entries." : "Switch off an entry that was not an injection. It stays out when the pen is scanned again.")
            }
        }
        .navigationTitle(stored.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if insulinChanged, !model.scannedDoses(serial: pen.serial, since: .distantPast).isEmpty { asksAboutDoses = true } else { save(includingDoses: false) }
                }
                .disabled(!isChanged)
                .confirmationDialog("Change the Doses already imported too?", isPresented: $asksAboutDoses, titleVisibility: .visible) {
                    Button("Change All Its Doses") { save(includingDoses: true) }
                    Button("Only New Doses") { save(includingDoses: false) }
                } message: {
                    Text("Change all if the pen was set up wrong. Bolus counts in Insulin on Board and the Forecast; basal does not.")
                }
            }
        }
    }

    private func save(includingDoses: Bool) {
        guard let kind = setup.kind else { return }
        model.updatePen(stored, name: setup.trimmedName, kind: kind, insulinName: setup.trimmedInsulin, includingDoses: includingDoses)
        dismiss()
    }
}
