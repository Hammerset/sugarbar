// The messages a NovoPen 6 or NovoPen Echo Plus exchanges over NFC.
//
// Derived from nvplib in nov-open-reader, https://github.com/lcacheux/nov-open-reader
// Copyright the nov-open-reader authors, licensed under the Apache License, Version 2.0
// (see THIRD_PARTY_NOTICES.md). Changed: rewritten in Swift with checked lengths, every
// number decoded in full, and entries kept with the reason when they are not valid.

import Foundation

enum PenWireError: Error, Equatable {
    case truncated
    case malformed(String)
}

/// Big-endian reads that throw rather than run past the end.
struct ByteReader {
    private let bytes: [UInt8]
    private var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - position }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= remaining else { throw PenWireError.truncated }
        defer { position += count }
        return Array(bytes[position..<position + count])
    }

    mutating func u8() throws -> Int { Int(try take(1)[0]) }
    mutating func u16() throws -> Int { try take(2).reduce(0) { $0 << 8 | Int($1) } }
    mutating func u32() throws -> Int { try take(4).reduce(0) { $0 << 8 | Int($1) } }
    /// Bytes preceded by their 16-bit count.
    mutating func block() throws -> [UInt8] { try take(try u16()) }
}

extension [UInt8] {
    static func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
    static func u32(_ value: Int) -> [UInt8] { u16(value >> 16 & 0xFFFF) + u16(value & 0xFFFF) }
    static func block(_ bytes: [UInt8]) -> [UInt8] { u16(bytes.count) + bytes }
}

/// ISO 7816 commands for an NFC Forum Type 4 tag.
enum PenCommand {
    static let applicationId: [UInt8] = [0xD2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01]
    static let capabilityContainer = [UInt8].u16(0xE103)
    static let ndefFile = [UInt8].u16(0xE104)
    static let maximumRead = 255

    static var selectApplication: [UInt8] { [0x00, 0xA4, 0x04, 0x00, UInt8(applicationId.count)] + applicationId + [0x00] }

    static func select(file: [UInt8]) -> [UInt8] { [0x00, 0xA4, 0x00, 0x0C, UInt8(file.count)] + file }

    static func read(offset: Int, count: Int) -> [UInt8] { [0x00, 0xB0] + .u16(offset) + [UInt8(count)] }

    /// Writes one NDEF message with its length in front.
    static func update(_ message: [UInt8]) -> [UInt8] { [0x00, 0xD6, 0x00, 0x00, UInt8(message.count + 2)] + .block(message) }

    /// An empty NDEF record: the message was read.
    static let acknowledgement = update([0xD0, 0x00, 0x00])
}

/// An NDEF record of type "PHD" with a running sequence number.
struct PenPacket: Equatable {
    var sequence: Int
    var content: [UInt8]

    private static let type = Array("PHD".utf8)
    private static let shortRecord = 0x10
    private static let hasId = 0x08

    var bytes: [UInt8] {
        [0xD1, UInt8(Self.type.count), UInt8(content.count + 1)] + Self.type + [UInt8(sequence & 0x0F) | 0x80] + content
    }

    init(sequence: Int, content: [UInt8]) {
        self.sequence = sequence
        self.content = content
    }

    init(_ message: [UInt8]) throws {
        var reader = ByteReader(message)
        let header = try reader.u8()
        let typeLength = try reader.u8()
        let payloadLength = header & Self.shortRecord != 0 ? try reader.u8() : try reader.u32()
        let idLength = header & Self.hasId != 0 ? try reader.u8() : 0
        guard try reader.take(typeLength) == Self.type else { throw PenWireError.malformed("not a PHD record") }
        _ = try reader.take(idLength)
        guard payloadLength > 0 else { throw PenWireError.malformed("empty PHD record") }
        sequence = try reader.u8() & 0x0F
        content = try reader.take(payloadLength - 1)
    }
}

/// An IEEE 11073-20601 message.
enum PenMessage: Equatable {
    case associationRequest(systemId: [UInt8], configuration: Int)
    case data(PenData)
    case released
    case aborted

    static let associate = 0xE200
    static let associateResponse = 0xE300
    static let present = 0xE700
    private static let dataProtocol = 20601

    init(_ bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        let type = try reader.u16()
        var body = ByteReader(try reader.block())
        switch type {
        case Self.associate:
            _ = try body.u32()
            let count = try body.u16()
            var protocols = ByteReader(try body.block())
            for _ in 0..<count {
                let id = try protocols.u16()
                var info = ByteReader(try protocols.block())
                guard id == Self.dataProtocol else { continue }
                _ = try info.take(4 + 2 + 4 + 4 + 4)
                self = .associationRequest(systemId: try info.block(), configuration: try info.u16())
                return
            }
            throw PenWireError.malformed("no IEEE 11073-20601 protocol offered")
        case Self.present: self = .data(try PenData(&body))
        case 0xE400, 0xE500: self = .released
        case 0xE600: self = .aborted
        default: throw PenWireError.malformed("unknown message \(String(type, radix: 16))")
        }
    }

