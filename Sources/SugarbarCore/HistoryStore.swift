import Foundation

/// Never pruned. Readings are de-duplicated by time; Doses by `id`, the latest copy winning.
/// `doses(in:)` is already reconciled: each injection once, without scanned entries that are left out.
public protocol HistoryStore: AnyObject, Sendable {
    func readings(in interval: ClosedRange<Date>) -> [Reading]
    func doses(in interval: ClosedRange<Date>) -> [InsulinDose]
    @discardableResult func append(readings: [Reading]) -> Int
    @discardableResult func append(doses: [InsulinDose]) -> Int
    func delete(dose: InsulinDose)
    /// Every stored Dose, not reconciled: a superseded manual Dose is still here.
    func allDoses() -> [InsulinDose]
    /// Doses deleted and not stored again since. Deletions recorded before they carried a time are left out.
    func doseDeletions() -> [DoseDeletion]
    func earliestReadingDate() -> Date?
    func glookoEchoes() -> Set<GlookoEcho>
    func setGlookoEchoes(_ echoes: Set<GlookoEcho>)
    func glookoZones() -> GlookoZones
    @discardableResult func updateGlookoZones(_ change: (inout GlookoZones) -> Void) -> GlookoZones
    /// The pens sugarbar scans itself.
    func pens() -> [Pen]
    func save(pen: Pen)
}

public extension HistoryStore {
    /// Delete-then-append, so an edit that moves a Dose into another month leaves no copy behind.
    func replace(_ old: InsulinDose, with new: InsulinDose) {
        delete(dose: old)
        append(doses: [new])
    }

    func recentManualDoses(now: Date, lookback: TimeInterval = 48 * 3600) -> [InsulinDose] {
        doses(in: now.addingTimeInterval(-lookback)...now.addingTimeInterval(86400))
            .filter(\.isManual)
            .reversed()
    }

    /// Every entry scanned from pens, newest first, with those that are left out.
    func scannedDoses(serial: String? = nil, since: Date = .distantPast) -> [InsulinDose] {
        allDoses()
            .filter { dose in dose.isScanned && dose.timestamp >= since && (serial.map { dose.pen?.serial == $0 } ?? true) }
            .reversed()
    }

    func latestInsulinName(kind: InsulinKind, now: Date, lookback: TimeInterval = 30 * 86400) -> String? {
        doses(in: now.addingTimeInterval(-lookback)...now)
            .last { $0.kind == kind && $0.insulinName != nil }?
            .insulinName
    }
}

/// How far outside an interval reconciliation must look.
public let doseReconciliationMargin: TimeInterval = 3 * 3600

/// Reconciliation must see the Doses just outside the interval, or a manual Dose at its edge
/// would lose the Dose that supersedes it. In the hour DST repeats, Glooko's copy can be an hour off.
func reconciledDoses(in interval: ClosedRange<Date>, echoes: Set<GlookoEcho>, glookoTimeZone: TimeZone?, raw: (ClosedRange<Date>) -> [InsulinDose]) -> [InsulinDose] {
    let widened = interval.lowerBound.addingTimeInterval(-doseReconciliationMargin)...interval.upperBound.addingTimeInterval(doseReconciliationMargin)
    return reconcileDoses(raw(widened), echoes: echoes, glookoTimeZone: glookoTimeZone).filter { interval.contains($0.timestamp) }
}

public struct DoseDeletion: Equatable, Sendable {
    public let id: String
    public let timestamp: Date

    public var isManual: Bool { id.hasPrefix(manualDoseIdPrefix) }
    public var isScanned: Bool { id.hasPrefix(scannedDoseIdPrefix) }
    public var isFromGlooko: Bool { !isManual && !isScanned }
}

struct DoseTombstone: Codable {
    let deletedDoseId: String
    let timestamp: Date?
}

/// LibreLinkUp and Glooko stamp the same sensor Reading a few seconds apart.
public let duplicateReadingTolerance: TimeInterval = 30

