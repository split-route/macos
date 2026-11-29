import Design
import SwiftUI

/// Edits a subscription, in the look of a server's dialog: its name and address, how it asks its provider and what it keeps
/// of the answer (a filter on names, a maximum, settings forced on every server), and Remove. The options apply at every
/// update; saving them updates the subscription now.
struct SubscriptionEditSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let subscription: Subscription
    @State private var name = ""
    @State private var url = ""
    @State private var savedURL: String? // nil while it is being read
    @State private var options = SubscriptionOptions()
    @State private var savedOptions = SubscriptionOptions()
    @State private var error: String?
    @State private var working = false
    @State private var confirmRemove = false
    /// What the green line says for a few seconds after an update or a test of unsaved settings.
    @State private var flash: String?
    @State private var failure: FailureNotice?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var optionsChanged: Bool { options != savedOptions }
    private var changed: Bool {
        guard let savedURL else { return false }
        return trimmedName != subscription.name || trimmedURL != savedURL || optionsChanged
    }
    private var canSave: Bool { changed && !trimmedName.isEmpty && !trimmedURL.isEmpty && !working && options.problem == nil && !trimmedURL.hasPrefix("http://") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { form }
                    .padding(.horizontal, 22).padding(.bottom, 16)
            }
            .frame(height: 430)
            Hairline()
            footer.padding(.horizontal, 22).padding(.vertical, 14)
        }
        .frame(width: 620)
        .font(TypeScale.body)
        .foregroundStyle(Palette.ink.color)
        .task {
            name = subscription.name
            options = model.subscriptionOptions(subscription.name)
            savedOptions = options
            switch await model.groupURL(subscription.name) {
            case .success(let u): url = u; savedURL = u
            case .failure(let e): error = e.localizedDescription
            }
        }
        .sheet(item: $failure) { FailureSheet(notice: $0).blurSheet() }
        .confirmationDialog("Remove \(subscription.name)?", isPresented: $confirmRemove) {
            Button("Remove subscription", role: .destructive) { Task { await remove() } }
        } message: {
            Text("Its \(plural(subscription.tunnels, "server")) and the saved address are deleted. A rule that uses one of them must be moved to another server first.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                AccentSurface(RoundedRectangle(cornerRadius: 11, style: .continuous))
                Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 18, weight: .medium)).foregroundStyle(Color.white)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(trimmedName.isEmpty ? subscription.name : trimmedName).font(TypeScale.title).lineLimit(1)
                HStack(spacing: 14) {
                    Text(subtitle).lineLimit(1)
                    if let flash {
                        HStack(spacing: 3) {
                            Circle().fill(Palette.success.color).frame(width: 7, height: 7)
                            Text(flash)
                        }
                        .transition(.opacity)
                    }
                }
                .font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
            }
            Spacer(minLength: 12)
            let updating = model.updatingGroups.contains(subscription.name)
            Button { Task { await update() } } label: {
                Group {
                    if updating { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .medium)) }
                }
                .roundGlass(34)
            }
            .buttonStyle(.plain).disabled(updating || working || savedURL == nil || trimmedURL.isEmpty || trimmedURL.hasPrefix("http://") || options.problem != nil)
            .help(changed ? "Test the update with these settings. Nothing is saved." : "Download this subscription again").accessibilityLabel(changed ? "Test update" : "Update")
        }
    }

    /// The subscription as it is now: an update here changes its count and its time under the name.
    private var live: Subscription { (model.tunnelList?.subscriptions ?? []).first { $0.name == subscription.name } ?? subscription }

    /// "15 servers · updated 2 hours ago".
    private var subtitle: String {
        var parts = [plural(live.tunnels, "server")]
        if let d = parseGoTime(live.updatedAt) { parts.append("updated \(relative(d))") }
        return parts.joined(separator: " · ")
    }

    /// Downloads it again: a green "Updated!" for a few seconds when it worked, a dialog with the reason when it didn't.
    private func update() async {
        let name = subscription.name
        if changed {
            // The settings on screen aren't saved: download with them and say what would come, without changing a server.
            working = true
            defer { working = false }
            do {
                let r = try await model.previewGroup(name, url: trimmedURL != savedURL ? trimmedURL : nil, options: options)
                await show(r.kept == r.offered ? "Works: \(plural(r.kept, "server"))" : "Works: keeps \(r.kept) of \(r.offered)")
            } catch {
                failure = FailureNotice(title: "Couldn't update", message: error.localizedDescription)
            }
            return
        }
        await model.updateGroup(name)
        if let why = model.error("group:\(name)") {
            failure = FailureNotice(title: "Couldn't update \(name)", message: why)
            return
        }
        await show("Updated!")
    }

    private func show(_ text: String) async {
        withAnimation { flash = text }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        withAnimation { flash = nil }
    }

    // MARK: Form

    @ViewBuilder private var form: some View {
        DialogCard {
            DialogInline(title: "Name") {
                TextField("Name", text: $name, prompt: Text("Subscription").foregroundColor(.secondary)).labelsHidden().darkField().accessibilityLabel("Name")
            }
            DialogDivider()
            DialogInline(title: "URL") {
                TextField("URL", text: $url, prompt: Text(savedURL == nil ? "Reading…" : "https://").foregroundColor(.secondary)).labelsHidden().darkField(mono: true).disabled(savedURL == nil).accessibilityLabel("Subscription address")
            }
        }
        if trimmedURL.hasPrefix("http://") {
            NoteLine(.error, "Subscriptions must use https://, because the address carries your token.")
        }

        SubscriptionOptionsView(options: $options)

        if let error { NoteLine(.error, error) }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(alignment: .center, spacing: 10) {
            Button { confirmRemove = true } label: { Label("Remove", systemImage: "trash") }
                .buttonStyle(.plain).font(TypeScale.bodyStrong).foregroundStyle(Palette.danger.color).padding(.vertical, 6).contentShape(Rectangle())
                .disabled(working)
            Spacer()
            if optionsChanged { Text("Saving updates it now").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color) }
            else if changed { Text("Unsaved changes").font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color) }
            Button("Cancel") { dismiss() }.buttonStyle(OutlineButtonStyle()).keyboardShortcut(.cancelAction)
            Button("Save") { Task { await save() } }
                .buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction).disabled(!canSave)
        }
    }

    // MARK: Actions

    private func save() async {
        working = true
        defer { working = false }
        error = await model.editGroup(subscription.name,
                                      newName: trimmedName != subscription.name ? trimmedName : nil,
                                      url: trimmedURL != savedURL ? trimmedURL : nil,
                                      options: optionsChanged ? options : nil)
        if error == nil { dismiss() }
    }

    private func remove() async {
        working = true
        defer { working = false }
        error = await model.removeGroup(subscription.name)
        if error == nil { dismiss() }
    }
}

