import Foundation
import GRDB

// Tunnels and subscriptions. The database holds metadata only; what a tunnel runs (an OpenVPN profile, or a link's
// options) is a 0600 file (Secrets), checked against `sha` before it is sent to the service.

extension Store {
    private static let tunnelColumns = "id, name, kind, source_sha256, remotes, needs_auth, key_encrypted, subscription_id, warning, server_override, origin_sha256, country, country_at, via_tunnel_id"

    private static func tunnel(_ r: Row) -> StoreTunnel {
        let remotes: String = r["remotes"]
        return StoreTunnel(id: r["id"], name: r["name"], kind: r["kind"], sha: r["source_sha256"],
                           remotes: remotes.isEmpty ? [] : remotes.components(separatedBy: "\n"),
                           needsAuth: (r["needs_auth"] as Int) == 1, keyEncrypted: (r["key_encrypted"] as Int) == 1,
                           subscriptionID: r["subscription_id"], warning: r["warning"],
                           serverOverride: r["server_override"], origin: r["origin_sha256"],
                           country: r["country"], countryAt: r["country_at"], viaID: r["via_tunnel_id"])
    }

    func tunnels() throws -> [StoreTunnel] {
        try queue.read { db in try Row.fetchAll(db, sql: "SELECT \(Store.tunnelColumns) FROM tunnels ORDER BY position, id").map(Store.tunnel) }
    }