    /// Accepts the pen's association and asks it to describe its configuration.
    static func associationResponse(systemId: [UInt8]) -> [UInt8] {
        let manager: [UInt8] = .u32(0x8000_0000)
        let information: [UInt8] = .u32(0x8000_0000) + .u16(0x8000) + .u32(0x8000_0000) + .u32(0) + manager
            + .block(systemId) + .u16(0) + .u32(0) + .u16(0) + .u16(0)
        let acceptedUnknownConfiguration = 3
        return .u16(associateResponse) + .block(.u16(acceptedUnknownConfiguration) + .u16(dataProtocol) + .block(information))
    }
}

struct PenData: Equatable {
    static let eventReport = 0x0101
    static let eventResponse = 0x0201
    static let getRequest = 0x0103
    static let getResponse = 0x0203
    static let actionRequest = 0x0107
    static let actionResponse = 0x0207

    static let segmentInformation = 0x0C0D
    static let triggerTransfer = 0x0C1C
    static let configurationEvent = 0x0D1C
    static let segmentDataEvent = 0x0D21
    static let storeHandle = 0x0100

    var invokeId: Int
    var choice: Int
    var body: [UInt8]

    init(invokeId: Int, choice: Int, body: [UInt8]) {
        self.invokeId = invokeId
        self.choice = choice
        self.body = body
    }

    fileprivate init(_ reader: inout ByteReader) throws {
        var inner = ByteReader(try reader.block())
        invokeId = try inner.u16()
        choice = try inner.u16()
        body = try inner.block()
    }

    var bytes: [UInt8] { .u16(PenMessage.present) + .block(.block(.u16(invokeId) + .u16(choice) + .block(body))) }

    static func acceptConfiguration(_ id: Int, invokeId: Int) -> PenData {
        PenData(invokeId: invokeId, choice: eventResponse, body: .u16(0) + .u32(0) + .u16(configurationEvent) + .block(.u16(id) + .u16(0)))
    }

    static func askInformation(invokeId: Int) -> PenData {
        PenData(invokeId: invokeId, choice: getRequest, body: .u16(0) + .u16(0) + .u16(0))
    }

    static func askSegments(invokeId: Int) -> PenData {
        PenData(invokeId: invokeId, choice: actionRequest, body: .u16(storeHandle) + .u16(segmentInformation) + .block([0, 1, 0, 2, 0, 0]))
    }

    static func startTransfer(segment: Int, invokeId: Int) -> PenData {
        PenData(invokeId: invokeId, choice: actionRequest, body: .u16(storeHandle) + .u16(triggerTransfer) + .block(.u16(segment)))
    }

    /// Confirms one report of log entries; the pen sends the next once it has this.
    static func confirm(_ report: PenLogReport, invokeId: Int) -> PenData {
        let confirmed = 0x0080
        let event: [UInt8] = .u16(report.segment) + .u32(report.firstIndex) + .u32(report.count) + .u16(confirmed)
        return PenData(invokeId: invokeId, choice: eventResponse, body: .u16(storeHandle) + .u32(0xFFFF_FFFF) + .u16(segmentDataEvent) + .block(event))
    }

    struct Event {
        var clock: Int
        var type: Int
        var body: [UInt8]
    }

    func event() throws -> Event {
        guard choice == Self.eventReport else { throw PenWireError.malformed("expected an event report") }
        var reader = ByteReader(body)
        _ = try reader.u16()
        return Event(clock: try reader.u32(), type: try reader.u16(), body: try reader.block())
    }

    func configurationId() throws -> Int {
        let event = try event()
        guard event.type == Self.configurationEvent else { throw PenWireError.malformed("expected the pen's configuration") }
        var reader = ByteReader(event.body)
        return try reader.u16()
    }

    func information() throws -> PenInformation {
        guard choice == Self.getResponse else { throw PenWireError.malformed("expected the pen's information") }
        var reader = ByteReader(body)
        _ = try reader.u16()
        return try PenInformation(attributes: PenAttribute.list(&reader))
    }

    private func actionResult(_ type: Int) throws -> [UInt8] {
        guard choice == Self.actionResponse else { throw PenWireError.malformed("expected an action result") }
        var reader = ByteReader(body)
        _ = try reader.u16()
        guard try reader.u16() == type else { throw PenWireError.malformed("result of another action") }
        return try reader.block()
    }

