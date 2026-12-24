import FTPCore
import SwiftUI

/// A color with the variants the interface needs. Every kind of connection has its own, and everything that belongs to it wears it.
struct Tone: Hashable {
    /// Dark enough for white text on top.
    let base: Int
    /// For symbols and text in dark mode, on a dark background.
    let bright: Int
    init(_ base: Int, _ bright: Int) { self.base = base; self.bright = bright }

    var color: Color { Color(nsColor: Self.rgb(base)) }
    /// For symbols and text on the window's own background.
    var ink: Color { Color(nsColor: NSColor(name: nil) { [base, bright] a in Self.rgb(a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? bright : base) }) }
    var fill: LinearGradient { LinearGradient(colors: [color, Color(nsColor: Self.rgb(base, toward: 0, 0.2))], startPoint: .top, endPoint: .bottom) }
    /// Livelier, for symbols only: white text would be hard to read on it.
    var badge: LinearGradient { LinearGradient(colors: [Color(nsColor: Self.rgb(base, toward: 1, 0.2)), color], startPoint: .topLeading, endPoint: .bottomTrailing) }
    /// For large symbols without a tile behind them.
    var icon: LinearGradient { LinearGradient(colors: [vivid(1.55), vivid(1.2)], startPoint: .top, endPoint: .bottom) }
    private func vivid(_ by: CGFloat) -> Color {
        let c = Self.rgb(base)
        return Color(nsColor: NSColor(colorSpace: .sRGB, hue: c.hueComponent, saturation: c.saturationComponent * 0.88, brightness: min(1, c.brightnessComponent * by), alpha: 1))
    }

    private static func rgb(_ v: Int, toward: CGFloat = 0, _ by: CGFloat = 0) -> NSColor {
        func part(_ shift: Int) -> CGFloat { let c = CGFloat(v >> shift & 255) / 255; return c + (toward - c) * by }
        return NSColor(srgbRed: part(16), green: part(8), blue: part(0), alpha: 1)
    }

    static let blue = Tone(0x135CC5, 0x80B8FF), violet = Tone(0x5E3BC5, 0xBCABFF), purple = Tone(0x832CB1, 0xDFA7FB), pink = Tone(0xB22373, 0xFF9ACD)
    static let red = Tone(0xB72626, 0xFF9595), orange = Tone(0xA74300, 0xFFB370), gold = Tone(0x825300, 0xF4C863), green = Tone(0x186F31, 0x7BDE98)
    static let teal = Tone(0x0A6A74, 0x70D8E1), cyan = Tone(0x006690, 0x78D2F6), indigo = Tone(0x3648BD, 0xA9B6FF), brown = Tone(0x7E4426, 0xE4AC8C), gray = Tone(0x535B68, 0xB3BBC8)
}

extension ServerKind {
    var tone: Tone {
        switch self {
        case .sftp: .violet
        case .ftp: .blue
        case .webdav: .purple
        case .s3: .orange
        case .azure: .cyan
        case .googleDrive: .green
        case .dropbox: .indigo
        case .oneDrive: .blue
        case .sharePoint: .teal
        case .box: .brown
        case .mac: .pink
        case .evidence: .gold
        }
    }
}
extension Pane {
    var tone: Tone { switch location { case .nowhere: .indigo; case .mac: .teal; case .server(let l): l.server.kind.tone } }
    var symbol: String { switch location { case .nowhere: "square.grid.2x2"; case .mac: "laptopcomputer"; case .server(let l): l.server.kind.symbol } }
}

/// A white symbol on a colored tile.
struct Badge: View {
    let symbol: String, tone: Tone
    var size: CGFloat = 20
    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white).frame(width: size, height: size)
            .background(tone.badge, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)).accessibilityHidden(true)
    }
}

/// The main thing to do: solid color.
struct FilledButton: ButtonStyle {
    var tone = Tone.blue
    func makeBody(configuration c: Configuration) -> some View { Pressable(configuration: c, tone: tone, filled: true) }
}
/// Everything else: a wash of color.
struct SoftButton: ButtonStyle {
    var tone = Tone.blue
    func makeBody(configuration c: Configuration) -> some View { Pressable(configuration: c, tone: tone, filled: false) }
}
extension ButtonStyle where Self == FilledButton { static func filled(_ t: Tone) -> FilledButton { FilledButton(tone: t) } }
extension ButtonStyle where Self == SoftButton { static func soft(_ t: Tone) -> SoftButton { SoftButton(tone: t) } }

