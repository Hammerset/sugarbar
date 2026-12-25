import Foundation

/// Finds a pen and reads it. The iPhone's is NFC; the simulator's is a made-up pen.
@MainActor
public protocol PenScanner: AnyObject {
    var isAvailable: Bool { get }
    /// `since` as for `PenReader.read`. An interrupted scan returns what it got, marked incomplete.
    func scan(since: @escaping @Sendable (_ serial: String, _ penClock: Int) -> Int?) async throws -> PenReading
    /// Every message of the last scan, for finding out why a pen is not understood. Holds its serial and Doses.
    var lastLog: String? { get }
}

public struct PenScanCancelled: Error {
    public init() {}
}

/// Passes messages on and remembers them.
public actor RecordingPenTransport: PenTransport {
    private let transport: PenTransport
    private var lines: [String] = []

    public init(_ transport: PenTransport) { self.transport = transport }

    public var log: String { lines.joined(separator: "\n") }

    public func exchange(_ command: [UInt8]) async throws -> [UInt8] {
        lines.append("> " + Self.hex(command))
        do {
            let answer = try await transport.exchange(command)
            lines.append("< " + Self.hex(answer))
            return answer
        } catch {
            lines.append("! \(error)")
            throw error
        }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16, uppercase: true) }.joined()
    }
}
