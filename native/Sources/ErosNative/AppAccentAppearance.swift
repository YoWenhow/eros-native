import SwiftUI
import UIKit
import ErosCore

extension EnvironmentValues {
    @Entry var appAccent: AppAccentColor = .preset(.systemBlue)
}

extension AppAccentColor {
    var title: String {
        switch self {
        case .preset(.systemBlue): "默认蓝"
        case .preset(.mint): "薄荷绿"
        case .preset(.teal): "青绿"
        case .preset(.cyan): "湖蓝"
        case .preset(.indigo): "靛蓝"
        case .preset(.purple): "紫藤"
        case .preset(.pink): "玫粉"
        case .preset(.orange): "杏橙"
        case .preset(.green): "叶绿"
        case .preset(.burgundy): "酒红"
        case .custom: "自定义"
        }
    }

    var uiColor: UIColor? {
        switch self {
        case .preset(.systemBlue): nil
        case .preset(.mint): .systemMint
        case .preset(.teal): .systemTeal
        case .preset(.cyan): .systemCyan
        case .preset(.indigo): .systemIndigo
        case .preset(.purple): .systemPurple
        case .preset(.pink): .systemPink
        case .preset(.orange): .systemOrange
        case .preset(.green): .systemGreen
        case .preset(.burgundy): Self.sRGB(Preset.burgundyRGB)
        case .custom(let rgb): Self.sRGB(rgb)
        }
    }

    var tint: Color? { uiColor.map { Color(uiColor: $0) } }
    var resolvedTint: Color { tint ?? .accentColor }
    var swatch: Color { Color(uiColor: uiColor ?? .systemBlue) }

    private static func sRGB(_ rgb: UInt32) -> UIColor {
        UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

extension View {
    func appAccentTint() -> some View { modifier(AppAccentTint()) }
    func appAccentForeground() -> some View { modifier(AppAccentForeground()) }
}

private struct AppAccentTint: ViewModifier {
    @Environment(\.appAccent) private var accent

    func body(content: Content) -> some View {
        content.tint(accent.tint)
    }
}

private struct AppAccentForeground: ViewModifier {
    @Environment(\.appAccent) private var accent
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.foregroundStyle(accent.resolvedTint)
        } else {
            content
        }
    }
}

struct AppAccentLabel: View {
    let title: LocalizedStringKey
    let systemImage: String

    init(_ title: LocalizedStringKey, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title).appAccentForeground()
        } icon: {
            Image(systemName: systemImage).appAccentForeground()
        }
    }
}

struct AppAccentSwatch: View {
    let color: AppAccentColor
    var size: CGFloat = 20

    var body: some View {
        Circle()
            .fill(color.swatch)
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.45), lineWidth: 1) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct AppAccentPicker: View {
    @Binding var selection: AppAccentColor
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section {
                ForEach(AppAccentColor.Preset.allCases, id: \.self) { preset in
                    let color = AppAccentColor.preset(preset)
                    Button { selection = color } label: {
                        HStack {
                            AppAccentSwatch(color: color)
                            Text(color.title)
                            Spacer()
                            if selection == color {
                                Image(systemName: "checkmark").font(.body.weight(.semibold)).accessibilityHidden(true)
                            }
                        }
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(NativeMainScrollAnchor())
                    .accessibilityAddTraits(selection == color ? .isSelected : [])
                }
            }
            ColorPicker(selection: custom, supportsOpacity: false) {
                LabeledContent("自定义颜色", value: isCustom ? "已选中" : "")
            }
        }
        .navigationTitle("应用强调色")
        .navigationBarTitleDisplayMode(.inline)
        .nativeTabPage(returnsToParent: true)
    }

    private var isCustom: Bool {
        if case .custom = selection { true } else { false }
    }

    private var custom: Binding<Color> {
        Binding(get: { selection.swatch }, set: { color in
            let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
            let source = UIColor(color).resolvedColor(with: traits).cgColor
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let rgb = source.converted(to: space, intent: .relativeColorimetric, options: nil)?.components,
                  rgb.count >= 3, rgb.prefix(3).allSatisfy(\.isFinite) else { return }
            let value = rgb.prefix(3).reduce(UInt32(0)) { value, component in
                (value << 8) | UInt32((min(max(component, 0), 1) * 255).rounded())
            }
            if selection != .custom(value) { selection = .custom(value) }
        })
    }
}