private struct Pressable: View {
    let configuration: ButtonStyleConfiguration, tone: Tone, filled: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var size
    @State private var hovers = false
    var body: some View {
        let small = size == .small || size == .mini
        configuration.label.lineLimit(1).fontWeight(filled ? .semibold : .medium).font(small ? .callout : .body)
            .foregroundStyle(!isEnabled ? AnyShapeStyle(.tertiary) : filled ? AnyShapeStyle(.white) : AnyShapeStyle(tone.ink))
            .padding(.horizontal, small ? 9 : 13).padding(.vertical, small ? 3 : 5)
            .background { if !isEnabled { Capsule().fill(.quaternary.opacity(0.5)) } else if filled { Capsule().fill(tone.fill) } else { Capsule().fill(tone.ink.opacity(hovers ? 0.2 : 0.1)) } }
            .brightness(!isEnabled ? 0 : configuration.isPressed ? -0.1 : filled && hovers ? 0.05 : 0)
            .contentShape(Capsule()).onHover { hovers = $0 }
    }
}

/// A round button with only a symbol.
struct RoundButton: ButtonStyle {
    var tone = Tone.blue
    func makeBody(configuration c: Configuration) -> some View { Round(configuration: c, tone: tone) }
    private struct Round: View {
        let configuration: ButtonStyleConfiguration, tone: Tone
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovers = false
        var body: some View {
            configuration.label.font(.system(size: 11, weight: .bold)).foregroundStyle(isEnabled ? AnyShapeStyle(tone.ink) : AnyShapeStyle(.tertiary)).frame(width: 24, height: 24)
                .background(isEnabled ? AnyShapeStyle(tone.ink.opacity(configuration.isPressed ? 0.3 : hovers ? 0.22 : 0.12)) : AnyShapeStyle(.quaternary.opacity(0.4)), in: Circle())
                .contentShape(Circle()).onHover { hovers = $0 }
        }
    }
}

struct ColorBar: ProgressViewStyle {
    let tone: Tone
    func makeBody(configuration c: Configuration) -> some View {
        GeometryReader { g in
            let f = CGFloat(c.fractionCompleted ?? 0)
            Capsule().fill(tone.ink.opacity(0.15)).overlay(alignment: .leading) { if f > 0 { Capsule().fill(tone.badge).frame(width: max(6, g.size.width * f)) } }
        }.frame(height: 6)
    }
}

extension Text {
    func tag(_ t: Tone) -> some View { font(.caption2.weight(.medium)).foregroundStyle(t.ink).padding(.horizontal, 6).padding(.vertical, 1).background(t.ink.opacity(0.13), in: Capsule()) }
}

/// The symbol in front of a file's name, colored by what the file is.
struct FileSymbol: View {
    let row: Pane.Row, folder: Tone
    @Environment(\.backgroundProminence) private var background
    var body: some View {
        // On a selected row the background is already a strong color.
        Image(systemName: row.symbol).foregroundStyle(background == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle((row.isFolder ? folder : row.tone).ink)).frame(width: 18)
    }
}

/// The top of a sheet.
struct SheetHeader: View {
    let title: String, subtitle: String, symbol: String, tone: Tone
    var body: some View {
        HStack(spacing: 12) {
            Badge(symbol: symbol, tone: tone, size: 38)
            VStack(alignment: .leading, spacing: 1) { Text(title).font(.title3).fontWeight(.semibold).lineLimit(2); Text(subtitle).font(.callout).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }.padding(.horizontal, 20).padding(.vertical, 14).background(LinearGradient(colors: [tone.ink.opacity(0.18), tone.ink.opacity(0.05)], startPoint: .top, endPoint: .bottom))
    }
}

/// A colored symbol above its name, for rows of icons.
struct IconLabel: View {
    let name: String, symbol: String, tone: Tone
    var isOn = false
    var size: CGFloat = 26
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).symbolVariant(.fill).font(.system(size: size * 0.85, weight: .medium)).foregroundStyle(isEnabled ? AnyShapeStyle(tone.icon) : AnyShapeStyle(.tertiary))
                .shadow(color: .black.opacity(isEnabled ? 0.18 : 0), radius: 0.5, y: 0.5).frame(height: size)
            Text(name).font(size < 20 ? .caption : .callout).fontWeight(isOn ? .medium : .regular).foregroundStyle(isEnabled ? .primary : .tertiary).lineLimit(1).fixedSize()
        }.accessibilityElement().accessibilityLabel(name)
    }
}
struct IconButton: ButtonStyle {
    var isOn = false
    func makeBody(configuration c: Configuration) -> some View { Cell(configuration: c, isOn: isOn) }
    private struct Cell: View {
        let configuration: ButtonStyleConfiguration, isOn: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovers = false
        var body: some View {
            configuration.label.padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.2 : isOn ? 0.13 : hovers ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle()).onHover { hovers = $0 }
        }
    }
}
extension ButtonStyle where Self == IconButton { static func icon(isOn: Bool = false) -> IconButton { IconButton(isOn: isOn) } }
