import SwiftUI
#if canImport(TokenBarCore)
import TokenBarCore
#endif

/// Command Line Tools on macOS 27 ships `SwiftUI.State` as an `@attached` macro
/// (`SwiftUIMacros.StateMacro`) whose plugin is only bundled in full Xcode.
/// Referencing `SwiftUI.State<Value>` via a typealias uses the property wrapper directly.
public typealias LegacyState<Value> = SwiftUI.State<Value>

/// Shared visual constants and Liquid Glass building blocks for the panel and widget.
public enum Theme {
    public static let panelWidth: CGFloat = 348
    public static let inset: CGFloat = 14

    public static let hoverFill = Color.primary.opacity(0.065)
    public static let pressedFill = Color.primary.opacity(0.12)
    public static let track = Color.primary.opacity(0.09)
    public static let groupFill = Color.primary.opacity(0.05)
    public static let neutralBar = Color.primary.opacity(0.34)
    public static let serious = Color(hex: 0xec835a)
}

public extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255)
    }
}

public extension CLIKind {
    /// Series color, stepped separately for light and dark modes (colorblind-safe palette).
    func color(_ scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        switch self {
        case .claudeCode:  return Color(hex: dark ? 0xd99512 : 0xeda100)
        case .codex:       return Color(hex: dark ? 0x4594f0 : 0x2a78d6)
        case .devin:       return Color(hex: dark ? 0x20a040 : 0x008300)
        case .pi:          return Color(hex: dark ? 0xe05d8e : 0xe87ba4)
        case .gemini:      return Color(hex: dark ? 0x978ef0 : 0x7663c4)
        case .opencode:    return Color(hex: dark ? 0x48c2bc : 0x167b79)
        case .magpie:      return Color(hex: dark ? 0xb4b4b4 : 0x646464)
        case .antigravity: return Color(hex: dark ? 0xeb9265 : 0xb65b30)
        }
    }

    var shortName: String {
        switch self {
        case .claudeCode:  return "Claude"
        case .codex:       return "Codex"
        case .devin:       return "Devin"
        case .pi:          return "pi"
        case .gemini:      return "Gemini"
        case .opencode:    return "OpenCode"
        case .magpie:      return "网关"
        case .antigravity: return "Antigravity"
        }
    }
}

/// Translucent card surface with specular glass hairline rim.
public struct GlassCardModifier: ViewModifier {
    public var cornerRadius: CGFloat = 12
    @Environment(\.colorScheme) private var scheme

    public init(cornerRadius: CGFloat = 12) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fill = scheme == .dark
            ? Color.white.opacity(0.055)
            : Color.primary.opacity(0.035)
        let rim = LinearGradient(
            colors: scheme == .dark
                ? [Color.white.opacity(0.18), Color.white.opacity(0.05)]
                : [Color.white.opacity(0.85), Color.black.opacity(0.08)],
            startPoint: .top,
            endPoint: .bottom
        )
        content
            .background(
                shape
                    .fill(fill)
                    .overlay(shape.strokeBorder(rim, lineWidth: 0.75))
            )
    }
}

public extension View {
    func glassCard(cornerRadius: CGFloat = 12) -> some View {
        modifier(GlassCardModifier(cornerRadius: cornerRadius))
    }
}

public struct HairlineDivider: View {
    public var inset: CGFloat = Theme.inset
    @Environment(\.colorScheme) private var scheme

    public init(inset: CGFloat = Theme.inset) {
        self.inset = inset
    }

    public var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(scheme == .dark ? 0.11 : 0.08))
            .frame(height: 0.5)
            .padding(.horizontal, inset)
    }
}

public struct SeriesDot: View {
    public let cli: CLIKind?
    public var size: CGFloat = 8
    @Environment(\.colorScheme) private var scheme

    public init(cli: CLIKind?, size: CGFloat = 8) {
        self.cli = cli
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(cli.map { $0.color(scheme) } ?? Theme.neutralBar)
            .overlay(
                Circle()
                    .strokeBorder(
                        Color.white.opacity(scheme == .dark ? 0.22 : 0.45),
                        lineWidth: 0.5
                    )
            )
            .frame(width: size, height: size)
    }
}

