import Foundation

/// Builds the snapshot of what the service should run and sends it. The service keeps nothing: it needs the snapshot
/// after every change here, and again whenever its boot ID changes (it restarted). A tunnel that failed stays failed
/// until a snapshot names it in `retry`, which only a user action adds (retrying bad credentials locks accounts).
@MainActor
final class ServiceLink {
    let store: Store
    let files: AppFiles
    /// The credentials for a tunnel by row ID: this session's, or the saved ones. Nil when there are none or the server
    /// refused them (they are asked for again, never re-sent).
    var credentials: (Int64) -> TunnelSecrets? = { _ in nil }

    /// Set while a connectivity test runs: the service loads every tunnel, OpenVPN ones included.
    var loadAll = false
    /// A server being tried with options that aren't saved (the edit dialog's Test): sent as one more server, never stored.
    var trial: WireTunnel?
    /// Set while the Mac sleeps with "Disconnect on sleep": the snapshot says the VPN is off, the saved switch isn't touched.
    var suspended = false
    /// Whether the engine counts the bytes it carries. Always on (there is no setting): the engine counts what it carries for Statistics and Home.
    var recordStats = true
    private(set) var bootID: String?
    private(set) var dirty = true
    private var retry = Set<String>()
    /// Tunnels that can't be sent, and why (a saved file that is missing or changed): shown as failed.
    private(set) var problems: [String: String] = [:]
    /// Tunnels (row IDs) whose credentials went out with the last snapshot.
    private(set) var sentCredentials = Set<Int64>()

    init(store: Store, files: AppFiles) {
        self.store = store
        self.files = files
    }

    func markDirty() { dirty = true }

    /// The user asked: a tunnel (or "*" for all) may be tried again.
    func retry(_ coreIDs: String...) {
        retry.formUnion(coreIDs)
        dirty = true
    }

    /// The service's API revision (nil: not known yet). A chain or a ShadowTLS server is sent only to a service that has them (rev 25):
    /// an older one ignores the route and would connect straight out, or refuse the key and start no server at all.
    private(set) var serviceRev: Int?
    /// Whether the service has answered yet. Until it has, nothing is pushed: its revision is unknown, and a chain or a ShadowTLS
    /// server would be left out as if the service were old (and with it the selected server, so the engine would stop).
    private(set) var heard = false

    /// Notes the service's boot ID. A change means it restarted with no state, so the snapshot goes again. A new revision (the
    /// service was updated) sends it again too.
    func saw(bootID id: String, apiRev: Int?) {
        heard = true
        if bootID != id {
            bootID = id
            dirty = true
        }
        if serviceRev != apiRev {
            serviceRev = apiRev
            dirty = true
        }
    }

    /// For tests that build a snapshot without a service.
    func assume(apiRev: Int?) { serviceRev = apiRev; heard = true }

    /// What the snapshot needs from the main actor: the retry and load-all asks and the credentials in use.
    private func inputs() throws -> (retry: Set<String>, loadAll: Bool, suspended: Bool, recordStats: Bool, credentials: [Int64: TunnelSecrets], trial: WireTunnel?) {
        var creds: [Int64: TunnelSecrets] = [:]
        for t in try store.tunnels() where t.hasSession { if let c = credentials(t.id) { creds[t.id] = c } }
        return (retry, loadAll, suspended, recordStats, creds, trial)
    }

    /// The snapshot, built here (tests, and anything that must be synchronous).
    func snapshot() throws -> Snapshot {
        let i = try inputs()
        let built = try Self.build(store: store, files: files, retry: i.retry, loadAll: i.loadAll, suspended: i.suspended, recordStats: i.recordStats, credentials: i.credentials, trial: i.trial, serviceRev: serviceRev)
        problems = built.problems
        sentCredentials = built.sent
        return built.snapshot
    }

    /// The snapshot, built off the main actor: it reads the database, every tunnel's saved file and every list (megabytes),
    /// and that must not stall the window.
    private func snapshotAsync() async throws -> Snapshot {
        let i = try inputs()
        let (store, files, rev) = (self.store, self.files, serviceRev)
        let built = try await Task.detached(priority: .userInitiated) {
            try ServiceLink.build(store: store, files: files, retry: i.retry, loadAll: i.loadAll, suspended: i.suspended, recordStats: i.recordStats, credentials: i.credentials, trial: i.trial, serviceRev: rev)
        }.value
        problems = built.problems
        sentCredentials = built.sent
        return built.snapshot
    }

    struct Built {
        var snapshot: Snapshot
        var problems: [String: String]
        var sent: Set<Int64>
    }

    /// What the service can't be sent is left out, with the reason shown on the server: a chain or a ShadowTLS server for a service that
    /// doesn't know them (older than rev 25, or not heard from yet), and then whatever goes through a server that was left out (the
    /// service refuses a snapshot that names a hop it wasn't given, and the server must never fall back to connecting directly).
    nonisolated static func limit(_ tunnels: inout [WireTunnel], _ problems: inout [String: String], serviceRev: Int?) {
        func shadowTLS(_ w: WireTunnel) -> Bool { if case .object(let o)? = w.options { return o["shadowtls"] != nil }; return false }
        if (serviceRev ?? 0) < 25 {
            for w in tunnels where w.via != nil || shadowTLS(w) {
                problems[w.id] = "This server needs a newer service. Update it from Settings > Advanced."
            }
            tunnels.removeAll { $0.via != nil || shadowTLS($0) }
        }
        var left = true
        while left {
            left = false
            let have = Set(tunnels.map(\.id))
            if let w = tunnels.first(where: { $0.via != nil && !have.contains($0.via ?? "") }) {
                problems[w.id] = "It goes through a server that can't be used, so it is left out too."
                tunnels.removeAll { $0.id == w.id }
                left = true
            }
        }
    }

