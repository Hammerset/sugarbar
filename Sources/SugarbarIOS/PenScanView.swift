import SwiftUI
import SugarbarCore
import SugarbarUI

/// One pen scan: the first sets the pen up and asks before importing; later ones import at once and show what they did.
struct PenScanView: View {
    enum Purpose { case importDoses, test }

    private enum Step {
        case ready(message: String?)
        case scanning
        case setUp(PenReading)
        case review(PenImport)
        case done(PenImport)
        case tested(PenReading)
    }

    let model: GlucoseViewModel
    var purpose = Purpose.importDoses
    @Environment(\.dismiss) private var dismiss

    @State private var step = Step.ready(message: nil)
    @State private var setup = PenSetup()
    @State private var setupSerial: String?
    /// The user's own choices before importing, by Dose id.
    @State private var choices: [String: Bool] = [:]

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(purpose == .test ? "Test Read" : "Scan Pen")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .interactiveDismissDisabled(isAwaitingImport)
        .task { await scan() }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case let .ready(message):
            ContentUnavailableView {
                Label("Hold the pen to the iPhone", systemImage: "wave.3.right.circle")
            } description: {
                Text(message ?? "The top of the iPhone reads the pen, the same way as for Glooko.")
            } actions: {
                Button("Scan") { Task { await scan() } }.buttonStyle(.borderedProminent)
                copyLog
            }
        case .scanning:
            ProgressView("Reading the pen…")
        case let .setUp(reading):
            Form {
                scanAgain(reading)
                PenSetupSection(setup: $setup, reading: reading, model: model)
                if let plan = plan(for: reading) {
                    PenImportSections(penImport: plan, isPreview: true) { choices[$0] = $1 }
                }
            }
        case let .review(plan):
            Form {
                scanAgain(plan.reading)
                PenImportSections(penImport: applyingChoices(to: plan), isPreview: true) { choices[$0] = $1 }
            }
        case let .done(plan):
            Form {
                scanAgain(plan.reading)
                if plan.isFirstScan, let pen = model.pens.first(where: { $0.serial == plan.pen.serial }) {
                    Section {
                        NavigationLink {
                            PenDetailView(model: model, pen: pen)
                        } label: {
                            LabeledContent("Insulin", value: PenInsulin(kind: pen.kind, name: pen.insulinName).summary)
                        }
                    } header: {
                        Text("New pen, serial \(pen.serial)")
                    } footer: {
                        Text("Does this pen hold another insulin? Change it here.")
                    }
                }
                PenImportSections(penImport: current(plan), isPreview: false, stored: model.allScannedDoses) { model.setLeftOut($1, scannedDoseId: $0) }
            }
        case let .tested(reading):
            PenTestResult(reading: reading) { copyLog }
        }
    }

    @ViewBuilder
    private func scanAgain(_ reading: PenReading) -> some View {
        if !reading.isComplete {
            Section {
                PenNotice(title: "Not everything was read", detail: "The pen moved away too early. \(whatIsMissing(reading)) Scan again to get the rest.")
                Button("Scan Again", systemImage: "arrow.clockwise") { Task { await scan() } }
            }
        }
    }

    private func whatIsMissing(_ reading: PenReading) -> String {
        guard let oldest = reading.entries.last else { return "None of its Doses were read." }
        let date = reading.date(ofPenTime: oldest.penTime).formatted(date: .abbreviated, time: .shortened)
        return "Doses back to \(date) were read; older ones may be missing."
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            if isAwaitingImport || isReady { Button("Cancel") { dismiss() } }
        }
        ToolbarItem(placement: .confirmationAction) {
            switch step {
            case let .setUp(reading):
                Button("Import") {
                    guard let plan = plan(for: reading) else { return }
                    if setup.isDefault { model.defaultPenInsulin = setup.insulin }
                    commit(plan)
                }
                    .disabled(setup.kind == nil || (reading.entries.isEmpty && !reading.isComplete))
            case let .review(plan):
                Button("Import") { commit(applyingChoices(to: plan)) }
            case .done, .tested:
                Button("Done") { dismiss() }
            case .ready, .scanning:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var copyLog: some View {
        if purpose == .test, let log = model.penScanner.lastLog {
            Button("Copy Technical Log") { UIPasteboard.general.string = log }
        }
    }

    private var isReady: Bool { if case .ready = step { true } else { false } }

    private var isAwaitingImport: Bool {
        switch step {
        case .setUp, .review: true
        default: false
        }
    }

    private func scan() async {
        step = .scanning
        choices = [:]
        let pens = Dictionary(uniqueKeysWithValues: model.pens.map { ($0.serial, $0) })
        let isTest = purpose == .test
        do {
            let reading = try await model.penScanner.scan { serial, clock in
                penTimeNeeded(clock: clock, pen: isTest ? nil : pens[serial])
            }
            if isTest {
                step = .tested(reading)
            } else if let pen = model.pens.first(where: { $0.serial == reading.serial }) {
                let plan = model.penImport(of: reading, pen: pen, isFirstScan: false)
                if plan.needsReview { step = .review(plan) } else { commit(plan) }
            } else {
                // A second try with the same pen keeps what was filled in.
                if setupSerial != reading.serial { setup = PenSetup(insulin: model.defaultPenInsulin) }
                setupSerial = reading.serial
                let hasNothing = reading.entries.isEmpty && !reading.isComplete
                if model.defaultPenInsulin != nil, !hasNothing, let plan = plan(for: reading), !plan.needsReviewWithDefaultInsulin {
                    commit(plan)
                } else {
                    step = .setUp(reading)
                }
            }
        } catch is PenScanCancelled {
            step = .ready(message: nil)
        } catch {
            step = .ready(message: error.sugarbarMessage)
        }
    }

    private func plan(for reading: PenReading) -> PenImport? {
        guard let pen = setup.pen(for: reading) else { return nil }
        return applyingChoices(to: model.penImport(of: reading, pen: pen, isFirstScan: true))
    }

    private func applyingChoices(to plan: PenImport) -> PenImport {
        var plan = plan
        for (id, isLeftOut) in choices { plan.setLeftOut(isLeftOut, id: id) }
        return plan
    }

    private func commit(_ plan: PenImport) {
        model.importPen(plan)
        step = .done(plan)
    }

    /// The import as it stands now, with what the user or another device has changed since.
    private func current(_ plan: PenImport) -> PenImport {
        var plan = plan
        let oldest = plan.rows.last?.dose.timestamp ?? .distantFuture
        for dose in model.scannedDoses(serial: plan.pen.serial, since: oldest.addingTimeInterval(-60)) {
            guard let row = plan.rows.first(where: { $0.id == dose.id }), row.dose.isLeftOut != dose.isLeftOut || row.dose.pen?.decidedAt != dose.pen?.decidedAt else { continue }
            plan.setLeftOut(dose.isLeftOut, id: dose.id)
        }
        return plan
    }
}

/// What a pen holds. The user can set one as the default, so a new pen is not asked about.
struct PenInsulin: Codable, Equatable {
    var kind: InsulinKind
    var name: String?

    private static let key = "defaultPenInsulin"

    var summary: String { [kind == .bolus ? "Bolus" : "Basal", name].compactMap { $0 }.joined(separator: ", ") }

    static func load(from defaults: UserDefaults) -> PenInsulin? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PenInsulin.self, from: $0) }
    }

    static func save(_ insulin: PenInsulin?, to defaults: UserDefaults) {
        defaults.set(insulin.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}

struct PenSetup: Equatable {
    var name = ""
    /// Nil until chosen: the pen cannot tell, and a guess would count long-acting insulin as rapid-acting.
    var kind: InsulinKind?
    var insulinName = ""
    var days = Pen.defaultImportDays
    /// Also use this insulin for every new pen, without asking.
    var isDefault = false

    init(insulin: PenInsulin? = nil) {
        kind = insulin?.kind
        insulinName = insulin?.name ?? ""
    }

    var insulin: PenInsulin? { kind.map { PenInsulin(kind: $0, name: trimmedInsulin) } }

    static let defaultName = "NovoPen"

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? Self.defaultName : name.trimmingCharacters(in: .whitespaces) }
    var trimmedInsulin: String? {
        let text = insulinName.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    func pen(for reading: PenReading) -> Pen? {
        kind.map { Pen(reading: reading, name: trimmedName, kind: $0, insulinName: trimmedInsulin, importDays: days) }
    }
}

/// Name, kind and insulin of a pen, for its first scan and for changing it later.
struct PenFields: View {
    @Binding var setup: PenSetup
    let insulinPrompt: String?

    var body: some View {
        Picker("Insulin type", selection: $setup.kind) {
            if setup.kind == nil { Text("Choose…").tag(InsulinKind?.none) }
            Text("Bolus (rapid-acting)").tag(InsulinKind?.some(.bolus))
            Text("Basal (long-acting)").tag(InsulinKind?.some(.basal))
        }
        LabeledContent("Insulin") {
            TextField("Insulin", text: $setup.insulinName, prompt: Text(insulinPrompt ?? "Optional"))
                .multilineTextAlignment(.trailing)
        }
        LabeledContent("Name") {
            TextField("Name", text: $setup.name, prompt: Text(PenSetup.defaultName))
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct PenSetupSection: View {
    @Binding var setup: PenSetup
    let reading: PenReading
    let model: GlucoseViewModel

    var body: some View {
        Section {
            PenFields(setup: $setup, insulinPrompt: setup.kind.flatMap { model.defaultInsulinName(for: $0) }.map { "e.g. \($0)" })
            Picker("Import the last", selection: $setup.days) {
                ForEach([1, 7, 14, 30], id: \.self) { days in Text(days == 1 ? "day" : "\(days) days").tag(days) }
            }
            if setup.kind != nil, setup.insulin != model.defaultPenInsulin { Toggle("Use this insulin for every new pen", isOn: $setup.isDefault) }
        } header: {
            Text("New pen, serial \(reading.serial)")
        } footer: {
            Text(setup.kind == nil
                ? "The pen does not know which insulin it holds. Choose it to see what would be imported."
                : "Asked once for each pen. You can change it later in Settings under Pens.")
        }
    }
}

/// What a scan found, with a switch on every entry. Nothing here is saved while `isPreview`.
struct PenImportSections: View {
    let penImport: PenImport
    let isPreview: Bool
    /// Once saved, everything read from any pen, so a question left open by an earlier scan is asked again.
    var stored: [InsulinDose] = []
    let setLeftOut: (_ id: String, _ isLeftOut: Bool) -> Void
    @State private var asked: Set<String> = []

    private var shown: [PenImport.Row] { isPreview ? penImport.rows.filter { $0.isNew || $0.isChanged } : penImport.news }
    private func isQuestion(_ row: PenImport.Row) -> Bool { asked.contains(row.id) || row.dose.pen?.awaitsAnswer == true }
    private var needsLook: [PenImport.Row] { listed.filter { $0.dose.isLeftOut || $0.dose.pen?.needsCheck == true || $0.dose.pen?.isDecidedByUser == true } }
    private var plain: [PenImport.Row] {
        let looked = Set(needsLook.map(\.id))
        return listed.filter { !looked.contains($0.id) }
    }
    private var listed: [PenImport.Row] { shown.filter { !isQuestion($0) } }

    var body: some View {
        ForEach(penImport.warnings, id: \.message) { warning in
            Section { PenNotice(title: "Check this", detail: warning.message) }
        }
        PenQuestionsSection(
            doses: isPreview ? penImport.rows.map(\.dose) : stored, asked: $asked,
            copies: Dictionary(uniqueKeysWithValues: penImport.rows.compactMap { row in row.copy.map { (row.id, $0) } }), setLeftOut: setLeftOut
        )
        Section {
            Text(summary).font(.headline)
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
        } header: {
            Text(isPreview ? "Not saved yet" : penImport.pen.name)
        }
        if !needsLook.isEmpty {
            Section {
                ForEach(needsLook) { row in PenDoseRow(dose: row.dose, copy: row.copy, setLeftOut: setLeftOut) }
            } header: {
                Text("Priming shots and other checks")
            } footer: {
                Text("Switched off means not counted in Insulin on Board, the graph or Glooko. Sugarbar takes up to 2 u as priming when the same pen fires again within 2 minutes, whatever the size. Of several in a row only the last counts. When it is unsure, it asks.")
            }
        }
        if !plain.isEmpty {
            Section("Doses") {
                ForEach(plain) { row in PenDoseRow(dose: row.dose, copy: row.copy, setLeftOut: setLeftOut) }
            }
        }
        if !penImport.reading.rejected.isEmpty {
            Section {
                ForEach(Array(penImport.reading.rejected.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(penImport.reading.date(ofPenTime: entry.penTime).formatted(date: .abbreviated, time: .shortened))
                        Text(entry.message).font(.caption).foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("Entries not imported")
            } footer: {
                Text("If one of these was a real injection, log it by hand.")
            }
        }
    }

    private var summary: String {
        let counted = shown.filter { !$0.dose.isLeftOut }
        guard !shown.isEmpty else {
            if !penImport.rows.isEmpty { return "No new Doses" }
            return penImport.reading.isComplete ? "No Doses in this period" : "No Doses read"
        }
        let count = counted.count == 1 ? "1 Dose of \(formatUnits(counted[0].dose.units)) u" : "\(counted.count) Doses"
        return isPreview ? "\(count) to import" : "\(count) counted"
    }

    private var detail: String? {
        let leftOut = shown.filter(\.dose.isLeftOut).count
        let fromGlooko = shown.filter { $0.copy == .penDoseInGlooko || $0.copy == .typedIntoGlooko }.count
        let entered = shown.filter { $0.copy == .enteredByHand }.count
        var parts: [String] = []
        if leftOut > 0 { parts.append("\(leftOut) left out") }
        if fromGlooko > 0 { parts.append("\(fromGlooko) already here from Glooko") }
        if entered > 0 { parts.append("\(entered) entered by hand before") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") + (fromGlooko + entered > 0 ? ". Each counts once." : "")
    }
}

/// "Was this priming or a Dose?", with one tap per shot. A shot answered here stays in place, so a second tap cannot
/// land on the next one and a wrong answer is easy to change.
struct PenQuestionsSection: View {
    let doses: [InsulinDose]
    @Binding var asked: Set<String>
    var copies: [String: PenImport.Copy] = [:]
    let setLeftOut: (_ id: String, _ isLeftOut: Bool) -> Void

    var body: some View {
        let questions = penQuestions(in: doses, asked: asked)
        if !questions.isEmpty {
            Section {
                ForEach(questions) { question in
                    PenQuestionRow(question: question, copy: copies[question.id]) { isLeftOut in
                        asked.formUnion(questions.map(\.id))
                        setLeftOut(question.id, isLeftOut)
                    }
                }
            } header: {
                Text("Was this priming or a Dose?")
            } footer: {
                Text("Until you answer, a shot counts in Insulin on Board and is not sent to Glooko. You can answer later in Settings under Pens.")
            }
        }
    }
}

private struct PenQuestionRow: View {
    let question: PenQuestion
    let copy: PenImport.Copy?
    let answer: (_ isPriming: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(formatUnits(question.dose.units)) u").fontWeight(.semibold)
                    Text(question.dose.timestamp.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))
                        .foregroundStyle(.secondary)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                button("Priming", isPriming: true)
                button("Dose", isPriming: false)
            }
        }
        .padding(.vertical, 2)
    }

    private func button(_ title: String, isPriming: Bool) -> some View {
        let isChosen = question.dose.pen?.isDecidedByUser == true && question.dose.isLeftOut == isPriming
        return Button { answer(isPriming) } label: {
            Label(title, systemImage: isChosen ? "checkmark.circle.fill" : "circle").frame(maxWidth: .infinity)
        }
        // Not the row's default style: a tap anywhere in the row would press both.
        .buttonStyle(.bordered)
        .tint(isChosen ? .accentColor : .secondary)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private var detail: String {
        var parts: [String] = []
        if let units = question.nextUnits, let seconds = question.nextAfter {
            parts.append("\(formatUnits(units)) u followed \(seconds < 120 ? "\(seconds) s" : "\(seconds / 60) min") later.")
        }
        if question.isMissingInGlooko { parts.append("Glooko has the Doses around it, but not this one.") }
        switch copy {
        case .penDoseInGlooko: parts.append("Glooko has it as a Dose.")
        case .typedIntoGlooko: parts.append("One like it was typed into Glooko.")
        case .enteredByHand: parts.append("You entered one like it by hand.")
        case nil: break
        }
        return parts.joined(separator: " ")
    }
}

struct PenNotice: View {
    let title: String
    let detail: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(.orange)
    }
}

/// One entry of a pen's log and whether it counts.
struct PenDoseRow: View {
    let dose: InsulinDose
    var copy: PenImport.Copy?
    let setLeftOut: (_ id: String, _ isLeftOut: Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { !dose.isLeftOut }, set: { setLeftOut(dose.id, !$0) })) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(formatUnits(dose.units)) u").fontWeight(.semibold).strikethrough(dose.isLeftOut)
                    Text(dose.timestamp.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))
                        .foregroundStyle(.secondary)
                }
                if let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(dose.pen?.needsCheck == true ? .orange : .secondary)
                }
            }
        }
    }

    private var note: String? {
        let copyNote: String? = switch (copy, dose.isLeftOut) {
        case (.penDoseInGlooko, false): "Already here from Glooko"
        case (.typedIntoGlooko, false): "Replaces the one typed into Glooko"
        case (.enteredByHand, false): "Replaces the one you entered"
        case (.typedIntoGlooko, true): "The one typed into Glooko counts instead"
        case (.enteredByHand, true): "The one you entered counts instead"
        case (.penDoseInGlooko, true), (nil, _): nil
        }
        let markNote: String? = switch dose.pen?.mark {
        case .priming: "Looks like a priming shot, not counted"
        case .unsure, .unsureNotInGlooko: "Counted. Was this priming or a Dose?"
        case .primingButEntered: "Counted, because you entered it too. Was this a priming shot?"
        case .notInGlooko: "Counted. Glooko has the Doses around it, but not this one."
        case .user: dose.isLeftOut ? "Left out by you" : "Counted by you"
        case nil: nil
        }
        let notes = [markNote, copyNote].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }
}

