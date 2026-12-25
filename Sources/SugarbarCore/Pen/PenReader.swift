// Derived from nvplib in nov-open-reader, https://github.com/lcacheux/nov-open-reader
// Copyright the nov-open-reader authors, licensed under the Apache License, Version 2.0
// (see THIRD_PARTY_NOTICES.md). Changed: rewritten in Swift, reads every segment, checks
// that the log arrived whole, and keeps what was read when the pen moves away.

import Foundation

/// Sends one ISO 7816 command to the pen. The app's NFC session is one; tests and the simulator use a made-up pen.
public protocol PenTransport: Sendable {
    /// The whole answer, its two status bytes last.
    func exchange(_ command: [UInt8]) async throws -> [UInt8]
}

public struct PenLogEntry: Equatable, Sendable {
    /// Seconds on the pen's own clock when it fired.
    public let penTime: Int
    public let units: Double

    public init(penTime: Int, units: Double) {
        self.penTime = penTime
        self.units = units
    }
}

/// A log entry sugarbar will not take as a Dose, with why.
public struct RejectedPenEntry: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case errorFlag(Int)
        case impossibleAmount(Double?)
        case laterThanPenClock
    }

    public let penTime: Int
    public let reason: Reason

    public init(penTime: Int, reason: Reason) {
        self.penTime = penTime
        self.reason = reason
    }

    public var message: String {
        switch reason {
        case let .errorFlag(flags): "The pen marked this entry with an error (\(String(flags, radix: 16)))"
        case let .impossibleAmount(units): units.map { "Not an amount this pen can give: \($0) u" } ?? "The amount cannot be read"
        case .laterThanPenClock: "Its time is later than the pen's own clock"
        }
    }
}

/// What one scan of a pen returned.
public struct PenReading: Equatable, Sendable {
    public var serial: String
    public var model: String
    public var software: String?
    /// The pen's own clock, and the phone's time when it was read.
    public var penClock: Int
    public var readAt: Date
    /// Newest first.
    public var entries: [PenLogEntry]
    public var rejected: [RejectedPenEntry]
    /// Entries the pen says it holds.
    public var entryCount: Int?
    /// Everything asked for arrived. False after an interruption: older entries may be missing.
    public var isComplete: Bool

    public init(
        serial: String, model: String, software: String? = nil, penClock: Int, readAt: Date,
        entries: [PenLogEntry], rejected: [RejectedPenEntry] = [], entryCount: Int? = nil, isComplete: Bool
    ) {
        self.serial = serial
        self.model = model
        self.software = software
        self.penClock = penClock
        self.readAt = readAt
        self.entries = entries
        self.rejected = rejected
        self.entryCount = entryCount
        self.isComplete = isComplete
    }

    /// When an entry happened, by the phone's clock, to the whole second.
    public func date(ofPenTime penTime: Int) -> Date {
        Date(timeIntervalSince1970: (readAt.timeIntervalSince1970 - Double(penClock - penTime)).rounded())
    }
}

public enum PenReadError: Error, Equatable, LocalizedError {
    case notAPen
    /// Lost before the pen had said which one it is.
    case interrupted
    case unexpectedAnswer(String)

    public var errorDescription: String? {
        switch self {
        case .notAPen: "This is not a NovoPen 6 or NovoPen Echo Plus."
        case .interrupted: "The pen moved away before it could be read. Nothing was read."
        case let .unexpectedAnswer(detail): "The pen answered in a way sugarbar does not understand (\(detail)). Nothing was read."
        }
    }
}

/// Reads a pen's dose log, newest first.
public struct PenReader: Sendable {
    /// NovoPen 6 gives at most 60 units, NovoPen Echo Plus 30.
    static let largestDose = 60.0

    private let transport: PenTransport
    private let now: @Sendable () -> Date