/// Where a Reading belongs in `sorted`, or nil when one that close is already there.
func insertionIndex(of reading: Reading, in sorted: [Reading]) -> Int? {
    let index = sorted.partitioningIndex { $0.timestamp >= reading.timestamp }
    if index < sorted.count, sorted[index].timestamp.timeIntervalSince(reading.timestamp) <= duplicateReadingTolerance {
        return nil
    }
    if index > 0, reading.timestamp.timeIntervalSince(sorted[index - 1].timestamp) <= duplicateReadingTolerance {
        return nil
    }
    return index
}

@discardableResult
func insertReading(_ reading: Reading, into sorted: inout [Reading]) -> Bool {
    guard let index = insertionIndex(of: reading, in: sorted) else { return false }
    sorted.insert(reading, at: index)
    return true
}

func readingsSlice(_ sorted: [Reading], in interval: ClosedRange<Date>) -> ArraySlice<Reading> {
    let start = sorted.partitioningIndex { $0.timestamp >= interval.lowerBound }
    let end = sorted.partitioningIndex { $0.timestamp > interval.upperBound }
    return sorted[start..<max(start, end)]
}

extension Array {
    func partitioningIndex(where belongsInSecondPartition: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if belongsInSecondPartition(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// Append-only month files, so a poll writes a line rather than rewriting the whole history.
public final class FileHistoryStore: HistoryStore, @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private var readingMonths: [MonthKey: [Reading]] = [:]
    private var doseMonths: [MonthKey: [String: InsulinDose]] = [:]
    private var deletionMonths: [MonthKey: [String: Date]] = [:]
    private var echoes: Set<GlookoEcho>?
    private var zones: GlookoZones?
    private var storedPens: [Pen]?

    public init(directory: URL = FileHistoryStore.defaultDirectory()) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The Mac app is ad-hoc signed, so the OS does not grant it the group container.
    public static func defaultDirectory() -> URL {
        #if os(iOS)
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: sugarbarAppGroupIdentifier) {
            return group.appending(path: "History", directoryHint: .isDirectory)
        }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appending(path: "Sugarbar/History", directoryHint: .isDirectory)
    }

    public func readings(in interval: ClosedRange<Date>) -> [Reading] {
        lock.withLock {
            MonthKey.covering(interval).flatMap { readingsSlice(loadedReadings($0), in: interval) }
        }
    }

    public func doses(in interval: ClosedRange<Date>) -> [InsulinDose] {
        lock.withLock {
            reconciledDoses(in: interval, echoes: loadedEchoes(), glookoTimeZone: loadedZones().timeZone) { widened in
                MonthKey.covering(widened).flatMap { loadedDoses($0).values.filter { widened.contains($0.timestamp) } }
            }
        }
    }

    @discardableResult
    public func append(readings: [Reading]) -> Int {
        lock.withLock {
            var added: [MonthKey: [Reading]] = [:]
            for reading in readings.map(\.wholeSecond) {
                let key = MonthKey(reading.timestamp)
                let neighbours = Set([
                    MonthKey(reading.timestamp.addingTimeInterval(-duplicateReadingTolerance)),
                    MonthKey(reading.timestamp.addingTimeInterval(duplicateReadingTolerance)),
                ]).subtracting([key])
                if neighbours.contains(where: { insertionIndex(of: reading, in: loadedReadings($0)) == nil }) { continue }
                // Taken out of the cache so the insert mutates in place instead of copying the month.
                var month = readingMonths.removeValue(forKey: key) ?? readReadings(key)
                if insertReading(reading, into: &month) {
                    added[key, default: []].append(reading)
                }
                readingMonths[key] = month
            }
            for (key, rows) in added {
                appendLines(rows.map(encodeReadingLine), to: readingsFile(key))
            }
            return added.values.reduce(0) { $0 + $1.count }
        }
    }

    @discardableResult
    public func append(doses: [InsulinDose]) -> Int {
        lock.withLock {
            var added: [MonthKey: [InsulinDose]] = [:]
            let months = doses.isEmpty ? [] : storedMonths(prefix: "doses-")
            let encoder = JSONEncoder()
            for dose in doses {
                let key = MonthKey(dose.timestamp)
                var month = loadedDoses(key)
                guard month[dose.id] != dose else { continue }
                month[dose.id] = dose
                doseMonths[key] = month
                deletionMonths[key]?[dose.id] = nil
                added[key, default: []].append(dose)
                for other in months where other != key && loadedDoses(other)[dose.id] != nil {
                    doseMonths[other]?[dose.id] = nil
                    // No time: the Dose moved to another month, it was not deleted.
                    if let line = try? encoder.encode(DoseTombstone(deletedDoseId: dose.id, timestamp: nil)) {
                        appendLines([String(decoding: line, as: UTF8.self)], to: dosesFile(other))
                    }
                }
            }
            for (key, rows) in added {
                let lines = rows.compactMap { (try? encoder.encode($0)).map { String(decoding: $0, as: UTF8.self) } }
                appendLines(lines, to: dosesFile(key))
            }
            return added.values.reduce(0) { $0 + $1.count }
        }
    }

    public func delete(dose: InsulinDose) {
        lock.withLock {
            let key = MonthKey(dose.timestamp)
            var month = loadedDoses(key)
            guard month.removeValue(forKey: dose.id) != nil,
                  let line = try? JSONEncoder().encode(DoseTombstone(deletedDoseId: dose.id, timestamp: dose.timestamp))
            else { return }
            doseMonths[key] = month
            deletionMonths[key, default: [:]][dose.id] = dose.timestamp
            appendLines([String(decoding: line, as: UTF8.self)], to: dosesFile(key))
        }
    }

    public func allDoses() -> [InsulinDose] {
        lock.withLock {
            storedMonths(prefix: "doses-").flatMap { loadedDoses($0).values }.chronological()
        }
    }

    public func doseDeletions() -> [DoseDeletion] {
        lock.withLock {
            storedMonths(prefix: "doses-").flatMap { key in
                _ = loadedDoses(key)
                return (deletionMonths[key] ?? [:]).map { DoseDeletion(id: $0.key, timestamp: $0.value) }
            }
            .sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
        }
    }

    public func earliestReadingDate() -> Date? {
        lock.withLock {
            storedMonths(prefix: "readings-").lazy.compactMap { self.loadedReadings($0).first?.timestamp }.first
        }
    }

    public func glookoEchoes() -> Set<GlookoEcho> {
        lock.withLock { loadedEchoes() }
    }

    public func setGlookoEchoes(_ echoes: Set<GlookoEcho>) {
        lock.withLock {
            self.echoes = echoes
            if let data = try? JSONEncoder().encode(echoes.sorted { ($0.t, $0.kind.rawValue, $0.units) < ($1.t, $1.kind.rawValue, $1.units) }) {
                try? data.write(to: echoesFile, options: .atomic)
            }
        }
    }

    private var echoesFile: URL { directory.appending(path: "glooko-echoes.json") }

    private func loadedEchoes() -> Set<GlookoEcho> {
        if let echoes { return echoes }
        let loaded = (try? Data(contentsOf: echoesFile)).flatMap { try? JSONDecoder().decode(Set<GlookoEcho>.self, from: $0) } ?? []
        echoes = loaded
        return loaded
    }

    public func glookoZones() -> GlookoZones {
        lock.withLock { loadedZones() }
    }

    @discardableResult
    public func updateGlookoZones(_ change: (inout GlookoZones) -> Void) -> GlookoZones {
        lock.withLock {
            var updated = loadedZones()
            change(&updated)
            guard updated != zones else { return updated }
            zones = updated
            if let data = try? JSONEncoder().encode(updated) { try? data.write(to: zonesFile, options: .atomic) }
            return updated
        }
    }

    private var zonesFile: URL { directory.appending(path: "glooko-zones.json") }

    private func loadedZones() -> GlookoZones {
        if let zones { return zones }
        let loaded = (try? Data(contentsOf: zonesFile)).flatMap { try? JSONDecoder().decode(GlookoZones.self, from: $0) } ?? GlookoZones()
        zones = loaded
        return loaded
    }

    public func pens() -> [Pen] {
        lock.withLock { loadedPens() }
    }

    public func save(pen: Pen) {
        lock.withLock {
            let updated = loadedPens().replacing(pen)
            storedPens = updated
            if let data = try? JSONEncoder().encode(updated) { try? data.write(to: pensFile, options: .atomic) }
        }
    }

    private var pensFile: URL { directory.appending(path: "pens.json") }

    private func loadedPens() -> [Pen] {
        if let storedPens { return storedPens }
        let loaded = (try? Data(contentsOf: pensFile)).flatMap { try? JSONDecoder().decode([Pen].self, from: $0) } ?? []
        storedPens = loaded
        return loaded
    }

    private func readingsFile(_ key: MonthKey) -> URL { directory.appending(path: "readings-\(key).tsv") }
    private func dosesFile(_ key: MonthKey) -> URL { directory.appending(path: "doses-\(key).jsonl") }

    private func storedMonths(prefix: String) -> [MonthKey] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        let cached = prefix == "doses-" ? Array(doseMonths.keys) : Array(readingMonths.keys)
        let onDisk = names.compactMap { name -> MonthKey? in
            guard name.hasPrefix(prefix), let dot = name.lastIndex(of: ".") else { return nil }
            return MonthKey(String(name[name.index(name.startIndex, offsetBy: prefix.count)..<dot]))
        }
        return Set(onDisk + cached).sorted { ($0.year, $0.month) < ($1.year, $1.month) }
    }

