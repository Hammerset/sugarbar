#if DEBUG
import Foundation

/// A made-up pen that answers like a real one, for tests and the simulator, which has no NFC.
public actor SyntheticPen: PenTransport {
    public struct Entry: Sendable {
        public var penTime: Int
        public var tenths: Int
        public var flags: Int

        public init(penTime: Int, units: Double, flags: Int = 0x0800_0000) {
            self.penTime = penTime
            tenths = Int((units * 10).rounded())
            self.flags = flags
        }
    }

    public struct Lost: Error {}

    private let serial: String
    private let clock: Int
    private let entries: [Entry]
    private let isPen: Bool
    private let segmentSizes: [Int]
    private var commandsLeft: Int?
    private var delay: Duration?
    private var selected: [UInt8] = []
    private var file: [UInt8] = []
    private var pending: [[UInt8]] = []
    private var sequence = 0
    private var transfers: [(segment: Int, start: Int, count: Int, offset: Int)] = []
    /// Commands answered so far.
    public private(set) var commandCount = 0

    /// `entries` newest first. `dropAfter` loses the connection after that many commands; `segmentSizes` splits the log.
    public init(serial: String, clock: Int, entries: [Entry], dropAfter: Int? = nil, delay: Duration? = nil, isPen: Bool = true, segmentSizes: [Int]? = nil) {
        self.serial = serial
        self.clock = clock
        self.entries = entries
        self.isPen = isPen
        self.segmentSizes = segmentSizes ?? [entries.count]
        self.delay = delay
        commandsLeft = dropAfter
    }

    public func exchange(_ command: [UInt8]) async throws -> [UInt8] {
        if let delay { try await Task.sleep(for: delay) }
        if let left = commandsLeft {
            guard left > 0 else { throw Lost() }
            commandsLeft = left - 1
        }
        commandCount += 1
        guard isPen else { return [0x6A, 0x82] }
        return try answer(command)
    }

    private func answer(_ command: [UInt8]) throws -> [UInt8] {
        let ok: [UInt8] = [0x90, 0x00]
        switch command[1] {
        case 0xA4:
            selected = Array(command[5..<5 + Int(command[4])])
            if selected == PenCommand.ndefFile { send(associationRequest) }
            return ok
        case 0xB0:
            let source = selected == PenCommand.capabilityContainer
                ? [0x00, 0x0F, 0x20, 0x01, 0x0C, 0x01, 0x0C, 0x04, 0x06, 0xE1, 0x04, 0x01, 0x0C, 0x00, 0x00] : [UInt8].block(file)
            let offset = Int(command[2]) << 8 | Int(command[3])
            return Array(source.dropFirst(offset).prefix(Int(command[4]))) + ok
        case 0xD6:
            let message = Array(command.dropFirst(7))
            // An empty record only says the last message was read.
            if message == [0xD0, 0x00, 0x00] {
                file = []
                return ok
            }
            try receive(try PenPacket(message).content)
            return ok
        default: return [0x6D, 0x00]
        }
    }

    private func send(_ content: [UInt8]) {
        file = PenPacket(sequence: sequence, content: content).bytes
        sequence += 2
    }

    private func receive(_ content: [UInt8]) throws {
        if content.isEmpty { return send(pending.isEmpty ? [] : pending.removeFirst()) }
        if content.starts(with: [UInt8].u16(PenMessage.associateResponse)) { return send(configuration) }
        guard case let .data(data) = try PenMessage(content) else { throw PenWireError.malformed("unexpected") }
        var body = ByteReader(data.body)
        switch data.choice {
        case PenData.getRequest: send(information(data.invokeId))
        case PenData.actionRequest:
            _ = try body.u16()
            let type = try body.u16()
            if type == PenData.segmentInformation {
                send(segments(data.invokeId))
            } else {
                var request = ByteReader(try body.block())
                let segment = try request.u16()
                let start = segmentSizes[..<(segment - 16)].reduce(0, +)
                transfers = [(segment, start, segmentSizes[segment - 16], 0)]
                pending = [nextReport()]
                send(PenData(invokeId: data.invokeId, choice: PenData.actionResponse, body: .u16(0x0100) + .u16(type) + .block(.u16(segment) + .u16(0))).bytes)
            }
        case PenData.eventResponse:
            _ = try body.take(6)
            // The configuration's acceptance has no answer of its own; a confirmed report brings the next one.
            send(try body.u16() == PenData.segmentDataEvent ? nextReport() : [])
        default: throw PenWireError.malformed("unexpected")
        }
    }

    private var associationRequest: [UInt8] {
        let systemId: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 1]
        let information: [UInt8] = .u32(0x8000_0000) + .u16(0x8000) + .u32(0) + .u32(0) + .u32(0x0080_0000) + .block(systemId) + .u16(0x400A) + .u16(1) + .u16(0) + .u16(0)
        return .u16(PenMessage.associate) + .block(.u32(0x8000_0000) + .u16(1) + .block(.u16(20601) + .block(information)))
    }

    private var configuration: [UInt8] {
        let event: [UInt8] = .u16(0) + .u32(clock) + .u16(PenData.configurationEvent) + .block(.u16(0x400A) + .u16(0) + .block([]))
        return PenData(invokeId: 0, choice: PenData.eventReport, body: event).bytes
    }

    private static func attributes(_ list: [(Int, [UInt8])]) -> [UInt8] {
        .u16(list.count) + .block(list.flatMap { [UInt8].u16($0.0) + .block($0.1) })
    }

    private func information(_ invokeId: Int) -> [UInt8] {
        let specifications = [(1, serial), (4, "01.00.00")].flatMap { [UInt8].u16($0.0) + .u16(0) + .block(Array($0.1.utf8)) }
        let attributes = Self.attributes([
            (PenAttribute.model, .block(Array("Novo Nordisk A/S\0".utf8)) + .block(Array("NovoPen\0".utf8))),
            (PenAttribute.productionSpecification, .u16(2) + .block(specifications)),
            (PenAttribute.relativeTime, .u32(clock)),
        ])
        return PenData(invokeId: invokeId, choice: PenData.getResponse, body: .u16(0) + attributes).bytes
    }

    private func segments(_ invokeId: Int) -> [UInt8] {
        let list = segmentSizes.enumerated().flatMap { index, count in
            [UInt8].u16(16 + index) + Self.attributes([(PenAttribute.segmentUsage, .u32(count))])
        }
        let result: [UInt8] = .u16(segmentSizes.count) + .block(list)
        return PenData(invokeId: invokeId, choice: PenData.actionResponse, body: .u16(0x0100) + .u16(PenData.segmentInformation) + .block(result)).bytes
    }

    private func nextReport() -> [UInt8] {
        guard var transfer = transfers.first else { return [] }
        let count = min(18, transfer.count - transfer.offset)
        guard count > 0 else { return [] }
        let first = transfer.start + transfer.offset
        let data = entries[first..<first + count].flatMap { entry in
            [UInt8].u32(entry.penTime) + .u32(0xFF00_0000 | entry.tenths) + .u32(entry.flags)
        }
        let isLast = transfer.offset + count == transfer.count
        let body: [UInt8] = .u16(transfer.segment) + .u32(transfer.offset) + .u32(count) + .u16(isLast ? 0x4000 : 0) + .block(data)
        transfer.offset += count
        transfers = [transfer]
        return PenData(invokeId: 1, choice: PenData.eventReport, body: .u16(0x0100) + .u32(clock) + .u16(PenData.segmentDataEvent) + .block(body)).bytes
    }
}
#endif
