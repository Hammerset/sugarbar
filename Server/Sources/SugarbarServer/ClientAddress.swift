import Foundation
import HTTPTypes
import Hummingbird

/// The address rate limits count a caller under. Each proxy in front of the server appends the
/// address it saw to `X-Forwarded-For`, so only the last `trustedProxyHops` entries are the
/// platform's; everything to their left is whatever the caller sent. With no trusted proxy the
/// header is ignored and the connection's own peer address is used.
struct ClientAddress: Sendable {
    let trustedProxyHops: Int

    static let forwardedFor = HTTPField.Name("X-Forwarded-For")!

    func key(request: Request, context: AppContext) -> String {
        Self.resolve(forwardedFor: request.headers[values: Self.forwardedFor], peer: context.peerAddress, trustedProxyHops: trustedProxyHops)
    }

    static func resolve(forwardedFor: [String], peer: String?, trustedProxyHops: Int) -> String {
        if trustedProxyHops > 0 {
            let hops = forwardedFor.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) }
            if hops.count >= trustedProxyHops, case let hop = hops[hops.count - trustedProxyHops], !hop.isEmpty {
                return bucket(hop)
            }
        }
        return peer.map(bucket) ?? "unknown"
    }

    /// An IPv6 caller usually holds a whole /64, so that is what gets counted.
    static func bucket(_ address: String) -> String {
        var v6 = in6_addr()
        guard address.contains(":"), inet_pton(AF_INET6, address, &v6) == 1 else { return String(address.prefix(64)) }
        return withUnsafeBytes(of: &v6) { $0.prefix(8).map { String(format: "%02x", $0) }.joined() } + "/64"
    }
}
