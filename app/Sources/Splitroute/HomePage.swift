import AppKit
import Design
import SwiftUI

/// The first page: the connection (a big switch, its state and time, the server, the address the world sees and the default
/// route), the speed now with this session's totals, the Routing and Auto Select switches, and a latency test of the server.
/// Nothing on it repeats on its own except Core Animation (`LayerMotion.swift`) and the figures that change once a second or less.
/// A row of the server box that is a button: a light wash under the pointer, as on the Routing and Auto Select cards.
private struct RowHover: ViewModifier {
    /// Where the row sits in its box: the box rounds only the outer corners, so the top row rounds its top, the bottom row
    /// its bottom and a middle row nothing; the hover light and the click area follow.
    enum Place { case top, middle, bottom }
    var place: Place = .middle
    var enabled = true
    @State private var hover = false

    private var shape: UnevenRoundedRectangle {
        let r: CGFloat = 16
        return UnevenRoundedRectangle(topLeadingRadius: place == .top ? r : 0, bottomLeadingRadius: place == .bottom ? r : 0,
                                      bottomTrailingRadius: place == .bottom ? r : 0, topTrailingRadius: place == .top ? r : 0, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .background(shape.fill(Color.white.opacity(hover && enabled ? 0.04 : 0)))
            .clipShape(shape)
            .contentShape(shape)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.2), value: hover)
    }
}

/// True while the connection is not up: every icon on Home is grey then.
private struct HomeIdleKey: EnvironmentKey { static let defaultValue = false }
private extension EnvironmentValues {
    var homeIdle: Bool {
        get { self[HomeIdleKey.self] }
        set { self[HomeIdleKey.self] = newValue }
    }
}

