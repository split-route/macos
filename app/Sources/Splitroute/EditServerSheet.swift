import Design
import SwiftUI

extension ServerForm.Field: Identifiable {
    var id: String { path.joined(separator: ".") + "/" + title }
    var isList: Bool { if case .list = kind { return true }; return false }
}

/// The one dialog for a server: its name, everything its protocol lets the person change, its log, and Remove. A proxy
/// server's fields come from `ServerForm` (the options as sing-box reads them); an OpenVPN server's are the server it
/// connects to in place of its profile's and its sign-in, like OpenVPN's own app. It is also what opens when a server
/// needs its credentials to connect. The same fields will make a server by hand in the Add dialog.
struct EditServerSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let tunnel: Tunnel
    @State private var name = ""
    /// The protocol the server will have once saved; changing it changes the fields and the options.
    @State private var kind = ""
    @State private var original: ServerForm.Options = [:]
    @State private var draft: ServerForm.Options = [:]
    /// Why the saved options can't be shown; the name, the log and Remove still work.
    @State private var unreadable: String?
    @State private var secrets = TunnelSecrets()
    @State private var remember = true
    @State private var server = ""
    @State private var error: String?
    @State private var working = false
    @State private var confirmRemove = false
    @State private var jsonError: String?
    /// What the test from this dialog found (nil until one ran); it runs on the options as edited, saved or not.
    @State private var trial: TunnelTest?
    @State private var trying = false
    /// The server this one goes through, as edited here (a chain), and what it started as.
    @State private var via: Int64?
    @State private var loadedVia: Int64?
    /// The saved sign-in as the dialog opened, to tell a typed one from the prefilled one.
    @State private var loadedSecrets = TunnelSecrets()

    private var isOpenVPN: Bool { tunnel.protocolName == "openvpn" }
    private var editable: Bool { ServerForm.kinds.contains(kind) && unreadable == nil }
    private var asksForCredentials: Bool { tunnel.needsAuth || tunnel.keyEncrypted || tunnel.need == "key" }
    /// Connecting needs the credentials the profile asks for.
    private var canConnect: Bool { !working && (!asksForCredentials || !secrets.isEmpty) }
    private var cleanName: String { name.trimmingCharacters(in: .whitespaces) }
    private var connectsOnSave: Bool { tunnel.hasSession && !tunnel.isActive }
    private var edited: Bool { editable && !NSDictionary(dictionary: original).isEqual(to: draft) }
    private var hasChanges: Bool { edited || cleanName != tunnel.name || (editable && kind != tunnel.protocolName) || effectiveVia != loadedVia }
    /// A protocol that can't go through another server (the Type menu was changed) goes direct.
    private var effectiveVia: Int64? { ChainRules.protocols.contains(kind) ? via : nil }
    /// A proxy server has nothing to save until something changed; an OpenVPN one also carries its sign-in.
    private var canSave: Bool { !working && !cleanName.isEmpty && jsonError == nil && (!editable || hasChanges || secretsChanged) }
    /// The sign-in typed here differs from what was saved: a new password after a refusal is a change on its own.
    private var secretsChanged: Bool { asksForCredentials && secrets != loadedSecrets }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 22).padding(.top, 20).padding(.bottom, editable ? 26 : 16)
            if editable {
                ServerEditor(name: $name, kind: $kind, draft: $draft, jsonError: $jsonError, height: 400, via: $via, viaChoices: model.viaChoices(for: tunnel)) {
                    if tunnel.protocolName == "openconnect" { openConnectSignIn }
                    if let g = tunnel.group { groupNote(g) }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) { form }.padding(.horizontal, 22).padding(.bottom, 16)
                }
                .frame(maxHeight: 480)
            }
            Hairline()
            footer.padding(.horizontal, 22).padding(.vertical, 14)
        }
        .frame(width: 620)
        .font(TypeScale.body)
        .foregroundStyle(Palette.ink.color)
        .onAppear(perform: load)
        .confirmationDialog("Remove \(tunnel.name)?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { Task { await remove() } }
        } message: {
            Text("The server and its saved credentials are deleted. Keep the profile or link if you want to add it again.")
        }
    }

    private func groupNote(_ g: String) -> some View {
        Label("From the subscription \(g). Your changes stay until the provider changes this server itself.", systemImage: "info.circle")
            .font(Flat.note).foregroundStyle(Palette.inkSecondary.color).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                AccentSurface(RoundedRectangle(cornerRadius: 11, style: .continuous))
                Image(systemName: isOpenVPN ? "lock.shield" : "shield.lefthalf.filled").font(.system(size: 19, weight: .medium)).foregroundStyle(Color.white)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(cleanName.isEmpty ? tunnel.name : cleanName).font(TypeScale.title).lineLimit(1)
                HStack(spacing: 14) {
                    Text(subtitle).lineLimit(1)
                    testResult
                }
                .font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
            }
            Spacer(minLength: 12)
            Button { Task { await runTest() } } label: {
                Group {
                    if trying || model.testingOne.contains(tunnel.name) { ProgressView().controlSize(.small) } else { Image(systemName: "waveform.path.ecg").font(.system(size: 14, weight: .medium)) }
                }
                .roundGlass(34)
            }
            .buttonStyle(.plain).disabled(trying || model.testingNames.contains(tunnel.name) || working)
            .help("Test this server with the options as they are now, saved or not.").accessibilityLabel("Test")
        }
    }

    /// "VLESS · WebSocket · TLS · Mux", from what is being edited.
    private var subtitle: String {
        if isOpenVPN { return ["OpenVPN", tunnel.serverOverride.nilIfEmpty ?? tunnel.remotes?.first ?? "no server"].joined(separator: " · ") }
        guard editable else { return tunnel.protocolLabel }
        var parts = [ServerForm.label(kind)]
        if ServerForm.sections(kind).contains(where: { $0.tab == .transport }) {
            switch ServerForm.string(draft, ["transport", "type"]) {
            case "ws": parts.append("WebSocket")
            case "http": parts.append("HTTP/2")
            case "grpc": parts.append("gRPC")
            case "httpupgrade": parts.append("HTTPUpgrade")
            case "quic": parts.append("QUIC")
            default: parts.append("TCP")
            }
        }
        if ServerForm.bool(draft, ["tls", "reality", "enabled"]) { parts.append("Reality") } else if ServerForm.tlsOn(kind, draft) { parts.append("TLS") }
        if ServerForm.bool(draft, ["multiplex", "enabled"]) { parts.append("Mux") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var testResult: some View {
        if !trying, let r = trial {
            switch r {
            case .ms(let ms):
                HStack(spacing: 3) {
                    Circle().fill(ms < 300 ? Palette.success.color : ms <= 1000 ? Palette.warning.color : Palette.danger.color).frame(width: 7, height: 7)
                    Text("\(ms) ms").monospacedDigit()
                }
            case .failed(let why, _):
                HStack(spacing: 3) {
                    Circle().fill(Palette.danger.color).frame(width: 7, height: 7)
                    Text(why)
                }
                .help(r.explanation)
            }
        }
    }

    // MARK: Form

    @ViewBuilder private var form: some View {
        if isOpenVPN {
            openVPNForm
        } else {
            card { nameRow }
            card { shell("Server") { Text(tunnel.remotes?.first ?? "Unknown").font(TypeScale.body).foregroundStyle(Palette.inkSecondary.color).textSelection(.enabled) } }
            NoteLine(.warning, unreadable ?? "The options of a \(tunnel.protocolLabel) server can't be edited here yet.")
        }
        if let g = tunnel.group { groupNote(g) }
    }

    /// OpenConnect: the sign-in is asked for here, never saved with the server's options.
    @ViewBuilder private var openConnectSignIn: some View {
        card {
            inline("Username") { TextField("Username", text: $secrets.username).labelsHidden().darkField().accessibilityLabel("Username") }
            divider
            inline("Password") { SecureField("Password", text: $secrets.password).labelsHidden().darkField().accessibilityLabel("Password") }
            divider
            shell("Save in the Keychain") { Toggle("Save in the Keychain", isOn: $remember).labelsHidden().toggleStyle(.switch).tint(Accent.color) }
        }
        Label("The sign-in is sent to the service to connect and kept in its memory only while the server is on. If the server refuses it, it is not sent again until you change it.", systemImage: "lock.fill")
            .font(Flat.note).foregroundStyle(Palette.inkSecondary.color).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14)
    }

    private var nameRow: some View {
        inline("Name") { TextField("Name", text: $name).labelsHidden().darkField().accessibilityLabel("Server name") }
    }

    private var divider: some View { DialogDivider() }
    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View { DialogCard(content: content) }
    private func shell<C: View>(_ title: String, subtitle: String? = nil, @ViewBuilder _ control: () -> C) -> some View {
        DialogRow(title: title, subtitle: subtitle, control: control)
    }
    private func inline<C: View>(_ title: String, @ViewBuilder _ control: () -> C) -> some View { DialogInline(title: title, control: control) }
    private func footnote(_ text: String) -> some View { DialogNote(text: text) }

    // MARK: OpenVPN

    @ViewBuilder private var openVPNForm: some View {
        card { nameRow }
        card {
            inline("Server") {
                TextField("Server", text: $server, prompt: Text(Self.host(of: tunnel.remotes?.first) ?? "host").foregroundColor(.secondary)).labelsHidden()
                    .darkField(mono: true).accessibilityLabel("Server override")
            }
            if tunnel.needsAuth {
                divider
                inline("Username") { TextField("Username", text: $secrets.username).labelsHidden().darkField() }
                divider
                inline("Password") { SecureField("Password", text: $secrets.password).labelsHidden().darkField() }
            }
            if tunnel.keyEncrypted || tunnel.need == "key" {
                divider
                inline("Key password") { SecureField("Private key password", text: $secrets.keyPassword).labelsHidden().darkField() }
            }
            if asksForCredentials {
                divider
                shell("Save in the Keychain") { Toggle("Save in the Keychain", isOn: $remember).labelsHidden().toggleStyle(.switch).tint(Accent.color) }
            }
        }
        footnote("Replaces the server in the profile. The port stays the profile's. Leave it empty to use the profile's server.")
        if tunnel.keyEncrypted || tunnel.need == "key" { footnote("The key password opens the profile's private key.") }
        if asksForCredentials {
            Label("Credentials are sent to the service to connect and kept in its memory only while the server is on.", systemImage: "lock.fill")
                .font(Flat.note).foregroundStyle(Palette.inkSecondary.color).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let error { NoteLine(.error, error) }
            HStack(alignment: .center, spacing: 10) {
                Button { confirmRemove = true } label: { Label("Remove", systemImage: "trash") }
                    .buttonStyle(.plain).font(TypeScale.bodyStrong).foregroundStyle(Palette.danger.color).padding(.vertical, 6).contentShape(Rectangle()).disabled(working)
                Spacer()
                if editable, hasChanges { Text("Unsaved changes").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color) }
                Button("Cancel") { dismiss() }.buttonStyle(OutlineButtonStyle()).keyboardShortcut(.cancelAction)
                if connectsOnSave {
                    Button("Save") { Task { await save(connect: false) } }.buttonStyle(OutlineButtonStyle()).disabled(working || cleanName.isEmpty)
                }
                Button(connectsOnSave ? "Connect" : "Save") { Task { await save(connect: connectsOnSave) } }
                    .buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(!canSave || (connectsOnSave && !canConnect))
            }
        }
    }

    // MARK: Actions

    /// The host of "host", "host:port" or "[v6]:port"; nil for nothing.
    private static func host(of spec: String?) -> String? {
        guard let spec, !spec.isEmpty else { return nil }
        return (try? OvpnProfile.parseServer(spec))?.map(\.host) ?? spec
    }

    private func load() {
        name = tunnel.name
        secrets = SavedCredentials.load(tunnel.rowID) ?? TunnelSecrets()
        loadedSecrets = secrets
        via = tunnel.viaID
        loadedVia = tunnel.viaID
        server = Self.host(of: tunnel.serverOverride) ?? "" // an old override that carried a port shows its server; saving drops the port
        kind = tunnel.protocolName
        guard ServerForm.kinds.contains(kind) else { return }
        do {
            original = try model.serverOptions(tunnel)
            draft = original
        } catch { unreadable = error.localizedDescription }
    }

    private func runTest() async {
        trying = true
        defer { trying = false }
        trial = nil
        if editable {
            trial = await model.testDraft(tunnel, kind: kind, options: draft, via: effectiveVia)
        } else {
            await model.testConnectivity(only: tunnel)
            trial = model.testResults[tunnel.name]
        }
    }

    private func save(connect: Bool) async {
        working = true
        defer { working = false }
        // The prefilled sign-in is not sent again when the server refused it (saving the sheet must not clear that mark): only
        // one the person changed, or one nobody refused.
        let refused = model.credentialsRefused.contains(tunnel.rowID)
        let s: TunnelSecrets? = asksForCredentials && !secrets.isEmpty && (secretsChanged || !refused) ? secrets : nil
        error = await model.saveServer(tunnel, name: cleanName, kind: kind, options: edited ? draft : nil, secrets: s, remember: remember,
                                       serverOverride: isOpenVPN ? server : "", via: editable && effectiveVia != loadedVia ? .some(effectiveVia) : nil, connect: connect)
        if error == nil { dismiss() }
    }

    private func remove() async {
        working = true
        defer { working = false }
        error = await model.removeTunnel(tunnel.name)
        if error == nil { dismiss() }
    }
}