/// Exactly what the pen returned. Nothing is saved or sent.
private struct PenTestResult<Log: View>: View {
    let reading: PenReading
    @ViewBuilder let log: Log

    var body: some View {
        Form {
            Section {
                Label("Nothing was saved or sent", systemImage: "checkmark.shield")
                if !reading.isComplete { PenNotice(title: "Not everything was read", detail: "The pen moved away too early, or answered in a way sugarbar does not understand.") }
                LabeledContent("Pen", value: reading.model)
                LabeledContent("Serial", value: reading.serial)
                if let software = reading.software { LabeledContent("Software", value: software) }
                LabeledContent("Entries in the pen", value: reading.entryCount.map(String.init) ?? "Not said")
                LabeledContent("Entries read", value: "\(reading.entries.count + reading.rejected.count)")
                LabeledContent("Read at", value: reading.readAt.formatted(date: .omitted, time: .standard))
                log
            } footer: {
                Text("Reads the last \(Pen.firstScanDays) days. Compare times and units with Glooko. The technical log holds the pen's serial number and Doses.")
            }
            if !reading.rejected.isEmpty {
                Section("Would not be imported") {
                    ForEach(Array(reading.rejected.enumerated()), id: \.offset) { _, entry in
                        LabeledContent(reading.date(ofPenTime: entry.penTime).formatted(date: .abbreviated, time: .standard), value: entry.message)
                    }
                }
            }
            Section("Entries, newest first") {
                ForEach(Array(reading.entries.enumerated()), id: \.offset) { _, entry in
                    LabeledContent(reading.date(ofPenTime: entry.penTime).formatted(date: .abbreviated, time: .standard), value: "\(formatUnits(entry.units)) u")
                }
            }
        }
    }
}