struct HomePage: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Prefs.smartSelect) private var smartWanted = false
    /// Opens another page.
    let go: (Destination) -> Void
    /// The content's width: three columns from 630 pt on (the default window leaves about 636), stacked below it.
    @State private var width: CGFloat = 0
    private var wide: Bool { width >= 630 }

    @Environment(\.pageScrollTarget) private var scrollTarget

    /// The page's own sections.
    private var sections: some View {
        VStack(alignment: .leading, spacing: 14) {
            hero
            lower
        }
        .environment(\.homeIdle, phase != .on)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// 32 pt above and below, the same, always. The page always scrolls (a window too short for it just scrolls, with the 32 pt
    /// still at both ends); when it is shorter than the window, the sections are centered in the window's height, measured by a
    /// reader around the scroll view, so it is the real viewport. (A "fits or scrolls" choice measured the sections at their ideal
    /// width, took the three-column height for the stacked layout, and cut the page off at both ends instead of scrolling.)
    var body: some View {
        if !model.ready {
            PageScaffold("Home", titled: false) { EmptyView() } content: { ServiceUnavailable() }
        } else {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        sections
                            .padding(.horizontal, Space.xl).padding(.vertical, 32)
                            .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
                            .id(PageScrollTop.id)
                    }
                    .scrollIndicators(.never)
                    .onChange(of: scrollTarget.wrappedValue) { _, t in
                        guard t != nil else { return }
                        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(PageScrollTop.id, anchor: .top) }
                        scrollTarget.wrappedValue = nil
                    }
                }
            }
        }
    }

    // MARK: State

    enum Phase: Equatable { case off, connecting, on, failed }

    private var phase: Phase {
        if model.pending.contains("vpn") && !model.vpnOn { return .connecting }
        guard model.vpnOn else { return model.error("vpn") != nil ? .failed : .off }
        if model.error("vpn") != nil { return .failed }
        switch model.health {
        case .active: return .on
        case .problem, .notRunning: return .failed
        case .idle:
            switch model.selectedTunnel?.state {
            case .failed?, .needsAuth?: return .failed
            default: return .connecting
            }
        }
    }


    private var title: String {
        switch phase {
        case .on: return "Connected"
        case .connecting: return "Connecting…"
        case .off: return "Not connected"
        case .failed: return "Not connected"
        }
    }

    /// Nothing while off or connecting (the title and pill say it); the protocol once connected.
    private var subtitle: String? {
        switch phase {
        case .on: return model.selectedTunnel?.protocolLabel ?? "Secured" // the protocol in use; "Protected" is already in the pill
        case .connecting: return nil
        case .off: return model.tunnels.isEmpty ? "Add a server first" : nil
        case .failed: return model.error("vpn") ?? model.status?.error ?? model.summary
        }
    }

    private var pill: (text: String, tone: Tone) {
        switch phase {
        case .on: return ("Protected", Palette.success)
        case .connecting: return ("Establishing connection", Accent.tone)
        case .off: return ("Unprotected", Palette.warning)
        case .failed: return (model.selectedTunnel?.state == .needsAuth ? "Needs sign-in" : "Connection failed", Palette.danger)
        }
    }

    /// The big button: on (or on its way) it disconnects, after the usual question; off it connects. A server that needs a
    /// password opens the Servers page, where its sheet is.
    private func power() {
        if model.vpnOn {
            guard model.confirmDisconnect() else { return }
            Task { await model.setVPN(false) }
        } else {
            Task {
                await model.setVPN(true)
                if let t = model.selectedTunnel, t.state == .needsAuth, model.needsCredentialPrompt(t) { go(.tunnels) }
            }
        }
    }

    private func retry() {
        if let t = model.selectedTunnel, t.state == .needsAuth { go(.tunnels); return }
        Task { await model.setVPN(true) } // on again lets the failed server try again
    }

    // MARK: Connection card

    private var hero: some View {
        let on = phase == .on
        // Side by side at every window size (the smallest leaves about 550 pt); a narrow window gets a smaller button and title.
        return HStack(alignment: .center, spacing: wide ? 22 : 12) {
            status.frame(maxWidth: .infinity, alignment: .leading)
            // The box gets its width first (on a narrow window just enough for an address and the copy icon); the title shrinks to fit.
            details.frame(width: 250) // fixed; an address that is too long shrinks a little, then ends in "…".layoutPriority(1)
        }
        .padding(wide ? 20 : 16)
        .background {
            RoundedRectangle(cornerRadius: Radius.hero, style: .continuous).fill(Glass.fill)
            RoundedRectangle(cornerRadius: Radius.hero, style: .continuous).fill(Palette.success.color.opacity(on ? 0.07 : 0))
        }
        .overlay(RoundedRectangle(cornerRadius: Radius.hero, style: .continuous).stroke(on ? Palette.success.color.opacity(0.3) : Glass.stroke, lineWidth: 1))
        .animation(.easeOut(duration: 0.4), value: on)
    }

    private var infoTransition: AnyTransition {
        reduceMotion ? .opacity : .offset(x: -14).combined(with: .opacity)
    }

    private var status: some View {
        HStack(spacing: wide ? 20 : 12) {
            PowerButton(phase: phase, motion: !reduceMotion, size: wide ? 88 : 84, action: power)
                .disabled(model.tunnels.isEmpty || (model.pending.contains("vpn") && !model.vpnOn))
            VStack(alignment: .leading, spacing: 10) {
                StatusPill(text: pill.text, tone: pill.tone, blink: phase == .connecting && !reduceMotion)
                Text(title).font(.custom(Fonts.family, size: wide ? 30 : 28).weight(.bold)).tracking(-1).foregroundStyle(Palette.ink.color)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .contentTransition(.opacity).animation(.easeOut(duration: 0.2), value: title)
                // Off or connecting: nothing here. Connected: the clock and the protocol slide in; failed: the error and Retry.
                ZStack(alignment: .leading) {
                    if phase == .on {
                        HStack(spacing: wide ? 10 : 6) {
                            Image(systemName: "clock").font(.system(size: 14)).foregroundStyle(Palette.inkSecondary.color)
                            SessionClock(since: model.connectedSince, ticking: model.settingsVisible).fixedSize()
                            if let subtitle {
                                Text("·").foregroundStyle(Palette.inkSecondary.color)
                                Text(subtitle).font(.custom(Fonts.family, size: 14)).foregroundStyle(Palette.inkSecondary.color).lineLimit(1)
                            }
                        }
                        .transition(infoTransition)
                    } else if let subtitle {
                        HStack(spacing: wide ? 10 : 6) {
                            Text(subtitle).font(.custom(Fonts.family, size: 14)).foregroundStyle(Palette.inkSecondary.color)
                                .lineLimit(phase == .failed ? 2 : 1)
                            if phase == .failed {
                                Button("Retry", action: retry).buttonStyle(.plain).font(.custom(Fonts.family, size: 14).weight(.semibold))
                                    .foregroundStyle(Accent.color)
                            }
                        }
                        .transition(infoTransition)
                    }
                }
                .frame(minHeight: 20, alignment: .leading) // the line keeps its height while empty: nothing above it moves
                .animation(.easeOut(duration: 0.3), value: phase)
            }
        }
    }

    @State private var copiedIP = false
    @State private var hoverIP = false

    private func copyIP(_ ip: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        copiedIP = true
        Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copiedIP = false }
    }

    private var details: some View {
        VStack(spacing: 0) {
            // The whole row opens the Servers page; the chevron says so (no "Change" label: the name gets the room).
            Button { go(.tunnels) } label: {
                DetailRow(label: "Server", value: model.selectedTunnel?.name ?? "None selected", mono: false,
                          badge: model.selectedTunnel.flatMap { Flags.prefix(name: $0.name, country: $0.country) }, tone: Palette.success) {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.inkSecondary.color.opacity(0.6)).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(RowHover(place: .top))
            .help(serverHelp)
            .accessibilityHint("Opens Servers")
            Hairline()
            // No Copy button: the address takes the whole row (room for IPv6) and a click on the row copies it.
            let copyable = phase == .on ? model.exitInfo?.ip : nil
            Button { if let ip = copyable { copyIP(ip) } } label: {
                DetailRow(label: copiedIP ? "Copied" : hoverIP && copyable != nil ? "Click to copy" : "Exit IP address", value: ipText,
                          mono: phase == .on && model.exitInfo != nil,
                          badge: phase == .on ? model.exitInfo?.code.map(Flags.emoji(code:)) : nil, tone: Accent.tone,
                          skeleton: phase != .on) { }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(copyable == nil)
            .modifier(RowHover(place: .middle, enabled: copyable != nil))
            .onHover { hoverIP = $0 } // an instant hint in the label's place (the native tooltip below waits and shows the country)
            .help(phase == .on ? model.exitInfo?.country ?? "" : "")
            .accessibilityHint(copyable == nil ? "" : "Copies the address")
            Hairline()
            // The Default Route bar is on the Routing page; the whole row opens it.
            Button { go(.lists) } label: {
                DetailRow(label: "Default route", value: finalText, mono: false, symbol: "arrow.triangle.branch", tone: Palette.violet) {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.inkSecondary.color.opacity(0.6)).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(RowHover(place: .bottom))
            .accessibilityHint("Opens Routing")
        }
        .background(Glass.inset, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous)) // a row's hover light stops at the box's corners
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Glass.divider, lineWidth: 1))
    }

    /// The server's full name and, when its country is known, the country (after a moment, like the address's).
    private var serverHelp: String {
        guard let t = model.selectedTunnel else { return "" }
        if t.country == Flags.cdn { return "\(t.name)\nBehind Cloudflare" }
        let country = AppModel.countryName(t.country.nilIfEmpty)
        return country.isEmpty ? t.name : "\(t.name)\n\(country)"
    }

    private var ipText: String {
        guard phase == .on else { return "—" }
        guard let i = model.exitInfo else { return model.exitLookupFailed ? "Unavailable" : "Looking up…" }
        return i.ip
    }

    private var finalText: String {
        switch model.config?.finalAction ?? .tunnel {
        case .direct: return "Direct"
        case .block: return "Block"
        default: return model.config?.finalTunnel ?? "Active server"
        }
    }

    // MARK: Lower half

    private var lower: some View {
        Group {
            if wide {
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 12) { SpeedCards(traffic: model.traffic, live: phase == .on); switches(stretch: true) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    LatencyCard(test: model.latency, connected: phase == .on, compact: false).frame(width: 230)
                }
                .fixedSize(horizontal: false, vertical: true) // the latency card is as tall as the column beside it
            } else {
                VStack(spacing: 14) {
                    SpeedCards(traffic: model.traffic, live: phase == .on)
                    switches(stretch: false)
                    LatencyCard(test: model.latency, connected: phase == .on, compact: true)
                }
            }
        }
    }

    /// `stretch`: the row takes the height left beside the latency card; else both tiles are as tall as the taller one.
    private func switches(stretch: Bool) -> some View {
        let routing = Binding(get: { model.routingOn }, set: { on in if !on && !model.confirmRoutingOff() { return }; Task { await model.setRoutingOn(on) } })
        // The same switch as on the Servers page: shown on only while connected; turning it on with the connection off connects.
        let smart = Binding(get: { smartWanted && model.vpnOn }, set: { on in Task { await model.setSmartSelect(on) } })
        return HStack(spacing: 12) {
            StatusTile(title: "Routing", symbol: "arrow.triangle.branch", tone: Palette.violet, isOn: routing, idle: phase != .on,
                       pending: model.pending.contains("routing"))
            StatusTile(title: "Auto Select", symbol: "bolt", tone: Palette.coral, isOn: smart, idle: phase != .on,
                       pending: model.smartChecking && smartWanted, enabled: !model.tunnels.isEmpty)
                .help(model.smartNote ?? "Keeps the fastest server active")
        }
        .fixedSize(horizontal: false, vertical: !stretch)
    }
}