/// The options of a subscription as cards: how it asks its provider, what it keeps of the answer and what it forces on
/// every server. The edit dialog shows them; the Add dialog folds them under Advanced.
struct SubscriptionOptionsView: View {
    @Binding var options: SubscriptionOptions

    var body: some View {
        DialogCard {
            DialogInline(title: "User agent") {
                TextField("User agent", text: $options.userAgent, prompt: Text("The app's own").foregroundColor(.secondary)).labelsHidden().darkField(mono: true)
            }
            DialogDivider()
            DialogRow(title: "Maximum servers") {
                DialogStepper(title: "Maximum servers", value: maximum, range: 1...10000, start: 50, step: 10, empty: "All")
            }
        }
        DialogNote(text: "Some panels send another format to another client. The maximum keeps the first servers the filter lets through.")

        DialogCard {
            DialogRow(title: "UDP relay") { popup("UDP relay", $options.udpRelay) }
            DialogDivider()
            DialogRow(title: "Allow insecure certificate") { popup("Allow insecure certificate", $options.allowInsecure) }
            DialogDivider()
            DialogRow(title: "TCP Fast Open") { popup("TCP Fast Open", $options.tcpFastOpen) }
        }
        DialogNote(text: "Forced on every server at each update, where its protocol has the setting. Default leaves what the provider sent. Allowing insecure certificates lets anyone on the path read the traffic.")

        DialogCard {
            DialogInline(title: "Keep names") {
                TextField("Keep names", text: $options.include, prompt: Text("Every name").foregroundColor(.secondary)).labelsHidden().darkField(mono: true)
            }
            DialogDivider()
            DialogInline(title: "Drop names") {
                TextField("Drop names", text: $options.exclude, prompt: Text("None").foregroundColor(.secondary)).labelsHidden().darkField(mono: true)
            }
        }
        if let why = options.problem { NoteLine(.error, why) }
        else { DialogNote(text: "Case-insensitive regular expressions on the servers' names, for example DE|NL to keep two countries. A server that doesn't match isn't kept.") }

    }

    private var maximum: Binding<Int?> {
        Binding(get: { options.maxServers > 0 ? options.maxServers : nil }, set: { options.maxServers = $0 ?? 0 })
    }

    private func popup(_ title: String, _ value: Binding<Forced>) -> some View {
        SelectMenu(title: value.wrappedValue.title, options: Forced.allCases, label: \.title, selected: value.wrappedValue) { value.wrappedValue = $0 }
            .accessibilityLabel(title)
    }

}