    private func loadedReadings(_ key: MonthKey) -> [Reading] {
        if let cached = readingMonths[key] { return cached }
        let month = readReadings(key)
        readingMonths[key] = month
        return month
    }

    private func readReadings(_ key: MonthKey) -> [Reading] {
        var month: [Reading] = []
        for line in lines(of: readingsFile(key)) {
            if let reading = decodeReadingLine(line) { insertReading(reading, into: &month) }
        }
        return month
    }

    private func loadedDoses(_ key: MonthKey) -> [String: InsulinDose] {
        if let cached = doseMonths[key] { return cached }
        let decoder = JSONDecoder()
        var month: [String: InsulinDose] = [:]
        var deletions: [String: Date] = [:]
        for line in lines(of: dosesFile(key)) {
            let data = Data(line.utf8)
            if let dose = try? decoder.decode(InsulinDose.self, from: data) {
                month[dose.id] = dose
                deletions[dose.id] = nil
            } else if let tombstone = try? decoder.decode(DoseTombstone.self, from: data) {
                month[tombstone.deletedDoseId] = nil
                deletions[tombstone.deletedDoseId] = tombstone.timestamp
            }
        }
        doseMonths[key] = month
        deletionMonths[key] = deletions
        return month
    }

    private func lines(of file: URL) -> [Substring] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n")
    }

    private func appendLines(_ lines: [String], to file: URL) {
        guard !lines.isEmpty else { return }
        var data = Data((lines.joined(separator: "\n") + "\n").utf8)
        if let handle = try? FileHandle(forUpdating: file) {
            defer { try? handle.close() }
            // A write cut short leaves a line without its newline, which would swallow the next one.
            if let end = try? handle.seekToEnd(), end > 0,
               (try? handle.seek(toOffset: end - 1)) != nil,
               let last = try? handle.read(upToCount: 1), last != Data([0x0A]) {
                data.insert(0x0A, at: 0)
            }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
    }
}

