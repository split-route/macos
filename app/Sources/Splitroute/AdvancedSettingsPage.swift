import AppKit
import Design
import SwiftUI

/// Settings > Advanced: leaks and browser traffic, how servers are found, how they are tested, and the system service. The
/// defaults are safe; this page is for when a network or a site needs something else.
struct AdvancedSettingsPage: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(Prefs.testMethod) private var testMethod = TestMethod.connect.rawValue
    @AppStorage(Prefs.testTimeout) private var testTimeout = 5
    @AppStorage(Prefs.testURL) private var testURL = Prefs.defaultTestURL
    @AppStorage(Prefs.testCustomURL) private var testCustomURL = ""
    @State private var editingURL = false
    @State private var editingResolver = false
    @State private var editingMTU = false
    @State private var confirmUninstall = false

    private static func fingerprintLabel(_ f: String) -> String {
        ["": "Automatic", "ios": "iOS", "android": "Android"][f] ?? f.prefix(1).uppercased() + f.dropFirst()
    }
    private static let bootstrapLabels = ["": "Automatic", "1.1.1.1": "Cloudflare (1.1.1.1)", "8.8.8.8": "Google (8.8.8.8)", "9.9.9.9": "Quad9 (9.9.9.9)", "system": "System resolver"]

    var body: some View {
        SettingsPage("Advanced") {
            if model.status == nil { ServiceUnavailable() }
            if model.status != nil { traffic; engine; network; testSection }
            service // always shown: a service that is not running is restarted from here
        }
        .confirmationDialog("Uninstall the Splitroute service?", isPresented: $confirmUninstall) {
            Button("Uninstall", role: .destructive) { Task { await model.uninstallService() } }
        } message: {
            Text("Servers disconnect and routing stops until you install the service again.")
        }
    }

    private func toggle(_ title: String, isOn: Binding<Bool>) -> some View { settingsSwitch(title, isOn: isOn) }

    @ViewBuilder private var traffic: some View {
        SettingsSection("Traffic") {
            FormRow("Block IPv6", detail: "Stops IPv6 from going around the tunnel and showing your real address.", error: model.error("blockIPv6")) {
                toggle("Block IPv6", isOn: Binding(get: { model.config?.blockIPv6 ?? true }, set: { on in Task { await model.setBlockIPv6(on) } }))
            }
            Hairline()
            FormRow("Block STUN (WebRTC)", detail: "Hides your real IP from browsers. May break calls.", error: model.error("blockSTUN")) {
                toggle("Block STUN", isOn: Binding(get: { model.config?.blockSTUN ?? false },
                                                   set: { on in Task { await model.setBlockSTUN(on) } }))
            }
            Hairline()
            FormRow("Block QUIC (HTTP/3)", detail: "Browsers fall back to HTTPS, so rules match names.", error: model.error("blockQUIC")) {
                toggle("Block QUIC", isOn: Binding(get: { model.config?.blockQUIC ?? false },
                                                   set: { on in Task { await model.setBlockQUIC(on) } }))
            }
        }
    }

    @ViewBuilder private var engine: some View {
        SettingsSection("Server access") {
            FormRow("Find servers with", detail: "How server names are looked up. Change it if servers fail with \"connection reset\".", error: model.error("bootstrap")) {
                SelectMenu(title: Self.bootstrapLabels[model.bootstrap] ?? model.bootstrap, options: ["", "1.1.1.1", "8.8.8.8", "9.9.9.9", "system"],
                           label: { Self.bootstrapLabels[$0] ?? $0 }, selected: model.bootstrap) { v in Task { await model.setBootstrap(v) } }
                    .disabled(model.busy)
            }
            Hairline()
            FormRow("TLS fingerprint", detail: "Make TLS servers look like a browser.", error: model.error("tlsFingerprint")) {
                SelectMenu(title: Self.fingerprintLabel(model.config?.tlsFingerprint ?? ""), options: [""] + Config.tlsFingerprints,
                           label: Self.fingerprintLabel, selected: model.config?.tlsFingerprint ?? "") { v in Task { await model.setTLSFingerprint(v) } }
                    .disabled(model.busy)
            }
        }
    }

    // MARK: Network

    private static let dnsTypeLabels = ["": "UDP", "tcp": "TCP", "tls": "TLS (DoT)", "https": "HTTPS (DoH)", "quic": "QUIC (DoQ)"]
    private static let resolverPresets = ["", "8.8.8.8", "9.9.9.9"]
    private static let resolverLabels = ["": "Cloudflare (1.1.1.1)", "8.8.8.8": "Google (8.8.8.8)", "9.9.9.9": "Quad9 (9.9.9.9)"]
    private static let customResolver = "Custom…"
    private static let stackLabels = ["": "System", "gvisor": "gVisor", "mixed": "Mixed"]
    private static let mtuPresets = [0, 1280, 1400, 1500, 9000]
    private static let customMTU = -1

    private var dnsType: String { model.config?.dnsType ?? "" }
    private var dnsServer: String { model.config?.dnsServer ?? "" }
    private var tunMTU: Int { model.config?.tunMTU ?? 0 }

    @ViewBuilder private var network: some View {
        SettingsSection("Network") {
            FormRow("DNS server",
                    detail: (model.serviceOutdated ? "Applies after the service is updated. " : "")
                        + "What the tunnel asks to look up names. TLS, HTTPS and QUIC need a resolver whose certificate names its address; Cloudflare, Google and Quad9 have one.",
                    error: model.error("dns")) {
                HStack(spacing: Space.s) {
                    SelectMenu(title: Self.dnsTypeLabels[dnsType] ?? dnsType, options: Config.dnsTypes, label: { Self.dnsTypeLabels[$0] ?? $0 }, selected: dnsType) { v in
                        Task { await model.setDNS(type: v, server: dnsServer) }
                    }
                    .disabled(model.busy)
                    SelectMenu(title: Self.resolverPresets.contains(dnsServer) ? Self.resolverLabels[dnsServer] ?? dnsServer : "Custom (\(dnsServer))",
                               options: Self.resolverPresets + [Self.customResolver], label: { Self.resolverLabels[$0] ?? $0 },
                               selected: Self.resolverPresets.contains(dnsServer) ? dnsServer : Self.customResolver) { v in
                        if v == Self.customResolver { editingResolver = true } else { Task { await model.setDNS(type: dnsType, server: v) } }
                    }
                    .disabled(model.busy)
                }
                .sheet(isPresented: $editingResolver) {
                    ValueSheet(title: "DNS server", prompt: "1.1.1.1", note: "An IP address, like 1.1.1.1 or 2606:4700:4700::1111. Not a name.",
                               current: dnsServer, check: { ResolverAddress.canonical($0) == nil ? "Enter an IP address, like 1.1.1.1." : nil }) { v in
                        Task { await model.setDNS(type: dnsType, server: v) }
                    }
                    .glassSheet()
                }
            }
            Hairline()
            FormRow("Network stack",
                    detail: (model.serviceOutdated ? "Applies after the service is updated. " : "")
                        + "How packets are carried. gVisor and Mixed use more CPU than System. The MTU is the largest packet; leave it on Default unless a network needs it.",
                    error: model.error("tun")) {
                HStack(spacing: Space.s) {
                    SelectMenu(title: Self.stackLabels[model.config?.tunStack ?? ""] ?? "System", options: Config.tunStacks, label: { Self.stackLabels[$0] ?? $0 },
                               selected: model.config?.tunStack ?? "") { v in Task { await model.setTun(stack: v, mtu: tunMTU) } }
                        .disabled(model.busy)
                    SelectMenu(title: tunMTU == 0 ? "MTU: Default" : "MTU: \(tunMTU)", options: Self.mtuPresets + [Self.customMTU],
                               label: { $0 == 0 ? "Default" : $0 == Self.customMTU ? "Custom…" : "\($0)" },
                               selected: Self.mtuPresets.contains(tunMTU) ? tunMTU : Self.customMTU) { v in
                        if v == Self.customMTU { editingMTU = true } else { Task { await model.setTun(stack: model.config?.tunStack ?? "", mtu: v) } }
                    }
                    .disabled(model.busy)
                }
                .sheet(isPresented: $editingMTU) {
                    ValueSheet(title: "MTU", prompt: "1500", note: "A number from 1280 to 9000.", current: tunMTU == 0 ? "" : String(tunMTU),
                               check: { Int($0.trimmingCharacters(in: .whitespaces)).map { (1280...9000).contains($0) } == true ? nil : "Enter a number from 1280 to 9000." }) { v in
                        Task { await model.setTun(stack: model.config?.tunStack ?? "", mtu: Int(v.trimmingCharacters(in: .whitespaces)) ?? 0) }
                    }
                    .glassSheet()
                }
            }
        }
    }

    // MARK: System service

    @ViewBuilder private var service: some View {
        SettingsSection("System service") {
            if model.serviceOutdated, let v = model.status?.version {
                FormRow("Update service", detail: "Service \(v), app \(AppModel.appVersion).") {
                    Button("Update") { Task { await model.restartService() } }
                        .buttonStyle(OutlineButtonStyle()).disabled(model.busy)
                }
                Hairline()
            }
            FormRow("Restart service",
                    detail: "The connection comes back by itself. To turn the service off, use System Settings > Login Items.",
                    error: model.actionError) {
                Button("Restart") { Task { await model.restartService() } }
                    .buttonStyle(OutlineButtonStyle()).disabled(model.busy)
            }
            Hairline()
            FormRow("Uninstall service", detail: "Stops the service. Settings are kept.") {
                Button("Uninstall…", role: .destructive) { confirmUninstall = true }
                    .buttonStyle(OutlineButtonStyle()).disabled(model.busy || model.connError == .notRunning)
            }
        }
    }

    // MARK: Test

    private var method: TestMethod { TestMethod(rawValue: testMethod) ?? .connect }

    @ViewBuilder private var testSection: some View {
        SettingsSection("Test") {
            FormRow("Test method", detail: method.detail) {
                SelectMenu(title: method.title, options: TestMethod.allCases, label: { $0.title }, selected: method) { testMethod = $0.rawValue }
            }
            Hairline()
            FormRow("Timeout", detail: "Give up after this long.") {
                SelectMenu(title: "\(testTimeout) s", options: [1, 2, 3, 5, 10, 15, 30], label: { "\($0) s" }, selected: testTimeout) { testTimeout = $0 }
            }
            if method == .connect {
                Hairline()
                FormRow("Test URL", detail: testURL) {
                    HStack(spacing: Space.s) {
                        SelectMenu(title: urlChoice, options: Self.urlChoices, label: { $0 }, selected: urlChoice) { c in
                            if let p = Prefs.testURLPresets.first(where: { $0.name == c }) { testURL = p.url } else { editingURL = true }
                        }
                        if urlChoice == Self.customChoice {
                            Button { editingURL = true } label: {
                                Image(systemName: "pencil").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.ink.color)
                                    .modifier(RoundGlass(size: 28))
                            }
                            .buttonStyle(.plain).help("Edit the test URL").accessibilityLabel("Edit the test URL")
                        }
                    }
                }
                .sheet(isPresented: $editingURL) {
                    TestURLSheet(current: urlChoice == Self.customChoice ? testURL : testCustomURL) { url in
                        testCustomURL = url
                        testURL = url
                    }
                    .glassSheet()
                }
            }
        }
    }

    private static let customChoice = "Custom"
    private static let urlChoices = Prefs.testURLPresets.map(\.name) + [customChoice]
    /// The preset the saved address belongs to, or Custom.
    private var urlChoice: String { Prefs.testURLPresets.first { $0.url == testURL }?.name ?? Self.customChoice }

}

