import GRDB
import XCTest
@testable import Splitroute

final class StoreTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func newStore() throws -> Store { try Store(path: dir.appendingPathComponent("db.sqlite").path) }

    func tunnel(_ name: String, kind: String = "vless", sha: String = String(repeating: "a", count: 64)) -> StoreTunnel {
        StoreTunnel(id: 0, name: name, kind: kind, sha: sha, remotes: ["example.com:443"])
    }

    // MARK: Schema and migrations

    func testNewDatabaseHasTheDefaultsAtTheLatestSchema() throws {
        let s = try newStore()
        XCTAssertEqual(try s.config().lists.map(\.name), ["ir-cidr"])
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, Schema.migrations.count)
        XCTAssertEqual(try s.vpn(), Store.VPN(on: false, selected: nil))
    }

    func testANewerSchemaIsRefusedAndLeftAlone() throws {
        _ = try newStore()
        let path = dir.appendingPathComponent("db.sqlite").path
        try DatabaseQueue(path: path).write { try $0.execute(sql: "PRAGMA user_version = \(Schema.migrations.count + 1)") }
        XCTAssertThrowsError(try Store(path: path)) { XCTAssertTrue("\($0)".contains("newer")) }
        XCTAssertEqual(try DatabaseQueue(path: path).read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, Schema.migrations.count + 1)
    }

    /// A database the daemon wrote at schema 3 (before subscriptions) upgrades in place, keeping its rows, and the rebuild
    /// migrations leave a copy to go back to.
    func testUpgradingAnOldDatabaseKeepsEverythingAndBacksUp() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        let q = try DatabaseQueue(path: path)
        try q.write { db in
            for m in Schema.migrations.prefix(3) { try db.execute(sql: m) }
            try db.execute(sql: "PRAGMA user_version = 3")
            try db.execute(sql: "INSERT INTO settings (id, created_at) VALUES (1, 'x')")
            try db.execute(sql: "INSERT INTO lists (name, source, action, position, created_at, updated_at) VALUES ('mine', 'custom', 'vpn', 0, 'x', 'x')")
            try db.execute(sql: "INSERT INTO tunnels (name, profile_sha256, position, created_at, updated_at) VALUES ('Work', '\(String(repeating: "b", count: 64))', 0, 'x', 'x')")
            try db.execute(sql: "INSERT INTO entries (list_id, position, kind, value) VALUES (1, 0, 'domain_suffix', 'example.com')")
            try db.execute(sql: "INSERT INTO lists (name, source, action, position, created_at, updated_at) VALUES ('feed', 'import', 'block', 1, 'x', 'x')")
            try db.execute(sql: "INSERT INTO import_sources (list_id, url) VALUES (2, 'https://example.com/x')")
            try db.execute(sql: "INSERT INTO entries (list_id, position, kind, value) VALUES (2, 0, 'domain_suffix', 'ads.example.net')")
        }
        try q.close()
        let s = try Store(path: path)
        XCTAssertEqual(try s.config().lists.first?.action, .tunnel, "the old vpn action reads as tunnel")
        XCTAssertEqual(try s.tunnels().map(\.name), ["Work"])
        // Foreign keys were off during the rebuild: dropping the old lists table must not have cascaded to the entries.
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries") }, 1, "the import's entry stays; the custom list's moved into its rule")
        XCTAssertEqual(try s.config().lists.first?.rules.domainSuffix, ["example.com"], "an entry of a custom list becomes a field of its rule")
        XCTAssertEqual(try s.importLines("feed"), ["ads.example.net"])
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") }, 1, "turned back on afterwards")
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'tunnels'") }, 1, "ids are never reused")
        let backup = try DatabaseQueue(path: path + ".v3")
        XCTAssertEqual(try backup.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, 3, "the copy is the database as it was")
        XCTAssertEqual(try backup.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries") }, 2)
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, Schema.migrations.count)
    }

    /// Migration 23: the lists and the default route of a database from before profiles become the profile "Default" (with
    /// their entries and import state), and settings no longer holds a server that could block its deletion.
    func testProfilesMigrationKeepsListsAndTheDefaultRoute() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        let q = try DatabaseQueue(path: path)
        let before = try XCTUnwrap(Schema.migrations.firstIndex { $0.contains("CREATE TABLE profiles") }) // the schema before profiles
        try q.write { db in
            for m in Schema.migrations.prefix(before) { try db.execute(sql: m) }
            try db.execute(sql: "PRAGMA user_version = \(before)")
            try db.execute(sql: "INSERT INTO settings (id, created_at) VALUES (1, 'x')")
            try db.execute(sql: "INSERT INTO tunnels (name, profile_sha256, position, created_at, updated_at) VALUES ('Work', '\(String(repeating: "b", count: 64))', 0, 'x', 'x')")
            try db.execute(sql: "UPDATE settings SET final_action = 'tunnel', final_tunnel_id = 1")
            try db.execute(sql: "INSERT INTO lists (name, source, action, position, created_at, updated_at) VALUES ('feed', 'import', 'block', 0, 'x', 'x')")
            try db.execute(sql: "INSERT INTO import_sources (list_id, url) VALUES (1, 'https://example.com/x')")
            try db.execute(sql: "INSERT INTO entries (list_id, position, kind, value) VALUES (1, 0, 'domain_suffix', 'ads.example.net')")
        }
        try q.close()
        let s = try Store(path: path)
        let cfg = try s.config()
        XCTAssertEqual(cfg.profiles, ["Default"])
        XCTAssertEqual(cfg.activeProfile, "Default")
        XCTAssertEqual(cfg.lists.map(\.name), ["feed"])
        XCTAssertEqual(cfg.finalTunnel, "Work", "the default route moved to the profile")
        XCTAssertEqual(try s.importLines("feed"), ["ads.example.net"])
        // Migration 24 made the route global again (it is in settings) and 25 dropped the profiles' columns for it.
        XCTAssertFalse(try s.queue.read { try $0.columns(in: "profiles").map(\.name) }.contains("final_tunnel_id"))
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") }, 1)
        XCTAssertEqual(try DatabaseQueue(path: path + ".v\(before)").read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, before)
    }

    // MARK: Profiles

    /// A profile has its own lists; the same list name can be in two profiles; switching shows each its own. The default route is
    /// global: it is the same whichever profile is active.
    func testProfilesKeepTheirOwnListsAndShareTheDefaultRoute() throws {
        let s = try newStore()
        _ = try s.addTunnels([tunnel("A")])
        try s.update { try $0.removing("ir-cidr") } // the list a new database starts with
        try s.update { var c = try $0.creating("Office", .direct); c.finalAction = .block; return c }
        XCTAssertEqual(try s.config().lists.map(\.name), ["Office"])

        XCTAssertEqual(try s.createProfile("  Travel "), "Travel", "the name is tidied")
        var c = try s.config()
        XCTAssertEqual(c.activeProfile, "Travel", "a new profile becomes the active one")
        XCTAssertEqual(c.profiles, ["Default", "Travel"])
        XCTAssertEqual(c.lists, [], "and starts empty")
        XCTAssertEqual(c.finalAction, .block, "the default route is the global one")
        try s.update { try $0.creating("Streaming", .tunnel) }
        try s.update { var c = $0; c.finalAction = .direct; return c }

        try s.setActiveProfile("Default")
        c = try s.config()
        XCTAssertEqual(c.lists.map(\.name), ["Office"], "Default is untouched by what Travel did")
        XCTAssertEqual(c.finalAction, .direct, "a change of the default route in one profile is a change in every profile")
        try s.update { try $0.creating("Streaming", .block) } // the same name as in Travel: fine in another profile
        XCTAssertEqual(try s.config().lists.map(\.name), ["Office", "Streaming"])
        try s.setActiveProfile("Travel")
        XCTAssertEqual(try s.config().lists.map(\.name), ["Streaming"])
        XCTAssertEqual(try s.config().lists.first?.action, .tunnel, "each profile's Streaming is its own")
    }

    func testProfileNamesAreUniqueAndTheLastProfileStays() throws {
        let s = try newStore()
        XCTAssertThrowsError(try s.createProfile("default"), "ignoring case")
        XCTAssertThrowsError(try s.createProfile("   "))
        try s.createProfile("Work")
        XCTAssertThrowsError(try s.renameProfile("Work", to: "DEFAULT"))
        try s.renameProfile("Work", to: "Work")  // its own name is fine
        try s.renameProfile("Work", to: "Office")
        XCTAssertEqual(try s.config().profiles, ["Default", "Office"])
        XCTAssertEqual(try s.deleteProfile("Office"), "Default", "the active one was deleted: the first other takes over")
        XCTAssertThrowsError(try s.deleteProfile("Default"), "the only profile")
        XCTAssertThrowsError(try s.setActiveProfile("Nope"))
    }

    /// Deleting a profile deletes its lists, their entries and import state, and no other profile's.
    func testDeletingAProfileDeletesItsListsOnly() throws {
        let s = try newStore()
        func addFeed() throws {
            try s.update { var c = $0; var l = RouteList(name: "feed", action: .block); l.importSource = ImportSource(url: "https://example.com/x", refreshHours: nil); c.lists.append(l); return c }
            try s.saveDownload(name: "feed", url: "https://example.com/x", lines: ["ads.example.net"], etag: "", lastModified: "", sha256: String(repeating: "c", count: 64), skipped: 0)
        }
        try addFeed()
        try s.createProfile("Other")
        try addFeed() // the same list in the new profile, with its own entries
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries") }, 2)
        try s.deleteProfile("Other")
        XCTAssertEqual(try s.config().activeProfile, "Default")
        XCTAssertEqual(try s.importLines("feed"), ["ads.example.net"], "the original keeps its entries")
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries") }, 1)
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM import_sources") }, 1)
    }

    /// A server another profile's rule uses can't be deleted either, and the message names the profile.
    func testAServerUsedByAnotherProfileIsProtected() throws {
        let s = try newStore()
        let t = try s.addTunnels([tunnel("A")]).tunnels[0]
        try s.createProfile("Work")
        try s.update { var c = try $0.creating("Streaming", .tunnel); c.lists[c.lists.count - 1].tunnel = "A"; return c }
        try s.setActiveProfile("Default")
        XCTAssertEqual(try s.listsUsing(tunnel: t.id), ["Work › Streaming"])
        XCTAssertThrowsError(try s.removeTunnel(t.id))
        // The default route is global and protects the server too, by that name.
        try s.update { var c = $0; c.finalAction = .tunnel; c.finalTunnel = "A"; return c }
        XCTAssertEqual(try s.listsUsing(tunnel: t.id), ["Work › Streaming", "Default Route"])
    }

    /// Migration 25 tidies names and integrity: every value survives, `disabled` turns into its inverse, a dangling active
    /// profile is repaired, and the dropped columns are gone.
    func testTidyMigrationKeepsEveryValue() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        let q = try DatabaseQueue(path: path)
        let before = try XCTUnwrap(Schema.migrations.firstIndex { $0.contains("Integrity and names") })
        let sha = String(repeating: "c", count: 64)
        try q.write { db in
            for m in Schema.migrations.prefix(before) { try db.execute(sql: m) }
            try db.execute(sql: "PRAGMA user_version = \(before)")
            try db.execute(sql: "INSERT INTO settings (id, created_at, migrated_from) VALUES (1, 'then', 'daemon')")
            try db.execute(sql: "INSERT INTO subscriptions (id, name, created_at, updated_at) VALUES (4, 'Sub', 'x', 'x')")
            try db.execute(sql: """
                INSERT INTO tunnels (id, name, kind, profile_sha256, remotes, needs_auth, auto_connect, scripts, subscription_id, position, created_at, updated_at, note, country)
                VALUES (9, 'Work', 'vless', '\(sha)', 'a:1', 1, 1, 'up', 4, 0, 'x', 'x', 'mine', 'DE')
                """)
            try db.execute(sql: "INSERT INTO profiles (id, name, position, created_at) VALUES (3, 'Other', 1, 'x')")
            try db.execute(sql: "INSERT INTO lists (id, profile_id, name, source, action, tunnel_id, position, note, created_at, updated_at) VALUES (5, 3, 'L', 'import', 'tunnel', 9, 0, 'old', 'x', 'x')")
            try db.execute(sql: "INSERT INTO import_sources (list_id, url) VALUES (5, 'https://example.com/l')")
            try db.execute(sql: "INSERT INTO entries (list_id, position, kind, value, note) VALUES (5, 0, 'domain', 'example.com', 'n')")
            try db.execute(sql: """
                UPDATE settings SET disabled = 1, vpn_on = 1, selected_tunnel_id = 9, final_action = 'tunnel', final_tunnel_id = 9, kill_switch = 1,
                    kill_switch_lan = 0, bootstrap = 'system', block_quic = 1, block_stun = 1, block_ipv6 = 0, tls_fingerprint = 'chrome', active_profile_id = 77
                """)
        }
        try q.close()
        let s = try Store(path: path)
        let row = try XCTUnwrap(try s.queue.read { try Row.fetchOne($0, sql: "SELECT * FROM settings") })
        XCTAssertEqual(row["routing_on"] as Int, 0, "disabled = 1 is Routing off")
        XCTAssertEqual(row["active_profile_id"] as Int64, 1, "a profile that doesn't exist becomes the first one")
        XCTAssertEqual(row["migrated_from"] as String, "daemon")
        XCTAssertEqual(row["created_at"] as String, "then")
        XCTAssertEqual(try s.vpn(), Store.VPN(on: true, selected: 9))
        XCTAssertEqual(try s.killSwitch(), Store.KillSwitch(on: true, lan: false))
        XCTAssertEqual(try s.bootstrap(), "system")
        let c = try s.config()
        XCTAssertFalse(c.routingOn)
        XCTAssertEqual(c.finalTunnel, "Work")
        XCTAssertTrue(c.blockQUIC); XCTAssertTrue(c.blockSTUN); XCTAssertFalse(c.blockIPv6)
        XCTAssertEqual(c.tlsFingerprint, "chrome")
        let t = try XCTUnwrap(try s.tunnels().first)
        XCTAssertEqual([t.sha, t.name, t.country, t.origin], [sha, "Work", "DE", ""])
        XCTAssertEqual(t.subscriptionID, 4)
        XCTAssertTrue(t.needsAuth)
        let columns = try s.queue.read { db in try ["tunnels", "lists", "entries"].map { try db.columns(in: $0).map(\.name) } }
        XCTAssertFalse(columns[0].contains("auto_connect") || columns[0].contains("scripts") || columns[0].contains("profile_sha256") || columns[0].contains("note"))
        XCTAssertFalse(columns[1].contains("note") || columns[2].contains("note"))
        try s.setActiveProfile("Other")
        XCTAssertEqual(try s.importLines("L"), ["full:example.com"], "entries and their list survive")
        XCTAssertThrowsError(try s.queue.write { try $0.execute(sql: "UPDATE settings SET active_profile_id = 99") }, "the active profile is a reference now")
        XCTAssertThrowsError(try s.queue.write { try $0.execute(sql: "DELETE FROM profiles WHERE id = 3") }, "the active profile can't be deleted from under the settings")
        let indexes = try s.queue.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'index'") }
        XCTAssertTrue(indexes.contains("lists_tunnel") && indexes.contains("tunnels_subscription"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".v\(before)"), "a rebuild leaves a copy to go back to")
    }

    /// Migration 28 adds the DNS and TUN settings to a database at version 27: every old value stays, the new ones are the defaults,
    /// the schema refuses a second spelling of a default, and what is set survives a read and a write.
    func testDNSAndTunSettingsArriveAtTheirDefaultsAndKeepEveryOldValue() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        let q = try DatabaseQueue(path: path)
        XCTAssertGreaterThanOrEqual(Schema.migrations.count, 28, "this test is about migration 28")
        try q.write { db in
            for m in Schema.migrations.prefix(27) {
                if m.contains(Schema.foreignKeysOff) { try db.execute(sql: "PRAGMA foreign_keys = OFF") }
                try db.execute(sql: m)
                try db.execute(sql: "PRAGMA foreign_keys = ON")
            }
            try db.execute(sql: "PRAGMA user_version = 27")
            try db.execute(sql: "INSERT INTO settings (id, created_at, migrated_from) VALUES (1, 'then', 'test')") // the app creates this row after migrating
            try db.execute(sql: """
                UPDATE settings SET routing_on = 0, kill_switch = 1, kill_switch_lan = 0, bootstrap = '9.9.9.9', block_quic = 1, block_stun = 1,
                    block_ipv6 = 0, tls_fingerprint = 'firefox', final_action = 'direct'
                """)
        }
        try q.close()
        let s = try Store(path: path)
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, Schema.migrations.count)
        var c = try s.config()
        XCTAssertEqual([c.dnsType, c.dnsServer, c.tunStack], ["", "", ""])
        XCTAssertEqual(c.tunMTU, 0)
        XCTAssertFalse(c.routingOn); XCTAssertTrue(c.blockQUIC); XCTAssertTrue(c.blockSTUN); XCTAssertFalse(c.blockIPv6)
        XCTAssertEqual(c.tlsFingerprint, "firefox"); XCTAssertEqual(c.finalAction, .direct)
        XCTAssertEqual(try s.killSwitch(), Store.KillSwitch(on: true, lan: false))
        XCTAssertEqual(try s.bootstrap(), "9.9.9.9")
        // A set value survives the read and write every update does (a column missing from the write would reset it).
        try s.update { var c = $0; c.dnsType = "tls"; c.dnsServer = "2606:4700:4700::1111"; c.tunStack = "mixed"; c.tunMTU = 1500; return c }
        try s.update { var c = $0; c.blockQUIC = false; return c } // an unrelated edit afterwards
        c = try s.config()
        XCTAssertEqual([c.dnsType, c.dnsServer, c.tunStack], ["tls", "2606:4700:4700::1111", "mixed"])
        XCTAssertEqual(c.tunMTU, 1500)
        XCTAssertFalse(c.blockQUIC)
        // The schema's own checks (a second line of defense behind Config.validate).
        for (column, value) in [("dns_type", "'udp'"), ("dns_type", "'TLS'"), ("tun_stack", "'system'"), ("tun_stack", "'lwip'"), ("tun_mtu", "1279"), ("tun_mtu", "9001"), ("dns_server", "'\(String(repeating: "1", count: 46))'")] {
            XCTAssertThrowsError(try s.queue.write { try $0.execute(sql: "UPDATE settings SET \(column) = \(value)") }, "\(column) = \(value)")
        }
        XCTAssertNoThrow(try s.queue.write { try $0.execute(sql: "UPDATE settings SET tun_mtu = 9000, dns_type = 'quic'") })
        // A stored address that isn't canonical (a hand edit, a raw write) reads as the default and never stops the settings loading.
        try s.queue.write { try $0.execute(sql: "UPDATE settings SET dns_server = 'abc'") }
        XCTAssertEqual(try s.config().dnsServer, "")
        // A bootstrap the service would refuse (a zone) reads as automatic, and can't be set.
        try s.queue.write { try $0.execute(sql: "UPDATE settings SET bootstrap = 'fe80::1%en0'") }
        XCTAssertEqual(try s.bootstrap(), "")
        XCTAssertThrowsError(try s.setBootstrap("fe80::1%en0"))
        XCTAssertThrowsError(try s.setBootstrap("dns.example.com"))
        XCTAssertNoThrow(try s.setBootstrap("9.9.9.9"))
        XCTAssertNoThrow(try s.setBootstrap("system"))
        // Config.validate says the same in words.
        for bad in [{ (c: inout Config) in c.dnsType = "udp" }, { $0.dnsType = "TLS" }, { $0.dnsServer = "dns.example.com" }, { $0.dnsServer = "1.1.1.1:53" }, { $0.dnsServer = " 1.1.1.1" },
                    { $0.dnsServer = "fe80::1%en0" }, { $0.dnsServer = "2606:4700:4700:0:0:0:0:1111" }, { $0.tunStack = "system" }, { $0.tunStack = "lwip" },
                    { $0.tunMTU = 1279 }, { $0.tunMTU = 9001 }, { $0.dnsServer = "127.0.0.1" }] as [(inout Config) -> Void] {
            var x = Config(); bad(&x)
            XCTAssertThrowsError(try x.validate())
        }
        var ok = Config(); ok.dnsType = "https"; ok.dnsServer = "8.8.8.8"; ok.tunStack = "gvisor"; ok.tunMTU = 9000
        XCTAssertNoThrow(try ok.validate())
    }

    // MARK: Chains (migration 29)

    /// Migration 29 adds `via_tunnel_id` to a version-28 database: every old value stays, the column is NULL, and the schema refuses a
    /// server that goes through itself and deleting a server others go through.
    func testChainColumnArrivesEmptyAndTheSchemaGuardsIt() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        let q = try DatabaseQueue(path: path)
        XCTAssertEqual(Schema.migrations.count, 29, "this test is about migration 29")
        let sha = String(repeating: "d", count: 64)
        try q.write { db in
            for m in Schema.migrations.prefix(28) { try db.execute(sql: m) }
            try db.execute(sql: "PRAGMA user_version = 28")
            try db.execute(sql: "INSERT INTO settings (id, created_at, migrated_from) VALUES (1, 'then', 'test')")
            try db.execute(sql: "UPDATE settings SET dns_type = 'tls', dns_server = '9.9.9.9', tun_stack = 'mixed', tun_mtu = 1500, routing_on = 0")
            for (i, name) in ["One", "Two"].enumerated() {
                try db.execute(sql: """
                    INSERT INTO tunnels (id, name, kind, source_sha256, remotes, position, created_at, updated_at, country, country_at)
                    VALUES (\(i + 1), '\(name)', 'vless', '\(sha)', 'a:1', \(i), 'x', 'x', 'DE', 5)
                    """)
            }
        }
        try q.close()
        let s = try Store(path: path)
        XCTAssertEqual(try s.queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, 29)
        let ts = try s.tunnels()
        XCTAssertEqual(ts.map(\.name), ["One", "Two"])
        XCTAssertEqual(ts.map(\.country), ["DE", "DE"], "old values stay")
        XCTAssertEqual(ts.map(\.viaID), [nil, nil])
        let c = try s.config()
        XCTAssertEqual([c.dnsType, c.dnsServer, c.tunStack], ["tls", "9.9.9.9", "mixed"], "migration 28's settings survive 29")
        XCTAssertFalse(c.routingOn)
        let indexes = try s.queue.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'index'") }
        XCTAssertTrue(indexes.contains("tunnels_via"))
        // The schema's own guards, behind the validator.
        XCTAssertThrowsError(try s.queue.write { try $0.execute(sql: "UPDATE tunnels SET via_tunnel_id = id WHERE id = 1") }, "a server through itself")
        XCTAssertThrowsError(try s.queue.write { try $0.execute(sql: "UPDATE tunnels SET via_tunnel_id = 99 WHERE id = 1") }, "a server that doesn't exist")
        try s.queue.write { try $0.execute(sql: "UPDATE tunnels SET via_tunnel_id = 2 WHERE id = 1") }
        XCTAssertThrowsError(try s.queue.write { try $0.execute(sql: "DELETE FROM tunnels WHERE id = 2") }, "deleting a server others go through")
        XCTAssertNoThrow(try s.queue.write { try $0.execute(sql: "DELETE FROM tunnels WHERE id IN (1, 2)") }, "both at once is fine: checked when the statement ends")
    }

    func chainStore(_ kinds: [String]) throws -> (Store, [StoreTunnel]) {
        let s = try newStore()
        let ts = try s.addTunnels(kinds.enumerated().map { tunnel("S\($0.offset)", kind: $0.element, sha: String(repeating: String($0.offset), count: 64)) }).tunnels
        return (s, ts)
    }

    func testChainRulesAreEnforcedOnEveryWrite() throws {
        let (s, t) = try chainStore(["vless", "trojan", "vmess", "shadowsocks", "vless", "ssh", "wireguard", "hysteria2"])
        try s.setVia(t[0].id, t[1].id) // vless through trojan
        XCTAssertEqual(try s.tunnels().first { $0.id == t[0].id }?.viaID, t[1].id)
        try s.setVia(t[0].id, nil)
        XCTAssertNil(try s.tunnels().first { $0.id == t[0].id }?.viaID)
        XCTAssertThrowsError(try s.setVia(t[0].id, t[0].id), "itself")
        try s.setVia(t[0].id, t[1].id)
        XCTAssertThrowsError(try s.setVia(t[1].id, t[0].id)) { XCTAssertTrue("\($0)".contains("itself"), "a loop of two: \($0)") }
        try s.setVia(t[1].id, t[2].id)
        XCTAssertThrowsError(try s.setVia(t[2].id, t[0].id), "a loop of three")
        try s.setVia(t[2].id, t[3].id) // 0 → 1 → 2 → 3: three hops
        XCTAssertThrowsError(try s.setVia(t[3].id, t[4].id), "a fourth hop") // 0 → 1 → 2 → 3 → 4
        XCTAssertThrowsError(try s.setVia(t[4].id, t[5].id), "a vless server through an ssh server")
        XCTAssertThrowsError(try s.setVia(t[4].id, t[6].id), "through WireGuard")
        XCTAssertThrowsError(try s.setVia(t[7].id, t[4].id), "a Hysteria2 server through another")
        XCTAssertThrowsError(try s.setVia(t[4].id, 12345), "through a server that doesn't exist") { e in
            XCTAssertFalse("\(e)".contains("FOREIGN KEY") || "\(e)".contains("constraint"), "a message, not SQLite's text: \(e)")
        }
        XCTAssertThrowsError(try s.updateTunnel(t[4].id, name: "S4", via: .some(12345))) { e in
            XCTAssertTrue("\(e)".contains("no longer exists"), "\(e)")
        }
        XCTAssertThrowsError(try s.setVia(t[4].id, t[4].id)) { XCTAssertTrue("\($0)".contains("itself"), "\($0)") }
        // The write that changes a protocol is checked too: a hop that becomes a QUIC server breaks the chain, and nothing is stored.
        XCTAssertThrowsError(try s.updateTunnel(t[1].id, name: "S1", kind: "hysteria2", source: (String(repeating: "a", count: 64), ["x:1"], "")))
        XCTAssertEqual(try s.tunnels().first { $0.id == t[1].id }?.kind, "trojan")
        XCTAssertThrowsError(try s.updateTunnel(t[0].id, name: "S0", kind: "ssh", source: (String(repeating: "b", count: 64), ["x:1"], "")), "a chained server that becomes ssh")
        XCTAssertNoThrow(try s.updateTunnel(t[1].id, name: "S1", kind: "vmess", source: (String(repeating: "c", count: 64), ["x:1"], "")), "to another allowed protocol")
        let nodes = try s.tunnels().map { ChainRules.Node(id: $0.id, name: $0.name, kind: $0.kind, via: $0.viaID) }
        XCTAssertFalse(ChainRules.canGo(t[3].id, through: t[0].id, in: nodes), "the menu doesn't offer what would loop")
        XCTAssertTrue(ChainRules.canGo(t[4].id, through: t[0].id, in: nodes) == false, "nor what would make four hops")
    }

    /// The provider changes a server's protocol (same name): the update stores the new protocol, so the chain rules see it. A hop that
    /// becomes a QUIC server refuses the whole update, with the reason, and nothing changes.
    func testASubscriptionUpdateThatChangesAProtocolIsCheckedAgainstTheChains() throws {
        let s = try newStore()
        let g = try s.addTunnels([tunnel("H", kind: "vless", sha: String(repeating: "1", count: 64))], subscription: "Sub")
        let hop = g.tunnels[0]
        let c = try s.addTunnels([tunnel("C", kind: "trojan", sha: String(repeating: "2", count: 64))]).tunnels[0]
        try s.setVia(c.id, hop.id)
        var changed = hop
        changed.kind = "hysteria2"
        changed.sha = String(repeating: "9", count: 64)
        XCTAssertThrowsError(try s.sync(subscription: try XCTUnwrap(g.subscription).id, Store.Sync(update: [changed])) { _ in }) { e in
            XCTAssertTrue((e as? StoreError)?.message.contains("can't be applied") == true, "\(e)")
        }
        let after = try XCTUnwrap(try s.tunnels().first { $0.id == hop.id })
        XCTAssertEqual([after.kind, after.sha], ["vless", hop.sha], "nothing changed")
        // A change to another protocol a chain allows is stored, so the row says what the options say.
        changed.kind = "vmess"
        _ = try s.sync(subscription: try XCTUnwrap(g.subscription).id, Store.Sync(update: [changed])) { _ in }
        XCTAssertEqual(try s.tunnels().first { $0.id == hop.id }?.kind, "vmess")
    }

    func testAServerOthersGoThroughCantBeRemovedAndTheMessageNamesThem() throws {
        let (s, t) = try chainStore(["vless", "trojan", "vmess"])
        try s.setVia(t[0].id, t[1].id)
        try s.setVia(t[2].id, t[1].id)
        XCTAssertThrowsError(try s.removeTunnel(t[1].id)) { e in
            XCTAssertTrue("\(e)".contains("S0") && "\(e)".contains("S2"), "names the servers that go through it: \(e)")
            XCTAssertFalse("\(e)".contains("FOREIGN KEY"), "a message, not SQLite's text")
        }
        try s.removeTunnel(t[0].id)
        try s.setVia(t[2].id, nil)
        XCTAssertNoThrow(try s.removeTunnel(t[1].id))
    }

    func testRemovingASubscriptionWhoseServersGoThroughEachOther() throws {
        let s = try newStore()
        let inside = try s.addTunnels([tunnel("A", kind: "vless", sha: String(repeating: "1", count: 64)), tunnel("B", kind: "trojan", sha: String(repeating: "2", count: 64))], subscription: "Sub")
        let (a, b) = (inside.tunnels[0], inside.tunnels[1])
        try s.setVia(a.id, b.id)
        let outsider = try s.addTunnels([tunnel("C", kind: "vmess", sha: String(repeating: "3", count: 64))]).tunnels[0]
        try s.setVia(outsider.id, b.id)
        XCTAssertThrowsError(try s.removeSubscription(try XCTUnwrap(inside.subscription).id)) { XCTAssertTrue("\($0)".contains("C"), "\($0)") }
        try s.setVia(outsider.id, nil)
        XCTAssertNoThrow(try s.removeSubscription(try XCTUnwrap(inside.subscription).id), "A through B, both in the group: removes cleanly")
        XCTAssertEqual(try s.tunnels().map(\.name), ["C"])
    }

    func testASubscriptionUpdateKeepsAServerOthersGoThrough() throws {
        let s = try newStore()
        let g = try s.addTunnels([tunnel("A", kind: "vless", sha: String(repeating: "1", count: 64)), tunnel("B", kind: "trojan", sha: String(repeating: "2", count: 64)),
                                  tunnel("D", kind: "vmess", sha: String(repeating: "4", count: 64))], subscription: "Sub")
        let (a, b, d) = (g.tunnels[0], g.tunnels[1], g.tunnels[2])
        let sub = try XCTUnwrap(g.subscription).id
        let c = try s.addTunnels([tunnel("C", kind: "vmess", sha: String(repeating: "3", count: 64))]).tunnels[0]
        try s.setVia(a.id, b.id)           // inside the group: A through B
        try s.setVia(c.id, d.id)           // outside: C through D, and D through
        // The provider drops A and B (inside the group, A through B): both go, in one statement, whatever the order.
        for (i, swapped) in [false, true].enumerated() {
            let pair = try s.addTunnels([tunnel("X", kind: "vless", sha: String(repeating: "7", count: 64)), tunnel("Y", kind: "trojan", sha: String(repeating: "8", count: 64))], subscription: "Pair\(i)")
            try s.setVia(pair.tunnels[0].id, pair.tunnels[1].id)
            let ids = pair.tunnels.map(\.id)
            var keptIDs: Set<Int64> = []
            _ = try s.sync(subscription: try XCTUnwrap(pair.subscription).id, Store.Sync(remove: swapped ? ids.reversed() : ids), kept: { keptIDs = $0 }) { _ in }
            XCTAssertTrue(keptIDs.isEmpty)
            XCTAssertFalse(try s.tunnels().contains { ids.contains($0.id) }, "X through Y, both dropped (listed \(swapped ? "Y first" : "X first")): both go")
        }
        // The provider drops D, which C (outside the group) goes through: D is kept, with its name unchanged, and so is whatever D goes through.
        var keptIDs: Set<Int64> = []
        _ = try s.sync(subscription: sub, Store.Sync(remove: [d.id]), kept: { keptIDs = $0 }) { _ in }
        XCTAssertEqual(keptIDs, [d.id])
        XCTAssertTrue(try s.tunnels().contains { $0.id == d.id })
        XCTAssertEqual(try s.tunnels().first { $0.id == c.id }?.viaID, d.id)
        // Dropping B (A goes through B and A stays) keeps B; dropping both A and B is fine.
        keptIDs = []
        _ = try s.sync(subscription: sub, Store.Sync(remove: [b.id]), kept: { keptIDs = $0 }) { _ in }
        XCTAssertEqual(keptIDs, [b.id], "A stays, so the server it goes through stays")
        keptIDs = []
        _ = try s.sync(subscription: sub, Store.Sync(remove: [a.id, b.id]), kept: { keptIDs = $0 }) { _ in }
        XCTAssertTrue(keptIDs.isEmpty)
        XCTAssertFalse(try s.tunnels().contains { $0.id == a.id || $0.id == b.id })
        XCTAssertTrue(try s.tunnels().contains { $0.id == d.id })
    }

    /// Migration 24: the default route is global again. The active profile's becomes the global one, and the profiles' own are cleared so
    /// they can't block deleting a server.
    func testTheDefaultRouteMovesBackToSettingsFromTheActiveProfile() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("db.sqlite").path
        let q = try DatabaseQueue(path: path)
        let before = try XCTUnwrap(Schema.migrations.firstIndex { $0.contains("The default route is global again") })
        try q.write { db in
            for m in Schema.migrations.prefix(before) { try db.execute(sql: m) }
            try db.execute(sql: "PRAGMA user_version = \(before)")
            try db.execute(sql: "INSERT INTO settings (id, created_at) VALUES (1, 'x')")
            try db.execute(sql: "INSERT INTO tunnels (name, profile_sha256, position, created_at, updated_at) VALUES ('Work', '\(String(repeating: "b", count: 64))', 0, 'x', 'x')")
            try db.execute(sql: "INSERT INTO profiles (id, name, position, final_action, final_tunnel_id, created_at) VALUES (2, 'Other', 1, 'block', NULL, 'x')")
            try db.execute(sql: "UPDATE profiles SET final_action = 'tunnel', final_tunnel_id = 1 WHERE id = 1")
            try db.execute(sql: "UPDATE settings SET active_profile_id = 1")
        }
        try q.close()
        let s = try Store(path: path)
        let c = try s.config()
        XCTAssertEqual(c.finalAction, .tunnel)
        XCTAssertEqual(c.finalTunnel, "Work", "the active profile's route is the global one")
        XCTAssertEqual(try s.queue.read { try $0.columns(in: "profiles").map(\.name) }, ["id", "name", "position", "created_at"], "the profiles' routes are gone (migration 25)")
        XCTAssertThrowsError(try s.removeTunnel(1), "the global default route holds the server")
    }

    /// A proxy server that is not the active one is loaded but idle (the service says disconnected); it still carries a
    /// list's traffic, so it is not "down". An OpenVPN server that says disconnected is.
    func testWhichServersCountAsUp() {
        func server(_ protocolName: String, _ state: TunnelState) -> Tunnel {
            Tunnel(name: "x", protocolName: protocolName, group: nil, warning: nil, transport: nil, remotes: nil, needsAuth: false,
                   keyEncrypted: false, state: state)
        }
        XCTAssertTrue(AppModel.isUp(server("vless", .disconnected), engineRunning: true))
        XCTAssertFalse(AppModel.isUp(server("vless", .disconnected), engineRunning: false), "no engine, nothing carries traffic")
        XCTAssertFalse(AppModel.isUp(server("openvpn", .disconnected), engineRunning: true))
        XCTAssertTrue(AppModel.isUp(server("openvpn", .connected), engineRunning: true))
        XCTAssertTrue(AppModel.isUp(server("vless", .ready), engineRunning: true))
        for s in [TunnelState.failed, .needsAuth, .connecting] { XCTAssertFalse(AppModel.isUp(server("vless", s), engineRunning: true)) }
    }

    /// The typed forms a plain list uses (v2fly's keyword:, regexp:, full:) become fields of a rule, and the stored kinds
    /// of the text imports still read back.
    func testPlainListLinesBecomeTheFieldsOfARule() {
        let r = RuleSpec(canonicalLines: ["# why", "keyword:tracker", #"regexp:^ads[0-9]+\.net$"#, "port:443", "port:8000-9000", "app:/Applications/Safari.app",
                                          "process:curl", "full:www.example.com", "example.com", "203.0.113.0/24", "2400:cb00::/32", "AS13335"])
        XCTAssertEqual(r.domainKeyword, ["tracker"])
        XCTAssertEqual(r.domainRegex, [#"^ads[0-9]+\.net$"#])
        XCTAssertEqual(r.port, [443])
        XCTAssertEqual(r.portRange, ["8000:9000"], "sing-box writes a range with a colon")
        XCTAssertEqual(r.applications, ["/Applications/Safari.app"])
        XCTAssertEqual(r.processName, ["curl"])
        XCTAssertEqual(r.domain, ["www.example.com"])
        XCTAssertEqual(r.domainSuffix, ["example.com"])
        XCTAssertEqual(r.ipCIDR, ["203.0.113.0/24", "2400:cb00::/32"])
        XCTAssertEqual(Entries.kind("keyword:x"), "keyword")
        XCTAssertEqual(Entries.kind("2400:cb00::/32"), "cidr", "an IPv6 address is not a typed entry")
        XCTAssertEqual(Entries.value("regexp:^a"), "^a")
    }

    /// The rule's JSON is the core's: the names are sing-box's, and only what is set is written.
    func testRuleSpecJSONIsTheCoresAndOmitsWhatIsEmpty() throws {
        var r = RuleSpec()
        r.domainSuffix = ["example.com"]; r.port = [443]; r.processPathRegex = ["^/opt/"]
        let json = String(decoding: try { let e = JSONEncoder(); e.outputFormatting = .sortedKeys; return try e.encode(r) }(), as: UTF8.self)
        XCTAssertEqual(json, #"{"domain_suffix":["example.com"],"port":[443],"process_path_regex":["^\/opt\/"]}"#)
        r.mode = "and"; r.invert = true
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(r), as: UTF8.self).contains(#""mode":"and""#))
        XCTAssertEqual(try JSONDecoder().decode(RuleSpec.self, from: Data(#"{"domain":["a.com"]}"#.utf8)).mode, "or", "no mode is or")
    }

    /// The fields about the traffic (protocol, client, IP version) use the core's names, count as values, and survive the database.
    func testRuleSpecTrafficFieldsUseTheCoresNamesAndCountAsValues() throws {
        var r = RuleSpec()
        XCTAssertTrue(r.isEmpty)
        r.sniffedProtocol = ["bittorrent"]
        XCTAssertFalse(r.isEmpty, "a rule of only a protocol has a value")
        r.client = ["chromium"]; r.ipVersion = 6
        let e = JSONEncoder(); e.outputFormatting = .sortedKeys
        let json = String(decoding: try e.encode(r), as: UTF8.self)
        XCTAssertEqual(json, #"{"client":["chromium"],"ip_version":6,"protocol":["bittorrent"]}"#)
        let back = try JSONDecoder().decode(RuleSpec.self, from: Data(json.utf8))
        XCTAssertEqual(back, r)
        var only = RuleSpec(); only.ipVersion = 4
        XCTAssertFalse(only.isEmpty)
        XCTAssertTrue(String(decoding: try e.encode(RuleSpec()), as: UTF8.self) == "{}", "unset fields are not written")
        // A list made of them is stored and read back by the store.
        let s = try newStore()
        try s.update { c in try c.creating("No torrents", .block).settingRules("No torrents", r) }
        XCTAssertEqual(try s.config().lists.first { $0.name == "No torrents" }?.rules, r)
    }

    /// A rule-set kept as it was imported lives in the database untouched, and a changed address drops it.
    func testARuleSetIsKeptAsItIsAndDroppedWithItsAddress() throws {
        let s = try newStore()
        try s.update { try $0.importing("Feed", .block, url: "https://example.com/a.srs") }
        let bytes = Data("SRS\u{05}whatever the service checked".utf8)
        XCTAssertTrue(try s.saveRuleSetDownload(name: "Feed", url: "https://example.com/a.srs", data: bytes, etag: "e", lastModified: "", sha256: "h"))
        XCTAssertEqual(try s.ruleSetData("Feed"), bytes)
        XCTAssertTrue(try s.config().lists.first { $0.name == "Feed" }!.ruleSet)
        XCTAssertTrue(try s.imports()[0].hasRuleSet)
        try s.update { try $0.settingDescription("Feed", "mine") }
        XCTAssertEqual(try s.ruleSetData("Feed"), bytes, "an unrelated edit keeps the download")
        try s.update { try $0.settingImportURL("Feed", to: "https://example.com/b.srs") }
        XCTAssertNil(try s.ruleSetData("Feed"), "a rule-set from another address would mislead")
        try s.update { try $0.creating("Mine", .block) }
        try s.setRuleSet(name: "Mine", data: bytes)
        XCTAssertTrue(try s.config().lists.first { $0.name == "Mine" }!.ruleSet)
    }

    /// Renaming a list with `renameList` keeps a rule-set that lives only in the database.
    func testRenamingARuleSetListKeepsItsBytes() throws {
        let s = try newStore()
        try s.update { try $0.creating("Shared", .block) }
        let bytes = Data("SRS\u{05}x".utf8)
        try s.setRuleSet(name: "Shared", data: bytes)
        try s.renameList("Shared", to: "Renamed")
        XCTAssertEqual(try s.ruleSetData("Renamed"), bytes)
        XCTAssertTrue(try s.config().lists.first { $0.name == "Renamed" }!.ruleSet)
    }

    func testListRulesRefuseWhatTheyMust() throws {
        let c = Config.initial
        XCTAssertThrowsError(try c.enablingRelease("ir-cidr", .direct)) // twice
        XCTAssertThrowsError(try c.enablingRelease("Bad Name", .direct))
        XCTAssertThrowsError(try c.importing("feed", .block, url: "http://example.com/x")) // not https
        XCTAssertThrowsError(try c.importing("feed", .block, url: "https://user:pw@example.com/x"))
        XCTAssertThrowsError(try c.renaming("ir-cidr", to: "other")) // a release list
        XCTAssertThrowsError(try c.settingAction("ir-cidr", .block, tunnel: "Work")) // only a tunnel list names a tunnel
        XCTAssertThrowsError(try c.creating("x", .direct).settingRules("ir-cidr", RuleSpec())) // not custom
        XCTAssertThrowsError(try c.moving("ir-cidr", to: 5))
    }

    func testAListMustNameATunnelThatExists() throws {
        let s = try newStore()
        XCTAssertThrowsError(try s.update { try $0.settingAction("ir-cidr", .tunnel, tunnel: "Ghost") })
        let t = try s.addTunnels([tunnel("Work")]).tunnels[0]
        try s.update { try $0.settingAction("ir-cidr", .tunnel, tunnel: "Work") }
        XCTAssertEqual(try s.listsUsing(tunnel: t.id), ["ir-cidr"])
        XCTAssertThrowsError(try s.removeTunnel(t.id)) { XCTAssertTrue("\($0)".contains("ir-cidr")) }
        XCTAssertEqual(try s.tunnels().count, 1, "a refused removal changes nothing")
    }

    /// The final route (everything no list matches) defaults to the selected tunnel, survives a round trip, refuses
    /// a missing tunnel or "no action", and keeps the tunnel it names from being removed.
    func testTheFinalRouteRoundTripsAndPinsItsTunnel() throws {
        let s = try newStore()
        var c = try s.config()
        XCTAssertEqual(c.finalAction, .tunnel)
        XCTAssertNil(c.finalTunnel)
        try s.update { try $0.settingFinal(.direct, tunnel: nil) }
        c = try s.config()
        XCTAssertEqual(c.finalAction, .direct)
        XCTAssertThrowsError(try s.update { try $0.settingFinal(.none, tunnel: nil) })
        XCTAssertThrowsError(try s.update { try $0.settingFinal(.direct, tunnel: "Work") }, "a tunnel only with the tunnel action")
        XCTAssertThrowsError(try s.update { try $0.settingFinal(.tunnel, tunnel: "Ghost") })
        let t = try s.addTunnels([tunnel("Work")]).tunnels[0]
        try s.update { try $0.settingFinal(.tunnel, tunnel: "Work") }
        c = try s.config()
        XCTAssertEqual(c.finalTunnel, "Work")
        XCTAssertEqual(try s.listsUsing(tunnel: t.id), ["Default Route"])
        XCTAssertThrowsError(try s.removeTunnel(t.id)) { XCTAssertTrue("\($0)".contains("Default Route")) }
        try s.update { try $0.settingFinal(.tunnel, tunnel: nil) }
        try s.removeTunnel(t.id)
    }

    func testAnImportKeepsItsEntriesUntilItsAddressChanges() throws {
        let s = try newStore()
        try s.update { try $0.importing("feed", .block, url: "https://example.com/a.txt") }
        XCTAssertTrue(try s.saveDownload(name: "feed", url: "https://example.com/a.txt", lines: ["ads.example.net", "full:x.example.net"],
                                         etag: "e1", lastModified: "", sha256: "s1", skipped: 2))
        XCTAssertEqual(try s.importLines("feed"), ["ads.example.net", "full:x.example.net"])
        try s.update { try $0.settingAction("feed", .direct, tunnel: nil) }
        XCTAssertEqual(try s.imports()[0].entries, 2, "an unrelated edit keeps the download")
        // The address changed while a download ran: it is discarded.
        try s.update { c in
            var c = c
            c.lists[c.lists.firstIndex { $0.name == "feed" }!].importSource = ImportSource(url: "https://example.com/b.txt", refreshHours: nil)
            return c
        }
        XCTAssertEqual(try s.imports()[0].entries, 0, "entries from another source would mislead")
        XCTAssertFalse(try s.saveDownload(name: "feed", url: "https://example.com/a.txt", lines: ["old.example.net"], etag: "", lastModified: "", sha256: "", skipped: 0))
        XCTAssertTrue(try s.imports()[0].isDue(), "never downloaded")
    }

    func testEntryKindsFromCanonicalLines() {
        XCTAssertEqual(Entries.kind("full:a.example.com"), "domain")
        XCTAssertEqual(Entries.kind("AS13335"), "asn")
        XCTAssertEqual(Entries.kind("8.8.8.0/24"), "cidr")
        XCTAssertEqual(Entries.kind("2400:cb00::/32"), "cidr")
        XCTAssertEqual(Entries.kind("example.com"), "domain_suffix")
        XCTAssertEqual(Entries.kind("ASUS.com"), "domain_suffix", "a name that starts with AS is not an AS number")
        for line in ["full:a.example.com", "AS13335", "8.8.8.0/24", "example.com"] {
            XCTAssertEqual(Entries.text(kind: Entries.kind(line), value: Entries.value(line)), line)
        }
    }

    // MARK: Tunnels and subscriptions

    func testNamesAreMadeUniqueAndFitTheSchema() throws {
        let s = try newStore()
        let added = try s.addTunnels([tunnel("Node"), tunnel("node"), tunnel("  Node\u{200E} "), tunnel(String(repeating: "é", count: 80))]).tunnels
        XCTAssertEqual(added.map(\.name).prefix(3), ["Node", "node 2", "Node 3"])
        XCTAssertLessThanOrEqual(added[3].name.utf8.count, 64)
        XCTAssertEqual(Store.cleanName("\u{0}\u{7}"), "Server")
    }

    func testRemovingASubscriptionRemovesItsTunnelsUnlessAListUsesOne() throws {
        let s = try newStore()
        let (sub, ts) = try s.addTunnels([tunnel("A"), tunnel("B")], subscription: "Provider")
        try s.update { try $0.settingAction("ir-cidr", .tunnel, tunnel: "B") }
        XCTAssertThrowsError(try s.removeSubscription(sub!.id))
        XCTAssertEqual(try s.tunnels().count, 2, "nothing changed")
        try s.update { try $0.settingAction("ir-cidr", .direct, tunnel: nil) }
        try s.removeSubscription(sub!.id)
        XCTAssertEqual(try s.tunnels().count, 0)
        XCTAssertEqual(try s.subscriptions().count, 0)
        _ = ts
    }

    func testTheSelectedTunnelCannotBeRemovedWhileTheVPNIsOn() throws {
        let s = try newStore()
        let t = try s.addTunnels([tunnel("A")]).tunnels[0]
        try s.setSelected(t.id)
        XCTAssertFalse(try s.isSelectedWhileOn([t.id])) // the VPN is off
        try s.setVPN(on: true)
        XCTAssertTrue(try s.isSelectedWhileOn([t.id]))
        XCTAssertThrowsError(try s.removeTunnel(t.id), "the removal itself refuses, not only a check before it")
        XCTAssertEqual(try s.tunnels().count, 1)
        let (sub, members) = try s.addTunnels([tunnel("B")], subscription: "P")
        try s.setSelected(members[0].id)
        XCTAssertThrowsError(try s.removeSubscription(sub!.id))
        var sy = Store.Sync()
        sy.remove = [members[0].id]
        XCTAssertThrowsError(try s.sync(subscription: sub!.id, sy) { _ in }, "a sync never drops the connected server")
        XCTAssertEqual(try s.tunnels().count, 2)
    }

    func testSyncKeepsIdentitiesAndRefusesToDropATunnelAListUses() throws {
        let s = try newStore()
        let (sub, ts) = try s.addTunnels([tunnel("A"), tunnel("B")], subscription: "P")
        try s.update { try $0.settingAction("ir-cidr", .tunnel, tunnel: "B") }
        var sy = Store.Sync()
        sy.remove = [ts[1].id]
        XCTAssertThrowsError(try s.sync(subscription: sub!.id, sy) { _ in })
        XCTAssertEqual(try s.tunnels().count, 2, "a refused sync changes nothing")
        var up = ts[0]
        up.sha = String(repeating: "c", count: 64)
        sy = Store.Sync(add: [tunnel("C")], update: [up], remove: [])
        let added = try s.sync(subscription: sub!.id, sy) { added in XCTAssertEqual(added.count, 1) }
        XCTAssertEqual(added[0].name, "C")
        XCTAssertEqual(try s.tunnels().first { $0.id == ts[0].id }?.sha, up.sha)
        // A files error rolls the whole sync back.
        struct Boom: Error {}
        XCTAssertThrowsError(try s.sync(subscription: sub!.id, Store.Sync(add: [tunnel("D")])) { _ in throw Boom() })
        XCTAssertEqual(try s.tunnels().count, 3)
    }

    @MainActor
    func testUpdatesMatchRenamedAndSuffixedTunnels() {
        let existing = [tunnel("Alpha"), tunnel("Beta 2", sha: String(repeating: "b", count: 64)), tunnel("Renamed", sha: String(repeating: "c", count: 64))]
        let rows = [tunnel("alpha"), tunnel("Beta", sha: String(repeating: "x", count: 64)), tunnel("Gamma", sha: String(repeating: "c", count: 64)), tunnel("New", sha: String(repeating: "n", count: 64))]
        let (match, used) = AppModel.match(rows, to: existing)
        XCTAssertEqual(match, [0, 1, 2, nil], "by name, by the suffix an import adds, by identical options")
        XCTAssertEqual(used, [true, true, true])
    }

    @MainActor func testChangingAServerToOpenConnectStoresItAsNeedingASignIn() throws {
        let s = try newStore()
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), c = String(repeating: "c", count: 64)
        let t = try s.addTunnels([tunnel("A", sha: a)]).tunnels[0]
        XCTAssertFalse(try XCTUnwrap(try s.tunnels().first).needsAuth)
        try s.updateTunnel(t.id, name: "A", kind: "openconnect", source: (b, ["vpn.example.com:443"], ""))
        var e = try XCTUnwrap(try s.tunnels().first)
        XCTAssertEqual(e.kind, "openconnect")
        XCTAssertTrue(e.needsAuth, "it asks for a sign-in when it connects")
        XCTAssertTrue(e.hasSession)
        try s.updateTunnel(t.id, name: "A", kind: "vless", source: (c, ["a.example.com:443"], ""))
        e = try XCTUnwrap(try s.tunnels().first)
        XCTAssertFalse(e.needsAuth)
        XCTAssertFalse(e.hasSession)
    }

    @MainActor func testAnEditedSubscriptionServerKeepsItsOriginAndTheEditSurvivesAnUpdate() throws {
        let s = try newStore()
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let t = try s.addTunnels([tunnel("A", sha: a)], subscription: "Provider").tunnels[0]
        var staged = false
        try s.updateTunnel(t.id, name: "Mine", source: (b, ["new.example.com:443"], "")) { staged = true }
        var e = try XCTUnwrap(try s.tunnels().first)
        XCTAssertTrue(staged)
        XCTAssertEqual([e.name, e.sha, e.origin, e.remotes.first], ["Mine", b, a, "new.example.com:443"])
        try s.updateTunnel(t.id, name: "Mine", source: (String(repeating: "c", count: 64), ["x:1"], ""))
        e = try XCTUnwrap(try s.tunnels().first)
        XCTAssertEqual(e.origin, a, "a second edit keeps the provider's hash it came from")
        try s.updateTunnel(t.id, name: "Mine", source: (a, ["example.com:443"], ""))
        XCTAssertEqual(try XCTUnwrap(try s.tunnels().first).origin, "", "back to the provider's version: nothing to remember")
        // A server with no subscription has no origin to keep.
        let own = try s.addTunnels([tunnel("Own", sha: a)]).tunnels[0]
        try s.updateTunnel(own.id, name: "Own", source: (b, ["o:1"], ""))
        XCTAssertEqual(try s.tunnels().first { $0.id == own.id }?.origin, "")
        // The matching for an update uses the provider's hash, so a renamed and edited server is still the same server.
        let edited = [StoreTunnel(id: 1, name: "Mine", kind: "vless", sha: b, remotes: [], origin: a)]
        XCTAssertEqual(AppModel.match([tunnel("Provider's name", sha: a)], to: edited).match, [0])
    }

    func testACaseOnlyChangeOfAnAddressKeepsTheCountry() throws {
        let s = try newStore()
        var t = tunnel("A")
        t.remotes = ["Host.Example.COM:443"]
        let (sub, ts) = try s.addTunnels([t], subscription: "Provider")
        try s.setCountries([ts[0].id: "XC"], at: 5)
        // A provider that randomizes the case of its names on every download: the same host, so the same country.
        var u = ts[0]
        u.sha = String(repeating: "d", count: 64)
        u.remotes = ["hOST.eXAMPLE.com:443"]
        _ = try s.sync(subscription: sub!.id, Store.Sync(update: [u])) { _ in }
        XCTAssertEqual(try s.tunnels().first?.country, "XC")
        try s.updateTunnel(ts[0].id, name: "A", source: (String(repeating: "e", count: 64), ["HOST.example.com:443"], ""))
        XCTAssertEqual(try s.tunnels().first?.country, "XC", "an edit that only changes case keeps it too")
        u.sha = String(repeating: "f", count: 64)
        u.remotes = ["other.example.com:443"]
        _ = try s.sync(subscription: sub!.id, Store.Sync(update: [u])) { _ in }
        XCTAssertEqual(try s.tunnels().first?.country, "", "another host clears it until the service answers")
    }

    func testRenamingToATakenNameIsRefusedAndStoresNothing() throws {
        let s = try newStore()
        let ts = try s.addTunnels([tunnel("A"), tunnel("B")]).tunnels
        XCTAssertThrowsError(try s.updateTunnel(ts[1].id, name: "a", source: (String(repeating: "d", count: 64), ["z:1"], "")))
        XCTAssertEqual(try s.tunnels().map(\.sha), [String(repeating: "a", count: 64), String(repeating: "a", count: 64)], "the options change rolled back with the name")
    }

    // MARK: Files and secrets

    func testATunnelFileThatChangedOnDiskIsRefused() throws {
        let files = AppFiles(root: dir)
        let data = Data(#"{"type":"vless"}"#.utf8)
        var t = tunnel("A")
        t.id = 7
        t.sha = AppFiles.sha256(data)
        try files.writeTunnelSource(t, data)
        XCTAssertEqual(try files.tunnelSource(t), data)
        let attrs = try FileManager.default.attributesOfItem(atPath: files.tunnelFile(t).path)
        XCTAssertEqual((attrs[.posixPermissions] as? Int) ?? 0, 0o600)
        try Data("{}".utf8).write(to: files.tunnelFile(t))
        XCTAssertThrowsError(try files.tunnelSource(t))
        files.removeTunnelFiles(7)
        XCTAssertThrowsError(try files.tunnelSource(t))
    }

    func testSubscriptionHeadersAndChecksums() {
        let u = Fetch.parseUserinfo("upload=1; download=2; total=-5; expire=9")
        XCTAssertEqual(u, SubscriptionUsage(upload: 1, download: 2, total: nil, expire: 9), "a negative number is ignored")
        XCTAssertNil(Fetch.parseUserinfo("garbage"))
        XCTAssertEqual(Fetch.parseSums("abc  ir-cidr.list\ndef *ads.list\nbad line here\n"), ["ir-cidr.list": "abc", "ads.list": "def"])
        XCTAssertThrowsError(try Fetch.checkSubscriptionURL("http://example.com/sub?token=x"))
        XCTAssertThrowsError(try Fetch.checkSubscriptionURL("https://u:p@example.com/sub"))
        XCTAssertNoThrow(try Fetch.checkSubscriptionURL("https://example.com/sub?token=x"))
    }

    /// Errors name the host and never the address: it carries the user's token.
    func testErrorsDoNotLeakTheSubscriptionAddress() async {
        do {
            _ = try await Fetch.subscription(URL(string: "https://127.0.0.1:1/secret/path?token=SECRETTOKEN")!)
            XCTFail("expected a failure")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("SECRETTOKEN"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("/secret"), error.localizedDescription)
        }
    }

    // MARK: The move from the service

    func testACopyThatCannotBeReadIsNotReplacedByADefaultDatabase() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let newer = dir.appendingPathComponent("newer.db").path
        try DatabaseQueue(path: newer).write { try $0.execute(sql: "CREATE TABLE settings (id); PRAGMA user_version = \(Schema.migrations.count + 1)") }
        let files = AppFiles(root: dir.appendingPathComponent("app"))
        XCTAssertThrowsError(try LegacyMigration.copyDatabase(to: files, from: newer, lists: ""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.databasePath), "the copy is retried at the next launch")
        let junk = dir.appendingPathComponent("junk.db").path
        try Data(repeating: 7, count: 4096).write(to: URL(fileURLWithPath: junk))
        XCTAssertNoThrow(try LegacyMigration.copyDatabase(to: files, from: junk, lists: ""), "not a database: start fresh")
    }

    func testTheServicesDatabaseIsCopiedOnceAndItsFilesImportedWithTheirHash() async throws {
        // A database the service wrote.
        let old = dir.appendingPathComponent("old.db").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let seed = try Store(path: old)
        let (sub, ts) = try seed.addTunnels([tunnel("Proxy", sha: AppFiles.sha256(Data(#"{"type":"vless"}"#.utf8))),
                                             tunnel("Work", kind: "openvpn", sha: AppFiles.sha256(Data("client\n".utf8)))], subscription: "P")
        try seed.setSelected(ts[0].id)
        try seed.setVPN(on: true)
        try seed.queue.close()

        let files = AppFiles(root: dir.appendingPathComponent("app"))
        try LegacyMigration.copyDatabase(to: files, from: old, lists: dir.appendingPathComponent("nolists").path)
        let s = try Store(path: files.databasePath)
        XCTAssertEqual(try s.migratedFrom(), LegacyMigration.pending)
        XCTAssertEqual(try s.vpn(), Store.VPN(on: true, selected: ts[0].id), "the VPN stays on across the move")
        // A second copy never overwrites.
        try s.setMigratedFrom("kept")
        try LegacyMigration.copyDatabase(to: files, from: old, lists: "")
        XCTAssertEqual(try Store(path: files.databasePath).migratedFrom(), "kept")
        try s.setMigratedFrom(LegacyMigration.pending)

        let legacy = WireLegacy(tunnels: [String(ts[0].id): .init(profile: nil, options: #"{"type":"vless"}"#),
                                          String(ts[1].id): .init(profile: "client\nTAMPERED\n", options: nil)],
                                subscriptions: [String(sub!.id): .init(url: "https://example.com/sub?token=t", usage: nil)])
        try LegacyMigration.importSecrets(legacy, store: s, files: files)
        XCTAssertEqual(try s.migratedFrom(), LegacyMigration.done)
        XCTAssertNoThrow(try files.tunnelSource(try s.tunnels()[0]))
        XCTAssertThrowsError(try files.tunnelSource(try s.tunnels()[1]), "a file that doesn't match its hash is not used")
        XCTAssertEqual(files.subscriptionURL(sub!.id), "https://example.com/sub?token=t")
    }
}

final class ImportDueTests: XCTestCase {
    func testDueRules() {
        let now = Date()
        func state(checked: Date?, error: String = "", force: Bool = false, hours: Int = 24) -> ImportState {
            var s = ImportState(name: "x", url: "https://example.com", refreshHours: hours)
            s.checkedAt = checked.map(Store.stamp) ?? ""
            s.lastError = error
            s.force = force
            return s
        }
        XCTAssertTrue(state(checked: nil).isDue(now), "never tried")
        XCTAssertFalse(state(checked: now.addingTimeInterval(-3600)).isDue(now))
        XCTAssertTrue(state(checked: now.addingTimeInterval(-25 * 3600)).isDue(now))
        XCTAssertTrue(state(checked: now.addingTimeInterval(-3600), force: true).isDue(now), "asked for")
        XCTAssertFalse(state(checked: now.addingTimeInterval(-60), error: "boom").isDue(now))
        XCTAssertTrue(state(checked: now.addingTimeInterval(-16 * 60), error: "boom").isDue(now), "a failure is retried after 15 minutes")
    }
}