public final class InMemoryHistoryStore: HistoryStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedReadings: [Reading] = []
    private var storedDoses: [String: InsulinDose] = [:]
    private var deletions: [String: Date] = [:]
    private var echoes: Set<GlookoEcho> = []
    private var zones = GlookoZones()
    private var storedPens: [Pen] = []

    public init() {}

    public func readings(in interval: ClosedRange<Date>) -> [Reading] {
        lock.withLock { Array(readingsSlice(storedReadings, in: interval)) }
    }

    public func doses(in interval: ClosedRange<Date>) -> [InsulinDose] {
        lock.withLock {
            reconciledDoses(in: interval, echoes: echoes, glookoTimeZone: zones.timeZone) { widened in storedDoses.values.filter { widened.contains($0.timestamp) } }
        }
    }

    public func delete(dose: InsulinDose) {
        lock.withLock {
            guard storedDoses.removeValue(forKey: dose.id) != nil else { return }
            deletions[dose.id] = dose.timestamp
        }
    }

    @discardableResult
    public func append(readings: [Reading]) -> Int {
        lock.withLock { readings.filter { insertReading($0.wholeSecond, into: &storedReadings) }.count }
    }

    @discardableResult
    public func append(doses: [InsulinDose]) -> Int {
        lock.withLock {
            doses.filter { dose in
                guard storedDoses[dose.id] != dose else { return false }
                storedDoses[dose.id] = dose
                deletions[dose.id] = nil
                return true
            }.count
        }
    }

    public func allDoses() -> [InsulinDose] {
        lock.withLock { storedDoses.values.chronological() }
    }

    public func doseDeletions() -> [DoseDeletion] {
        lock.withLock { deletions.map { DoseDeletion(id: $0.key, timestamp: $0.value) }.sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) } }
    }

    public func earliestReadingDate() -> Date? { lock.withLock { storedReadings.first?.timestamp } }

    public func glookoEchoes() -> Set<GlookoEcho> { lock.withLock { echoes } }
    public func setGlookoEchoes(_ echoes: Set<GlookoEcho>) { lock.withLock { self.echoes = echoes } }
    public func glookoZones() -> GlookoZones { lock.withLock { zones } }

    @discardableResult
    public func updateGlookoZones(_ change: (inout GlookoZones) -> Void) -> GlookoZones {
        lock.withLock {
            change(&zones)
            return zones
        }
    }

    public func pens() -> [Pen] { lock.withLock { storedPens } }
    public func save(pen: Pen) { lock.withLock { storedPens = storedPens.replacing(pen) } }
}