    /// Stores what the service said about where servers are (tunnel row ID to code, "" when the address says nothing), in
    /// one transaction. A server the service couldn't look up isn't in `found`, so it keeps what it had.
    func setCountries(_ found: [Int64: String], at time: Int = Int(Date().timeIntervalSince1970)) throws {
        try queue.write { db in
            for (id, code) in found {
                guard code == "" || (code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) }) else { continue } // what the CHECK accepts
                try db.execute(sql: "UPDATE tunnels SET country = ?, country_at = ? WHERE id = ?", arguments: [code, time, id])
            }
        }
    }

    func subscriptions() throws -> [StoreSubscription] {
        try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name, last_error, updated_at, user_agent, max_servers, include_filter, exclude_filter, udp_relay, allow_insecure, tcp_fast_open
                FROM subscriptions ORDER BY id
                """).map {
                var s = StoreSubscription(id: $0["id"], name: $0["name"], lastError: $0["last_error"], updatedAt: $0["updated_at"])
                s.options = SubscriptionOptions(userAgent: $0["user_agent"], maxServers: $0["max_servers"], include: $0["include_filter"], exclude: $0["exclude_filter"],
                                                udpRelay: Forced(rawValue: $0["udp_relay"]) ?? .provider, allowInsecure: Forced(rawValue: $0["allow_insecure"]) ?? .provider,
                                                tcpFastOpen: Forced(rawValue: $0["tcp_fast_open"]) ?? .provider)
                return s
            }
        }
    }

    /// Makes a display name fit the schema: no control characters, no edge spaces, at most 64 bytes without cutting a
    /// character, never empty.
    static func cleanName(_ s: String, fallback: String = "Server") -> String {
        let mapped = String(s.unicodeScalars.map { u -> Character in
            (u.value < 0x20 || u.value == 0x7f || u.value == 0x200E || u.value == 0x200F || u.value == 0xFEFF) ? " " : Character(u)
        })
        var out = mapped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while out.utf8.count > 64 { out.removeLast() }
        out = out.trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? fallback : out
    }

    /// `base`, or `base 2`, `base 3` ... when a name in `table` already has it (names compare without case).
    private static func uniqueName(_ db: Database, _ table: String, _ base: String) throws -> String {
        for i in 1...(maxTunnels + 1) {
            var name = base
            if i > 1 {
                let suffix = " \(i)"
                var b = base
                while b.utf8.count > 64 - suffix.utf8.count { b.removeLast() }
                name = b + suffix
            }
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE name = ?", arguments: [name]) == 0 { return name }
        }
        throw StoreError("Too many servers with the same name.")
    }

    private static func insert(_ db: Database, _ t: StoreTunnel, now: String) throws -> Int64 {
        guard t.sha.count == 64 else { throw StoreError("A server needs its content's SHA-256.") }
        try db.execute(sql: """
            INSERT INTO tunnels (name, kind, source_sha256, remotes, needs_auth, key_encrypted, subscription_id, warning, position, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, (SELECT coalesce(max(position), -1) + 1 FROM tunnels), ?, ?)
            """, arguments: [t.name, t.kind, t.sha, t.remotes.joined(separator: "\n"), t.needsAuth ? 1 : 0, t.keyEncrypted ? 1 : 0,
                             t.subscriptionID, t.warning, now, now])
        return db.lastInsertedRowID
    }

    /// Stores tunnels in one transaction: all of them or none. A name that is taken gets a number. With `subscription`
    /// they join a new group of that name (made unique the same way). Each returned tunnel has its ID and final name.
    func addTunnels(_ ts: [StoreTunnel], subscription: String? = nil) throws -> (subscription: StoreSubscription?, tunnels: [StoreTunnel]) {
        try queue.write { db in
            let n = try Int.fetchOne(db, sql: "SELECT count(*) FROM tunnels") ?? 0
            guard n + ts.count <= Store.maxTunnels else { throw StoreError("At most \(Store.maxTunnels) servers; remove some first.") }
            let now = Store.stamp()
            var sub: StoreSubscription?
            if let name = subscription {
                let unique = try Store.uniqueName(db, "subscriptions", Store.cleanName(name, fallback: "Subscription"))
                try db.execute(sql: "INSERT INTO subscriptions (name, created_at, updated_at) VALUES (?, ?, ?)", arguments: [unique, now, now])
                sub = StoreSubscription(id: db.lastInsertedRowID, name: unique, lastError: "", updatedAt: now)
            }
            var out: [StoreTunnel] = []
            for var t in ts {
                t.name = try Store.uniqueName(db, "tunnels", Store.cleanName(t.name))
                t.subscriptionID = sub?.id
                t.id = try Store.insert(db, t, now: now)
                out.append(t)
            }
            return (sub, out)
        }
    }

    func listsUsing(tunnel id: Int64) throws -> [String] {
        try queue.read { try Store.listsUsing($0, id) }
    }

    private static func listsUsing(_ db: Database, _ id: Int64) throws -> [String] {
        // Lists of every profile count; another profile's are named with it ("Work › list"). The default route is global.
        func label(_ r: Row, _ what: String) -> String { (r["active"] as Int) == 1 ? what : "\(r["profile"] as String) › \(what)" }
        var names = try Row.fetchAll(db, sql: """
            SELECT p.name AS profile, l.name AS list, p.id = \(Store.activeProfile) AS active FROM lists l JOIN profiles p ON p.id = l.profile_id
            WHERE l.tunnel_id = ? ORDER BY p.position, l.position
            """, arguments: [id]).map { label($0, $0["list"]) }
        if try Int.fetchOne(db, sql: "SELECT 1 FROM settings WHERE final_tunnel_id = ?", arguments: [id]) != nil { names.append("Default Route") }
        return names
    }

    static func inUse(_ lists: [String]) -> StoreError {
        StoreError("This server is used by the rules \(lists.joined(separator: ", ")); choose another server for them first.")
    }

    /// Refused while a list uses it, or while it is selected and the VPN is on.
    func removeTunnel(_ id: Int64) throws {
        try queue.write { db in
            guard try !Store.isSelectedWhileOn(db, [id]) else { throw Store.selectedAndConnected }
            let using = try Store.listsUsing(db, id)
            guard using.isEmpty else { throw Store.inUse(using) }
            let through = try Store.goingThrough(db, [id])
            guard through.isEmpty else { throw Store.routeOf(through) }
            try db.execute(sql: "DELETE FROM tunnels WHERE id = ?", arguments: [id])
        }
    }

    /// Sets or clears (empty) the server an OpenVPN tunnel connects to in place of its profile's.
    func setServerOverride(_ id: Int64, _ spec: String) throws {
        try queue.write { try $0.execute(sql: "UPDATE tunnels SET server_override = ?, updated_at = ? WHERE id = ?", arguments: [spec, Store.stamp(), id]) }
    }

    func renameTunnel(_ id: Int64, to name: String) throws {
        let clean = Store.cleanName(name)
        do {
            try queue.write { try $0.execute(sql: "UPDATE tunnels SET name = ?, updated_at = ? WHERE id = ?", arguments: [clean, Store.stamp(), id]) }
        } catch let e as DatabaseError where e.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE {
            throw StoreError("A server with that name already exists.")
        }
    }

    /// Saves an edit in one transaction: the name, and when given the OpenVPN server override and a proxy server's options
    /// (hash, remotes, warning). A subscription's server keeps the hash it came with in `origin_sha256`, so the next update
    /// leaves the edit alone unless the provider changed that server. `files` runs before the commit (it writes the new
    /// options beside the old file); if it throws nothing is stored.
    func updateTunnel(_ id: Int64, name: String, kind: String? = nil, serverOverride: String? = nil, via: Int64?? = nil,
                      source: (sha: String, remotes: [String], warning: String)? = nil, files: () throws -> Void = {}) throws {
        let clean = Store.cleanName(name)
        do {
            try queue.write { db in
                guard let old = try Row.fetchOne(db, sql: "SELECT source_sha256, remotes, subscription_id, origin_sha256 FROM tunnels WHERE id = ?", arguments: [id]) else {
                    throw StoreError("No such server.")
                }
                let now = Store.stamp()
                try db.execute(sql: "UPDATE tunnels SET name = ?, updated_at = ? WHERE id = ?", arguments: [clean, now, id])
                // OpenConnect asks for a sign-in when it connects, so it is stored as needing one; any other kind never does.
                if let kind { try db.execute(sql: "UPDATE tunnels SET kind = ?, needs_auth = ? WHERE id = ?", arguments: [kind, kind == "openconnect" ? 1 : 0, id]) }
                if let serverOverride { try db.execute(sql: "UPDATE tunnels SET server_override = ? WHERE id = ?", arguments: [serverOverride, id]) }
                // `via`: nil leaves the route alone, .some(nil) makes the server connect directly, .some(id) goes through that server
                // (the chain rules are checked below, in this same transaction).
                if let via {
                    try Store.checkViaTarget(db, id, via)
                    try db.execute(sql: "UPDATE tunnels SET via_tunnel_id = ? WHERE id = ?", arguments: [via, id])
                }
                if let s = source, s.sha != (old["source_sha256"] as String) {
                    let origin: String = old["origin_sha256"]
                    let from = (old["subscription_id"] as Int64?) == nil ? "" : (origin.isEmpty ? old["source_sha256"] as String : origin)
                    let remotes = s.remotes.joined(separator: "\n")
                    let moved = remotes.lowercased() != (old["remotes"] as String).lowercased()
                    try db.execute(sql: """
                        UPDATE tunnels SET source_sha256 = ?, origin_sha256 = ?, remotes = ?, warning = ?,
                            country = CASE WHEN ? THEN '' ELSE country END, country_at = CASE WHEN ? THEN 0 ELSE country_at END
                        WHERE id = ?
                        """, arguments: [s.sha, from == s.sha ? "" : from, remotes, s.warning, moved, moved, id])
                }
                try Store.validateChains(db) // a new protocol can break a chain (a QUIC server can't go through another, nor be gone through)
                try files()
            }
        } catch let e as DatabaseError where e.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE {
            throw StoreError("A server with that name already exists.")
        }
    }

    // MARK: Subscriptions

    func listsUsing(subscription id: Int64) throws -> [String] {
        try queue.read { try Store.listsUsingSubscription($0, id) }
    }

    private static func listsUsingSubscription(_ db: Database, _ id: Int64) throws -> [String] {
        func label(_ r: Row, _ what: String) -> String { (r["active"] as Int) == 1 ? what : "\(r["profile"] as String) › \(what)" }
        var names = try Row.fetchAll(db, sql: """
            SELECT DISTINCT p.name AS profile, l.name AS list, p.id = \(Store.activeProfile) AS active, p.position AS pp, l.position AS lp
            FROM lists l JOIN profiles p ON p.id = l.profile_id JOIN tunnels t ON l.tunnel_id = t.id WHERE t.subscription_id = ? ORDER BY pp, lp
            """, arguments: [id]).map { label($0, $0["list"]) }
        if try Int.fetchOne(db, sql: "SELECT 1 FROM settings s JOIN tunnels t ON s.final_tunnel_id = t.id WHERE t.subscription_id = ?", arguments: [id]) != nil {
            names.append("Default Route")
        }
        return names
    }

    /// Deletes a subscription and its tunnels in one transaction. Refused while a list uses one of them, or while one of them is
    /// selected and the VPN is on.
    func removeSubscription(_ id: Int64) throws {
        try queue.write { db in
            let members = try Int64.fetchAll(db, sql: "SELECT id FROM tunnels WHERE subscription_id = ?", arguments: [id])
            guard try !Store.isSelectedWhileOn(db, members) else {
                throw StoreError("The selected server is in this group, and it is connected: select a server outside it or disconnect first.")
            }
            let using = try Store.listsUsingSubscription(db, id)
            guard using.isEmpty else {
                throw StoreError("A server of this subscription is used by the rules \(using.joined(separator: ", ")); choose another server for them first.")
            }
            // Servers outside the group that go through one of its servers: refused with their names. Servers of the group that go
            // through each other are fine (the key is checked when the statement ends).
            let through = try Store.goingThrough(db, members)
            guard through.isEmpty else {
                throw StoreError("\(through.joined(separator: ", ")) \(through.count == 1 ? "goes" : "go") through a server of this subscription; choose another route for \(through.count == 1 ? "it" : "them") first.")
            }
            try db.execute(sql: "DELETE FROM tunnels WHERE subscription_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM subscriptions WHERE id = ?", arguments: [id])
            guard db.changesCount > 0 else { throw StoreError("No such subscription.") }
        }
    }

    /// At most 200 characters the way SQLite counts them (code points, not what a person sees as one letter), which is what the CHECKs allow.
    static func clip(_ s: String) -> String { String(String.UnicodeScalarView(s.unicodeScalars.prefix(200))) }

    func setSubscriptionOptions(_ id: Int64, _ o: SubscriptionOptions) throws {
        if let why = o.problem { throw StoreError(why) }
        try queue.write {
            try $0.execute(sql: """
                UPDATE subscriptions SET user_agent = ?, max_servers = ?, include_filter = ?, exclude_filter = ?, udp_relay = ?, allow_insecure = ?, tcp_fast_open = ?
                WHERE id = ?
                """, arguments: [Store.clip(o.userAgent), min(max(o.maxServers, 0), 10000), Store.clip(o.include), Store.clip(o.exclude),
                                 o.udpRelay.rawValue, o.allowInsecure.rawValue, o.tcpFastOpen.rawValue, id])
            guard $0.changesCount > 0 else { throw StoreError("No such subscription.") }
        }
    }

    func renameSubscription(_ id: Int64, to name: String) throws {
        do {
            try queue.write {
                try $0.execute(sql: "UPDATE subscriptions SET name = ? WHERE id = ?", arguments: [Store.cleanName(name, fallback: "Subscription"), id])
                guard $0.changesCount > 0 else { throw StoreError("No such subscription.") }
            }
        } catch let e as DatabaseError where e.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE {
            throw StoreError("A subscription with that name already exists.")
        }
    }

    /// Why the last update failed. The text never holds the address.
    func setSubscriptionError(_ id: Int64, _ message: String) throws {
        try queue.write { try $0.execute(sql: "UPDATE subscriptions SET last_error = ? WHERE id = ?", arguments: [String(message.prefix(300)), id]) }
    }

    // Host names don't differ by case, and some providers randomize it on every download: a case-only change keeps the country.
    /// The change an update makes to a subscription's tunnels. `update` holds tunnels with their IDs; only the hash, the
    /// remotes and the warning change, so lists and the selected tunnel keep pointing at them.
    struct Sync {
        var add: [StoreTunnel] = []
        var update: [StoreTunnel] = []
        var remove: [Int64] = []
    }

    /// Applies a sync in one transaction and marks the subscription updated now. A tunnel a list uses is never removed:
    /// the whole sync is refused and nothing changes. `files` runs before the commit with the added tunnels (IDs and
    /// final names set); if it throws, nothing is stored.
    ///
    /// A server the provider dropped that another server goes through is **kept** (and so is whatever it goes through itself):
    /// deleting it would send the dependent's traffic straight out. `kept` is told their row IDs, inside the transaction.
    func sync(subscription id: Int64, _ sy: Sync, kept: ((Set<Int64>) -> Void)? = nil, files: ([StoreTunnel]) throws -> Void) throws -> [StoreTunnel] {
        try queue.write { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM subscriptions WHERE id = ?", arguments: [id]) == 1 else { throw StoreError("No such subscription.") }
            let n = try Int.fetchOne(db, sql: "SELECT count(*) FROM tunnels") ?? 0
            let now = Store.stamp()
            guard try !Store.isSelectedWhileOn(db, sy.remove) else { throw Store.selectedAndConnected }
            for tid in sy.remove {
                let using = try Store.listsUsing(db, tid)
                guard using.isEmpty else { throw Store.inUse(using) }
            }
            // What goes: the dropped servers, less any a server that stays goes through (repeated: keeping one keeps what it goes through).
            var going = Set(sy.remove)
            let routes = try Row.fetchAll(db, sql: "SELECT id, via_tunnel_id FROM tunnels WHERE via_tunnel_id IS NOT NULL").map { ($0["id"] as Int64, $0["via_tunnel_id"] as Int64) }
            var stayed = true
            while stayed {
                stayed = false
                for (child, hop) in routes where going.contains(hop) && !going.contains(child) { going.remove(hop); stayed = true }
            }
            // The limit counts what is really removed: a kept server stays.
            guard n + sy.add.count - going.count <= Store.maxTunnels else { throw StoreError("At most \(Store.maxTunnels) servers; remove some first.") }
            let keptIDs = Set(sy.remove).subtracting(going)
            if !keptIDs.isEmpty { kept?(keptIDs) }
            // One statement, so servers of the group that go through each other leave together (the key is checked at its end).
            if !going.isEmpty {
                let marks = going.map { _ in "?" }.joined(separator: ",")
                try db.execute(sql: "DELETE FROM tunnels WHERE id IN (\(marks)) AND subscription_id = ?", arguments: StatementArguments(Array(going) + [id]))
            }
            for t in sy.update {
                // A new address means the old country may be wrong: forget it until the service answers again. (The right-hand
                // sides of an UPDATE see the old row, so `remotes` below is still the previous address list.)
                let remotes = t.remotes.joined(separator: "\n")
                try db.execute(sql: """
                    UPDATE tunnels SET source_sha256 = ?, origin_sha256 = '', remotes = ?, warning = ?, updated_at = ?, kind = ?, needs_auth = ?,
                        country = CASE WHEN lower(remotes) = lower(?) THEN country ELSE '' END, country_at = CASE WHEN lower(remotes) = lower(?) THEN country_at ELSE 0 END
                    WHERE id = ? AND subscription_id = ?
                    """, arguments: [t.sha, remotes, t.warning, now, t.kind, t.needsAuth ? 1 : 0, remotes, remotes, t.id, id])
            }
            var added: [StoreTunnel] = []
            for var t in sy.add {
                t.name = try Store.uniqueName(db, "tunnels", Store.cleanName(t.name))
                t.subscriptionID = id
                t.id = try Store.insert(db, t, now: now)
                added.append(t)
            }
            try db.execute(sql: "UPDATE subscriptions SET updated_at = ?, last_error = '' WHERE id = ?", arguments: [now, id])
            do { try Store.validateChains(db) } catch let e as StoreError {
                // The provider changed a server (its protocol) that a chain depends on: nothing is applied, and the person is told why.
                throw StoreError("The update can't be applied: \(e.message)")
            }
            try files(added)
            return added
        }
    }
}