    public init(transport: PenTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    /// `since` gives, for a serial and the pen's clock, the pen time below which entries are not needed; nil reads the whole log.
    /// Throws only when the pen could not be identified; after that, a lost connection gives an incomplete reading.
    public func read(
        since: @Sendable (_ serial: String, _ penClock: Int) -> Int? = { _, _ in nil },
        progress: @Sendable (_ entriesRead: Int) -> Void = { _ in }
    ) async throws -> PenReading {
        var link = PenLink(transport: transport)
        let information: PenInformation
        let invokeId: Int
        let readAt: Date
        do {
            guard case let .associationRequest(systemId, _) = try await link.open() else { throw PenReadError.notAPen }
            guard case let .data(configuration) = try await link.request(PenMessage.associationResponse(systemId: systemId)) else {
                throw PenWireError.malformed("no configuration")
            }
            invokeId = configuration.invokeId
            // The pen has nothing to say to this, so an empty answer is not waited out.
            _ = try await link.exchange(PenData.acceptConfiguration(try configuration.configurationId(), invokeId: invokeId).bytes)
            guard case let .data(answer) = try await link.request(PenData.askInformation(invokeId: invokeId).bytes) else {
                throw PenWireError.malformed("no information")
            }
            information = try answer.information()
            readAt = now()
        } catch let error as PenReadError {
            throw error
        } catch let error as PenWireError {
            throw PenReadError.unexpectedAnswer(error.detail)
        } catch {
            throw PenReadError.interrupted
        }

        let oldest = since(information.serial, information.clock)
        var log = PenLog(clock: information.clock)
        var entryCount: Int?
        var isComplete = false
        do {
            guard case let .data(answer) = try await link.request(PenData.askSegments(invokeId: invokeId).bytes) else {
                throw PenWireError.malformed("no dose log")
            }
            let segments = try answer.segments()
            let counts = segments.compactMap(\.entryCount)
            entryCount = counts.count == segments.count ? counts.reduce(0, +) : nil
            isComplete = true
            for segment in segments where segment.entryCount != 0 {
                let whole = try await transfer(segment, invokeId: invokeId, oldest: oldest, link: &link, log: &log, progress: progress)
                isComplete = isComplete && whole
            }
        } catch {
            isComplete = false
        }
        return PenReading(
            serial: information.serial, model: information.model, software: information.software,
            penClock: information.clock, readAt: readAt,
            entries: log.entries, rejected: log.rejected, entryCount: entryCount, isComplete: isComplete
        )
    }

    /// Whether everything back to `oldest` arrived.
    private func transfer(
        _ segment: PenSegment, invokeId: Int, oldest: Int?, link: inout PenLink, log: inout PenLog, progress: @Sendable (Int) -> Void
    ) async throws -> Bool {
        guard case let .data(answer) = try await link.request(PenData.startTransfer(segment: segment.id, invokeId: invokeId).bytes) else {
            throw PenWireError.malformed("no answer to the transfer")
        }
        try answer.checkTransferStarted(segment: segment.id)
        var expectedIndex = 0
        var isOrdered = true
        var newestAllowed = Int.max
        var oldInARow = 0
        var next = try await link.poll()
        while true {
            guard case let .data(data) = next else { return false }
            let event = try data.event()
            guard event.type == PenData.segmentDataEvent else { throw PenWireError.malformed("unexpected event") }
            let report = try PenLogReport(event.body)
            guard report.segment == segment.id, report.firstIndex == expectedIndex, report.count > 0 else {
                throw PenWireError.malformed("part of the dose log is missing")
            }
            // The time of a rejected entry says nothing about where in the log this is.
            for entry in report.entries where log.add(entry) {
                if entry.penTime > newestAllowed { isOrdered = false }
                newestAllowed = entry.penTime
                if let oldest { oldInARow = entry.penTime < oldest ? oldInARow + 1 : 0 }
            }
            expectedIndex += report.count
            progress(log.entries.count)
            if report.isLast || expectedIndex == segment.entryCount {
                // Everything has arrived; losing the pen while thanking it changes nothing.
                _ = try? await link.exchange(PenData.confirm(report, invokeId: data.invokeId).bytes)
                return segment.entryCount.map { $0 == expectedIndex } ?? report.isLast
            }
            // Only a log that runs newest first can be left early, and not on the word of one entry: its time may be wrong.
            if isOrdered, oldInARow >= 2 { return true }
            next = try await link.request(PenData.confirm(report, invokeId: data.invokeId).bytes)
        }
    }
}

private struct PenLog {
    let clock: Int
    var entries: [PenLogEntry] = []
    var rejected: [RejectedPenEntry] = []