private extension [Pen] {
    func replacing(_ pen: Pen) -> [Pen] {
        (filter { $0.serial != pen.serial } + [pen]).sorted { $0.serial < $1.serial }
    }
}

struct MonthKey: Hashable, CustomStringConvertible {
    let year: Int
    let month: Int

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    init(_ date: Date) {
        let parts = Self.calendar.dateComponents([.year, .month], from: date)
        self.init(year: parts.year!, month: parts.month!)
    }

    init?(_ text: String) {
        let parts = text.split(separator: "-")
        guard parts.count == 2, let year = Int(parts[0]), let month = Int(parts[1]), (1...12).contains(month) else { return nil }
        self.init(year: year, month: month)
    }

    var description: String { String(format: "%04d-%02d", year, month) }

    var start: Date { Self.calendar.date(from: DateComponents(year: year, month: month, day: 1))! }

    /// Every instant in the month; the History stores whole seconds.
    var interval: ClosedRange<Date> { start...next.start.addingTimeInterval(-0.001) }

    var next: MonthKey { month == 12 ? MonthKey(year: year + 1, month: 1) : MonthKey(year: year, month: month + 1) }

    static func covering(_ interval: ClosedRange<Date>) -> [MonthKey] {
        let last = MonthKey(interval.upperBound)
        var keys = [MonthKey(interval.lowerBound)]
        while keys.last != last, keys.count < 10_000 { keys.append(keys.last!.next) }
        return keys
    }
}

private extension Reading {
    var wholeSecond: Reading {
        Reading(value: value, timestamp: Date(timeIntervalSince1970: timestamp.timeIntervalSince1970.rounded()), trend: trend)
    }
}

func encodeReadingLine(_ reading: Reading) -> String {
    "\(Int(reading.timestamp.timeIntervalSince1970))\t\(reading.value)\t\(reading.trend.apiValue)"
}

func decodeReadingLine(_ line: Substring) -> Reading? {
    let fields = line.split(separator: "\t")
    guard fields.count == 3, let seconds = Int(fields[0]), let value = Double(fields[1]), let trend = Int(fields[2])
    else { return nil }
    return Reading(value: value, timestamp: Date(timeIntervalSince1970: TimeInterval(seconds)), trend: Trend(apiValue: trend))
}