public struct HoverHighlight: ViewModifier {
    public var enabled = true
    @LegacyState private var hovering = false
    @Environment(\.colorScheme) private var scheme

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let active = enabled && hovering
        content
            .background(
                shape
                    .fill(active ? (scheme == .dark ? Color.white.opacity(0.085) : Color.white.opacity(0.42)) : .clear)
                    .overlay(
                        shape.strokeBorder(
                            active ? Color.white.opacity(scheme == .dark ? 0.12 : 0.55) : .clear,
                            lineWidth: 0.5
                        )
                    )
            )
            .animation(.easeOut(duration: 0.12), value: hovering)
            .onHover { hovering = $0 }
    }
}

public extension View {
    func hoverHighlight(_ enabled: Bool = true) -> some View {
        modifier(HoverHighlight(enabled: enabled))
    }
}

/// Circular Liquid Glass glyph button for the popover footer.
public struct IconButtonStyle: ButtonStyle {
    public init() {}

    @MainActor public func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    public struct Body: View {
        let configuration: Configuration
        @LegacyState private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var scheme

        public var body: some View {
            let label = configuration.label
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering && isEnabled ? HierarchicalShapeStyle.primary : .secondary)
                .frame(width: 26, height: 26)
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Circle())

            if #available(macOS 26.0, *) {
                label
                    .background(
                        Circle()
                            .fill(
                                configuration.isPressed
                                    ? Color.primary.opacity(0.10)
                                    : hovering && isEnabled
                                        ? Color.white.opacity(scheme == .dark ? 0.10 : 0.45)
                                        : .clear
                            )
                    )
                    .glassEffect(.clear.interactive(), in: Circle())
                    .animation(.easeOut(duration: 0.12), value: hovering)
                    .onHover { hovering = $0 }
            } else {
                label
                    .background(
                        Circle()
                            .fill(configuration.isPressed ? Theme.pressedFill
                                  : hovering && isEnabled ? Theme.hoverFill : .clear)
                    )
                    .onHover { hovering = $0 }
            }
        }
    }
}

/// Segmented Liquid Glass capsule control.
public struct PillPicker<Value: Hashable>: View {
    public let options: [Value]
    @Binding public var selection: Value
    public let title: (Value) -> String

    @Namespace private var pill
    @Environment(\.colorScheme) private var scheme

    public init(options: [Value], selection: Binding<Value>, title: @escaping (Value) -> String) {
        self.options = options
        self._selection = selection
        self.title = title
    }

    public var body: some View {
        let trackFill = scheme == .dark
            ? Color.black.opacity(0.26)
            : Color.primary.opacity(0.065)
        let trackRim = LinearGradient(
            colors: scheme == .dark
                ? [Color.white.opacity(0.06), Color.white.opacity(0.14)]
                : [Color.black.opacity(0.07), Color.white.opacity(0.65)],
            startPoint: .top,
            endPoint: .bottom
        )
        let thumbFill = scheme == .dark
            ? Color.white.opacity(0.16)
            : Color.white.opacity(0.88)
        let thumbRim = LinearGradient(
            colors: scheme == .dark
                ? [Color.white.opacity(0.32), Color.white.opacity(0.07)]
                : [Color.white, Color.black.opacity(0.08)],
            startPoint: .top,
            endPoint: .bottom
        )

        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? HierarchicalShapeStyle.primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4.5)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(.ultraThinMaterial)
                                    .overlay(Capsule().fill(thumbFill))
                                    .overlay(Capsule().strokeBorder(thumbRim, lineWidth: 0.75))
                                    .shadow(
                                        color: .black.opacity(scheme == .dark ? 0.24 : 0.10),
                                        radius: 2.5,
                                        y: 1
                                    )
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(trackFill)
                .overlay(Capsule().strokeBorder(trackRim, lineWidth: 0.6))
        )
        .animation(.snappy(duration: 0.22), value: selection)
    }
}