// MARK: Pieces

private extension View {
    /// A Home card: glass with an edge, rounder than a settings panel.
    func homeCard() -> some View {
        background(Glass.fill, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).stroke(Glass.stroke, lineWidth: 1))
    }
}

/// A rounded square holding an icon, tinted with its color.
private struct IconTile: View {
    let symbol: String
    let tone: Tone
    var size: CGFloat = 28
    @Environment(\.homeIdle) private var idle
    var body: some View {
        let tone = idle ? Palette.inkSecondary : tone // grey while not connected
        Image(systemName: symbol).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(tone.color)
            .frame(width: size, height: size)
            .background(tone.color.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .animation(.easeOut(duration: 0.25), value: idle)
            .accessibilityHidden(true)
    }
}

/// The round switch of the connection, with a pulse while connected and a spinner while connecting (both Core Animation).
private struct PowerButton: View {
    let phase: HomePage.Phase
    let motion: Bool
    /// The whole control, ring included; the button is 100/116 of it.
    var size: CGFloat = 116
    let action: () -> Void

    var body: some View {
        ZStack {
            if phase == .on && motion { LayerRing(kind: .pulse, tone: Palette.success).allowsHitTesting(false) }
            if phase == .connecting { LayerRing(kind: .spin, tone: Accent.tone).padding(-4).allowsHitTesting(false) }
            Button(action: action) {
                Image(systemName: "power").font(.system(size: size * 0.31, weight: .semibold))
                    .foregroundStyle(icon)
                    .frame(width: size * 100 / 116, height: size * 100 / 116)
                    .background(Circle().fill(fill))
                    .overlay(Circle().stroke(border, lineWidth: 1))
                    .shadow(color: Palette.success.color.opacity(phase == .on ? 0.28 : 0), radius: 15, y: 10)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(phase == .off || phase == .failed ? "Connect" : "Disconnect")
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.3), value: phase)
    }

