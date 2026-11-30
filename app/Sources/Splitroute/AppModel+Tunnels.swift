import Foundation
import Design

// Tunnels, subscriptions, the VPN switch. The database holds the metadata, 0600 files hold what a tunnel runs and a
// subscription's address and saved credentials (`SavedCredentials`); the service gets all of it in the next snapshot.

extension TunnelSecrets {
    var isEmpty: Bool { username.isEmpty && password.isEmpty && keyPassword.isEmpty }
}

extension AppModel {
    var tunnels: [Tunnel] { tunnelList?.tunnels ?? [] }

    func stored(_ name: String) throws -> StoreTunnel {
        guard let t = try store?.tunnels().first(where: { $0.name == name }) else { throw StoreError("No server named \"\(name)\".") }
        return t
    }

    func stored(id: Int64) throws -> StoreTunnel {
        guard let t = try store?.tunnels().first(where: { $0.id == id }) else { throw StoreError("This server was removed.") }
        return t
    }

    func subscriptionOptions(_ name: String) -> SubscriptionOptions { (try? subscription(name))?.options ?? SubscriptionOptions() }

    private func subscription(_ name: String) throws -> StoreSubscription {
        guard let s = try store?.subscriptions().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw StoreError("No subscription named \"\(name)\".")
        }
        return s
    }

    // MARK: Credentials

    /// A tunnel waiting for credentials that this run has or that are saved: they go out with the next snapshot, or, for a
    /// running tunnel that asks again (a challenge), straight to it. At most once a minute per tunnel, so a server that
    /// keeps asking isn't hammered.
    func supplyTunnelCredentials() async {
        guard let link else { return }
        // A sign-in the server refused is never sent again: it is marked here as soon as the failure is seen, so the next snapshot
        // leaves it out, whichever screen the person is on.
        for t in tunnels where t.hasSession && t.state == .failed && Self.credentialsRefused(t.error) { credentialsRefused.insert(t.rowID) }
        for t in tunnels where t.state == .needsAuth {
            if credentialsRefused.contains(t.rowID) { continue } // the server refused them: ask, don't re-send
            // OpenConnect asks for more than a user name and a password only when it wants something this can't give (a one-time
            // code): answering again would send the same ones for nothing.
            if t.protocolName == "openconnect" { continue }
            if let last = tunnelSupplied[t.rowID], Date().timeIntervalSince(last) < 60 { continue }
            tunnelSupplied[t.rowID] = Date()
            guard let s = sessionSecrets[t.rowID] ?? SavedCredentials.load(t.rowID), !(s.username.isEmpty && s.password.isEmpty) else { continue }
            if link.sentCredentials.contains(t.rowID) {
                try? await ServiceClient.answer(t.coreID, username: s.username, password: s.password)
            } else {
                link.markDirty()
            }
        }
    }

    /// Connecting needs a prompt when the profile wants credentials and none are saved.
    func needsCredentialPrompt(_ t: Tunnel) -> Bool {
        (t.needsAuth || t.keyEncrypted) && sessionSecrets[t.rowID] == nil && SavedCredentials.load(t.rowID) == nil
    }

    func connectTunnel(_ t: Tunnel, secrets: TunnelSecrets? = nil, remember: Bool = false) async {
        if let secrets { keep(secrets, for: t, remember: remember) }
        errors["tunnel:\(t.name)"] = nil
        link?.retry(t.coreID)
        await changed()
        await followTunnel(t.name)
    }

    /// The options of a proxy server as the edit dialog shows them; throws when the saved file can't be read (the hash
    /// check refuses a file that changed on disk).
    func serverOptions(_ t: Tunnel) throws -> ServerForm.Options {
        let data = try files.tunnelSource(try stored(id: t.rowID))
        guard let o = try JSONSerialization.jsonObject(with: data) as? ServerForm.Options else { throw StoreError("The saved options of this server aren't valid.") }
        return o
    }

    /// Saves an edit of any server: its name, and for OpenVPN the server it connects to in place of its profile's and its
    /// credentials, for a proxy server its options when `options` is given (nil: unchanged). The service checks new options
    /// the way it checks an import, so a server it would refuse is refused here, not when the connection starts. A changed
    /// OpenVPN server reconnects a running one; `connect` also connects it. Returns what is wrong, or nil.
    func saveServer(_ t: Tunnel, name: String, kind: String, options: ServerForm.Options?, secrets: TunnelSecrets?, remember: Bool,
                    serverOverride: String, via: Int64?? = nil, connect: Bool) async -> String? {
        if options != nil, serviceOutdated { return Self.outdatedService }
        var located = false
        do {
            guard let store else { throw StoreError("The settings database isn't open.") }
            let st = try stored(id: t.rowID)
            let spec = serverOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if st.isOpenVPN, try OvpnProfile.parseServer(spec)?.port != nil {
                throw StoreError("Enter the server's name or address only: the port stays the profile's.")
            }
            var source: (sha: String, remotes: [String], warning: String)?
            var data: Data?
            if !st.isOpenVPN, let options {
                if let why = ServerForm.problem(kind, options) { throw StoreError(why) }
                let parsed = try await ServiceClient.parseLinks(try ServerForm.wrapped(ServerForm.normalized(options)))
                let (rows, datas) = try nodes(parsed)
                guard rows.count == 1, rows[0].kind == kind else {
                    throw StoreError(parsed.skipped?.first?.reason ?? "The engine can't run these options.")
                }
                source = (rows[0].sha, rows[0].remotes, rows[0].warning)
                data = datas[0]
            }
            // The new options go beside the old file and are renamed in after the commit (the hash check refuses a file that
            // doesn't match its stored hash), like a subscription update.
            let staged = files.tunnelFile(st).appendingPathExtension("new")
            defer { try? FileManager.default.removeItem(at: staged) }
            try store.updateTunnel(st.id, name: name, kind: source == nil ? nil : kind, serverOverride: st.isOpenVPN ? spec : nil, via: via, source: source) {
                if let data { try files.writePrivate(data, to: staged) }
            }
            if data != nil { _ = try FileManager.default.replaceItemAt(files.tunnelFile(st), withItemAt: staged) }
            located = (source != nil && source?.remotes != st.remotes) || (st.isOpenVPN && st.serverOverride != spec)
        } catch { return error.localizedDescription }
        if !t.hasSession {
            link?.retry(t.coreID) // a server that failed on its old options is tried again with the new ones
            await changed()
        } else if connect {
            await connectTunnel(t, secrets: secrets, remember: remember)
        } else if let secrets, t.isActive {
            await answerCredentials(t, secrets: secrets, remember: remember)
        } else {
            if let secrets { keep(secrets, for: t, remember: remember) }
            await changed()
        }
        if located { Task { await self.locateServers([t.rowID]) } } // the snapshot that holds the new address has gone out
        return nil
    }

    /// Credentials for a tunnel that is running and asks for them (a challenge), or that waits for them.
    func answerCredentials(_ t: Tunnel, secrets: TunnelSecrets, remember: Bool) async {
        keep(secrets, for: t, remember: remember)
        if t.state == .needsAuth, t.protocolName != "openconnect", link?.sentCredentials.contains(t.rowID) == true {
            try? await ServiceClient.answer(t.coreID, username: secrets.username, password: secrets.password)
        } else {
            await changed()
        }
    }

    /// Keeps what the person typed: saved, or for this run only. New credentials may be sent even if the server refused the
    /// old ones.
    private func keep(_ secrets: TunnelSecrets, for t: Tunnel, remember: Bool) {
        if remember { SavedCredentials.save(t.rowID, secrets) } else { sessionSecrets[t.rowID] = secrets }
        credentialsRefused.remove(t.rowID)
    }

    /// Drops what this run kept for a removed tunnel.
    private func forgetSession(_ id: Int64) {
        sessionSecrets[id] = nil
        tunnelSupplied[id] = nil
        credentialsRefused.remove(id)
    }

    /// Re-reads the tunnel every second until it settles, so the switch reflects the progress.
    private func followTunnel(_ name: String) async {
        for _ in 0..<20 {
            await refreshStatus()
            reloadLocal()
            if let t = tunnels.first(where: { $0.name == name }), [.connected, .ready, .failed, .needsAuth, .disconnected].contains(t.state) { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    // MARK: The VPN switch and the selected tunnel

    /// Whether the user has the VPN on.
    var vpnOn: Bool { tunnelList?.vpn ?? false }

    /// The tunnel that carries all traffic no list names.
    var selectedTunnel: Tunnel? {
        guard let n = tunnelList?.selected else { return nil }
        return tunnels.first { $0.name == n }
    }

    /// Turns the VPN on or off. Turning it on with no tunnel selected selects the first; with no tunnels it is refused.
    /// `automatic` is the app turning it on by itself (Always on): it never lets a failed server try again.
    func setVPN(_ on: Bool, automatic: Bool = false) async {
        errors["vpn"] = nil
        pending.insert("vpn")
        defer { pending.remove("vpn") }
        do {
            guard let store else { throw StoreError("The settings database isn't open.") }
            if on {
                let ts = try store.tunnels()
                guard !ts.isEmpty else { throw StoreError("Add a server first.") }
                if try store.vpn().selected == nil { try store.setSelected(ts[0].id) }
                if !automatic { link?.retry("*") } // the user asked: tunnels that failed may be tried again
            }
            try store.setVPN(on: on)
            if !on { testResults = [:]; pingRank = [:] } // the tunnels stop running: the numbers no longer mean anything
        } catch { errors["vpn"] = error.localizedDescription }
        await changed()
    }

    /// How proxy tunnels' server names are found: "" (the service's default, Google DoH), a DoH server's address, or
    /// "system". 8.8.8.8 is the default, so it is shown as "".
    var bootstrap: String { tunnelList?.bootstrap ?? "" } // "" is automatic

    func setBootstrap(_ value: String) async {
        errors["bootstrap"] = nil
        do {
            guard let store else { throw StoreError("The settings database isn't open.") }
            try store.setBootstrap(value)
            link?.retry("*") // the tunnels that failed to find their server may be tried again
        } catch { errors["bootstrap"] = error.localizedDescription }
        await changed()
    }

    var killSwitchOn: Bool { tunnelList?.killSwitch ?? false }
    var killSwitchLAN: Bool { tunnelList?.killSwitchLAN ?? true }
    /// The firewall rules are loaded: traffic that isn't the VPN's is blocked, so a dropped tunnel means no network.
    var killSwitchArmed: Bool { tunnelList?.killSwitchArmed ?? false }

    func setKillSwitch(on: Bool? = nil, lan: Bool? = nil) async {
        errors["killswitch"] = nil
        pending.insert("killswitch")
        defer { pending.remove("killswitch") }
        do {
            guard let store else { throw StoreError("The settings database isn't open.") }
            try store.setKillSwitch(on: on, lan: lan)
        } catch { errors["killswitch"] = error.localizedDescription }
        await changed()
    }

    /// Chooses the tunnel for all traffic no list names. While the VPN is on, the engine switches to it without
    /// restarting. Returns true when the credentials sheet should open: the tunnel needs credentials that aren't saved,
    /// or the server refused the saved ones (those are never sent again without asking).
    func selectTunnel(_ t: Tunnel) async -> Bool {
        errors["tunnel:\(t.name)"] = nil
        let refused = t.state == .failed && Self.credentialsRefused(t.error)
        if refused { credentialsRefused.insert(t.rowID) }
        do {
            let st = try stored(t.name)
            try store?.setSelected(st.id)
            link?.retry(st.coreID)
        } catch {
            errors["tunnel:\(t.name)"] = error.localizedDescription
            return false
        }
        await changed()
        guard vpnOn else { return false }
        return refused || (tunnels.first { $0.name == t.name }.map { $0.state == .needsAuth && needsCredentialPrompt($0) } ?? false)
    }

    static func credentialsRefused(_ error: String?) -> Bool {
        guard let e = error else { return false }
        return e.contains("username or password") || e.contains("key password") || e.lowercased().contains("authentication failed")
    }

    // MARK: Connectivity test

    /// Sends one request through every tunnel and shows how long each took, or "Timeout". With the VPN off it turns it
    /// on first and leaves it on. OpenVPN tunnels that aren't in use are loaded for the test (their sessions come up,
    /// which takes a few seconds) and put away again after. A tunnel that failed earlier stays failed, with its message:
    /// a test never retries credentials. One that needs a sign-in says so.
    /// What the service answers a request through the engine while the engine is off (Go: the connection is off).
    static let vpnOffMessage = "The VPN is off"

    /// How servers are tested (Settings > Advanced): the method, the timeout in seconds and the address.
    struct TestOptions: Sendable {
        var method: TestMethod
        var timeout: Int
        var url: String
        /// A preset address goes to an OpenVPN tunnel as none: the service then uses an IP address, because a name would be
        /// looked up through the selected tunnel.
        func address(openVPN: Bool) -> String? { openVPN && Prefs.testURLPresets.contains { $0.url == url } ? nil : url }
    }

    nonisolated static var testOptions: TestOptions {
        TestOptions(method: TestMethod(rawValue: UserDefaults.standard.string(forKey: Prefs.testMethod) ?? "") ?? .connect,
                    timeout: min(max(Prefs.int(Prefs.testTimeout, 5), Prefs.timeoutRange.lowerBound), Prefs.timeoutRange.upperBound),
                    url: Prefs.validTestURL(UserDefaults.standard.string(forKey: Prefs.testURL) ?? "") ?? Prefs.defaultTestURL)
    }

    /// What an older service can't do (the protocols added since it was built): said plainly, not as its "isn't supported".
    static let outdatedService = "The service is older than this app and doesn't know all its protocols. Restart it (Settings → General → Restart service), or reinstall the app's service."

    /// Whether a Test button for these servers can be pressed: not while every one of them is under test already (by it or
    /// by another button).
    func canTest(_ ts: [Tunnel]) -> Bool { ts.contains { !testingNames.contains($0.name) } }

    /// Measures every server, one server (`one`), or the servers of one subscription (`group`). Each button runs by itself,
    /// beside the others, up to `testSlots` requests at once.
    func testConnectivity(only one: Tunnel? = nil, group: String? = nil) async {
        errors["test"] = nil
        if serviceOutdated {
            errors["test"] = "The service is older than this app and can't run this test. Restart it (Settings → General → Restart service), or reinstall the app's service."
            return
        }
        guard let store, let every = try? store.tunnels(), !every.isEmpty, let link else { return }
        var all = one.map { o in every.filter { $0.name == o.name } } ?? every
        if group == Self.localGroup { all = every.filter { $0.subscriptionID == nil } }
        else if let group, let sub = try? store.subscriptions().first(where: { $0.name == group }) { all = every.filter { $0.subscriptionID == sub.id } }
        // A server another button is already testing is left to it: two tests of one server would race for its result.
        all = all.filter { !testingNames.contains($0.name) }
        guard !all.isEmpty else { return }
        let names = Set(all.map(\.name))
        testingNames.formUnion(names)
        if let one { testingOne.insert(one.name) } else if let group { testingGroups.insert(group) } else { testingAll = true }
        defer {
            testingNames.subtract(names)
            if let one { testingOne.remove(one.name) } else if let group { testingGroups.remove(group) } else { testingAll = false }
        }
        // The numbers of what is tested go; the others keep theirs (a test of one server leaves the rest as they were).
        let existing = Set(every.map(\.name))
        if one == nil && group == nil { testResults = testResults.filter { existing.contains($0.key) && !names.contains($0.key) } }
        else { for t in all { testResults[t.name] = nil } }
        if one == nil { for n in names { pingRank[n] = nil } } // the order goes back while its test runs
        let (method, timeout) = (Self.testOptions.method, Self.testOptions.timeout)
        let isOpenVPN = Dictionary(uniqueKeysWithValues: all.map { ($0.coreID, $0.hasSession) })
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.coreID, $0.name) })
        // TCP and ping time the server itself, outside the tunnel: no engine, no sessions, nothing to switch on.
        let direct = method != .connect
        var loadedAll = false
        if !direct {
            if !vpnOn {
                await setVPN(true)
                if let e = errors["vpn"] { errors["test"] = e; return }
                // The engine starts after the settle time; wait until it runs.
                guard await awaitEngine() else {
                    errors["test"] = "It didn't connect, so there is nothing to test. See the server's message."
                    return
                }
            }
            // Only an OpenVPN server needs loading for a test (a session of its own; the proxies are always loaded). Loading
            // them opens a session for every OpenVPN server, so a test of a proxy server never does it: the others would
            // show "Needs sign-in" for no reason.
            let openVPN = all.filter(\.hasSession)
            if !openVPN.isEmpty {
                loadAllUsers += 1
                loadedAll = true
                link.loadAll = true
                await changed()
                // Wait for each OpenVPN session to come up, fail or ask for a sign-in.
                for _ in 0..<50 where openVPN.contains(where: { ![.connected, .failed, .needsAuth].contains(service?.tunnels[$0.coreID]?.state) }) {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await refreshStatus()
                }
            }
        }
        defer {
            if loadedAll {
                loadAllUsers -= 1
                if loadAllUsers == 0 { Task { link.loadAll = false; await changed() } } // the extra sessions go away
            }
        }
        // One call per tunnel, a few at a time (shared by every Test button: `testSlots`), so each result shows when it is in
        // instead of when the slowest one is. A preset address goes to OpenVPN tunnels as "none": the service then uses
        // an IP address, because a name would be looked up through the selected tunnel.
        var ids = all.map(\.coreID).makeIterator()
        let measure: @Sendable (String) async -> (String, WireTest?, Error?) = { id in
            await Self.testSlots.acquire()
            defer { Task { await Self.testSlots.release() } }
            if Task.isCancelled { return (id, nil, CancellationError()) }
            let address = Self.testOptions.address(openVPN: isOpenVPN[id] == true)
            do { return (id, try await ServiceClient.test([id], method: method.rawValue, url: address, timeout: timeout)[id], nil) } catch { return (id, nil, error) }
        }
        await withTaskGroup(of: (String, WireTest?, Error?).self) { group in
            for _ in 0..<8 { if let id = ids.next() { group.addTask { await measure(id) } } }
            for await (id, r, err) in group {
                // The connection was turned off in the middle of the test: stop, and don't record the answers it caused.
                if !direct && !vpnOn || r?.error == Self.vpnOffMessage { group.cancelAll(); break }
                if let err {
                    if !(err is CancellationError) { errors["test"] = err.localizedDescription }
                    group.cancelAll()
                    break
                }
                if let r, let name = byID[id] {
                    switch direct ? nil : service?.tunnels[id]?.state {
                    case .failed?: testResults[name] = .failed("Failed", detail: service?.tunnels[id]?.error?.nilIfEmpty)
                    case .needsAuth?: testResults[name] = .failed("Needs sign-in", detail: nil)
                    default: testResults[name] = r.error.map { .failed($0, detail: r.detail?.nilIfEmpty) } ?? .ms(r.ms ?? 0)
                    }
                }
                if let next = ids.next() { group.addTask { await measure(next) } }
            }
        }
        if one == nil {
            // What was tested is sorted by its numbers: the fastest first, the ones that didn't answer last, ties in the stored order.
            func ms(_ t: StoreTunnel) -> Int { if case .ms(let v)? = testResults[t.name] { return v }; return Int.max }
            for (i, e) in all.enumerated().sorted(by: { ms($0.element) != ms($1.element) ? ms($0.element) < ms($1.element) : $0.offset < $1.offset }).enumerated() {
                pingRank[e.element.name] = i
            }
        }
        if one == nil, group == nil, errors["test"] == nil, vpnOn { Task { await self.smartApplyAfterTest() } } // Auto Select: move to the fastest
    }

    /// The servers `t` may be made to go through: the ones that would break no chain rule (not itself, no loop, at most three hops,
    /// only VLESS, VMess, Trojan and Shadowsocks). Empty for a protocol that can't go through another server.
    func viaChoices(for t: Tunnel) -> [ViaChoice] {
        guard ChainRules.protocols.contains(t.protocolName), let all = try? store?.tunnels() else { return [] }
        let nodes = all.map { ChainRules.Node(id: $0.id, name: $0.name, kind: $0.kind, via: $0.viaID) }
        return all.filter { $0.id != t.rowID && ChainRules.canGo(t.rowID, through: $0.id, in: nodes) }.map { ViaChoice(id: $0.id, name: $0.name) }
    }

    /// Tests a proxy server with the options in the edit dialog, saved or not. They go to the service as one more server for
    /// the length of the test (its own ID, nothing stored) and are dropped after, so the real server is never touched.
    func testDraft(_ t: Tunnel, kind: String, options: ServerForm.Options, via: Int64? = nil) async -> TunnelTest {
        if serviceOutdated { return .failed("Service too old", detail: "Restart the service (Settings → General), then test again.") }
        guard let link else { return .failed("Not ready", detail: nil) }
        let data: Data, wire: WireTunnel
        do {
            let draft = ServerForm.normalized(options)
            if let why = ServerForm.problem(kind, draft) { return .failed("Not valid", detail: why) }
            let parsed = try await ServiceClient.parseLinks(try ServerForm.wrapped(draft))
            let (rows, datas) = try nodes(parsed)
            guard rows.count == 1, rows[0].kind == kind else { return .failed("Not valid", detail: parsed.skipped?.first?.reason ?? "The engine can't run these options.") }
            data = datas[0]
            wire = WireTunnel(id: "t\(t.rowID)-trial", name: "Trial \(t.rowID)", protocol: kind, options: try JSONDecoder().decode(JSONValue.self, from: data), needsAuth: false,
                              via: via.map { "t\($0)" }) // the trial goes through the chain it will have, so "connect" measures that
        } catch { return .failed("Not valid", detail: error.localizedDescription) }
        // `testing` stays off: it is the Servers page's own test state (its spinners and disabled buttons), and this test
        // is the dialog's; it writes no `testResults` either, so the rows don't change.
        let (method, timeout) = (Self.testOptions.method, Self.testOptions.timeout)
        if method == .connect, !vpnOn {
            await setVPN(true)
            guard errors["vpn"] == nil, await awaitEngine() else { return .failed("Not connected", detail: errors["vpn"] ?? "It didn't connect, so there is nothing to test.") }
        }
        link.trial = wire
        await changed()
        defer { Task { link.trial = nil; await changed() } } // the extra server goes away
        // The service wants it at once, but the engine takes it up after the settle time (a restart), and the status can't
        // say when: a loaded server that isn't the selected one reads "disconnected" like an unloaded one. So give the restart
        // a moment, and try again when the answer is a failure other than a timeout: the engine may not have it yet.
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        var last: TunnelTest = .failed("Failed", detail: nil)
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_000_000_000); await refreshStatus() }
            do {
                guard let r = try await ServiceClient.test([wire.id], method: method.rawValue, url: Self.testOptions.address(openVPN: false), timeout: timeout)[wire.id] else { continue }
                if let why = r.error { last = .failed(why, detail: r.detail?.nilIfEmpty) } else { return .ms(r.ms ?? 0) }
                if why(last) == "Timeout" { return last }
            } catch { return .failed("Failed", detail: error.localizedDescription) }
        }
        return last
    }

    private func why(_ t: TunnelTest) -> String { if case .failed(let w, _) = t { return w }; return "" }

    // MARK: Adding

    /// Returns the error, or nil when the tunnel was added.
    func importTunnel(name: String, text: String, secrets: TunnelSecrets?) async -> String? {
        var newID: Int64?
        let e = await attempt {
            guard let store = self.store else { throw StoreError("The settings database isn't open.") }
            let check = try await ServiceClient.checkProfile(text)
            if let why = check.refused?.nilIfEmpty { throw StoreError(why) }
            let clean = Store.cleanName(name)
            if try store.tunnels().contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
                throw StoreError("A server with that name already exists.")
            }
            let data = Data(text.utf8)
            var t = StoreTunnel(id: 0, name: clean, kind: "openvpn", sha: AppFiles.sha256(data), remotes: check.remotes ?? [])
            t.needsAuth = check.needsAuth
            t.keyEncrypted = check.keyEncrypted
            let added = try store.addTunnels([t]).tunnels[0]
            do { try self.files.writeTunnelSource(added, data) } catch {
                try? store.removeTunnel(added.id)
                self.files.removeTunnelFiles(added.id)
                throw error
            }
            if let secrets, !secrets.isEmpty { SavedCredentials.save(added.id, secrets) }
            newID = added.id
        }
        if e == nil, let id = newID { Task { await self.locateServers([id]) } } // attempt() has sent the snapshot that holds it
        return e
    }

    /// What a profile asks for, before it is imported.
    func checkTunnel(text: String) async -> Result<TunnelCheck, Error> {
        do { return .success(try await ServiceClient.checkProfile(text)) } catch { return .failure(error) }
    }

    /// Imports share links or a subscription. `url` is kept as a subscription (named `name`, or by its host); `text` is
    /// pasted links, a subscription body or one address. Nodes the engine can't run are skipped with a reason.
    func addTunnels(text: String?, url: String?, name: String?, options: SubscriptionOptions = SubscriptionOptions(),
                    allowAddress: Bool = true, singleName: String? = nil) async -> Result<AddResult, Error> {
        busy = true
        defer { busy = false }
        if serviceOutdated { return .failure(StoreError(Self.outdatedService)) }
        do {
            guard let store else { throw StoreError("The settings database isn't open.") }
            if let why = options.problem { throw StoreError(why) }
            var raw = url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            var body = text ?? ""
            if raw == nil, Fetch.looksLikeURL(body.trimmingCharacters(in: .whitespacesAndNewlines)) {
                guard allowAddress else { throw StoreError("That is a subscription address: add it in the Subscription tab.") }
                raw = body.trimmingCharacters(in: .whitespacesAndNewlines)
                body = ""
            }
            var u: URL?
            var usage: SubscriptionUsage?
            var providerTitle: String?
            if let raw {
                u = try Fetch.checkSubscriptionURL(raw)
                (body, usage, providerTitle) = try await Fetch.subscription(u!, userAgent: options.userAgent.nilIfEmpty)
            }
            var parsed: WireNodes
            do { parsed = try await ServiceClient.parseLinks(body) } catch let ServiceError.failed(m) where u != nil {
                throw StoreError("\(u?.host ?? "The server") did not return a subscription: \(m)")
            }
            if u != nil {
                let offered = parsed.nodes.count
                parsed.nodes = options.shaping(parsed.nodes) // the filter, the maximum and the forced settings
                if offered > 0, parsed.nodes.isEmpty { throw StoreError("The filter keeps none of the \(offered) servers \(u?.host ?? "the provider") sent.") }
            }
            var res = AddResult(added: 0, skipped: parsed.skipped, group: nil)
            var (rows, datas) = try nodes(parsed)
            guard !rows.isEmpty else { return .success(res) } // nothing to store; the sheet shows why each was skipped
            if rows.count == 1, u == nil, let one = singleName?.nilIfEmpty { rows[0].name = one } // a file with one server is named by the file
            // The name: what was typed, else the one after # in the address, else what the provider says, else its host.
            let fragment = u?.fragment?.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let groupName = name?.nilIfEmpty ?? fragment ?? providerTitle ?? u?.host ?? "Subscription"
            let (sub, added) = try store.addTunnels(rows, subscription: u.map { _ in groupName })
            do {
                for (i, t) in added.enumerated() { try files.writeTunnelSource(t, datas[i]) }
                if let sub, let u {
                    try files.writeSubscriptionURL(sub.id, u.absoluteString)
                    files.saveUsage(sub.id, usage)
                    if options != SubscriptionOptions() { try store.setSubscriptionOptions(sub.id, options) }
                    res.group = sub.name
                }
            } catch {
                for t in added { files.removeTunnelFiles(t.id) }
                if let sub { files.removeSubscriptionFiles(sub.id); try? store.removeSubscription(sub.id) } else { for t in added { try? store.removeTunnel(t.id) } }
                throw error
            }
            res.added = added.count
            await changed()
            let ids = added.map(\.id)
            Task { await self.locateServers(ids) } // after the import returns: a big subscription doesn't hold the sheet
            return .success(res)
        } catch {
            return .failure(error)
        }
    }

    /// Adds a server made by hand (the Add dialog's Manual tab): checked and stored like an import. Returns the reason it
    /// can't be added, or nil.
    func addManualServer(name: String, kind: String, options: ServerForm.Options) async -> String? {
        busy = true
        defer { busy = false }
        if serviceOutdated { return Self.outdatedService }
        var newID: Int64?
        do {
            guard let store else { throw StoreError("The settings database isn't open.") }
            let draft = ServerForm.normalized(options)
            if let why = ServerForm.problem(kind, draft) { throw StoreError(why) }
            let parsed = try await ServiceClient.parseLinks(try ServerForm.wrapped(draft))
            var (rows, datas) = try nodes(parsed)
            guard rows.count == 1, rows[0].kind == kind else { throw StoreError(parsed.skipped?.first?.reason ?? "The engine can't run these options.") }
            rows[0].name = name
            let added = try store.addTunnels(rows).tunnels[0]
            do { try files.writeTunnelSource(added, datas[0]) } catch {
                try? store.removeTunnel(added.id)
                files.removeTunnelFiles(added.id)
                throw error
            }
            newID = added.id
        } catch { return error.localizedDescription }
        await changed()
        if let id = newID { Task { await self.locateServers([id]) } }
        return nil
    }

    /// The nodes as rows and the bytes of the options file each row's hash covers.
    private func nodes(_ parsed: WireNodes) throws -> (rows: [StoreTunnel], datas: [Data]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var rows: [StoreTunnel] = [], datas: [Data] = []
        for n in parsed.nodes {
            let data = try enc.encode(n.options)
            var t = StoreTunnel(id: 0, name: n.name, kind: n.protocol, sha: AppFiles.sha256(data), remotes: [n.server])
            t.warning = n.warning ?? ""
            t.needsAuth = n.protocol == "openconnect" // asks for a sign-in when it connects; a server that needs none is edited later
            rows.append(t)
            datas.append(data)
        }
        return (rows, datas)
    }

    // MARK: Removing and renaming

    func removeTunnel(_ name: String) async -> String? {
        await attempt {
            guard let store = self.store else { return }
            let t = try self.stored(name)
            try store.removeTunnel(t.id) // refuses while a list uses it or it is selected and connected
            self.files.removeTunnelFiles(t.id)
            SavedCredentials.delete(t.id)
            self.forgetSession(t.id)
        }
    }

    func renameTunnel(_ name: String, to new: String) async -> String? {
        await attempt {
            let t = try self.stored(name)
            try self.store?.renameTunnel(t.id, to: new) // credentials and session state are keyed by the row: nothing moves
        }
    }

    // MARK: Subscriptions

    /// Removes a subscription and its tunnels; refused while a list uses one of them. Returns the reason when it refuses.
    func removeGroup(_ name: String) async -> String? {
        let e = await attempt {
            guard let store = self.store else { return }
            let sub = try self.subscription(name)
            let ts = try store.tunnels().filter { $0.subscriptionID == sub.id }
            try store.removeSubscription(sub.id) // refuses while a list uses one of its tunnels or the selected one is connected
            for t in ts { self.files.removeTunnelFiles(t.id); SavedCredentials.delete(t.id); self.forgetSession(t.id) }
            self.files.removeSubscriptionFiles(sub.id)
        }
        if e == nil { forgetCollapsed(name) }
        return e
    }

    /// The saved address (it carries the user's token).
    func groupURL(_ name: String) async -> Result<String, Error> {
        do {
            guard let u = files.subscriptionURL(try subscription(name).id) else { throw StoreError("The saved address of this subscription can't be read.") }
            return .success(u)
        } catch { return .failure(error) }
    }

    /// What an update would find with this address and these options, without changing anything: the edit dialog's test of
    /// settings that aren't saved. Throws the reason it would fail (the same messages as an update).
    func previewGroup(_ name: String, url: String?, options: SubscriptionOptions) async throws -> (kept: Int, offered: Int) {
        if let why = options.problem { throw StoreError(why) }
        let sub = try subscription(name)
        guard let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? files.subscriptionURL(sub.id) else {
            throw StoreError("The saved address of this subscription can't be read; set it again.")
        }
        let u = try Fetch.checkSubscriptionURL(raw)
        let body = try await Fetch.subscription(u, userAgent: options.userAgent.nilIfEmpty).body
        let parsed: WireNodes
        do { parsed = try await ServiceClient.parseLinks(body) } catch let ServiceError.failed(m) {
            throw StoreError("\(u.host ?? "The server") did not return a subscription: \(m)")
        }
        let offered = parsed.nodes.count
        let kept = options.shaping(parsed.nodes).count
        guard kept > 0 else {
            throw StoreError(offered > 0 ? "The filter keeps none of the \(offered) servers \(u.host ?? "the provider") sent."
                                         : "\(u.host ?? "The server") returned no server this app can run.")
        }
        return (kept, offered)
    }

    /// Renames a subscription and/or replaces its address (checked like a new one, downloaded by the next update).
    /// A new address drops the old usage report and error: they belong to the old one. Returns the reason when it refuses.
    func editGroup(_ name: String, newName: String?, url: String?, options: SubscriptionOptions? = nil) async -> String? {
        var optionsChanged = false
        let e = await attempt {
            guard let store = self.store else { return }
            let sub = try self.subscription(name)
            var newURL: URL?
            if let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { newURL = try Fetch.checkSubscriptionURL(raw) }
            let rename = newName?.trimmingCharacters(in: .whitespaces).nilIfEmpty.flatMap { $0 != sub.name ? $0 : nil }
            let old = self.files.subscriptionURL(sub.id)
            let urlChanged = newURL.map { $0.absoluteString != old } ?? false
            if let newURL, urlChanged { try self.files.writeSubscriptionURL(sub.id, newURL.absoluteString) }
            if let rename {
                do { try store.renameSubscription(sub.id, to: rename) } catch {
                    if urlChanged, let old { try? self.files.writeSubscriptionURL(sub.id, old) } // all or nothing
                    throw error
                }
            }
            if urlChanged {
                self.files.saveUsage(sub.id, nil)
                try? store.setSubscriptionError(sub.id, "")
            }
            if let options, options != sub.options {
                try store.setSubscriptionOptions(sub.id, options)
                optionsChanged = true
            }
        }
        var current = name
        if e == nil, let n = newName, !n.isEmpty, n != name { renameCollapsed(name, to: n); current = n }
        // The options apply to what the provider sends, so the subscription is downloaded again now.
        if e == nil, optionsChanged { Task { await self.updateGroup(current) } }
        return e
    }

    /// Downloads a subscription again. A tunnel the provider still lists keeps its row (so lists and the selection
    /// stay); new ones are added; dropped ones are removed unless a list uses them or they are selected while the VPN is
    /// on, which keeps them. A download that fails or has no usable node changes nothing and is recorded as the error.
    func updateGroup(_ name: String) async {
        guard !updatingGroups.contains(name) else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Prefs.subsLastAttempt)
        updatingGroups.insert(name)
        errors["group:\(name)"] = nil
        groupResults[name] = nil
        defer { updatingGroups.remove(name) }
        var synced = false
        do {
            groupResults[name] = Self.describe(try await syncSubscription(name))
            synced = true
        } catch {
            errors["group:\(name)"] = error.localizedDescription
        }
        await changed()
        // The names may resolve elsewhere now, so every server of the group is looked up again, not only the changed ones.
        if synced, let sub = try? subscription(name), let all = try? store?.tunnels() {
            let ids = all.filter { $0.subscriptionID == sub.id }.map(\.id)
            Task { await self.locateServers(ids) }
        }
    }

    private func syncSubscription(_ name: String) async throws -> UpdateResult {
        guard let store else { throw StoreError("The settings database isn't open.") }
        let sub = try subscription(name)
        guard let raw = files.subscriptionURL(sub.id) else { throw StoreError("The saved address of this subscription can't be read; set it again.") }
        let u = try Fetch.checkSubscriptionURL(raw)
        func fail(_ message: String) -> StoreError {
            if files.subscriptionURL(sub.id) == raw { try? store.setSubscriptionError(sub.id, message) }
            return StoreError(message)
        }
        let body: String, usage: SubscriptionUsage?
        let options = sub.options
        do { (body, usage, _) = try await Fetch.subscription(u, userAgent: options.userAgent.nilIfEmpty) } catch { throw fail(error.localizedDescription) }
        var parsed: WireNodes
        do { parsed = try await ServiceClient.parseLinks(body) } catch let ServiceError.failed(m) {
            throw fail("\(u.host ?? "The server") did not return a subscription: \(m)")
        }
        let offered = parsed.nodes.count
        parsed.nodes = options.shaping(parsed.nodes) // the filter, the maximum and the forced settings
        let (rows, datas) = try nodes(parsed)
        guard !rows.isEmpty else {
            throw fail(offered > 0 ? "The filter keeps none of the \(offered) servers \(u.host ?? "the provider") sent; nothing was changed."
                                   : "\(u.host ?? "The server") returned no server this app can run; nothing was changed.")
        }
        // The subscription may have been removed, or its address replaced, during the download.
        guard (try? subscription(name)) != nil else { throw StoreError("No such subscription.") }
        guard files.subscriptionURL(sub.id) == raw else { throw StoreError("The address changed during the download; update again.") }

        let existing = try store.tunnels().filter { $0.subscriptionID == sub.id }
        var res = UpdateResult(added: 0, updated: 0, removed: 0, kept: nil, skipped: parsed.skipped)
        let (match, used) = Self.match(rows, to: existing)
        var sy = Store.Sync()
        var updateData: [Int64: Data] = [:]
        var addData: [Data] = []
        for (i, r) in rows.enumerated() {
            if let j = match[i] {
                let old = existing[j]
                // A server the person edited is left alone unless the provider's own version of it changed.
                let changed = old.origin.isEmpty ? (old.sha != r.sha || old.warning != r.warning || old.remotes != r.remotes) : old.origin != r.sha
                if changed {
                    var u = r
                    u.id = old.id
                    u.name = old.name
                    sy.update.append(u)
                    updateData[old.id] = datas[i]
                }
                continue
            }
            sy.add.append(r)
            addData.append(datas[i])
        }
        var kept = 0
        for (j, t) in existing.enumerated() where !used[j] {
            let inUse = !(try store.listsUsing(tunnel: t.id)).isEmpty
            if try inUse || store.isSelectedWhileOn([t.id]) { kept += 1; continue }
            sy.remove.append(t.id)
        }
        // Changed options are written beside the old file and renamed in after the commit, so a failure never leaves a
        // stored hash over a file that doesn't match it.
        func newFile(_ t: StoreTunnel) -> URL { files.tunnelFile(t).appendingPathExtension("new") }
        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        func dropNew() { for id in updateData.keys { if let t = byID[id] { try? FileManager.default.removeItem(at: newFile(t)) } } }
        for (id, data) in updateData {
            guard let t = byID[id] else { continue }
            do { try files.writePrivate(data, to: newFile(t)) } catch { dropNew(); throw error }
        }
        var wrote: [Int64] = []
        var keptByRoute: Set<Int64> = [] // dropped by the provider, but another server goes through it: kept, never deleted from under it
        do {
            _ = try store.sync(subscription: sub.id, sy, kept: { keptByRoute = $0 }) { added in
                for (i, t) in added.enumerated() {
                    wrote.append(t.id)
                    try files.writeTunnelSource(t, addData[i])
                }
            }
        } catch {
            dropNew()
            for id in wrote { files.removeTunnelFiles(id) }
            try? store.setSubscriptionError(sub.id, error.localizedDescription)
            throw error
        }
        for id in updateData.keys {
            guard let t = byID[id] else { continue }
            _ = try? FileManager.default.replaceItemAt(files.tunnelFile(t), withItemAt: newFile(t)) // the hash check refuses it until the next update if this fails
        }
        for id in sy.remove where !keptByRoute.contains(id) { files.removeTunnelFiles(id); SavedCredentials.delete(id); forgetSession(id) }
        files.saveUsage(sub.id, usage)
        res.added = sy.add.count
        res.updated = sy.update.count
        res.removed = sy.remove.count - keptByRoute.count
        res.kept = kept + keptByRoute.count == 0 ? nil : kept + keptByRoute.count
        return res
    }

    /// Matches each node to the tunnel it already is: by name, then by identical options (a renamed tunnel), then by name
    /// plus the " N" an import adds when a name was taken. Names alone would replace every suffixed or renamed tunnel
    /// on each update.
    static func match(_ rows: [StoreTunnel], to existing: [StoreTunnel]) -> (match: [Int?], used: [Bool]) {
        var match = [Int?](repeating: nil, count: rows.count)
        var used = [Bool](repeating: false, count: existing.count)
        func pass(_ same: (StoreTunnel, StoreTunnel) -> Bool) {
            for (i, r) in rows.enumerated() where match[i] == nil {
                if let j = existing.indices.first(where: { !used[$0] && same(r, existing[$0]) }) { match[i] = j; used[j] = true }
            }
        }
        pass { r, t in Store.cleanName(r.name).caseInsensitiveCompare(t.name) == .orderedSame }
        pass { r, t in r.kind == t.kind && r.sha == (t.origin.isEmpty ? t.sha : t.origin) }
        pass { r, t in
            let base = Store.cleanName(r.name).lowercased() + " "
            let name = t.name.lowercased()
            guard name.hasPrefix(base) else { return false }
            let rest = name.dropFirst(base.count)
            return !rest.isEmpty && Int(rest) != nil
        }
        return (match, used)
    }

    static func describe(_ r: UpdateResult) -> String {
        var p: [String] = []
        if r.added > 0 { p.append("\(r.added) added") }
        if r.updated > 0 { p.append("\(r.updated) changed") }
        if r.removed > 0 { p.append("\(r.removed) removed") }
        if let k = r.kept, k > 0 { p.append("\(k) kept, still in use") }
        if let s = r.skipped, !s.isEmpty { p.append("\(s.count) skipped") }
        return p.isEmpty ? "Already up to date" : "Updated: " + p.joined(separator: ", ")
    }

    // MARK: Folded groups

    private static let collapsedKey = "collapsedGroups"

    /// A subscription is open until the user folds it; the choice is kept for the next launch.
    func isCollapsed(_ name: String) -> Bool { collapsedGroups.contains(name) }

    func toggleCollapsed(_ name: String) {
        if collapsedGroups.contains(name) { collapsedGroups.remove(name) } else { collapsedGroups.insert(name) }
        saveCollapsed()
    }

    private func forgetCollapsed(_ name: String) {
        if collapsedGroups.remove(name) != nil { saveCollapsed() }
    }

    private func renameCollapsed(_ old: String, to new: String) {
        if collapsedGroups.remove(old) != nil { collapsedGroups.insert(new); saveCollapsed() }
    }

    private func saveCollapsed() {
        UserDefaults.standard.set(collapsedGroups.sorted(), forKey: Self.collapsedKey)
    }

    static func loadCollapsed() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collapsedKey) ?? [])
    }

    /// The row's state as the design shows it.
    func designState(_ t: Tunnel) -> Design.TunnelState {
        switch t.state {
        case .disconnected: return .off
        case .connecting, .reconnecting: return .connecting
        case .needsAuth: return .needsAuth
        case .connected: return .connected
        case .ready: return .ready
        case .failed: return .failed(t.error ?? "The server stopped.")
        }
    }
}

extension Tunnel {
    /// "VLESS", "OpenVPN", ...: the protocol as people write it.
    var protocolLabel: String {
        switch protocolName {
        case "openvpn": return "OpenVPN"
        case "openconnect": return "OpenConnect"
        case "vless": return "VLESS"
        case "vmess": return "VMess"
        case "trojan": return "Trojan"
        case "shadowsocks": return "Shadowsocks"
        case "hysteria2": return "Hysteria2"
        case "tuic": return "TUIC"
        case "anytls": return "AnyTLS"
        case "wireguard": return "WireGuard"
        case "hysteria": return "Hysteria"
        case "ssh": return "SSH"
        case "socks": return "SOCKS"
        case "http": return "HTTP"
        case "snell": return "Snell"
        default: return protocolName
        }
    }
}
