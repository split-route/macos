import AppKit
import Design
import SwiftUI

/// The row on every settings page: a title with a gray description on the left,
/// the control on the right, the daemon's error under both. The settings look
/// is set here, so pages don't style rows themselves.
struct SettingRow<Control: View>: View {
    let title: String
    var description: String?
    var error: String?
    let control: Control

    init(_ title: String, description: String? = nil, error: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.description = description
        self.error = error
        self.control = control()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let description, !description.isEmpty {
                        Text(description)
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                control
            }
            if let error { ErrorText(error) }
        }
        .padding(.vertical, 4)
    }
}

extension SettingRow where Control == EmptyView {
    init(_ title: String, description: String? = nil, error: String? = nil) {
        self.init(title, description: description, error: error) { EmptyView() }
    }
}

struct ErrorText: View {
    let message: String
    init(_ message: String) { self.message = message }

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct WarningText: View {
    let message: String
    init(_ message: String) { self.message = message }

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline)
            .foregroundStyle(.orange)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Direct / Block / Tunnel, applied as soon as it changes. For Tunnel a second
/// menu picks which one: the default tunnel (the first connected) or a named one.
struct ActionPicker: View {
    let action: Action
    var tunnel: String?
    var tunnels: [String] = []
    let set: (Action, String?) -> Void

    var body: some View {
        HStack(spacing: 6) {
            SelectMenu(title: action.label, options: Action.allCases, label: \.label, selected: action) {
                if $0 != action { set($0, nil) }
            }
            if action == .tunnel, !tunnels.isEmpty || tunnel != nil {
                // "" is the default tunnel. A named tunnel is always an option, even if it's missing from the list.
                let options = [""] + (tunnel.map { n in tunnels.contains(n) ? tunnels : tunnels + [n] } ?? tunnels)
                SelectMenu(title: tunnel ?? "Default server", options: options,
                           label: { $0.isEmpty ? "Default server" : $0 }, selected: tunnel ?? "") {
                    set(.tunnel, $0.isEmpty ? nil : $0)
                }
            }
        }
    }
}

/// A Raycast-style select: the value and a chevron as plain text, no bezel,
/// opening a popover. Lists longer than 8 get a search field.
struct SelectMenu<Value: Hashable>: View {
    let title: String
    let options: [Value]
    let label: (Value) -> String
    var selected: Value?
    /// A colored dot before each option and before the title.
    var dot: ((Value) -> Color)?
    /// A group title above the first visible option of each group; nil: no group.
    var group: ((Value) -> String?)?
    /// The title is one line, cut with … beyond this width: a long server name never makes its row wrap.
    var maxTitleWidth: CGFloat? = 200
    /// Smaller text and chevron, for the menu bar panel.
    var compact = false
    /// Opens the same list from another control (a round toolbar button, say) instead of the title and chevron.
    var customLabel: AnyView?
    /// false: the selected option has no checkmark at its end (its dot says it); the title keeps no dot when `titleDot` is false.
    var checkmark = true
    var titleDot = true
    /// A symbol in the dot's place for some options (a plus for "New…").
    var symbol: ((Value) -> String?)?
    /// Icon buttons at the end of an option's row (rename, delete); the second argument closes the list.
    var accessory: ((Value, @escaping () -> Void) -> AnyView?)?
    let onSelect: (Value) -> Void

    @State private var open = false
    @State private var query = ""
    @State private var highlighted: Int? // index into matches, moved by arrow keys and the pointer
    @State private var keyMonitor: Any?
    private var searchable: Bool { options.count > 8 }

    var body: some View {
        Button { open.toggle() } label: {
            if let customLabel { customLabel } else { titleLabel }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) { list }
    }

    private var titleLabel: some View {
        HStack(spacing: 6) {
            if titleDot, let dot, let selected { Circle().fill(dot(selected)).frame(width: compact ? 7 : 8, height: compact ? 7 : 8) }
            titleText
            // The arrow points down and turns up while the list is open.
            Image(systemName: "chevron.down")
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(open ? 180 : 0))
                .animation(.easeOut(duration: 0.15), value: open)
        }
        .padding(.horizontal, compact ? 10 : 13)
        .padding(.vertical, compact ? 4 : 6)
        .glassCapsule()
        .contentShape(Capsule())
    }

    /// One line that hugs its text, cut with … only when it would be wider than `maxTitleWidth`. (A frame with a maximum
    /// would grow to the maximum and leave a gap between the dot and the words.)
    @ViewBuilder private var titleText: some View {
        let text = Text(title).font(compact ? TypeScale.secondary : TypeScale.body).lineLimit(1)
        if let max = maxTitleWidth, Self.estimatedWidth(title) > max {
            // Flexible, and the first to give: when the row is short of room it is this name that is cut, not its neighbors.
            text.truncationMode(.tail).frame(maxWidth: max, alignment: .leading).layoutPriority(-1)
        } else {
            text.fixedSize()
        }
    }

    private static func estimatedWidth(_ s: String) -> CGFloat {
        let font = NSFont(name: "Inter", size: 13.5) ?? NSFont.systemFont(ofSize: 13.5)
        return (s as NSString).size(withAttributes: [.font: font]).width
    }

    private var matches: [Value] {
        let q = query.trimmingCharacters(in: .whitespaces)
        // A group's title matches too, so typing a subscription's name lists its servers.
        return q.isEmpty ? options : options.filter { label($0).localizedCaseInsensitiveContains(q) || (group?($0)?.localizedCaseInsensitiveContains(q) ?? false) }
    }

    private func pick(_ v: Value) {
        open = false
        query = ""
        onSelect(v)
    }