    nonisolated static func build(store: Store, files: AppFiles, retry: Set<String>, loadAll: Bool, suspended: Bool = false, recordStats: Bool = false, credentials: [Int64: TunnelSecrets], trial: WireTunnel? = nil, serviceRev: Int? = nil) throws -> Built {
        let vpn = try store.vpn()
        let ks = try store.killSwitch()
        let bootstrap = try store.bootstrap()
        let cfg = try store.config()
        let stored = try store.tunnels()
        var problems: [String: String] = [:]
        var sent = Set<Int64>()
        var tunnels: [WireTunnel] = []
        for t in stored {
            let data: Data
            do { data = try files.tunnelSource(t) } catch {
                problems[t.coreID] = error.localizedDescription
                continue
            }
            var w = WireTunnel(id: t.coreID, name: t.name, protocol: t.kind, needsAuth: t.needsAuth)
            w.via = t.viaID.map { "t\($0)" }
            if t.isOpenVPN {
                var profile = String(decoding: data, as: UTF8.self)
                if !t.serverOverride.isEmpty {
                    do { profile = try OvpnProfile.overridingServer(profile, with: t.serverOverride) } catch {
                        problems[t.coreID] = "The server override isn't valid: \(error.localizedDescription)"
                        continue
                    }
                }
                w.profile = profile
                if let c = credentials[t.id] {
                    if t.needsAuth, !(c.username.isEmpty && c.password.isEmpty) {
                        w.username = c.username.nilIfEmpty
                        w.password = c.password.nilIfEmpty
                        sent.insert(t.id)
                    }
                    if t.keyEncrypted, !c.keyPassword.isEmpty {
                        w.keyPassword = c.keyPassword
                        sent.insert(t.id)
                    }
                }
            } else {
                guard let o = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                    problems[t.coreID] = "The saved options of this server are not valid. Import it again."
                    continue
                }
                w.options = o
                // OpenConnect: the options hold no sign-in; the service adds it in memory for the one login.
                if t.isOpenConnect, t.needsAuth, let c = credentials[t.id], !(c.username.isEmpty && c.password.isEmpty) {
                    w.username = c.username.nilIfEmpty
                    w.password = c.password.nilIfEmpty
                    sent.insert(t.id)
                }
            }
            tunnels.append(w)
        }
        if let trial { tunnels.append(trial) }
        limit(&tunnels, &problems, serviceRev: serviceRev)
        let selected = stored.first { $0.id == vpn.selected }.map(\.coreID).flatMap { id in tunnels.contains { $0.id == id } ? id : nil }
        var lists: [WireList] = []
        for l in cfg.lists where l.action != .none { // a list with no action isn't sent: the service never sees it
            var w = WireList(name: l.name, action: l.action, tunnel: l.action == .tunnel ? l.tunnel : nil)
            if l.ruleSet {
                // A rule-set kept as it was imported: its bytes go to the engine unchanged.
                guard let bytes = try store.ruleSetData(l.name) else { continue }
                (w.format, w.data) = ("ruleset", bytes)
            } else if l.custom {
                guard !l.rules.isEmpty else { continue } // a rule with no values yet applies nothing
                (w.format, w.rules) = ("rules", l.rules)
            } else if l.importSource != nil {
                w.entries = try store.importLines(l.name)
            } else if let text = files.releaseText(l.name) {
                w.format = "release"
                w.text = text
            } // a release list not downloaded yet is sent empty: the lists that are downloaded still apply
            lists.append(w)
        }
        // Nothing is sent for the default (the selected tunnel): an older snapshot shape stays valid.
        let final = cfg.finalAction == .tunnel && cfg.finalTunnel == nil ? nil : WireFinal(action: cfg.finalAction, tunnel: cfg.finalTunnel)
        let snap = Snapshot(vpn: vpn.on && !suspended, listsOn: cfg.routingOn, selected: selected, final: final, blockQuic: cfg.blockQUIC ? true : nil, blockStun: cfg.blockSTUN ? true : nil, blockIPv6: cfg.blockIPv6 ? true : nil, tlsFingerprint: cfg.tlsFingerprint.nilIfEmpty,
                        dns: cfg.dnsType.isEmpty && cfg.dnsServer.isEmpty ? nil : WireDNS(type: cfg.dnsType.nilIfEmpty, server: cfg.dnsServer.nilIfEmpty),
                        tun: cfg.tunStack.isEmpty && cfg.tunMTU == 0 ? nil : WireTun(stack: cfg.tunStack.nilIfEmpty, mtu: cfg.tunMTU == 0 ? nil : cfg.tunMTU), stats: recordStats ? true : nil, retry: retry.isEmpty ? nil : retry.sorted(),
                        loadAll: loadAll ? true : nil, bootstrap: bootstrap.nilIfEmpty, killSwitch: ks.on ? true : nil, killSwitchLAN: ks.on && ks.lan ? true : nil,
                        tunnels: tunnels, lists: lists)
        return Built(snapshot: snap, problems: problems, sent: sent)
    }

    /// Sends the snapshot if something changed or the service restarted.
    func pushIfNeeded() async throws {
        guard dirty else { return }
        try await push()
    }

    private var pushing = false

    /// One push at a time, so an older snapshot never lands after a newer one: a change made while one is in flight
    /// is sent when it finishes.
    func push() async throws {
        guard !pushing, heard else { return } // stays dirty until the service has answered once
        pushing = true
        defer { pushing = false }
        repeat {
            let sentRetry = retry
            let s = try await snapshotAsync()
            dirty = false
            do {
                try await ServiceClient.apply(s)
            } catch {
                dirty = true // sent again at the next poll
                throw error
            }
            retry.subtract(sentRetry)
        } while dirty
    }
}
