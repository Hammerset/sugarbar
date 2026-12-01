import Crypto
import CryptoExtras
import Foundation

/// scrypt with N=2^15, r=8, p=1 (32 MiB, about 0.1 s): the parameters travel with the hash so
/// they can be raised later without invalidating stored passwords.
enum OwnerPassword {
    static let minimumLength = 12

    static func hash(_ password: String, logN: Int = 15) throws -> String {
        let salt = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        let key = try derive(password, salt: salt, logN: logN, r: 8, p: 1)
        return "scrypt$\(logN)$8$1$\(Data(salt).base64EncodedString())$\(key.base64EncodedString())"
    }

    static func verify(_ password: String, against stored: String) -> Bool {
        let parts = stored.split(separator: "$").map(String.init)
        guard parts.count == 6, parts[0] == "scrypt",
              let logN = Int(parts[1]), let r = Int(parts[2]), let p = Int(parts[3]),
              (10...20).contains(logN), (1...16).contains(r), (1...4).contains(p),
              let salt = Data(base64Encoded: parts[4]), let expected = Data(base64Encoded: parts[5]),
              let actual = try? derive(password, salt: Array(salt), logN: logN, r: r, p: p)
        else { return false }
        return constantTimeEqual(actual, expected)
    }

    /// Spends the same time as a real check, so a wrong account name is not faster to reject.
    static func burn() {
        _ = try? derive("", salt: [UInt8](repeating: 0, count: 16), logN: 15, r: 8, p: 1)
    }

    private static func derive(_ password: String, salt: [UInt8], logN: Int, r: Int, p: Int) throws -> Data {
        let key = try KDF.Scrypt.deriveKey(
            from: Data(password.utf8), salt: salt, outputByteCount: 32,
            rounds: 1 << logN, blockSize: r, parallelism: p, maxMemory: 256 * 1024 * 1024
        )
        return key.withUnsafeBytes { Data($0) }
    }
}

func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for (x, y) in zip(a, b) { difference |= x ^ y }
    return difference == 0
}
