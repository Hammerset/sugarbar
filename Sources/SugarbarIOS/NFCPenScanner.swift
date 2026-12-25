import CoreNFC
import Foundation
import SugarbarCore
import os

struct PenScanFailure: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

/// Reads a NovoPen 6 or NovoPen Echo Plus over the iPhone's NFC. Everything it understands of the pen is in `PenReader`.
@MainActor
final class NFCPenScanner: PenScanner {
    private(set) var lastLog: String?

    var isAvailable: Bool { NFCTagReaderSession.readingAvailable }

    func scan(since: @escaping @Sendable (String, Int) -> Int?) async throws -> PenReading {
        let scan = NFCPenScan(since: since)
        do {
            let reading = try await scan.run()
            lastLog = await scan.log()
            return reading
        } catch {
            lastLog = await scan.log()
            throw error
        }
    }
}

private struct NFCPenTransport: PenTransport, @unchecked Sendable {
    let tag: any NFCISO7816Tag

    func exchange(_ command: [UInt8]) async throws -> [UInt8] {
        guard let apdu = NFCISO7816APDU(data: Data(command)) else { throw PenScanFailure("sugarbar made a message NFC cannot send") }
        let (data, status1, status2) = try await tag.sendCommand(apdu: apdu)
        return Array(data) + [status1, status2]
    }
}

/// One NFC sheet, from the moment it opens until it closes. A pen that slips away can be held to the iPhone again
/// while the sheet is up; what was read stays if it is not.
private final class NFCPenScan: NSObject, NFCTagReaderSessionDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<PenReading, any Error>?
        var session: NFCTagReaderSession?
        var partial: PenReading?
        var attempts = 0
        var recorders: [RecordingPenTransport] = []
    }

    /// Core NFC's objects are safe to use from any one task at a time, but do not say so.
    private struct Found: @unchecked Sendable {
        let session: NFCTagReaderSession
        let tag: NFCTag
        let pen: any NFCISO7816Tag
    }

    private static let maximumAttempts = 5

    private let since: @Sendable (String, Int) -> Int?
    private let queue = DispatchQueue(label: "com.sugarbar.pen-scan")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(since: @escaping @Sendable (String, Int) -> Int?) { self.since = since }

    func run() async throws -> PenReading {
        try await withCheckedThrowingContinuation { continuation in
            guard let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: queue) else {
                continuation.resume(throwing: PenScanFailure("NFC is not available right now."))
                return
            }
            session.alertMessage = "Hold the pen to the top of the iPhone, the way you do for Glooko, and keep it still."
            state.withLockUnchecked {
                $0.continuation = continuation
                $0.session = session
            }
            session.begin()
        }
    }

    func log() async -> String? {
        var logs: [String] = []
        for recorder in state.withLockUnchecked({ $0.recorders }) { logs.append(await recorder.log) }
        return logs.isEmpty ? nil : logs.joined(separator: "\n\n")
    }

    private func finish(_ result: Result<PenReading, any Error>) {
        let continuation = state.withLockUnchecked { state in
            defer {
                state.continuation = nil
                state.session = nil
            }
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard tags.count == 1, let tag = tags.first, case let .iso7816(pen) = tag else {
            session.alertMessage = tags.count > 1 ? "Hold only the pen to the iPhone." : PenReadError.notAPen.localizedDescription
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.state.withLockUnchecked { $0.session }?.restartPolling() }
            return
        }
        let found = Found(session: session, tag: tag, pen: pen)
        Task { await read(found) }
    }

    private func read(_ found: Found) async {
        let session = found.session
        let recorder = RecordingPenTransport(NFCPenTransport(tag: found.pen))
        let attempt = state.withLockUnchecked { state in
            state.recorders.append(recorder)
            state.attempts += 1
            return state.attempts
        }
        do {
            try await session.connect(to: found.tag)
            let reading = try await PenReader(transport: recorder).read(since: since) { count in
                found.session.alertMessage = "Reading… \(count) doses. Keep the pen still."
            }
            if reading.isComplete {
                session.alertMessage = "The pen was read."
                finish(.success(reading))
                session.invalidate()
                return
            }
            state.withLockUnchecked { state in
                if state.partial?.serial != reading.serial || state.partial!.entries.count <= reading.entries.count { state.partial = reading }
            }
            again(session, attempt: attempt, message: "The pen moved away before everything was read. Hold it to the iPhone again.")
        } catch let error as PenReadError where error != .interrupted {
            finish(state.withLockUnchecked { $0.partial }.map(Result.success) ?? .failure(error))
            session.invalidate(errorMessage: error.localizedDescription)
        } catch {
            again(session, attempt: attempt, message: "The pen moved away. Hold it to the iPhone again.")
        }
    }

    /// Gives up after a few tries: a pen that lies still but answers oddly would be read over and over.
    private func again(_ session: NFCTagReaderSession, attempt: Int, message: String) {
        guard attempt >= Self.maximumAttempts else {
            session.alertMessage = message
            session.restartPolling()
            return
        }
        let partial = state.withLockUnchecked { $0.partial }
        finish(partial.map(Result.success) ?? .failure(PenReadError.interrupted))
        session.invalidate(errorMessage: partial == nil ? "The pen could not be read." : "Only part of the pen was read.")
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: any Error) {
        if let partial = state.withLockUnchecked({ $0.partial }) { return finish(.success(partial)) }
        finish(.failure(Self.failure(for: error)))
    }

    private static func failure(for error: any Error) -> any Error {
        switch (error as? NFCReaderError)?.code {
        case .readerSessionInvalidationErrorUserCanceled: PenScanCancelled()
        case .readerSessionInvalidationErrorSessionTimeout: PenScanFailure("No pen was found in time. Nothing was read.")
        case .readerSessionInvalidationErrorSystemIsBusy: PenScanFailure("NFC is busy. Try again in a moment.")
        case .readerErrorSecurityViolation, .readerErrorAccessNotAccepted:
            PenScanFailure("This build of Sugarbar may not use NFC: its App ID needs the NFC Tag Reading capability (see the README).")
        default: PenScanFailure("The scan stopped: \(error.localizedDescription)")
        }
    }
}
