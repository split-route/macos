import AppKit
import Design
import SwiftUI
import UniformTypeIdentifiers

/// How servers are given.
private enum AddServerTab: String, CaseIterable, Identifiable {
    case paste = "Paste", subscription = "Subscription", file = "Import file", manual = "Manual"
    var id: String { rawValue }
}

/// The Add dialog, in the look of the edit dialogs. Paste: share links, a sing-box configuration, a list of them (never a
/// subscription address). Subscription: an address, kept on this Mac, with the options of the edit dialog folded under
/// Advanced. Import file: an OpenVPN profile (which has its own steps), a WireGuard file, a sing-box configuration or a text
/// of links. Manual: a server built by hand, with the same fields as editing one. Nothing is read from the clipboard until
/// the person asks.
struct AddServersSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// Closes this sheet and opens the OpenVPN profile one, with the file already chosen when there is one.
    let openProfile: (URL?) -> Void

    @State private var tab: AddServerTab = .paste
    // Paste
    @State private var text: String
    @State private var pasteDropping = false
    @State private var choosingImage = false
    // Subscription
    @State private var subURL = ""
    @State private var subName = ""
    @State private var subOptions = SubscriptionOptions()
    @State private var advancedOpen = false
    // Import file
    @State private var fileURL: URL?
    @State private var fileText: String?
    @State private var fileError: String?
    @State private var choosing = false
    @State private var dropping = false
    // Manual
    @State private var manualName = ""
    @State private var manualKind = "vless"
    @State private var manualDraft = ServerForm.blank("vless")
    @State private var manualJSONError: String?
    // All
    @State private var working = false
    @State private var error: String?
    @State private var result: AddResult?
    /// Why an add failed or found nothing: a dialog, not a page in this one.
    @State private var failure: FailureNotice?
    @FocusState private var editing: Bool

    private static let maxFile = 4 << 20
    /// Small on the first three tabs, taller only on Manual (the full editor).
    private static let compactHeight: CGFloat = 340
    private static let manualHeight: CGFloat = 440
    private var contentHeight: CGFloat { tab == .manual ? Self.manualHeight : Self.compactHeight }

    /// The initial text and result are for the debug snapshots; the app opens the sheet empty.
    init(openProfile: @escaping (URL?) -> Void, text: String = "", result: AddResult? = nil) {
        self.openProfile = openProfile
        self._text = State(initialValue: text)
        self._result = State(initialValue: result)
    }

    private var pasted: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var subTrimmed: String { subURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// One word that starts with http:// or https://.
    private var pastedAddress: Bool { Fetch.looksLikeURL(pasted) }
    private var isProfile: Bool { tab == .file && fileURL?.pathExtension.lowercased() == "ovpn" }

    private var canAdd: Bool {
        if working { return false }
        switch tab {
        case .paste: return !pasted.isEmpty && !(pastedAddress && pasted.hasPrefix("http://"))
        case .subscription: return subTrimmed.hasPrefix("https://") && subOptions.problem == nil
        case .file: return isProfile || fileText != nil
        case .manual: return manualJSONError == nil
        }
    }

    private var primaryTitle: String {
        switch tab {
        case .paste: return pastedAddress ? "Download and add" : "Add"
        case .file: return isProfile ? "Continue" : "Add"
        case .subscription: return "Download and add"
        case .manual: return "Add server"
        }
    }

    private var subtitle: String {
        switch tab {
        case .paste: return "Paste share links or a configuration."
        case .subscription: return "Add a subscription by its address."
        case .file: return "Import an OpenVPN, WireGuard or sing-box file."
        case .manual: return "Build a server by hand."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 18)
            // The tab bar stays in the layout (hidden while working and on the result); the content height depends only on
            // the tab, so the dialog doesn't change size while working or on the result.
            let showsTabs = result == nil
            SheetTabs(options: AddServerTab.allCases, selection: $tab).frame(maxWidth: 440).frame(maxWidth: .infinity).padding(.bottom, 12)
                .opacity(showsTabs ? 1 : 0).allowsHitTesting(showsTabs && !working).accessibilityHidden(!showsTabs)
            Group {
                if let result { resultView(result) } else { content.disabled(working) }
            }
            .frame(height: contentHeight, alignment: .top)
            Hairline()
            footer.padding(.horizontal, 22).padding(.vertical, 14)
        }
        .frame(width: 620)
        .font(TypeScale.body)
        .foregroundStyle(Palette.ink.color)
        .animation(.easeOut(duration: 0.18), value: tab)
        .onChange(of: tab) { _, _ in error = nil }
        .sheet(item: $failure) { FailureSheet(notice: $0).blurSheet() }
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) { r in
            if case .success(let u) = r { addQR(from: { QRReader.payloads(from: u) }) }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data, .plainText, .json]) { r in
            switch r {
            case .success(let u): load(u)
            case .failure(let e): fileError = e.localizedDescription
            }
        }
    }

    // MARK: Header and footer

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                AccentSurface(RoundedRectangle(cornerRadius: 11, style: .continuous))
                Image(systemName: "shield.lefthalf.filled").font(.system(size: 19, weight: .medium)).foregroundStyle(Color.white)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Add servers").font(TypeScale.title)
                Text(result == nil ? subtitle : "Done").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let error { NoteLine(.error, error) }
            HStack(spacing: 10) {
                Spacer()
                if result != nil {
                    Button("Done") { dismiss() }.buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.buttonStyle(OutlineButtonStyle()).keyboardShortcut(.cancelAction)
                    Button { primary() } label: {
                        // The title stays (hidden) while the progress shows, so the button doesn't change size.
                        Text(primaryTitle).opacity(working ? 0 : 1).overlay { if working { ProgressView().controlSize(.small) } }
                    }
                    .buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction).disabled(!canAdd)
                }
            }
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch tab {
        case .manual:
            ServerEditor(name: $manualName, kind: $manualKind, draft: $manualDraft, jsonError: $manualJSONError, height: contentHeight, pinsTabs: false) { EmptyView() }
        default:
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .paste: pasteTab
                    case .subscription: subscriptionTab
                    default: fileTab
                    }
                }
                .padding(.horizontal, 22).padding(.bottom, 16)
            }
            .frame(height: contentHeight)
        }
    }

    // MARK: Paste

    private var pasteTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineSpacing(5)
                    .scrollContentBackground(.hidden)
                    .focused($editing)
                    .padding(8)
                    .accessibilityLabel("Share links or a configuration")
                if text.isEmpty {
                    // verbatim: Text turns an address in a string into a blue link, and a placeholder is all one color
                    Text(verbatim: "vless://…\nvmess://…\ntrojan://…")
                        .font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Palette.inkSecondary.color.opacity(0.7))
                        .lineSpacing(5).padding(.horizontal, 13).padding(.vertical, 16).allowsHitTesting(false)
                }
            }
            .frame(height: 180)
            .background(pasteDropping ? Accent.color.opacity(0.10) : Flat.card, in: RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous)
                .stroke(editing ? Accent.color.opacity(0.9) : Flat.cardEdge, lineWidth: editing ? 1.5 : 0.5))
            .animation(.easeOut(duration: 0.15), value: editing)
            // A picture with a QR code, or a link, dropped on the box.
            .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $pasteDropping) { providers in dropOnPaste(providers) }
            .onAppear { editing = true }

            // What the text is, under the box.
            if pastedAddress && pasted.hasPrefix("http://") {
                NoteLine(.error, "Subscriptions must use https://, because the address carries your token.")
            } else if let seen = Self.recognized(text) {
                Label(seen, systemImage: "checkmark.circle.fill").font(TypeScale.secondary).foregroundStyle(Palette.success.color).padding(.horizontal, 4).transition(.opacity)
            }
            HStack(spacing: 10) {
                Button { pasteFromClipboard() } label: { Label("Paste from clipboard", systemImage: "doc.on.clipboard") }
                    .buttonStyle(OutlineButtonStyle())
                Button { choosingImage = true } label: { Label("Scan QR image…", systemImage: "qrcode.viewfinder") }
                    .buttonStyle(OutlineButtonStyle())
                Spacer()
            }
            .animation(.easeOut(duration: 0.15), value: Self.recognized(text))
        }
    }

    /// The clipboard's text, or the QR code in an image on it. Read only when the person presses the button.
    private func pasteFromClipboard() {
        if let s = NSPasteboard.general.string(forType: .string) { text = s; error = nil; return }
        addQR(from: { QRReader.payloads(from: .general) })
    }

    /// Adds what the QR codes in a picture say, one per line; says so when there is none.
    private func addQR(from read: @escaping @Sendable () -> [String]) {
        error = nil
        Task {
            let found = await Task.detached { read() }.value
            guard !found.isEmpty else { error = "No QR code found in that picture."; return }
            text = ([text.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty } + found).joined(separator: "\n")
        }
    }

    /// A dropped picture is read for QR codes; a dropped link or text is added as it is.
    private func dropOnPaste(_ providers: [NSItemProvider]) -> Bool {
        guard let p = providers.first else { return false }
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { addQR(from: { QRReader.payloads(from: url) }) }
            }
            return true
        }
        _ = p.loadObject(ofClass: String.self) { s, _ in
            guard let s, !s.isEmpty else { return }
            DispatchQueue.main.async { text = ([text.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty } + [s]).joined(separator: "\n") }
        }
        return true
    }

    /// What the text looks like, said back to the person: a quiet check that the paste worked.
    private static func recognized(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if Fetch.looksLikeURL(t) { return "Looks like subscription url" }
        if t.contains("[Interface]") { return "A WireGuard configuration" }
        let schemes = ["vless://", "vmess://", "trojan://", "ss://", "hysteria2://", "hy2://", "tuic://", "anytls://"]
        let links = t.split(whereSeparator: \.isNewline).filter { l in schemes.contains { l.trimmingCharacters(in: .whitespaces).hasPrefix($0) } }.count
        if links > 0 { return plural(links, "share link") }
        if t.hasPrefix("{") { return "A sing-box configuration" }
        return nil
    }

    // MARK: Subscription

    private var subscriptionTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            DialogCard {
                DialogInline(title: "Name") {
                    TextField("Name", text: $subName, prompt: Text("Optional").foregroundColor(.secondary)).labelsHidden().darkField().accessibilityLabel("Subscription name")
                }
                DialogDivider()
                DialogInline(title: "URL") {
                    TextField("URL", text: $subURL, prompt: Text("https://").foregroundColor(.secondary)).labelsHidden().darkField(mono: true).accessibilityLabel("Subscription address")
                }
            }
            if subTrimmed.hasPrefix("http://") {
                NoteLine(.error, "Subscriptions must use https://, because the address carries your token.")
            } else {
                DialogNote(text: "Without a name, the one after # in the address is used, then the one the provider sends, then its host.")
            }
            DialogCard {
                Button { withAnimation(.easeOut(duration: 0.15)) { advancedOpen.toggle() } } label: {
                    HStack(spacing: 12) {
                        Text("Advanced")
                        Spacer()
                        Text(subOptions == SubscriptionOptions() ? "Default" : "Changed").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.inkSecondary.color)
                            .rotationEffect(.degrees(advancedOpen ? 90 : 0))
                    }
                    .padding(.horizontal, 14).frame(minHeight: 50).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityValue(advancedOpen ? "Expanded" : "Collapsed")
            }
            if advancedOpen { SubscriptionOptionsView(options: $subOptions) }
        }
    }

    // MARK: Import file

    private var fileTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: Space.s) {
                if let url = fileURL {
                    Image(systemName: isProfile ? "lock.shield" : "doc.text").font(.system(size: 30, weight: .light)).foregroundStyle(Accent.color)
                    Text(url.lastPathComponent).font(TypeScale.heading).lineLimit(1).truncationMode(.middle)
                    Text(fileKind).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color).multilineTextAlignment(.center)
                    Button("Choose Another…") { choosing = true }.buttonStyle(OutlineButtonStyle()).padding(.top, 4)
                } else {
                    Image(systemName: "arrow.down.doc").font(.system(size: 30, weight: .light)).foregroundStyle(dropping ? Accent.color : Palette.inkSecondary.color)
                    Text("Drop a file here").font(TypeScale.heading)
                    Text("OpenVPN, WireGuard or sing-box files, or a list of links")
                        .font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color).multilineTextAlignment(.center)
                    Button("Choose File…") { choosing = true }.buttonStyle(OutlineButtonStyle()).padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 250)
            .padding(Space.l)
            .background(dropping ? Accent.color.opacity(0.10) : Flat.card, in: RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous)
                .strokeBorder(dropping ? Accent.color : Flat.cardEdge, style: StrokeStyle(lineWidth: 1.5, dash: fileURL == nil ? [6, 5] : [])))
            .animation(.easeOut(duration: 0.15), value: dropping)
            .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
                guard let p = providers.first else { return false }
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { load(url) } }
                }
                return true
            }
            if let fileError { NoteLine(.error, fileError) }
        }
    }

    /// What the chosen file is, said back.
    private var fileKind: String {
        if isProfile { return "An OpenVPN profile. The next step asks for its name and sign-in." }
        let t = fileText ?? ""
        if t.contains("[Interface]") { return "A WireGuard configuration" }
        return Self.recognized(t) ?? "A file of servers"
    }

    private func load(_ url: URL) {
        fileError = nil
        fileText = nil
        fileURL = url
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.pathExtension.lowercased() == "ovpn" { return } // read by the OpenVPN steps
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= Self.maxFile else {
            fileError = "This file is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)); the limit is 4 MB."
            return
        }
        guard let data = try? Data(contentsOf: url), let s = String(data: data, encoding: .utf8) else {
            fileError = "This isn't a text file (UTF-8)."
            return
        }
        fileText = s
    }

    // MARK: Result

    @ViewBuilder private func resultView(_ r: AddResult) -> some View {
        let skipped = r.skipped ?? []
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(r.added == 0 ? "Nothing was added" : "Added \(plural(r.added, "server"))").font(TypeScale.heading)
                Text(summary(r, skipped: skipped.count)).font(TypeScale.secondary)
                    .foregroundStyle(Palette.inkSecondary.color).fixedSize(horizontal: false, vertical: true)
            }
            if !skipped.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.s) {
                        ForEach(skipped) { s in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(s.label).font(TypeScale.bodyStrong).lineLimit(1)
                                Text(s.reason).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
                .frame(maxHeight: 220)
                .background(Flat.card, in: RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous).stroke(Flat.cardEdge, lineWidth: 0.5))
            }
        }
        .padding(.horizontal, 22).padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func summary(_ r: AddResult, skipped: Int) -> String {
        var parts: [String] = []
        if let g = r.group { parts.append("They are in the group “\(g)”.") }
        if skipped > 0 {
            parts.append(r.added == 0 ? "\(plural(skipped, "link")) couldn't be used:" : "\(plural(skipped, "link")) were skipped:")
        } else if r.added > 0 {
            parts.append("Connect one from the list.")
        }
        return parts.joined(separator: " ")
    }

    // MARK: Action

    private func primary() {
        if isProfile { openProfile(fileURL); return }
        Task { await add() }
    }

    private func add() async {
        error = nil
        working = true
        defer { working = false }
        switch tab {
        case .paste:
            // An address pasted here is a subscription too, added under the name its address or provider gives.
            report(pastedAddress ? await model.addTunnels(text: nil, url: pasted, name: nil)
                                 : await model.addTunnels(text: pasted, url: nil, name: nil, allowAddress: false))
        case .subscription:
            report(await model.addTunnels(text: nil, url: subTrimmed, name: subName.trimmingCharacters(in: .whitespaces), options: subOptions))
        case .file:
            report(await model.addTunnels(text: fileText, url: nil, name: nil, allowAddress: false, singleName: fileURL?.deletingPathExtension().lastPathComponent))
        case .manual:
            var name = manualName.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { name = ServerForm.string(manualDraft, ["server"]).nilIfEmpty ?? ServerForm.string(manualDraft, ["peers", "0", "address"]).nilIfEmpty ?? ServerForm.label(manualKind) }
            error = await model.addManualServer(name: name, kind: manualKind, options: manualDraft)
            if error == nil { dismiss() }
        }
    }

    private func report(_ r: Result<AddResult, Error>) {
        switch r {
        case .success(let res):
            if res.added > 0 { result = res; return }
            let what = (tab == .subscription || (tab == .paste && pastedAddress)) ? "this subscription url" : tab == .file ? "this file" : "what you pasted"
            failure = FailureNotice(title: "Nothing was added", message: "No valid link found in \(what).")
        case .failure(let e):
            failure = FailureNotice(title: "Couldn't add servers", message: e.localizedDescription)
        }
    }
}
