import AppKit
import Design
import SwiftUI

/// Settings > About: the app's version, updates and credits.
struct AboutSettingsPage: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var updater: AppUpdater
    @AppStorage(Prefs.autoCheckUpdates) private var autoCheck = true
    @AppStorage(Prefs.autoDownloadUpdates) private var autoDownload = true

    var body: some View {
        SettingsPage("About") {
            if model.status == nil { ServiceUnavailable() }
            about
        }
        .confirmationDialog("Install Splitroute \(updater.stagedUpdate ?? "")?", isPresented: $updater.confirmingInstall) {
            Button("Install and Restart") { updater.installUpdate() }
        } message: {
            Text("Splitroute quits and opens again. The connection stays on, but may drop for a few seconds while the service restarts."
                 + (model.killSwitchOn && model.vpnOn ? " The kill switch is on, so the network stays blocked until the new version has reconnected." : ""))
        }
    }

    /// The newer version: where it is (not downloaded, downloading with its percentage, ready), and the button for the next step.
    private func newVersionRow(_ r: AppUpdate.Release) -> some View {
        let blocked = updater.updateBlockedReason
        let ready = updater.stagedUpdate == r.version
        var detail = "Not downloaded yet."
        var detailColor = Palette.inkSecondary.color
        if case .failed(let why)? = updater.updateDownload { (detail, detailColor) = (why, Palette.danger.color) }
        else if case .running(let p)? = updater.updateDownload { detail = "Downloading… " + (p.map { "\(Int($0 * 100))%" } ?? "") }
        else if ready { detail = "Downloaded and verified." }
        else if let blocked { detail = blocked } else if r.zip == nil { detail = "This release has no app archive to download." }
        return HStack(alignment: .center, spacing: Space.l) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle().fill(Palette.success.color).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(ready ? "\(r.version) is ready to install" : "\(r.version) is available").font(TypeScale.bodyStrong).foregroundStyle(Palette.success.color)
                }
                Text(detail).font(TypeScale.secondary).foregroundStyle(detailColor).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.m)
            // One height for every state (a button, a progress bar): the row doesn't jump when the download starts.
            HStack(spacing: Space.m) {
                if case .running(let p)? = updater.updateDownload {
                    HStack(spacing: Space.s) {
                        if let p { ProgressView(value: p).frame(width: 120) } else { ProgressView().controlSize(.small) }
                        Text(p.map { "\(Int($0 * 100))%" } ?? "").font(TypeScale.secondary).monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                } else {
                    if blocked != nil || r.zip == nil {
                        // Nothing to download here: the release page is the way to update.
                        Link("Open release page", destination: r.page).font(TypeScale.bodyStrong)
                    } else if ready {
                        Button("Install…") { updater.confirmingInstall = true }.buttonStyle(SolidButtonStyle())
                    } else {
                        Button("Download") { Task { await updater.downloadUpdate() } }.buttonStyle(SolidButtonStyle())
                    }
                }
            }
            .frame(height: 40)
        }
        .padding(.vertical, Space.m).padding(.horizontal, Space.l)
    }

    /// What the last check came to, beside its button: green for up to date, red for a failure.
    private var checkResult: (text: String, color: Color)? {
        guard let n = updater.updateCheckNote else { return nil }
        if n.hasPrefix("Couldn't") { return (n, Palette.danger.color) }
        return (n, n == "Splitroute is up to date." ? Palette.success.color : Palette.inkSecondary.color)
    }

    // MARK: About

    @ViewBuilder private var about: some View {
        SettingsSection("About") {
            FormRow("Version", detail: AppModel.appVersion + (model.status.map { $0.version != AppModel.appVersion ? ", service \($0.version)" : "" } ?? "")) {
                HStack(spacing: Space.m) {
                    if let r = checkResult {
                        Text(r.text).font(TypeScale.secondary).foregroundStyle(r.color).lineLimit(2).multilineTextAlignment(.trailing)
                            .frame(maxWidth: 280, alignment: .trailing).help(r.text)
                    }
                    if updater.checkingUpdate { ProgressView().controlSize(.small) }
                    Button("Check for updates") { Task { await updater.checkForUpdate(manual: true) } }
                        .buttonStyle(OutlineButtonStyle()).disabled(updater.checkingUpdate)
                }
            }
            if let r = updater.newerRelease {
                Hairline()
                newVersionRow(r)
            }
            Hairline()
            FormRow("Check for updates automatically", detail: "Asks GitHub once a day.") {
                settingsSwitch("Check for updates automatically", isOn: Binding(get: { autoCheck }, set: { on in
                    autoCheck = on
                    if on { Task { await updater.checkForUpdate(manual: false) } } else { updater.forgetRelease() }
                }))
            }
            Hairline()
            FormRow("Download updates automatically", detail: "Have new versions ready to install. Nothing installs without you.") {
                settingsSwitch("Download updates automatically", isOn: $autoDownload).disabled(!autoCheck)
            }
            Hairline()
            FormRow("Country data", detail: "Server flags use IP to Country Lite by DB-IP.com (CC BY 4.0).") {
                Link("db-ip.com", destination: URL(string: "https://db-ip.com")!).font(TypeScale.bodyStrong)
            }
        }
    }
}