    /// Whether the entry was accepted.
    mutating func add(_ raw: PenLogReport.RawEntry) -> Bool {
        let reason: RejectedPenEntry.Reason? = if raw.flags != PenLogReport.valid {
            .errorFlag(raw.flags)
        } else if raw.penTime > clock + 60 {
            .laterThanPenClock
        } else if let units = raw.units, units > 0, units <= PenReader.largestDose, abs(units * 2 - (units * 2).rounded()) < 0.001 {
            nil
        } else {
            .impossibleAmount(raw.units)
        }
        if let reason {
            rejected.append(RejectedPenEntry(penTime: raw.penTime, reason: reason))
        } else {
            entries.append(PenLogEntry(penTime: raw.penTime, units: raw.units!))
        }
        return reason == nil
    }
}

extension PenWireError {
    var detail: String {
        switch self {
        case .truncated: "a message was cut short"
        case let .malformed(what): what
        }
    }
}

/// Turns messages into writes and reads of the tag's NDEF file.
private struct PenLink {
    let transport: PenTransport
    private var sequence = 1

    init(transport: PenTransport) { self.transport = transport }

    mutating func open() async throws -> PenMessage {
        do {
            _ = try await command(PenCommand.selectApplication)
            _ = try await command(PenCommand.select(file: PenCommand.capabilityContainer))
            _ = try await command(PenCommand.read(offset: 0, count: 15))
            _ = try await command(PenCommand.select(file: PenCommand.ndefFile))
            let packet = try PenPacket(try await readMessage())
            _ = try await command(PenCommand.acknowledgement)
            return try PenMessage(packet.content)
        } catch is PenWireError {
            throw PenReadError.notAPen
        }
    }

    mutating func request(_ content: [UInt8]) async throws -> PenMessage {
        let answer = try await exchange(content)
        // An empty record means the answer comes with a later read.
        return answer.isEmpty ? try await poll() : try PenMessage(answer)
    }

    mutating func poll() async throws -> PenMessage {
        for _ in 0..<20 {
            let answer = try await exchange([])
            if !answer.isEmpty { return try PenMessage(answer) }
        }
        throw PenWireError.malformed("no answer")
    }

    /// The pen's next message; empty when it has none yet.
    mutating func exchange(_ content: [UInt8]) async throws -> [UInt8] {
        _ = try await command(PenCommand.update(PenPacket(sequence: sequence, content: content).bytes))
        let packet = try PenPacket(try await readMessage())
        sequence = packet.sequence + 1
        _ = try await command(PenCommand.acknowledgement)
        return packet.content
    }

    private func readMessage() async throws -> [UInt8] {
        var length = 0
        for attempt in 0..<50 {
            let answer = try await command(PenCommand.read(offset: 0, count: 2))
            guard answer.count == 2 else { throw PenWireError.truncated }
            length = Int(answer[0]) << 8 | Int(answer[1])
            if length > 0 { break }
            if attempt > 5 { try await Task.sleep(for: .milliseconds(20)) }
        }
        guard length > 0 else { throw PenWireError.malformed("no message") }
        var message: [UInt8] = []
        while message.count < length {
            let count = min(PenCommand.maximumRead, length - message.count)
            let part = try await command(PenCommand.read(offset: 2 + message.count, count: count))
            guard part.count == count else { throw PenWireError.truncated }
            message += part
        }
        return message
    }

    private func command(_ bytes: [UInt8]) async throws -> [UInt8] {
        let answer = try await transport.exchange(bytes)
        guard answer.count >= 2 else { throw PenWireError.truncated }
        guard answer.suffix(2) == [0x90, 0x00] else {
            throw PenWireError.malformed("status \(answer.suffix(2).map { String(format: "%02X", $0) }.joined())")
        }
        return Array(answer.dropLast(2))
    }
}
