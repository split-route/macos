import Design
import SwiftUI

/// A server another one may be made to go through.
struct ViaChoice: Hashable { let id: Int64; let name: String }

/// The tabs and fields of a proxy server: Connection (Name and Type first), Transport, Security and the JSON of every key.
/// The edit dialog and the Add dialog's Manual tab share it, so a server is edited the same way as it is made.
/// `extra` is shown at the end of the Connection tab.
struct ServerEditor<Extra: View>: View {
    @Binding var name: String
    @Binding var kind: String
    @Binding var draft: ServerForm.Options
    /// Why the JSON tab's text can't be used yet; the dialog keeps its save button off meanwhile.
    @Binding var jsonError: String?
    var height: CGFloat = 400
    /// The tabs stay above the scrolling form (the edit dialog); false: they are the first thing in it and scroll away with it.
    var pinsTabs = true
    /// The server this one connects to its own server through (a chain), and the servers it may be set to: shown on the Connection
    /// tab for the protocols that can; nil binding: no such row (the Add dialog).
    var via: Binding<Int64?>?
    var viaChoices: [ViaChoice] = []
    @ViewBuilder let extra: Extra

    @State private var tab = ServerForm.Tab.connection
    @State private var advancedOpen = false
    @State private var jsonText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if pinsTabs { tabBar.padding(.bottom, 12) }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !pinsTabs { tabBar.padding(.top, 14).padding(.bottom, 2) }
                    editableForm
                    if tab == .connection { extra }
                }
                .padding(.horizontal, 22).padding(.bottom, 16)
            }
            .frame(height: height)
        }
        .onChange(of: tab) { old, now in
            if old == .json { jsonError = nil } // text that didn't parse is dropped on leaving: the other tabs show the last valid options
            if now == .json { jsonText = ServerForm.json(draft) }
        }
    }

    private var tabBar: some View {
        SheetTabs(options: tabs, selection: $tab).frame(maxWidth: 400).frame(maxWidth: .infinity)
    }

    /// Transport is a tab only for the protocols that have one.
    private var tabs: [ServerForm.Tab] {
        let have = Set(ServerForm.sections(kind).map(\.tab)).union([.json])
        return ServerForm.Tab.allCases.filter(have.contains)
    }

    @ViewBuilder private var editableForm: some View {
        let sections = ServerForm.sections(kind)
        let shown: ([ServerForm.Field]) -> [ServerForm.Field] = { $0.filter { $0.visible(draft) } }
        switch tab {
        case .connection:
            let server = sections.first { $0.title == "Server" }?.fields ?? []
            let main = shown(server.filter { !$0.advanced })
            card {
                nameRow
                divider
                shell("Type") { typeMenu }
                if let via, ChainRules.protocols.contains(kind) {
                    divider
                    shell("Connect through", subtitle: "Reach this server by way of another one. TCP and ping tests still reach this server directly.") { viaMenu(via) }
                }
            }
            card { fieldRows(main) }
            notes(main)
            // More WireGuard peers: each when the one before has an address.
            ForEach(sections.filter { $0.title.hasPrefix("Peer ") }, id: \.title) { peer in
                let fields = shown(peer.fields)
                if !fields.isEmpty {
                    Text(peer.title).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color).padding(.horizontal, 14)
                    card { fieldRows(fields) }
                }
            }
            if let mux = sections.first(where: { $0.title == "Multiplex" }) {
                let fields = shown(mux.fields)
                card { fieldRows(fields) }
                if ServerForm.bool(draft, ["multiplex", "enabled"]) { footnote(muxSummary) }
            }
            let advanced = shown(server.filter(\.advanced) + (sections.first { $0.title == "Advanced" }?.fields ?? []))
            if !advanced.isEmpty { advancedCard(advanced) }
        case .transport, .security:
            let all = shown(sections.filter { $0.tab == tab }.flatMap(\.fields))
            let main = all.filter { !$0.advanced }
            card { fieldRows(main) }
            notes(main)
            let advanced = all.filter(\.advanced)
            if !advanced.isEmpty { advancedCard(advanced) }
        case .json:
            jsonEditor
        }
    }

    /// Every key of the server as text, secrets included: for what the other tabs don't have (certificates, extra headers,
    /// a Hysteria2 realm, private keys). The service still refuses a key the core forbids when it is saved.
    private var jsonEditor: some View {
        VStack(alignment: .leading, spacing: 14) { // the note tucks 8 pt back up, like every note under a card
            TextEditor(text: Binding(get: { jsonText }, set: { jsonText = $0; applyJSON() }))
                .font(.system(size: 12, design: .monospaced)).scrollContentBackground(.hidden)
                .autocorrectionDisabled().frame(height: 300).padding(8)
                .background(Flat.card, in: RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous).stroke(Flat.cardEdge, lineWidth: 0.5))
                .accessibilityLabel("Server options as JSON")
            if let jsonError { NoteLine(.error, jsonError) }
            else { footnote("sing-box's own options for this server. Changes apply to the other tabs as soon as the JSON is valid.") }
        }
    }

    /// The text becomes the options as soon as it is a JSON object; until then the last valid ones stay.
    private func applyJSON() {
        guard let data = jsonText.data(using: .utf8), !jsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { jsonError = "The JSON is empty."; return }
        do {
            guard let o = try JSONSerialization.jsonObject(with: data) as? ServerForm.Options else { jsonError = "The options must be a JSON object."; return }
            guard let t = o["type"] as? String, ServerForm.kinds.contains(t) else { jsonError = "\"type\" must be one of \(ServerForm.order.joined(separator: ", "))."; return }
            draft = o
            kind = t
            jsonError = nil
        } catch { jsonError = "Not valid JSON: \(error.localizedDescription)" }
    }

    private var nameRow: some View {
        inline("Name") { TextField("Name", text: $name).labelsHidden().darkField().accessibilityLabel("Server name") }
    }

    /// "smux · up to 4 connections · 8 streams each".
    private var muxSummary: String {
        var parts = [ServerForm.string(draft, ["multiplex", "protocol"]).nilIfEmpty ?? "smux"]
        if let c = ServerForm.value(draft, ["multiplex", "max_connections"]) as? Int { parts.append("up to \(c) connection\(c == 1 ? "" : "s")") }
        if let s = ServerForm.value(draft, ["multiplex", "max_streams"]) as? Int { parts.append("\(s) stream\(s == 1 ? "" : "s") each") }
        return parts.joined(separator: " · ")
    }

    /// The footnotes of the fields that have one, under their card; a switch carries its own line.
    @ViewBuilder private func notes(_ fields: [ServerForm.Field]) -> some View {
        ForEach(fields.filter { $0.hint != nil && !isToggle($0) }, id: \.id) { footnote($0.hint ?? "") }
    }

    private func isToggle(_ f: ServerForm.Field) -> Bool { if case .toggle = f.kind { return true }; return false }

    private func footnote(_ text: String) -> some View { DialogNote(text: text) }

    private func advancedCard(_ fields: [ServerForm.Field]) -> some View {
        let changed = fields.filter(isSet).count
        return card {
            Button { withAnimation(.easeOut(duration: 0.15)) { advancedOpen.toggle() } } label: {
                HStack(spacing: 12) {
                    Text("Advanced")
                    Spacer()
                    Text(changed == 0 ? "Default" : "\(changed) changed").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.inkSecondary.color)
                        .rotationEffect(.degrees(advancedOpen ? 90 : 0))
                }
                .padding(.horizontal, 14).frame(minHeight: 50).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityValue(advancedOpen ? "Expanded" : "Collapsed")
            if advancedOpen {
                divider
                fieldRows(fields)
            }
        }
    }

    /// Whether the field holds something other than its default.
    private func isSet(_ f: ServerForm.Field) -> Bool {
        switch f.kind {
        case .toggle: return ServerForm.bool(draft, f.path)
        case .choice, .segmented: return ServerForm.current(f, draft) != (ServerForm.choices(f, ServerForm.Options()).first?.value ?? "")
        case .pem, .list: return !ServerForm.list_(draft, f.path).isEmpty
        default: return !ServerForm.string(draft, f.path).isEmpty
        }
    }

    // MARK: Cards and rows

    private var divider: some View { DialogDivider() }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View { DialogCard(content: content) }

    /// A label (and a line under it) on the left, the control on the right.
    private func shell<C: View>(_ title: String, subtitle: String? = nil, @ViewBuilder _ control: () -> C) -> some View {
        DialogRow(title: title, subtitle: subtitle, control: control)
    }

    /// A label with room for a field after it.
    private func inline<C: View>(_ title: String, @ViewBuilder _ control: () -> C) -> some View { DialogInline(title: title, control: control) }

    @ViewBuilder private func fieldRows(_ fields: [ServerForm.Field]) -> some View {
        ForEach(Array(fields.enumerated()), id: \.element.id) { i, f in
            if i > 0 { divider }
            fieldRow(f)
        }
    }

    @ViewBuilder private func fieldRow(_ f: ServerForm.Field) -> some View {
        switch f.kind {
        case .text, .list:
            inline(f.title) {
                TextField(f.title, text: f.isList ? list(f) : text(f), prompt: Text(f.placeholder).foregroundColor(.secondary)).labelsHidden().darkField(mono: true)
            }
        case .pem:
            VStack(alignment: .leading, spacing: 6) {
                Text(f.title).font(TypeScale.body)
                TextEditor(text: Binding(get: { ServerForm.pem(draft, f.path) }, set: { ServerForm.setPEM(&draft, f.path, $0) }))
                    .font(.system(size: 11.5, design: .monospaced)).scrollContentBackground(.hidden).autocorrectionDisabled()
                    .frame(height: 84).padding(6)
                    .background(Flat.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Flat.cardEdge, lineWidth: 0.5))
                    .accessibilityLabel(f.title)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        case .secret:
            inline(f.title) { SecretField(title: f.title, text: text(f)) }
        case .int:
            shell(f.title) {
                TextField(f.title, text: Binding(get: { ServerForm.string(draft, f.path) }, set: { ServerForm.setInt(&draft, f.path, $0) }),
                          prompt: Text(f.placeholder).foregroundColor(.secondary)).labelsHidden().darkField(mono: true)
                    .multilineTextAlignment(.trailing).frame(width: 110)
            }
        case .toggle:
            shell(f.title, subtitle: f.hint) { Toggle(f.title, isOn: toggle(f)).labelsHidden().toggleStyle(.switch).tint(Accent.color) }
        case .choice:
            shell(f.title) { popup(f) }
        case .segmented:
            shell(f.title) { pills(f) }
        case .chips:
            shell(f.title) { chips(f) }
        case .stepper:
            shell(f.title) { stepper(f) }
        }
    }

    private func popup(_ f: ServerForm.Field) -> some View {
        let options = ServerForm.choices(f, draft)
        let current = ServerForm.current(f, draft)
        let label: (String) -> String = { v in options.first { $0.value == v }?.label ?? v }
        return SelectMenu(title: label(current.isEmpty ? options.first?.value ?? "" : current), options: options.map(\.value), label: label, selected: current,
                          maxTitleWidth: 260) { v in ServerForm.choose(f, v, in: &draft) }
            .accessibilityLabel(f.title)
    }

    private func pills(_ f: ServerForm.Field) -> some View {
        let current = ServerForm.current(f, draft)
        return HStack(spacing: 2) {
            ForEach(ServerForm.choices(f, draft), id: \.value) { o in
                let on = o.value == current
                Text(o.label).font(.system(size: 12.5, weight: on ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(on ? Palette.ink.color : Palette.inkSecondary.color)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background { if on { Capsule().fill(Flat.selected) } }
                    .contentShape(Capsule())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { ServerForm.choose(f, o.value, in: &draft) } }
                    .accessibilityElement(children: .ignore).accessibilityLabel("\(f.title) \(o.label)")
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .pillTrack()
    }

    private func chips(_ f: ServerForm.Field) -> some View {
        HStack(spacing: 6) {
            ForEach(ServerForm.chipValues(f, draft), id: \.self) { v in
                let on = ServerForm.list_(draft, f.path).contains(v)
                Text(v).font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(on ? Accent.color : Palette.inkSecondary.color)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .glassCapsule()
                    .overlay(Capsule().fill(Accent.color.opacity(on ? 0.22 : 0)))
                    .overlay(Capsule().stroke(Accent.color.opacity(on ? 0.55 : 0), lineWidth: 0.5))
                    .contentShape(Capsule())
                    .onTapGesture { ServerForm.toggleChip(&draft, f.path, v) }
                    .accessibilityElement(children: .ignore).accessibilityLabel("\(f.title) \(v)")
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
    }

    /// Minus, the number (typed or stepped) and plus on a glass capsule; empty is "Auto".
    private func stepper(_ f: ServerForm.Field) -> some View {
        let number = Binding<String>(get: { ServerForm.string(draft, f.path) }, set: { ServerForm.setInt(&draft, f.path, $0) })
        return HStack(spacing: 0) {
            stepButton("minus", "Decrease \(f.title)") { ServerForm.step(&draft, f, by: -1) }
            ZStack {
                // The prompt of a text field can't be centered, so "Auto" is drawn here while it is empty.
                if number.wrappedValue.isEmpty { Text("Auto").foregroundStyle(.secondary) }
                TextField("", text: number).labelsHidden().textFieldStyle(.plain).accessibilityLabel(f.title).multilineTextAlignment(.center)
            }
            .monospacedDigit().font(TypeScale.bodyStrong).frame(width: 64)
            stepButton("plus", "Increase \(f.title)") { ServerForm.step(&draft, f, by: 1) }
        }
        .pillTrack()
    }

    private func stepButton(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.ink.color).frame(width: 30, height: 24).contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    private func viaMenu(_ via: Binding<Int64?>) -> some View {
        let none: Int64 = -1
        let current = via.wrappedValue
        let title = current.flatMap { id in viaChoices.first { $0.id == id }?.name } ?? (current == nil ? "Directly" : "Unavailable")
        return SelectMenu(title: title, options: [none] + viaChoices.map(\.id), label: { id in id == none ? "Directly" : viaChoices.first { $0.id == id }?.name ?? "" },
                          selected: current ?? none) { via.wrappedValue = $0 == none ? nil : $0 }
            .accessibilityLabel("Connect through")
    }

    /// The protocol; another one keeps what the two have in common and the person fills in the rest.
    private var typeMenu: some View {
        SelectMenu(title: ServerForm.label(kind), options: ServerForm.order, label: { ServerForm.label($0) }, selected: kind) { new in
            guard new != kind else { return }
            draft = ServerForm.converted(draft, to: new)
            kind = new
            if !tabs.contains(tab) { tab = .connection }
        }
        .accessibilityLabel("Protocol")
    }

    private func text(_ f: ServerForm.Field) -> Binding<String> {
        Binding(get: { ServerForm.string(draft, f.path) }, set: { ServerForm.setString(&draft, f.path, $0) })
    }
    private func list(_ f: ServerForm.Field) -> Binding<String> {
        Binding(get: { ServerForm.list(draft, f.path) }, set: { ServerForm.setList(&draft, f.path, $0, ints: f.ints) })
    }
    private func toggle(_ f: ServerForm.Field) -> Binding<Bool> {
        Binding(get: { ServerForm.bool(draft, f.path) }, set: { ServerForm.setBool(&draft, f.path, $0) })
    }
}
