import Foundation

extension SubscriptionOptions {
    /// What the provider sent, the way this subscription wants it: only the servers it keeps, the first `maxServers` of
    /// them, and its forced settings on each. Nothing changes for a subscription with no options.
    func shaping(_ nodes: [WireNode]) -> [WireNode] {
        var kept = nodes.filter { keeps($0.name) }
        if maxServers > 0 { kept = Array(kept.prefix(maxServers)) }
        return kept.map(forcing)
    }

    /// The forced settings on one node. A setting a protocol doesn't have is left alone (no UDP relay on TUIC, no TCP Fast Open on AnyTLS).
    func forcing(_ n: WireNode) -> WireNode {
        guard udpRelay != .provider || allowInsecure != .provider || tcpFastOpen != .provider,
              let data = try? JSONEncoder().encode(n.options),
              var o = (try? JSONSerialization.jsonObject(with: data)) as? ServerForm.Options else { return n }
        apply(to: &o, kind: n.protocol)
        guard let out = try? JSONSerialization.data(withJSONObject: o), let value = try? JSONDecoder().decode(JSONValue.self, from: out) else { return n }
        var node = n
        node.options = value
        return node
    }

    func apply(to o: inout ServerForm.Options, kind: String) {
        let has = Set(ServerForm.sections(kind).flatMap(\.fields).map { $0.path.joined(separator: ".") })
        if has.contains("network") {
            switch udpRelay {
            case .off: ServerForm.set(&o, ["network"], "tcp")
            case .on: ServerForm.set(&o, ["network"], nil)
            case .provider: break
            }
        }
        if has.contains("tls.insecure"), ServerForm.tlsOn(kind, o) {
            switch allowInsecure {
            case .on: ServerForm.set(&o, ["tls", "insecure"], true)
            case .off: ServerForm.set(&o, ["tls", "insecure"], nil)
            case .provider: break
            }
        }
        if has.contains("tcp_fast_open") {
            switch tcpFastOpen {
            case .on: ServerForm.set(&o, ["tcp_fast_open"], true)
            case .off: ServerForm.set(&o, ["tcp_fast_open"], nil)
            case .provider: break
            }
        }
    }
}
