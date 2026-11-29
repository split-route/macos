import SwiftUI

/// A one-line message under a row: what went wrong, or what to know.
public struct NoteLine: View {
    public enum Kind: Sendable { case error, warning }
    let kind: Kind
    let text: String
    public init(_ kind: Kind, _ text: String) { self.kind = kind; self.text = text }

    public var body: some View {
        let tone = kind == .error ? Palette.danger : Palette.warning
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: kind == .error ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11))
            Text(text).font(TypeScale.secondary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(tone.color)
    }
}

/// A settings row: title and description on the left, the control on the right.
public struct FormRow<Control: View>: View {
    let title: String
    let detail: String?
    let error: String?
    let control: Control
    @Environment(\.searchQuery) private var query

    public init(_ title: String, detail: String? = nil, error: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title; self.detail = detail; self.error = error; self.control = control()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .center, spacing: Space.l) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Highlight.attributed(title, query)).font(TypeScale.bodyStrong).foregroundStyle(Palette.ink.color)
                    if let detail, !detail.isEmpty {
                        Text(Highlight.attributed(detail, query)).font(TypeScale.secondary).foregroundStyle(Palette.inkSecondary.color)
                            .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Space.m)
                control
            }
            if let error { NoteLine(.error, error) }
        }
        .padding(.vertical, Space.m).padding(.horizontal, Space.l)
        .preference(key: RowTextsKey.self, value: ["\(title) \(detail ?? "")"])
    }
}

public extension FormRow where Control == EmptyView {
    init(_ title: String, detail: String? = nil, error: String? = nil) {
        self.init(title, detail: detail, error: error) { EmptyView() }
    }
}

/// A row that shows a value instead of a control.
public struct ValueRow: View {
    let title: String
    let value: String
    let detail: String?
    public init(_ title: String, _ value: String, detail: String? = nil) { self.title = title; self.value = value; self.detail = detail }
    public var body: some View {
        FormRow(title, detail: detail) {
            Text(value).font(TypeScale.body).monospacedDigit().foregroundStyle(Palette.inkSecondary.color)
                .textSelection(.enabled).multilineTextAlignment(.trailing)
        }
    }
}

/// The name of a group of rows on a page.
public struct SectionTitle: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text).font(TypeScale.heading).foregroundStyle(Palette.ink.color)
            .padding(.top, Space.m).accessibilityAddTraits(.isHeader)
    }
}

/// How far a page has scrolled.
private struct ScrollOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// A page: header on top, content below, scrolling when it is long. Once it scrolls, a blue Liquid Glass bar floats at the
/// top with the title (and the page's controls) on it. An inner page passes `back` and gets a round back button left of
/// its title.
private struct PageViewportHeightKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

public extension EnvironmentValues {
    /// The height of the page's visible area (the window's content), for a page that wants to fill it.
    var pageViewportHeight: CGFloat {
        get { self[PageViewportHeightKey.self] }
        set { self[PageViewportHeightKey.self] = newValue }
    }
}

private struct PageScrollTargetKey: EnvironmentKey { static let defaultValue: Binding<String?> = .constant(nil) }

public extension EnvironmentValues {
    /// A section (`SettingsSection` title) the page should scroll to when it appears; the page clears it once it has.
    var pageScrollTarget: Binding<String?> {
        get { self[PageScrollTargetKey.self] }
        set { self[PageScrollTargetKey.self] = newValue }
    }
}

/// What a sidebar asks for when the page that is open is chosen again (the id of the top of every `PageScaffold`).
public enum PageScrollTop { public static let id = "pageTop" }

public struct PageScaffold<Trailing: View, Content: View, Footer: View>: View {
    let title: String
    let back: (() -> Void)?
    let trailing: Trailing
    let content: Content
    /// Pinned under the scrolling page (the buttons of an editor); empty for most pages.
    let footer: Footer
    /// False: no title and no floating bar (Home: the page is its own header).
    let titled: Bool
    /// False: the header scrolls away with the page and no floating bar takes over (a page that barely scrolls).
    let floatingBar: Bool
    /// The space above the content; the default is 36 pt. Home sets it to the sidebar panel's own inset so the two tops line up.
    let topInset: CGFloat?
    @State private var scrolled = false
    @Environment(\.pageScrollTarget) private var scrollTarget
    public init(_ title: String, back: (() -> Void)? = nil, titled: Bool = true, floatingBar: Bool = true, topInset: CGFloat? = nil,
                @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.title = title; self.back = back; self.titled = titled; self.floatingBar = floatingBar; self.topInset = topInset; self.trailing = trailing(); self.content = content(); self.footer = footer()
    }
    public var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                scaffold
                footer
            }
            .environment(\.pageViewportHeight, geo.size.height)
        }
    }

    /// The id of the top of the page: the sidebar asks to scroll to it when the page that is open is chosen again.
    static var topID: String { PageScrollTop.id }

    /// Scrolls to the section a button elsewhere asked for, then clears the request. When the page has just appeared it waits for
    /// the layout; a request made while it is showing is done at once.
    private func scrollToTarget(_ proxy: ScrollViewProxy, after delay: TimeInterval) {
        guard let target = scrollTarget.wrappedValue else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(target, anchor: .top) }
            scrollTarget.wrappedValue = nil
        }
    }

    private var scaffold: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    if titled {
                        PageHeader(title, back: back) { trailing }
                            .opacity(scrolled && floatingBar ? 0 : 1).allowsHitTesting(!(scrolled && floatingBar)) // the bar carries them now
                            .animation(.easeOut(duration: 0.18), value: scrolled)
                    }
                    // A section title sits close to its panel; the gap above it separates sections.
                    VStack(alignment: .leading, spacing: Space.s) { content }
                }
                .padding(.horizontal, Space.xl).padding(.bottom, Space.xl)
                .padding(.top, topInset ?? Space.xl + Space.m)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(GeometryReader { g in
                    Color.clear.preference(key: ScrollOffsetKey.self, value: -g.frame(in: .named("page")).minY)
                })
                .id(Self.topID) // the very start of the page, its top margin included, so the page header shows and not the floating bar
            }
            .coordinateSpace(name: "page")
            .onPreferenceChange(ScrollOffsetKey.self) { scrolled = $0 > 16 }
            .modifier(ScrollTracker { scrolled = $0 })
            .scrollIndicators(.never)
            .onAppear { scrollToTarget(proxy, after: 0.3) }
            .onChange(of: scrollTarget.wrappedValue) { _, _ in scrollToTarget(proxy, after: 0) }
            }
            if titled && floatingBar { FloatingBar(title, back: back, visible: scrolled) { trailing } }
        }
    }
}

public extension PageScaffold where Footer == EmptyView {
    init(_ title: String, back: (() -> Void)? = nil, titled: Bool = true, floatingBar: Bool = true, topInset: CGFloat? = nil,
              @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: () -> Content) {
        self.init(title, back: back, titled: titled, floatingBar: floatingBar, topInset: topInset, trailing: trailing, content: content, footer: { EmptyView() })
    }
}

/// A destination chip: a dot in the destination's color, then its name.
public struct DestinationLabel: View {
    let name: String
    let color: Color
    public init(_ name: String, color: Color) { self.name = name; self.color = color }
    public var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(TypeScale.bodyStrong).lineLimit(1)
        }
        .foregroundStyle(Palette.ink.color)
    }
}
