import Design
import SwiftUI

/// Tunnels: one switch turns the VPN on or off, and the tunnel with the mark is the one
/// that carries all traffic no rule names. Choosing another switches at once. Tunnels
/// that came from a subscription are grouped under it; the rest are listed first.
struct TunnelsPage: View {
    @EnvironmentObject private var model: AppModel
    @State private var importing = false
    private var query: Binding<String> { Binding(get: { model.searches["servers"] ?? "" }, set: { model.searches["servers"] = $0 }) }
    /// An OpenVPN profile chosen in the Add servers dialog, handed to the profile dialog.
    @State private var profileFile: ProfileChoice?
    @State private var editing: Tunnel?
    @State private var editingGroup: Subscription?
    @State private var failure: FailureNotice?
    @AppStorage(Prefs.sortByPing) private var sortByPing = true

    private var unavailable: Bool { model.connError != nil || model.tunnelList?.unavailable != nil }
    private var selectedName: String? { model.tunnelList?.selected }

    /// Subscriptions that just finished updating: true if it worked. Cleared after a few seconds.
    @State private var updated: [String: Bool] = [:]

    /// The default group first, then one per subscription in the order they were added.
    private struct Group: Identifiable {
        var name: String?
        var subscription: Subscription?
        var tunnels: [Tunnel]
        var id: String { name ?? "" }
    }

    @State private var latency: LatencyFilter = .all

    private var searching: Bool { !query.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty || latency != .all }

    /// Matches by name, protocol, transport or group, and by the latency filter once a test has run.
    private func matches(_ t: Tunnel) -> Bool {
        guard latency.allows(model.testResults[t.name]) else { return false }
        let q = query.wrappedValue.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return ([t.name, t.protocolName, t.transport ?? "", t.group ?? ""] + (t.remotes ?? [])).contains { $0.localizedCaseInsensitiveContains(q) }
    }

    private var groups: [Group] {
        var out: [Group] = []
        let def = ordered(model.tunnels.filter { $0.group == nil && matches($0) })
        if !def.isEmpty { out.append(Group(name: nil, tunnels: def)) }
        for sub in model.tunnelList?.subscriptions ?? [] {
            let ts = ordered(model.tunnels.filter { $0.group == sub.name && matches($0) })
            // While searching, a group with no match is hidden; otherwise an empty subscription still shows.
            if searching && ts.isEmpty { continue }
            out.append(Group(name: sub.name, subscription: sub, tunnels: ts))
        }
        return out
    }

