import Design
import SwiftUI

// The look the edit dialogs share (a server's, a subscription's): grouped rows on the sheet's own glass, a hairline
// between rows, a label on the left and its control on the right, and glass capsules for what is typed.

// The dialog is grouped rows on the sheet's own glass: cards with a hairline between rows, a label on the left and its
// control on the right, and flat dark boxes for what is typed. The fills follow the appearance.
func adaptive(dark: Color, light: Color) -> Color {
    Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(light) })
}
enum Flat {
    static let field = adaptive(dark: .black.opacity(0.28), light: .black.opacity(0.05))
    static let edge = adaptive(dark: .white.opacity(0.10), light: .black.opacity(0.12))
    static let card = adaptive(dark: .white.opacity(0.045), light: .black.opacity(0.035))
    static let cardEdge = adaptive(dark: .white.opacity(0.07), light: .black.opacity(0.08))
    static let divider = adaptive(dark: .white.opacity(0.08), light: .black.opacity(0.08))
    static let selected = adaptive(dark: .white.opacity(0.14), light: .white)
    static let radius: CGFloat = 8
    static let cardRadius: CGFloat = 14
    static let note = Font.system(size: 11)
}

extension View {
    /// An input's box: a glass capsule like the app's round buttons.
    func darkBox() -> some View { glassSurface(Capsule()) }

    /// A text field inside it.
    func darkField(mono: Bool = false) -> some View {
        textFieldStyle(.plain).font(mono ? .system(size: 12.5, design: .monospaced) : TypeScale.body)
            .padding(.horizontal, 14).padding(.vertical, 7).darkBox()
    }

    func pillTrack() -> some View { padding(2).glassCapsule() }
}


/// A card of rows: a faint fill and a hairline edge.
struct DialogCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(Flat.card, in: RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous).stroke(Flat.cardEdge, lineWidth: 0.5))
    }
}

struct DialogDivider: View {
    var body: some View { Rectangle().fill(Flat.divider).frame(height: 0.5) }
}

/// A label (and a line under it) on the left, the control on the right.
struct DialogRow<Control: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let control: Control
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle { Text(subtitle).font(Flat.note).foregroundStyle(Palette.inkSecondary.color) }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: subtitle == nil ? 50 : 54)
    }
}

/// A label with room for a field after it (at most 320 pt wide, on the right).
struct DialogInline<Control: View>: View {
    let title: String
    @ViewBuilder let control: Control
    var body: some View {
        HStack(spacing: 14) {
            Text(title).frame(width: 104, alignment: .leading)
            Spacer(minLength: 8)
            control.frame(maxWidth: 320)
        }
        .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 52)
    }
}

/// Small print under a card (`tucked`: close to it).
struct DialogNote: View {
    let text: String
    var tucked = true
    var body: some View {
        Text(text).font(Flat.note).foregroundStyle(Palette.inkSecondary.color).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.top, tucked ? -8 : 0)
    }
}

/// Minus, the number (typed or stepped) and plus on a glass capsule; empty shows `empty`.
struct DialogStepper: View {
    let title: String
    @Binding var value: Int?
    let range: ClosedRange<Int>
    let start: Int
    var step = 1
    var empty = "Auto"

    var body: some View {
        let text = Binding<String>(get: { value.map(String.init) ?? "" }, set: { new in
            let digits = new.filter(\.isNumber)
            value = Int(digits.prefix(9)).map { min(max($0, range.lowerBound), range.upperBound) }
        })
        HStack(spacing: 0) {
            button("minus", "Decrease \(title)") {
                guard let v = value else { return }
                value = v - step < range.lowerBound ? nil : v - step
            }
            ZStack {
                // The prompt of a text field can't be centered, so the empty word is drawn here while it is empty.
                if text.wrappedValue.isEmpty { Text(empty).foregroundStyle(.secondary) }
                TextField("", text: text).labelsHidden().textFieldStyle(.plain).multilineTextAlignment(.center).accessibilityLabel(title)
            }
            .monospacedDigit().font(TypeScale.bodyStrong).frame(width: 64)
            button("plus", "Increase \(title)") { value = value.map { min($0 + step, range.upperBound) } ?? start }
        }
        .pillTrack()
    }

    private func button(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.ink.color).frame(width: 30, height: 24).contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }
}

/// A secret that stays dots until the eye is pressed.
struct SecretField: View {
    let title: String
    @Binding var text: String
    var mono = true
    @State private var shown = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Group {
                    if shown { TextField(title, text: $text) } else { SecureField(title, text: $text) }
                }
                .textFieldStyle(.plain).font(mono ? .system(size: 12.5, design: .monospaced) : TypeScale.body).labelsHidden()
            }
            .padding(.horizontal, 14).padding(.vertical, 7).darkBox()
            Button { shown.toggle() } label: {
                Image(systemName: shown ? "eye.slash" : "eye").font(.system(size: 13, weight: .medium)).roundGlass(32)
            }
            .buttonStyle(.plain).help(shown ? "Hide" : "Show").accessibilityLabel(shown ? "Hide \(title)" : "Show \(title)")
        }
    }
}

/// Why something failed, as a dialog the person can read whole and copy: the message can be long (an error from a provider).
struct FailureNotice: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
}

struct FailureSheet: View {
    @Environment(\.dismiss) private var dismiss
    let notice: FailureNotice
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Palette.danger.color.opacity(0.18))
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.danger.color)
                }
                .frame(width: 44, height: 44).accessibilityHidden(true)
                Text(notice.title).font(TypeScale.title).lineLimit(2)
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 16)
            ScrollView {
                Text(notice.message).font(.system(size: 12.5)).foregroundStyle(Palette.ink.color).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .frame(maxHeight: 200)
            .background(Flat.card, in: RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Flat.cardRadius, style: .continuous).stroke(Flat.cardEdge, lineWidth: 0.5))
            .padding(.horizontal, 22).padding(.bottom, 16)
            Hairline()
            HStack(spacing: 10) {
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(notice.message, forType: .string)
                    copied = true
                }
                .buttonStyle(OutlineButtonStyle())
                Button("Done") { dismiss() }.buttonStyle(SolidButtonStyle()).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22).padding(.vertical, 14)
        }
        .frame(width: 460)
        .font(TypeScale.body)
        .foregroundStyle(Palette.ink.color)
    }
}