/// How a server is measured. TCP and ICMP time the server's own address, outside the tunnel; CONNECT times a request
/// through it.
enum TestMethod: String, CaseIterable {
    case tcp, icmp, connect

    var title: String { self == .connect ? "CONNECT" : rawValue.uppercased() }

    var detail: String {
        switch self {
        case .tcp: "Time to connect to the server's port. Not for UDP servers (WireGuard, Hysteria2, TUIC)."
        case .icmp: "Server ping time. Not available while the kill switch is on."
        case .connect: "A request through the server."
        }
    }
}

/// Asks for one value and saves it only when `check` finds nothing wrong with it (a custom DNS address, an MTU).
struct ValueSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let prompt: String
    let note: String
    let current: String
    let check: (String) -> String?
    let save: (String) -> Void
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(title).font(TypeScale.bodyStrong)
                TextField(title, text: $text, prompt: Text(prompt).foregroundColor(.secondary))
                    .labelsHidden().textFieldStyle(.plain).multilineTextAlignment(.leading).fieldBox().onSubmit(commit)
                Text(note).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
            }
            .padding(Space.xl)
            SheetButtons(error: error) {
                Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(OutlineButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Save", action: commit).buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .frame(width: 440)
        .onAppear { text = current }
    }

    private func commit() {
        if let problem = check(text) { error = problem; return }
        save(text)
        dismiss()
    }
}

/// Asks for the custom test address and saves it only when it is a valid https address.
struct TestURLSheet: View {
    @Environment(\.dismiss) private var dismiss
    let current: String
    let save: (String) -> Void
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("Test URL").font(TypeScale.bodyStrong)
                TextField("Test URL", text: $text, prompt: Text("https://example.com/generate_204").foregroundColor(.secondary))
                    .labelsHidden().textFieldStyle(.plain).multilineTextAlignment(.leading).fieldBox().onSubmit(commit)
                Text("An https address with a small reply.")
                    .font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
            }
            .padding(Space.xl)
            SheetButtons(error: error) {
                Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(OutlineButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Save", action: commit).buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .frame(width: 440)
        .onAppear { text = current }
    }

    private func commit() {
        guard let ok = Prefs.validTestURL(text) else {
            error = "Enter an https address, like https://example.com/generate_204."
            return
        }
        save(ok)
        dismiss()
    }
}
