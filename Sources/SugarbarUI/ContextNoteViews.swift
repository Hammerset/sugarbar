import SwiftUI
import SugarbarCore

/// What Sugarbar and Claude should know about the user: standing facts and events.
public struct ContextNotesView: View {
    let model: GlucoseModel
    @State private var edited: ContextNote?

    public init(model: GlucoseModel) { self.model = model }

    public var body: some View {
        let events = model.contextNotes.filter { $0.start != nil }.sorted { $0.start! > $1.start! }
        let facts = model.contextNotes.filter { $0.start == nil }.sorted { $0.createdAt < $1.createdAt }
        List {
            Section {
                rows(facts)
                Button("New Fact…", systemImage: "plus") { edited = ContextNote(kind: .fact, text: "") }
            } header: {
                Text("Good to Know")
            } footer: {
                Text("What is true in general, about you or your therapy. Claude reads these with your data; they never change your settings.")
                    .foregroundStyle(.secondary)
            }
            Section {
                rows(events)
                Button("New Event…", systemImage: "plus") { edited = ContextNote(kind: .illness, text: "", start: Date()) }
            } header: {
                Text("Events")
            } footer: {
                Text("Illness, exercise and the like. Meals eaten then are left out of what is learned about foods.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Notes")
        .sheet(item: $edited) { ContextNoteEditor(model: model, note: $0) }
    }

    private func rows(_ notes: [ContextNote]) -> some View {
        ForEach(notes) { note in
            Button { edited = note } label: {
                VStack(alignment: .leading, spacing: 2) {
                    if !note.text.isEmpty { Text(note.text) }
                    Text(caption(note)).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private func caption(_ note: ContextNote) -> String {
        func text(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated).hour().minute()) }
        var line = note.kind.label
        if let start = note.start {
            line += " · \(text(start))"
            if let end = note.end { line += " to \(text(end))" } else if note.isOngoing { line += ", still going on" }
        }
        return line
    }
}

struct ContextNoteEditor: View {
    let model: GlucoseModel
    @State var note: ContextNote
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var confirmsDelete = false

    private var isSaved: Bool { model.contextNotes.contains { $0.id == note.id } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: Binding(get: { note.kind }, set: change)) {
                        ForEach(ContextKind.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    TextField("What to remember", text: $note.text, axis: .vertical)
                }
                if note.kind.isEvent {
                    Section {
                        DatePicker("Started", selection: Binding(get: { note.start ?? Date() }, set: { note.start = $0 }))
                        Toggle("Still going on", isOn: Binding(get: { note.isOngoing }, set: {
                            note.isOngoing = $0
                            if $0 { note.end = nil }
                        }))
                        if !note.isOngoing {
                            Toggle("Has an end", isOn: Binding(get: { note.end != nil }, set: { note.end = $0 ? max(Date(), note.start ?? Date()) : nil }))
                            if let end = note.end {
                                DatePicker("Ended", selection: Binding(get: { end }, set: { note.end = $0 }))
                            }
                        }
                        Toggle("Leave Meals then out of what is learned", isOn: $note.leavesOutMeals)
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
                if isSaved {
                    Section { Button("Delete Note", role: .destructive) { confirmsDelete = true } }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isSaved ? "Edit Note" : "New Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .confirmationDialog("Delete this note?", isPresented: $confirmsDelete) {
                Button("Delete", role: .destructive) {
                    model.deleteContextNote(note)
                    dismiss()
                }
            }
        }
        .personalSheetSize()
    }

    private func change(_ kind: ContextKind) {
        note.kind = kind
        note.leavesOutMeals = kind.isEvent && kind != .other
        if kind.isEvent {
            note.start = note.start ?? Date()
        } else {
            (note.start, note.end, note.isOngoing) = (nil, nil, false)
        }
    }

    private func save() {
        note.text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        problem = note.validationError
        guard problem == nil else { return }
        model.saveContextNote(note)
        dismiss()
    }
}