    private var fill: Color {
        switch phase {
        case .on: return Palette.success.color
        case .connecting: return Accent.color.opacity(0.15)
        case .off, .failed: return Glass.control
        }
    }
    private var icon: Color {
        switch phase {
        case .on: return Palette.onSuccess.color
        case .connecting: return Accent.color
        case .off, .failed: return Palette.inkSecondary.color
        }
    }
    private var border: Color {
        switch phase {
        case .on: return .clear
        case .connecting: return Accent.color.opacity(0.35)
        case .off, .failed: return Glass.stroke
        }
    }
}

private struct StatusPill: View {
    let text: String
    let tone: Tone
    let blink: Bool
    var body: some View {
        HStack(spacing: 8) {
            if blink { LayerBlink(content: .dot(diameter: 8), tone: tone).frame(width: 8, height: 8) }
            else { Circle().fill(tone.color).frame(width: 8, height: 8) }
            Text(text).font(.custom(Fonts.family, size: 12).weight(.semibold)).foregroundStyle(tone.color)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(tone.color.opacity(0.12), in: Capsule())
        .animation(.easeOut(duration: 0.2), value: text)
    }
}

/// HH:MM:SS since the connection came up, on the connection's own second; 00:00:00 when not connected. It ticks only while the
/// window is on screen.
private struct SessionClock: View {
    let since: Date?
    let ticking: Bool
    var body: some View {
        if let since, ticking {
            TimelineView(.periodic(from: since, by: 1)) { ctx in text(ctx.date.timeIntervalSince(since)) }
        } else {
            text(since.map { Date().timeIntervalSince($0) } ?? 0)
        }
    }
    private func text(_ seconds: TimeInterval) -> some View {
        let s = max(Int(seconds), 0)
        return Text(String(format: "%02d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60))
            .font(.system(size: 16, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.ink.color)
    }
}

private struct DetailRow<Trailing: View>: View {
    let label: String
    let value: String
    let mono: Bool
    var badge: String?
    var symbol: String?
    let tone: Tone
    /// Nothing to show yet (not connected, connecting): blank bars instead of dashes.
    var skeleton = false
    @Environment(\.homeIdle) private var idle
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let tone = idle ? Palette.inkSecondary : tone // grey while not connected
        HStack(spacing: 14) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(tone.color)
                } else if skeleton {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Glass.control).frame(width: 30, height: 24)
                } else {
                    Text(badge ?? "—").font(.system(size: badge == nil ? 12 : 15)).foregroundStyle(Palette.inkSecondary.color)
                        .frame(width: 30, height: 24)
                        .background(tone.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color).lineLimit(1)
                    .contentTransition(.opacity).animation(.easeOut(duration: 0.2), value: label)
                if skeleton {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Glass.control).frame(width: 110, height: 12)
                        .frame(height: 20, alignment: .leading)
                } else {
                Text(value).font(mono ? .system(size: 14, weight: .semibold, design: .monospaced) : .custom(Fonts.family, size: 14).weight(.semibold))
                    .foregroundStyle(Palette.ink.color).lineLimit(1).minimumScaleFactor(mono ? 0.75 : 1).truncationMode(.tail) // one line, "…" at the end (an address may shrink a little first)
                    .frame(height: 20, alignment: .leading) // the same height as the skeleton bar: the card does not jump when the address arrives
                }
            }
            Spacer(minLength: Space.s)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(minHeight: 56)
        .accessibilityElement(children: .combine)
    }
}

/// A switch card: the whole card is the button. The state is a small chip under the title ("ON" in green on a light green chip,
/// "OFF" and "IDLE" in grey on a grey one, the icon grey unless on); the chip, and the card lighting up under the pointer, say
/// it can be pressed. It does nothing while a change is being applied.
private struct StatusTile: View {
    let title: String
    let symbol: String
    let tone: Tone
    let isOn: Binding<Bool>
    /// Not connected: nothing is being routed or selected, so it reads "IDLE" in grey whatever the setting is.
    var idle = false
    var pending = false
    var enabled = true
    @State private var hover = false