    func segments() throws -> [PenSegment] {
        var reader = ByteReader(try actionResult(Self.segmentInformation))
        let count = try reader.u16()
        var list = ByteReader(try reader.block())
        return try (0..<count).map { _ in
            let id = try list.u16()
            let usage = try PenAttribute.list(&list).first { $0.type == PenAttribute.segmentUsage }
            return PenSegment(id: id, entryCount: try usage?.integer())
        }
    }

    func checkTransferStarted(segment: Int) throws {
        var reader = ByteReader(try actionResult(Self.triggerTransfer))
        let started = try reader.u16()
        let code = try reader.u16()
        guard started == segment, code == 0 else { throw PenWireError.malformed("the pen refused to send its dose log (\(code))") }
    }
}

struct PenSegment: Equatable {
    var id: Int
    var entryCount: Int?
}

struct PenAttribute {
    static let model = 0x0928
    static let productionSpecification = 0x092D
    static let relativeTime = 0x098F
    static let segmentUsage = 0x097B

    var type: Int
    var data: [UInt8]

    static func list(_ reader: inout ByteReader) throws -> [PenAttribute] {
        let count = try reader.u16()
        var list = ByteReader(try reader.block())
        return try (0..<count).map { _ in PenAttribute(type: try list.u16(), data: try list.block()) }
    }

    func integer() throws -> Int {
        guard data.count == 4 || data.count == 2 else { throw PenWireError.malformed("unexpected number size") }
        return data.reduce(0) { $0 << 8 | Int($1) }
    }
}

struct PenInformation: Equatable {
    var serial: String
    var model: String
    var software: String?
    /// Seconds on the pen's own clock.
    var clock: Int

    init(attributes: [PenAttribute]) throws {
        var serial: String?
        var software: String?
        var model: [String] = []
        var clock: Int?
        for attribute in attributes {
            var reader = ByteReader(attribute.data)
            switch attribute.type {
            case PenAttribute.productionSpecification:
                let count = try reader.u16()
                var list = ByteReader(try reader.block())
                for _ in 0..<count {
                    let kind = try list.u16()
                    _ = try list.u16()
                    let text = Self.text(try list.block())
                    if kind == 1 { serial = text }
                    if kind == 4 { software = text }
                }
            case PenAttribute.model:
                while reader.remaining > 0 { model.append(Self.text(try reader.block())) }
            case PenAttribute.relativeTime:
                clock = try reader.u32()
            default: break
            }
        }
        guard let serial, !serial.isEmpty else { throw PenWireError.malformed("the pen gave no serial number") }
        guard let clock else { throw PenWireError.malformed("the pen gave no clock") }
        self.serial = serial
        self.model = model.joined(separator: " ")
        self.software = software
        self.clock = clock
    }

    private static func text(_ bytes: [UInt8]) -> String {
        String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

/// One stretch of the dose log, newest entry first.
struct PenLogReport: Equatable {
    static let entrySize = 12
    /// The flag word of an entry without errors.
    static let valid = 0x0800_0000

    var segment: Int
    var firstIndex: Int
    var count: Int
    var isLast: Bool
    var entries: [RawEntry]

    struct RawEntry: Equatable {
        var index: Int
        var penTime: Int
        /// Nil when the pen sent something that is not a number.
        var units: Double?
        var flags: Int
    }

    init(_ body: [UInt8]) throws {
        var reader = ByteReader(body)
        segment = try reader.u16()
        firstIndex = try reader.u32()
        count = try reader.u32()
        let status = try reader.u16()
        isLast = status & 0x4000 != 0
        var data = ByteReader(try reader.block())
        guard data.remaining == count * Self.entrySize else { throw PenWireError.malformed("dose log entries of an unknown size") }
        entries = []
        for offset in 0..<count {
            entries.append(RawEntry(index: firstIndex + offset, penTime: try data.u32(), units: Self.decimal(try data.u32()), flags: try data.u32()))
        }
    }

    /// An IEEE 11073 FLOAT: an 8-bit power of ten and a 24-bit whole number, both signed.
    static func decimal(_ raw: Int) -> Double? {
        let mantissa = Int(Int32(truncatingIfNeeded: raw << 8) >> 8)
        let exponent = Int(Int8(truncatingIfNeeded: raw >> 24))
        guard (-0x7F_FFFD...0x7F_FFFD).contains(mantissa), (-6...6).contains(exponent) else { return nil }
        return exponent < 0 ? Double(mantissa) / pow(10, Double(-exponent)) : Double(mantissa) * pow(10, Double(exponent))
    }
}
