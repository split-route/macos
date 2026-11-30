import Foundation
import GRDB

/// Servers that connect to their own server through another server (a chain; `tunnels.via_tunnel_id`). The same rules as the
/// core's `CheckChains` and the service's snapshot check: the database only forbids a server going through itself, so this is the
/// one validator every write path calls (`Store.validateChains`).
enum ChainRules {
    /// Both the server that goes through another and the one it goes through: all four carry their own UDP inside the connection
    /// the hop gives them, and none is a login session or an endpoint. A first version, on purpose.
    static let protocols: Set<String> = ["vless", "vmess", "trojan", "shadowsocks"]
    /// Servers a chain may pass through before its own.
    static let maxHops = 3

    struct Node: Equatable {
        var id: Int64
        var name: String
        var kind: String
        var via: Int64?
    }

    /// What is wrong with the chains of `nodes`, or nil.
    static func problem(_ nodes: [Node]) -> String? {
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        for n in nodes {
            guard let first = n.via else { continue }
            guard protocols.contains(n.kind) else {
                return "\(n.name) is a \(ServerForm.label(n.kind)) server, which can't go through another server (only VLESS, VMess, Trojan and Shadowsocks can)."
            }
            var seen: Set<Int64> = [n.id]
            var cur = n, hops = 0, next: Int64? = first
            while let id = next {
                guard let hop = byID[id] else { return "\(cur.name) goes through a server that doesn't exist." }
                if seen.contains(hop.id) { return "\(n.name) would go through itself (a loop through \(hop.name))." }
                guard protocols.contains(hop.kind) else {
                    return "\(cur.name) goes through \(hop.name), a \(ServerForm.label(hop.kind)) server, which can't carry another server (only VLESS, VMess, Trojan and Shadowsocks can)."
                }
                seen.insert(hop.id)
                hops += 1
                if hops > maxHops { return "\(n.name) goes through more than \(maxHops) servers." }
                cur = hop
                next = hop.via
            }
        }
        return nil
    }

    /// Whether `id` could go through `target` without breaking a rule (for the menu that offers the choices).
    static func canGo(_ id: Int64, through target: Int64, in nodes: [Node]) -> Bool {
        var changed = nodes
        guard let i = changed.firstIndex(where: { $0.id == id }), id != target else { return false }
        changed[i].via = target
        return problem(changed) == nil
    }
}

extension Store {
    /// Throws what is wrong with the chains in the database; every transaction that writes tunnels calls it before it commits.
    static func validateChains(_ db: Database) throws {
        let nodes = try Row.fetchAll(db, sql: "SELECT id, name, kind, via_tunnel_id FROM tunnels").map {
            ChainRules.Node(id: $0["id"], name: $0["name"], kind: $0["kind"], via: $0["via_tunnel_id"])
        }
        if let why = ChainRules.problem(nodes) { throw StoreError(why) }
    }

    /// The names of the servers that go through `ids`, outside `ids` themselves.
    static func goingThrough(_ db: Database, _ ids: [Int64]) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        return try String.fetchAll(db, sql: "SELECT name FROM tunnels WHERE via_tunnel_id IN (\(marks)) AND id NOT IN (\(marks)) ORDER BY position, id",
                                   arguments: StatementArguments(ids + ids))
    }

    static func routeOf(_ names: [String]) -> StoreError {
        StoreError("\(names.joined(separator: ", ")) \(names.count == 1 ? "goes" : "go") through this server; choose another route for \(names.count == 1 ? "it" : "them") first.")
    }

    /// A message (not SQLite's) for a target that is the server itself or is gone (removed while a dialog was open).
    static func checkViaTarget(_ db: Database, _ id: Int64, _ via: Int64?) throws {
        guard let via else { return }
        guard via != id else { throw StoreError("A server can't go through itself.") }
        guard try Int.fetchOne(db, sql: "SELECT 1 FROM tunnels WHERE id = ?", arguments: [via]) != nil else {
            throw StoreError("The server this one should go through no longer exists.")
        }
    }

    /// Sets or clears (nil) the server `id` connects to its own server through.
    func setVia(_ id: Int64, _ via: Int64?) throws {
        try queue.write { db in
            try Store.checkViaTarget(db, id, via)
            try db.execute(sql: "UPDATE tunnels SET via_tunnel_id = ?, updated_at = ? WHERE id = ?", arguments: [via, Store.stamp(), id])
            guard db.changesCount > 0 else { throw StoreError("No such server.") }
            try Store.validateChains(db)
        }
    }
}