    var body: some View {
        let on = isOn.wrappedValue
        let lit = on && !idle
        Button {
            if !pending { isOn.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 12) {
                IconTile(symbol: symbol, tone: lit ? tone : Palette.inkSecondary, size: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.custom(Fonts.family, size: 14).weight(.semibold)).foregroundStyle(Palette.ink.color).lineLimit(1)
                    SlideText(idle ? "IDLE" : pending ? "…" : on ? "ON" : "OFF", fade: true)
                        .font(.custom(Fonts.family, size: 12).weight(.bold)).tracking(0.9)
                        .foregroundStyle(lit ? Palette.success.color : Palette.inkSecondary.color)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(lit ? Palette.success.color.opacity(0.16) : Glass.control, in: Capsule())
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .homeCard()
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Color.white.opacity(hover && enabled ? 0.04 : 0)))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.2), value: hover)
        .animation(.easeOut(duration: 0.25), value: lit)
        .accessibilityLabel(title)
        .accessibilityValue(idle ? "Idle" : pending ? "Applying" : on ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

// MARK: Speed

/// Download and upload now, with this connection's totals and peaks. Watches the monitor itself, so a new sample redraws these
/// cards only. The figures are the average of the last 3 s and change every 3 s (`TrafficMonitor.stepped`). The session comes from
/// the service, which counts from the moment the switch went on, so a reconnect starts at zero.
private struct SpeedCards: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var traffic: TrafficMonitor
    let live: Bool

    /// The service's session, while it is this connection's (`since` is `connected_since`).
    private var session: WireSession? {
        guard live, let s = traffic.session, let since = model.connectedSince,
              abs(Double(s.since) / 1000 - since.timeIntervalSince1970) < 1 else { return nil }
        return s
    }

    var body: some View {
        let now = live ? TrafficMonitor.stepped(traffic.samples) : nil
        let s = session
        HStack(spacing: 12) {
            SpeedCard(title: "Download", symbol: "arrow.down", tone: Palette.success, speed: now?.down ?? 0, total: s.map { Double($0.down) },
                      peak: s.map { Double($0.peakDown) }, floor: 250_000, live: live) // the meter's scale is never under 2 Mbps
            SpeedCard(title: "Upload", symbol: "arrow.up", tone: Palette.warning, speed: now?.up ?? 0, total: s.map { Double($0.up) },
                      peak: s.map { Double($0.peakUp) }, floor: 62_500, live: live) // 500 Kbps
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SpeedCard: View {
    let title: String
    let symbol: String
    let tone: Tone
    let speed: Double
    let total: Double?
    let peak: Double?
    let floor: Double
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let parts = speedParts(speed)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                IconTile(symbol: symbol, tone: tone)
                Text(title).font(.custom(Fonts.family, size: 14).weight(.semibold)).foregroundStyle(Palette.ink.color)
                Spacer()
                if live && !reduceMotion {
                    LayerBlink(content: .text("LIVE", size: 12, tracking: 0.7), tone: tone).fixedSize()
                } else {
                    Text(live ? "LIVE" : "IDLE").font(.custom(Fonts.family, size: 12).weight(.semibold)).tracking(0.7)
                        .foregroundStyle(live ? tone.color : Palette.inkSecondary.color)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // A slide + fade (`SlideText`). Not `numericText`: a roll kept Home at 13-20% CPU (it blurs every glyph on the CPU;
                // re-measured ~20%), a counting number at about 18% (whole-page layout every frame), a fade at about 3%.
                if live {
                    SlideText(parts.value)
                        .font(.custom(Fonts.family, size: 34).weight(.bold)).tracking(-1).monospacedDigit()
                        .foregroundStyle(Palette.ink.color).lineLimit(1).minimumScaleFactor(0.6)
                    Text(parts.unit).font(.custom(Fonts.family, size: 14).weight(.semibold)).foregroundStyle(tone.color)
                } else {
                    // Not connected: a blank bar, not "0 bps" (that would be a measurement).
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Glass.control).frame(width: 76, height: 26)
                }
            }
            .frame(minHeight: 42, alignment: .leading) // the line keeps its height either way
            .animation(.easeOut(duration: 0.25), value: live)
            LevelMeter(fraction: speed / max(peak ?? 0, floor), tone: tone)
            Hairline()
            HStack(spacing: 14) {
                figure("This session", total) { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .decimal) }
                figure("Peak", peak) { speedText($0) }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .homeCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(live ? speedText(speed) : "idle")")
    }

    private func figure(_ label: String, _ value: Double?, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.custom(Fonts.family, size: 12)).foregroundStyle(Palette.inkSecondary.color)
            Group {
                // A slide + fade (`SlideText`), on request; the old plain text was for the layout cost of a per-frame animation.
                if let value = value.map(format) {
                    SlideText(value)
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Glass.control).frame(width: 44, height: 12)
                        .frame(height: 18, alignment: .center)
                }
            }
            .frame(height: 18, alignment: .leading) // the blank bar and the figure are the same height
            .font(.custom(Fonts.family, size: 14).weight(.semibold)).monospacedDigit().foregroundStyle(Palette.ink.color)
        }
    }
}