    private var rows: some View {
        VStack(spacing: 4) {
            if matches.isEmpty {
                Text("No matches").foregroundStyle(.secondary).padding(12)
            }
            ForEach(Array(matches.enumerated()), id: \.element) { i, v in
                if let g = group?(v), i == 0 || group?(matches[i - 1]) != g {
                    Text(g).font(TypeScale.secondary.weight(.semibold)).foregroundStyle(Palette.inkSecondary.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.top, i == 0 ? 2 : 10).padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                }
                MenuRow(text: label(v), dot: dot?(v), symbol: symbol?(v), checked: checkmark && v == selected, highlighted: highlighted == i,
                        accessory: accessory?(v) { open = false }, hover: { if $0 { highlighted = i } }) { pick(v) }
                    .id(v)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    /// Up/Down move the highlight, Return picks it. A local monitor works on
    /// macOS 13 (onKeyPress is 14+) and sees keys even while the search field
    /// has focus; only these keys are taken, the rest go to the field.
    private func installKeys() {
        highlighted = matches.firstIndex { $0 == selected } ?? 0
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let n = matches.count
            switch e.keyCode {
            case 125: // down
                if n > 0 { highlighted = min((highlighted ?? -1) + 1, n - 1) }
            case 126: // up
                if n > 0 { highlighted = max((highlighted ?? n) - 1, 0) }
            case 36, 76: // return, enter
                if let i = highlighted, i < n { pick(matches[i]) }
            default:
                return e
            }
            return nil
        }
    }

    private func removeKeys() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    @ViewBuilder private var list: some View {
        if searchable {
            VStack(spacing: 0) {
                TextField("Search…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .onChange(of: query) { highlighted = matches.isEmpty ? nil : 0 }
                Divider()
                ScrollViewReader { proxy in
                    ScrollView { rows }
                        .frame(maxHeight: 360)
                        .onChange(of: highlighted) { _, i in
                            if let i, i < matches.count { proxy.scrollTo(matches[i]) }
                        }
                }
            }
            .frame(width: 300)
            .onAppear(perform: installKeys)
            .onDisappear(perform: removeKeys)
        } else {
            rows.frame(minWidth: 200)
                .onAppear(perform: installKeys)
                .onDisappear(perform: removeKeys)
        }
    }
}

/// A row in SelectMenu's popover; highlighted by the pointer or arrow keys, like a menu item.
private struct MenuRow: View {
    let text: String
    var dot: Color?
    var symbol: String?
    let checked: Bool
    let highlighted: Bool
    var accessory: AnyView?
    let hover: (Bool) -> Void
    let action: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: action) {
                HStack(spacing: 10) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .bold)).frame(width: 9, height: 9) }
                    else if let dot { Circle().fill(dot).frame(width: 9, height: 9) }
                    Text(text).font(.system(size: 14))
                    Spacer(minLength: 8)
                    if checked { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Accent.color) }
                }
                .padding(.leading, 12).padding(.trailing, accessory == nil ? 12 : 4)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let accessory { accessory.padding(.trailing, 8) }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(highlighted ? 0.1 : 0)))
        .onHover(perform: hover)
    }
}

/// A small icon button for row actions.
struct RowButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
    }
}

extension View {
    /// Liquid Glass on macOS 26+, the classic prominent style before.
    @ViewBuilder func prominent() -> some View {
        if #available(macOS 26, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }
}

/// Go's time.Time in JSON (RFC 3339, with or without fractional seconds).
/// The zero time ("0001-01-01T00:00:00Z") is nil.
func parseGoTime(_ s: String?) -> Date? {
    guard let s, !s.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var d = f.date(from: s)
    if d == nil {
        f.formatOptions = [.withInternetDateTime]
        d = f.date(from: s)
    }
    guard let d, d > Date(timeIntervalSince1970: 0) else { return nil }
    return d
}

/// "2 hours ago", "in 3 days"; "just now" within a few seconds either way (a stamp made a moment ago can read as a moment ahead).
func relative(_ d: Date, now: Date = Date()) -> String {
    if abs(d.timeIntervalSince(now)) < 5 { return "just now" }
    return RelativeDateTimeFormatter().localizedString(for: d, relativeTo: now)
}

func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
    "\(n.grouped) \(n == 1 ? one : (many ?? one + "s"))"
}

extension Int {
    /// Digit grouping per System Settings > Language & Region, including custom
    /// separators. `formatted()` ignores those overrides (it would show 1.928 in a
    /// region that defaults to dots even when the user chose commas); NumberFormatter
    /// honors them.
    var grouped: String { Self.formatter.string(from: NSNumber(value: self)) ?? String(self) }

    private static let formatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = .autoupdatingCurrent
        return f
    }()
}

/// The icon of a card with a switch: lit (the accent gradient with a glow) while on, grey while off, and the symbol turns
/// into the other one when the switch moves. `whiteInside` is for a symbol with a body and a mark in it (a shield and its check).
struct SwitchIcon: View {
    let on: Bool
    let onSymbol: String
    let offSymbol: String
    var whiteInside = false
    var size: CGFloat = 34

    var body: some View {
        let lit: AnyShapeStyle = AnyShapeStyle(Accent.gradient)
        let grey: AnyShapeStyle = AnyShapeStyle(Palette.inkSecondary.color)
        Image(systemName: on ? onSymbol : offSymbol)
            .font(.system(size: size, weight: .regular))
            .symbolRenderingMode(.palette)
            .foregroundStyle(on ? (whiteInside ? AnyShapeStyle(Color.white) : lit) : grey, on ? lit : grey)
            .shadow(color: on ? Accent.glow : .clear, radius: 6)
            .contentTransition(.symbolEffect(.replace))
            .animation(.easeOut(duration: 0.25), value: on)
            .accessibilityHidden(true)
    }
}