    /// After a connectivity test: the fastest first, the ones that didn't answer last, the rest of the order kept. Only
    /// the display changes; the stored order doesn't. The order goes back when the next test starts or the VPN stops.
    private func ordered(_ ts: [Tunnel]) -> [Tunnel] {
        var out = ts
        if sortByPing, !model.testingAll, model.testingGroups.isEmpty, !model.testResults.isEmpty { // a single server's test doesn't move the list
            func rank(_ t: Tunnel) -> Int {
                if case .ms(let ms)? = model.testResults[t.name] { return ms }
                return Int.max
            }
            out = ts.enumerated().sorted { a, b in
                let (x, y) = (rank(a.element), rank(b.element))
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
        return out
    }

    var body: some View {
        PageScaffold("Servers") {
            // The controls fade in and out with the page's state instead of popping.
            let showBar = !model.tunnels.isEmpty && model.connError == nil
            ZStack {
                if showBar {
                    ToolbarGroup {
                        ToolbarSearch(text: query, prompt: "Search servers…")
                        testButton
                        latencyMenu
                        ToolbarAddButton("Add servers") { importing = true }.disabled(unavailable)
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: showBar)
        } content: {
            if model.connError != nil {
                ServiceUnavailable()
            } else if model.tunnels.isEmpty && (model.tunnelList?.subscriptions ?? []).isEmpty {
                VStack(alignment: .leading, spacing: Space.m) {
                    if let u = model.tunnelList?.unavailable { NoteLine(.warning, u) }
                    if let e = model.error("tunnels") { NoteLine(.error, e) }
                    Panel {
                        EmptyState(symbol: "shield", title: "Add your first server",
                                   message: "Paste a share link or a subscription address, or import an OpenVPN profile. Then connect.",
                                   action: "Add servers") { importing = true }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: Space.l) {
                    if let u = model.tunnelList?.unavailable { NoteLine(.warning, u) }
                    vpnCard
                    if searching && groups.isEmpty {
                        Text("No servers match.").font(TypeScale.body).foregroundStyle(Palette.inkSecondary.color)
                            .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, Space.xl)
                    }
                    ForEach(groups) { group in groupView(group, titled: group.name != nil) }
                }
            }
        }
        .sheet(isPresented: $importing) {
            AddServersSheet(openProfile: { file in
                importing = false
                DispatchQueue.main.async { profileFile = ProfileChoice(url: file) }
            }).environmentObject(model).glassSheet()
        }
        .sheet(item: $profileFile) { choice in AddTunnelSheet(initialFile: choice.url).environmentObject(model).glassSheet() }
        .sheet(item: $editing) { t in EditServerSheet(tunnel: t).environmentObject(model).blurSheet() }
        .sheet(item: $failure) { FailureSheet(notice: $0).blurSheet() }
        .sheet(item: $editingGroup) { g in SubscriptionEditSheet(subscription: g).environmentObject(model).blurSheet() }
    }

    // MARK: The switch

    /// The one switch. Off, traffic uses the normal connection. On, everything no rule names goes
    /// through the tunnel with the mark.
    private var vpnBinding: Binding<Bool> {
        Binding(get: { model.vpnOn }, set: { on in
            if !on && !model.confirmDisconnect() { return }
            Task { await model.setVPN(on) }
        })
    }
    private var smartBinding: Binding<Bool> { Binding(get: { smartWanted && model.vpnOn }, set: { on in Task { await model.setSmartSelect(on) } }) }

    private var vpnCard: some View {
        Panel {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.l) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 40, weight: .regular))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Accent.gradient) // this symbol: the check is the first layer, the shield body the second
                        .shadow(color: Accent.glow, radius: 6)
                        .overlay(alignment: .top) {
                            // A gloss on the upper half, like a lit glass shield.
                            Image(systemName: "shield").font(.system(size: 40))
                                .foregroundStyle(LinearGradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0.05)], startPoint: .top, endPoint: .bottom))
                                .allowsHitTesting(false)
                        }
                        .frame(width: 52)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.vpnOn ? "Connected" : "Disconnected").font(TypeScale.heading).foregroundStyle(Palette.ink.color)
                        ConnectionLine(fallback: vpnSubtitle).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Space.m)
                    PendingToggle("Connection", isOn: vpnBinding, pending: model.pending.contains("vpn"))
                        .disabled(model.tunnels.isEmpty)
                }
                if let e = model.error("vpn") { NoteLine(.error, e) }
            }
            .tapToToggle(vpnBinding, pending: model.pending.contains("vpn"), enabled: !model.tunnels.isEmpty)
            .padding(Space.l)
            Hairline()
            connectivityRow
        }
    }

    /// What the person asked for. It stays on while the connection is off, so the next connection turns it on again.
    @AppStorage(Prefs.smartSelect) private var smartWanted = false

    /// What the connection is doing; with it off, the tunnel that will carry the traffic once it is on.
    private var vpnSubtitle: String {
        if !model.vpnOn { return model.selectedTunnel?.name ?? "Select a server, then connect." }
        return model.summary
    }

    /// Measures every server (connecting first if needed) and shows a time or "Timeout" on each row.
    private var testButton: some View {
        Button { Task { await model.testConnectivity() } } label: {
            SwiftUI.Group {
                if model.testingAll { ProgressView().controlSize(.small) }
                else { Image(systemName: "waveform.path.ecg").font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.ink.color) }
            }
            .frame(width: 38, height: 38).contentShape(Circle())
        }
        .buttonStyle(.plain).toolbarCircleGlass()
        .disabled(!model.canTest(model.tunnels) || unavailable)
        .help("Test every server").accessibilityLabel("Test servers")
        .accessibilityHint("Connects if needed, then measures a request through each running server.")
    }

    /// Auto Select keeps the active server the best one; its rules are in Settings > General. With the connection off it
    /// shows off, and comes back on with the next connection if it was on.
    private var connectivityRow: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                Image(systemName: "bolt").font(.system(size: 14)).frame(width: 18).foregroundStyle(Palette.inkSecondary.color).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto Select").font(TypeScale.body).foregroundStyle(Palette.ink.color)
                    Text("Use the fastest server automatically.").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                }
                Spacer(minLength: Space.m)
                SmartScopeMenu()
                PendingToggle("Auto Select", isOn: smartBinding, pending: model.smartChecking && smartWanted)
                    .disabled(unavailable || model.tunnels.isEmpty)
            }
            .tapToToggle(smartBinding, pending: model.smartChecking && smartWanted, enabled: !unavailable && !model.tunnels.isEmpty)
            if let e = model.error("test") { NoteLine(.warning, e) }
        }
        .padding(.vertical, Space.m).padding(.horizontal, Space.l)
    }

    // MARK: Groups and rows

    @ViewBuilder private func groupView(_ group: Group, titled: Bool) -> some View {
        let all = group.tunnels
        // Subscriptions are open until the user folds them; the default group has no header to fold.
        let open = !titled || !model.isCollapsed(group.id)
        VStack(alignment: .leading, spacing: Space.s) {
            Panel {
                // The title row is the first row of the group, on a tinted ground.
                if titled {
                    groupHeader(group, open: open)
                        .padding(.vertical, Space.m).padding(.horizontal, Space.l)
                        .background(Glass.header)
                }
                if open {
                    if all.isEmpty {
                        Text("This group has no servers.").font(TypeScale.body).foregroundStyle(Palette.inkSecondary.color)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(Space.l)
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(Array(all.enumerated()), id: \.element.id) { i, t in
                            if i > 0 || titled { Hairline() }
                            row(t)
                        }
                    }
                }
            }
        }
    }

    /// The group's name and what the provider reported, a button to fold it, the tunnel count, and the update and info buttons.
    @ViewBuilder private func groupHeader(_ group: Group, open: Bool) -> some View {
        let name = group.name ?? ""
        let updating = model.updatingGroups.contains(name)
        HStack(alignment: .center, spacing: Space.m) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { model.toggleCollapsed(name) } } label: {
                HStack(alignment: .center, spacing: Space.s) {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14)
                        .foregroundStyle(Palette.inkSecondary.color)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(TypeScale.heading).foregroundStyle(Palette.ink.color).lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                        if let u = group.subscription?.usage { usageLine(u) }
                    }
                    Spacer(minLength: Space.m)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows or hides the servers of this subscription")
            if let sub = group.subscription {
                Text("\(group.tunnels.count)").font(TypeScale.secondary).monospacedDigit()
                    .foregroundStyle(Palette.inkSecondary.color)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .glassCapsule()
                    .accessibilityLabel(plural(group.tunnels.count, "server"))
                Button { Task { await model.testConnectivity(group: sub.name) } } label: {
                    if model.testingGroups.contains(sub.name) { ProgressView().controlSize(.small).roundGlass(30) }
                    else { Image(systemName: "waveform.path.ecg").font(.system(size: 14, weight: .regular)).roundGlass(30) }
                }
                .buttonStyle(.plain).disabled(!model.canTest(group.tunnels) || unavailable)
                .help("Test the servers of this subscription").accessibilityLabel("Test \(sub.name)")
                Button { update(sub.name) } label: {
                    ZStack {
                        if updating {
                            ProgressView().controlSize(.small)
                        } else if let ok = updated[sub.name] {
                            // The outcome for a moment, then the refresh icon again; a failure's reason is the button's tooltip.
                            Image(systemName: ok ? "checkmark" : "exclamationmark.triangle")
                                .foregroundStyle(ok ? Palette.ink.color : Palette.danger.color)
                                .transition(.opacity)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .font(.system(size: 14, weight: .regular)).roundGlass(30)
                }
                .buttonStyle(.plain).disabled(updating || unavailable)
                .help(model.error("group:\(sub.name)") ?? sub.error?.nilIfEmpty.map { "Last update failed: \($0)" } ?? "Update this subscription")
                .accessibilityLabel("Update \(sub.name)")
                Button { editingGroup = sub } label: {
                    Image(systemName: "info.circle").font(.system(size: 14, weight: .regular)).roundGlass(30)
                }
                .buttonStyle(.plain)
                .help("Edit or remove this subscription")
                .accessibilityLabel("Edit \(sub.name)")
            }
        }
    }

    /// What the provider reported, as icons: up, down, the plan's size and its end. Within 10 days the end is yellow with
    /// the days left; past it is red with (Expired).
    @ViewBuilder private func usageLine(_ u: SubscriptionUsage) -> some View {
        let expires = (u.expire ?? 0) > 0 ? Date(timeIntervalSince1970: TimeInterval(u.expire ?? 0)) : nil
        HStack(spacing: Space.m) {
            usageItem("arrow.up", Self.bytes(u.upload), "Uploaded")
            usageItem("arrow.down", Self.bytes(u.download), "Downloaded")
            if let t = u.total, t > 0 {
                switch Self.quota(used: u.upload + u.download, total: t) {
                case .out: usageItem("chart.pie", "\(Self.bytes(t)) (Used up)", "Plan used up", tone: Palette.danger.color)
                case .low(let left): usageItem("chart.pie", "\(Self.bytes(t)) (\(left)% left)", "\(left) percent of the plan left", tone: left <= 5 ? Palette.danger.color : Palette.warning.color)
                case .fine: usageItem("chart.pie", Self.bytes(t), "Plan size")
                }
            }
            if let e = expires {
                let days = Self.daysLeft(e)
                if days < 0 {
                    usageItem("calendar", "\(Self.day(e)) (Expired)", "Expired", tone: Palette.danger.color)
                } else if days < 10 {
                    usageItem("calendar", "\(Self.day(e)) (\(days == 1 ? "1 day" : "\(days) days"))", "Expires in \(days) days", tone: Palette.warning.color)
                } else {
                    usageItem("calendar", Self.day(e), "Expires")
                }
            }
        }
        .font(TypeScale.secondary).monospacedDigit().lineLimit(1)
    }

    enum Quota: Equatable { case fine, low(Int), out }

    /// How much of the plan is left: out at 0, orange under 15 percent, red under 5 (like the expiry date's colors).
    static func quota(used: Int64, total: Int64) -> Quota {
        guard total > 0 else { return .fine }
        let left = total - used
        if left <= 0 { return .out }
        let pct = Int((Double(left) / Double(total) * 100).rounded(.up))
        return pct < 15 ? .low(pct) : .fine
    }

    /// Whole days from now to the end of the plan's last day; negative once it has passed.
    static func daysLeft(_ end: Date, now: Date = Date()) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: end)).day ?? 0
    }

    private func usageItem(_ icon: String, _ text: String, _ label: String, tone: Color? = nil) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            Text(text)
        }
        .foregroundStyle(tone ?? Palette.inkSecondary.color)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label) \(text)")
    }

    private static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .decimal) }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    /// Updates a subscription and shows how it went on the button for a few seconds.
    private func update(_ name: String) {
        Task {
            await model.updateGroup(name)
            let why = model.error("group:\(name)")
            let ok = why == nil
            if let why { failure = FailureNotice(title: "Couldn't update \(name)", message: why) } // only this button's update: scheduled ones stay quiet
            withAnimation { updated[name] = ok }
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: ok ? "Updated \(name)" : "Update of \(name) failed", .priority: NSAccessibilityPriorityLevel.high.rawValue])
            try? await Task.sleep(nanoseconds: ok ? 2_000_000_000 : 4_000_000_000)
            withAnimation { updated[name] = nil }
        }
    }

    /// Show only servers that answered a test within a time. Servers with no result yet are hidden while a filter is on.
    private var latencyMenu: some View {
        SelectMenu(title: latency.title, options: LatencyFilter.allCases, label: { $0.title }, selected: latency,
                   customLabel: AnyView(
                       Image(systemName: "line.3.horizontal.decrease").font(.system(size: 14, weight: .medium))
                           .foregroundStyle(latency == .all ? Palette.ink.color : Accent.color)
                           .frame(width: 38, height: 38).contentShape(Circle()))) { latency = $0 }
            .toolbarCircleGlass()
            .help("Filter by latency").accessibilityLabel("Filter by latency")
    }

    private func select(_ t: Tunnel) {
        Task { if await model.selectTunnel(t) { editing = t } }
    }

    @ViewBuilder private func row(_ t: Tunnel) -> some View {
        let selected = t.name == selectedName
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                Button { select(t) } label: {
                    HStack(spacing: Space.m) {
                        // A tick for the tunnel that carries the traffic; an empty ring for the rest.
                        ZStack {
                            if selected {
                                AccentSurface(Circle())
                                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Color.white)
                            } else {
                                Circle().strokeBorder(Palette.inkSecondary.color.opacity(0.6), lineWidth: 1.5)
                            }
                        }
                        .frame(width: 22, height: 22)
                        .frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(Highlight.attributed((Flags.prefix(name: t.name, country: t.country).map { $0 + " " } ?? "") + t.name, query.wrappedValue)).font(TypeScale.bodyStrong).foregroundStyle(Palette.ink.color).lineLimit(1).help(t.country == Flags.cdn ? "\(t.name)\nBehind Cloudflare" : t.name)
                            }
                            Text(detail(t)).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                                .monospacedDigit().lineLimit(2)
                        }
                        .layoutPriority(-1)
                        Spacer(minLength: Space.m)
                        if let r = model.testResults[t.name] {
                            switch r {
                            case .ms(let ms): LatencyPill(ms: ms)
                            case .failed(let why, _): FailurePill(why).help(r.explanation)
                            }
                        } else if let l = label(t, selected: selected) {
                            Text(l).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.name)
                .accessibilityValue(testWords(t) ?? label(t, selected: selected) ?? "")
                .accessibilityHint("Use this server for all traffic that no rule names")
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                Button { Task { await model.testConnectivity(only: t) } } label: {
                    if model.testingOne.contains(t.name) { ProgressView().controlSize(.small).roundGlass(28) }
                    else { Image(systemName: "waveform.path.ecg").font(.system(size: 13, weight: .semibold)).roundGlass(28) }
                }
                .buttonStyle(.plain).disabled(model.testingNames.contains(t.name))
                .help("Test \(t.name)").accessibilityLabel("Test \(t.name)")
                Button { editing = t } label: {
                    Image(systemName: "info.circle").font(.system(size: 13, weight: .semibold)).roundGlass(28)
                }
                .buttonStyle(.plain)
                .help("Edit \(t.name)").accessibilityLabel("Edit \(t.name)")
            }
            if t.state == .failed, let e = t.error { NoteLine(.error, e) }
            if t.state == .reconnecting, let e = t.error { NoteLine(.warning, e) }
            if let e = model.error("tunnel:\(t.name)") { NoteLine(.error, e) }
        }
        .padding(.vertical, Space.m).padding(.horizontal, Space.l)
    }

    private func testWords(_ t: Tunnel) -> String? {
        guard let r = model.testResults[t.name] else { return nil }
        if case .failed(let why, _) = r { return "\(why): \(r.explanation)" }
        return r.explanation
    }

    /// The state, shown only where it means something: on the selected tunnel while the VPN is on,
    /// and on an OpenVPN tunnel a list uses that is up or trying.
    private func label(_ t: Tunnel, selected: Bool) -> String? {
        switch t.state {
        case .disconnected: return nil
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .needsAuth: return "Needs sign-in"
        case .connected: return "Connected"
        case .ready: return selected ? "Ready" : nil
        case .failed: return "Failed"
        }
    }

    /// The protocol and the server, then what the state adds.
    private func detail(_ t: Tunnel) -> String {
        // Like Shadowrocket: the protocol and its transport, not the server's address. OpenVPN keeps its remote.
        let base = t.protocolName == "openvpn"
            ? [t.protocolLabel, t.serverOverride.nilIfEmpty ?? t.remotes?.first].compactMap { $0 }.joined(separator: ", ")
            : [t.protocolLabel, t.transport].compactMap { $0 }.joined(separator: " / ")
        switch t.state {
        case .needsAuth: return t.need == "key" ? "Needs the private key password" : "Needs a username and password"
        case .connected:
            var p: [String] = []
            if let ip = t.localIP, !ip.isEmpty { p.append(ip) }
            if let since = parseGoTime(t.since) { p.append("since \(relative(since))") }
            return p.isEmpty ? base : p.joined(separator: ", ")
        default: return base
        }
    }
}

/// A chosen .ovpn file, carried with the sheet that imports it.
struct ProfileChoice: Identifiable {
    let id = UUID()
    let url: URL?
}

/// Which servers the Servers page shows by their last test.
enum LatencyFilter: String, CaseIterable {
    case all, answered, under100, under300, under500

    var title: String {
        switch self {
        case .all: return "All servers"
        case .answered: return "Answered the test"
        case .under100: return "Under 100 ms"
        case .under300: return "Under 300 ms"
        case .under500: return "Under 500 ms"
        }
    }

    /// `all` lets everything through; the others need a result, and a failed one never passes.
    func allows(_ r: TunnelTest?) -> Bool {
        if self == .all { return true }
        guard case .ms(let ms)? = r else { return false }
        switch self {
        case .under100: return ms < 100
        case .under300: return ms < 300
        case .under500: return ms < 500
        default: return true
        }
    }
}