/// 28 rising bars, lit up to the speed's share of the session's peak (not a chart: no history).
private struct LevelMeter: View {
    let fraction: Double
    let tone: Tone
    private static let count = 24
    var body: some View {
        let lit = Int((min(max(fraction, 0), 1) * Double(Self.count)).rounded())
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<Self.count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2).fill(i < lit ? tone.color : Glass.control).frame(height: 8 + CGFloat(i) * 0.5)
            }
        }
        .frame(height: 22, alignment: .bottom)
        .animation(.easeOut(duration: 0.3), value: lit)
        .accessibilityHidden(true)
    }
}

// MARK: Latency

/// A test of the active server, the way Settings > Advanced says (method, address, timeout): ten probes one after another; the
/// median, the jitter between them and the share that got no answer.
private struct LatencyCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var test: LatencyTest
    let connected: Bool
    /// Stacked page: the gauge beside the figures instead of above them.
    let compact: Bool
    /// What the card shows of a running test. A probe can answer in a few milliseconds on a good network, and a fade per answer
    /// flickers, so the card takes the newest value at most every `liveInterval` (the first at once, the last one still lands).
    @State private var liveMS: Int?
    @State private var livePercent = 0
    @State private var lastLive = Date.distantPast
    @State private var pendingLive: Task<Void, Never>?
    private static let liveInterval: TimeInterval = 0.5

    private func commitLive() {
        liveMS = test.latest
        livePercent = Int(((test.progress ?? 0) * 100).rounded())
        lastLive = Date()
    }

    private func showLive() {
        pendingLive?.cancel()
        let wait = Self.liveInterval - Date().timeIntervalSince(lastLive)
        if wait <= 0 { commitLive(); return }
        pendingLive = Task {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            if !Task.isCancelled { commitLive() }
        }
    }

    private var server: Tunnel? { model.selectedTunnel }
    /// The last result, while it is for the server in use.
    private var result: LatencyResult? {
        guard connected, let r = test.result, r.server == server?.name else { return nil }
        return r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(symbol: "waveform.path.ecg", tone: Accent.tone)
                Text("Latency").font(.custom(Fonts.family, size: 14).weight(.semibold)).foregroundStyle(Palette.ink.color)
                Spacer()
                tested
            }
            if compact {
                HStack(alignment: .center, spacing: 24) {
                    gauge
                    VStack(alignment: .leading, spacing: 10) { tiles; runButton }
                }
            } else {
                gauge.frame(maxWidth: .infinity)
                tiles
                Spacer(minLength: 0)
                runButton
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .homeCard()
        .onChange(of: server?.name) { _, _ in test.cancel() }
        .onChange(of: connected) { _, on in if !on { test.cancel() } }
        .onChange(of: test.latest) { _, _ in showLive() }
        .onChange(of: test.progress) { _, _ in showLive() }
        .onChange(of: test.running) { _, _ in pendingLive?.cancel(); commitLive() }
    }

    @ViewBuilder private var tested: some View {
        Group {
            if test.running { Text("Running…") }
            else if let r = result {
                if model.settingsVisible {
                    TimelineView(.periodic(from: r.at, by: 30)) { ctx in Text(Self.ago(r.at, now: ctx.date)) }
                } else {
                    Text(Self.ago(r.at, now: Date()))
                }
            } else { Text(connected ? "Not tested" : "") }
        }
        .font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color).lineLimit(1)
    }

    private static func ago(_ at: Date, now: Date) -> String {
        let s = now.timeIntervalSince(at)
        if s < 60 { return "Just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: at, relativeTo: now)
    }

    /// What the gauge shows: the newest probe while running, else the result.
    private var shownMS: Int? { test.running ? liveMS : result?.ms }

    private var gauge: some View {
        let ms = shownMS
        let quality = ms.map(LatencyResult.quality)
        let color: Color = !connected ? Glass.control : test.running ? Accent.color : quality.map(Self.tone)?.color ?? Glass.control
        return ZStack(alignment: .bottom) {
            GaugeArc(fraction: 1).stroke(Glass.control, style: StrokeStyle(lineWidth: 12, lineCap: .round))
            GaugeArc(fraction: connected ? ms.map(LatencyResult.gauge) ?? 0 : 0)
                .stroke(color, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                .opacity((connected && ms != nil) ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: ms)
            if connected && test.running && ms == nil { LayerArcSweep(tone: Accent.tone).allowsHitTesting(false) }
            VStack(spacing: 2) {
                // No number until there is one: the label alone (and the sweep on the arc) says what is going on.
                if connected, let ms {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        SlideText(String(ms), fade: true).font(.custom(Fonts.family, size: 34).weight(.bold)).tracking(-1).monospacedDigit()
                            .foregroundStyle(Palette.ink.color)
                        Text("ms").font(.custom(Fonts.family, size: 14).weight(.semibold)).foregroundStyle(Palette.inkSecondary.color)
                    }
                    .transition(.opacity)
                }
                SlideText(label, fade: true).font(.custom(Fonts.family, size: connected && ms != nil ? 11 : 13).weight(.semibold))
                    .foregroundStyle(labelColor).lineLimit(1).frame(maxWidth: 170)
            }
            .padding(.bottom, connected && ms != nil ? 2 : 26)
            .animation(.easeOut(duration: 0.25), value: ms == nil)
        }
        .frame(width: 198, height: 112)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ms.map { "Latency \($0) milliseconds, \(label)" } ?? "Latency: \(label)")
    }

    private var label: String {
        if !connected { return "Connect to test" }
        if test.running { return "Testing…" }
        guard let r = result else { return "Not tested yet" }
        if let f = r.failure { return f }
        return r.ms.map { LatencyResult.quality($0).rawValue } ?? "—"
    }

    private var labelColor: Color {
        guard connected, !test.running, let r = result else { return Palette.inkSecondary.color }
        if r.failure != nil { return Palette.danger.color }
        return r.ms.map { Self.tone(LatencyResult.quality($0)).color } ?? Palette.inkSecondary.color
    }

    private static func tone(_ q: LatencyResult.Quality) -> Tone {
        switch q {
        case .excellent: return Palette.success
        case .good: return Accent.tone
        case .fair: return Palette.warning
        case .poor: return Palette.danger
        }
    }

    private var tiles: some View {
        HStack(spacing: 10) {
            tile("Jitter", result?.jitter.map { "\($0) ms" })
            tile("Loss", result.map { "\(Int(($0.loss * 100).rounded()))%" })
                .help("The share of the \(LatencyTest.probes) probes that got no answer")
        }
    }

    /// `nil`: nothing to show yet, a blank bar instead of a dash. The last result is dimmed while a new test runs.
    private func tile(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
            if let value {
                SlideText(value).font(.custom(Fonts.family, size: 14).weight(.semibold)).monospacedDigit().foregroundStyle(Palette.ink.color)
                    .opacity(test.running ? 0.4 : 1).animation(.easeOut(duration: 0.2), value: test.running)
                    .frame(height: 20, alignment: .leading) // as tall as the blank bar: the card does not shrink when a result lands
            } else {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Glass.control).frame(width: 44, height: 12)
                    .frame(height: 20, alignment: .center)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Glass.header, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var runButton: some View {
        let busy = test.running || model.testing
        let enabled = connected && !busy && server != nil
        return Button(action: run) {
            SlideText(test.running ? "Testing… \(livePercent)%" : "Run latency test", fade: true)
            .font(.custom(Fonts.family, size: 14).weight(.semibold))
            .foregroundStyle(connected ? Color.white : Palette.inkSecondary.color)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        (connected ? Accent.color.opacity(test.running ? 0.35 : 1) : Glass.control)
                        if test.running {
                            Accent.color.frame(width: g.size.width * (test.progress ?? 0)).animation(.linear(duration: 0.2), value: test.progress)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func run() { model.runLatencyIfDue(now: true) }
}

/// A figure or label that slides a few points and fades when its text changes. Cheap (the window server moves a layer; a
/// `numericText` roll blurs every glyph on the CPU, measured ~20% on Home). Reduce Motion: a plain fade.
private struct SlideText: View {
    let text: String
    /// Fade only, no slide.
    let fade: Bool
    /// What identifies the text for the transition. While it stays the same the text changes in place, with no animation (a
    /// latency test on a good network changes its number every ~100 ms; fading each one flickers). Default: the text itself.
    let key: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ text: String, fade: Bool = false, key: String? = nil) { self.text = text; self.fade = fade; self.key = key ?? text }

    var body: some View {
        ZStack {
            Text(text).id(key).transition(reduceMotion || fade ? .opacity : .asymmetric(
                insertion: .offset(y: 10).combined(with: .opacity), removal: .offset(y: -10).combined(with: .opacity)))
        }
        .animation(.easeOut(duration: 0.25), value: key)
    }
}

/// The top half of a circle, from the left end over the top, `fraction` of the way to the right end.
private struct GaugeArc: Shape {
    var fraction: Double
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }
    func path(in r: CGRect) -> Path {
        let radius = min(r.width / 2 - 20, r.height - 34) // 90 in the card's 220 x 124
        var p = Path()
        p.addArc(center: CGPoint(x: r.midX, y: r.minY + 22 + radius), radius: radius, startAngle: .degrees(180),
                 endAngle: .degrees(180 + 180 * fraction), clockwise: false)
        return p
    }
}
