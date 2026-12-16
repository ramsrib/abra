// Theme.swift — Unified "Ink & Paper / Obsidian & Chalk" high-contrast
// monochrome design system shared across the Menu Bar Popover, Unified Main
// Window (Library + Settings), and Floating Recording HUD.

import AppKit
import SwiftUI

// MARK: - Dynamic Monochrome Palette

enum AbraTheme {
    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        })
    }

    private static func hex(_ rgb: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    // Typography inks (3 high-contrast steps — never washed-out gray)
    static let ink = dynamic(light: hex(0x0A0A0A), dark: hex(0xF5F5F2))
    static let ink2 = dynamic(light: hex(0x3A3A3C), dark: hex(0xC9C9CE))
    static let ink3 = dynamic(light: hex(0x636368), dark: hex(0x909096))

    // Elevation surfaces
    static let sidebar = dynamic(light: hex(0xECECE9), dark: hex(0x121215))
    static let sidebarSelection = dynamic(light: hex(0xFFFFFF), dark: hex(0x212126))
    static let canvas = dynamic(light: hex(0xF4F4F1), dark: hex(0x0D0D0F))
    static let listTrack = dynamic(light: hex(0xF4F4F1), dark: hex(0x0D0D0F))
    static let card = dynamic(light: hex(0xFFFFFF), dark: hex(0x18181C))
    static let cardRaised = dynamic(light: hex(0xFAFAF8), dark: hex(0x161619))
    static let surfaceInset = dynamic(light: hex(0xE8E8E3), dark: hex(0x151519))

    // Hairline borders & interactive fills
    static let hairline = dynamic(
        light: NSColor.black.withAlphaComponent(0.09),
        dark: NSColor.white.withAlphaComponent(0.10)
    )
    static let hairlineStrong = dynamic(
        light: NSColor.black.withAlphaComponent(0.18),
        dark: NSColor.white.withAlphaComponent(0.20)
    )
    static let fillSubtle = dynamic(
        light: hex(0x0A0A0A, alpha: 0.05),
        dark: hex(0xF5F5F2, alpha: 0.07)
    )
    static let fillMid = dynamic(
        light: hex(0x0A0A0A, alpha: 0.11),
        dark: hex(0xF5F5F2, alpha: 0.14)
    )

    // Inverted solid-ink accents (primary CTAs, active badges, play button, active pills)
    static let invFill = dynamic(light: hex(0x111113), dark: hex(0xF5F5F2))
    static let invFillHover = dynamic(light: hex(0x262629), dark: hex(0xFFFFFF))
    static let invInk = dynamic(light: hex(0xFFFFFF), dark: hex(0x0B0B0C))

    // Fixed obsidian/chalk tokens for the floating HUD pill
    static let obsidian = Color(nsColor: hex(0x111113))
    static let chalk = Color(nsColor: hex(0xF5F5F2))
}

// MARK: - Inverted Context Environment Key

private struct AbraOnInvertedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var abraOnInverted: Bool {
        get { self[AbraOnInvertedKey.self] }
        set { self[AbraOnInvertedKey.self] = newValue }
    }
}

// MARK: - Monochrome Button Styles

struct AbraPrimaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        PrimaryButtonBody(configuration: configuration, compact: compact, isEnabled: isEnabled)
    }

    private struct PrimaryButtonBody: View {
        let configuration: Configuration
        let compact: Bool
        let isEnabled: Bool
        @State private var hovered = false

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: .semibold))
                .foregroundStyle(isEnabled ? AbraTheme.invInk : AbraTheme.ink3)
                .environment(\.abraOnInverted, isEnabled)
                .padding(.horizontal, compact ? 11 : 14)
                .frame(height: compact ? 28 : 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            !isEnabled
                                ? AbraTheme.fillMid
                                : (hovered ? AbraTheme.invFillHover : AbraTheme.invFill)
                        )
                )
                .scaleEffect(configuration.isPressed && isEnabled ? 0.98 : 1.0)
                .opacity(configuration.isPressed && isEnabled ? 0.88 : 1.0)
                .animation(.snappy(duration: 0.16), value: hovered)
                .animation(.snappy(duration: 0.12), value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { hovered = $0 }
        }
    }
}

struct AbraSecondaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        SecondaryButtonBody(configuration: configuration, compact: compact, isEnabled: isEnabled)
    }

    private struct SecondaryButtonBody: View {
        let configuration: Configuration
        let compact: Bool
        let isEnabled: Bool
        @State private var hovered = false

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: .medium))
                .foregroundStyle(isEnabled ? AbraTheme.ink : AbraTheme.ink3)
                .padding(.horizontal, compact ? 10 : 12)
                .frame(height: compact ? 28 : 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovered && isEnabled ? AbraTheme.cardRaised : AbraTheme.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isEnabled ? AbraTheme.hairlineStrong : AbraTheme.hairline,
                            lineWidth: 1
                        )
                )
                .scaleEffect(configuration.isPressed && isEnabled ? 0.985 : 1.0)
                .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1.0) : 0.65)
                .animation(.snappy(duration: 0.16), value: hovered)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { hovered = $0 }
        }
    }
}

struct AbraGhostButtonStyle: ButtonStyle {
    var compact: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        GhostButtonBody(configuration: configuration, compact: compact, isEnabled: isEnabled)
    }

    private struct GhostButtonBody: View {
        let configuration: Configuration
        let compact: Bool
        let isEnabled: Bool
        @State private var hovered = false

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13, weight: .medium))
                .foregroundStyle(
                    !isEnabled
                        ? AbraTheme.ink3
                        : (hovered ? AbraTheme.ink : AbraTheme.ink2)
                )
                .padding(.horizontal, compact ? 8 : 10)
                .padding(.vertical, compact ? 5 : 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(hovered && isEnabled ? AbraTheme.fillSubtle : Color.clear)
                )
                .opacity(configuration.isPressed && isEnabled ? 0.82 : 1.0)
                .animation(.snappy(duration: 0.15), value: hovered)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - Shared Monochrome Primitives

struct AbraKeycap: View {
    let label: String
    @Environment(\.abraOnInverted) private var onInverted

    var body: some View {
        Text(label)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(onInverted ? AbraTheme.invInk : AbraTheme.ink2)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(onInverted ? AbraTheme.invInk.opacity(0.18) : AbraTheme.fillSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        onInverted ? AbraTheme.invInk.opacity(0.32) : AbraTheme.hairlineStrong,
                        lineWidth: 0.75
                    )
            )
    }
}

struct AbraCountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(AbraTheme.invInk)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(AbraTheme.invFill, in: Capsule())
    }
}

enum AbraDotStyle {
    case solid
    case ring
    case warning
}

struct AbraStatusDot: View {
    let style: AbraDotStyle
    var size: CGFloat = 7

    var body: some View {
        switch style {
        case .solid:
            Circle()
                .fill(AbraTheme.ink)
                .frame(width: size, height: size)
        case .ring:
            Circle()
                .strokeBorder(AbraTheme.ink3, lineWidth: 1.5)
                .frame(width: size, height: size)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: size + 2, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
        }
    }
}

struct AbraToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.16)) {
                configuration.isOn.toggle()
            }
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? AbraTheme.invFill : AbraTheme.fillMid)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                configuration.isOn ? Color.clear : AbraTheme.hairlineStrong,
                                lineWidth: 1
                            )
                    )
                    .frame(width: 38, height: 22)

                Circle()
                    .fill(configuration.isOn ? AbraTheme.invInk : AbraTheme.card)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                configuration.isOn ? Color.clear : AbraTheme.hairlineStrong,
                                lineWidth: 0.5
                            )
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, y: 0.5)
                    .frame(width: 16, height: 16)
                    .padding(3)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.45)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) {
                configuration.label
            }
        }
    }
}

struct AbraCardModifier: ViewModifier {
    var radius: CGFloat = 12
    var raised: Bool = false
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background(raised ? AbraTheme.cardRaised : AbraTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(AbraTheme.hairline, lineWidth: 1)
            )
            .shadow(
                color: scheme == .light ? Color.black.opacity(0.045) : Color.clear,
                radius: 3,
                y: 1
            )
    }
}

extension View {
    func abraCard(radius: CGFloat = 12, raised: Bool = false) -> some View {
        modifier(AbraCardModifier(radius: radius, raised: raised))
    }
}

// MARK: - Settings Layout Primitives

struct AbraPageHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(AbraTheme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AbraSection<Content: View>: View {
    let label: String
    var footer: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(AbraTheme.ink3)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                content()
            }
            .abraCard(radius: 12)

            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 12))
                    .foregroundStyle(AbraTheme.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }
        }
    }
}

struct AbraSettingsRow<Control: View>: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var showDivider: Bool = true
    @ViewBuilder let control: () -> Control

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AbraTheme.ink)
                    .frame(width: 28, height: 28)
                    .background(AbraTheme.fillSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AbraTheme.ink)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(AbraTheme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                control()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 46)

            if showDivider {
                Rectangle()
                    .fill(AbraTheme.hairline)
                    .frame(height: 1)
                    .padding(.leading, 54)
            }
        }
    }
}

struct AbraSegmentedProgressBar: View {
    let current: Int
    let target: Int
    var segments: Int = 25

    private var filledSegments: Int {
        guard target > 0 else { return 0 }
        let ratio = min(1.0, max(0.0, Double(current) / Double(target)))
        return Int((ratio * Double(segments)).rounded(.down))
    }

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<segments, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(idx < filledSegments ? AbraTheme.ink : AbraTheme.fillMid)
                    .frame(height: 6)
            }
        }
        .accessibilityLabel("\(current) of \(target) verified clips")
    }
}

struct AbraMonochromeSegmentedPicker<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { opt in
                let active = opt == selection
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        selection = opt
                    }
                } label: {
                    Text(label(opt))
                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? AbraTheme.invInk : AbraTheme.ink2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(active ? AbraTheme.invFill : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? [.isButton, .isSelected] : [.isButton])
            }
        }
        .padding(3)
        .background(AbraTheme.fillSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AbraTheme.hairline, lineWidth: 1)
        )
    }
}

// MARK: - Monochrome Search Field (Zero Blue Focus Ring, Fixed 28pt Height)

struct AbraSearchField: View {
    @Binding var text: String
    var placeholder: String = "Search"
    var focusNonce: Int = 0
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(focused ? AbraTheme.ink : AbraTheme.ink3)

            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(AbraTheme.ink3))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(AbraTheme.ink)
                .focused($focused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(AbraTheme.ink3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    focused ? AbraTheme.ink.opacity(0.65) : AbraTheme.hairlineStrong,
                    lineWidth: focused ? 1.25 : 1
                )
        )
        .animation(.snappy(duration: 0.14), value: focused)
        .onChange(of: focusNonce) { _, newVal in
            if newVal > 0 { focused = true }
        }
    }
}

// MARK: - Uniform 28pt Monochrome Menu Picker (Exact Height & Right-Edge Alignment)

private struct AbraMenuButtonStyle: ButtonStyle {
    var fillWidth: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10)
            .frame(maxWidth: fillWidth ? .infinity : nil, minHeight: 28, maxHeight: 28, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovered || configuration.isPressed ? AbraTheme.cardRaised : AbraTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
            .animation(.snappy(duration: 0.14), value: hovered)
    }
}

struct AbraMenuPicker<Option: Hashable>: View {
    let title: String
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var fillWidth: Bool = false

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { opt in
                    Text(label(opt)).tag(opt)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 8) {
                Text(label(selection))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(AbraTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if fillWidth {
                    Spacer(minLength: 4)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(AbraTheme.ink3)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(AbraMenuButtonStyle(fillWidth: fillWidth))
        .accessibilityLabel(title)
        .accessibilityValue(label(selection))
    }
}

// MARK: - Animated Monochrome Refresh Toolbar Button (Exact 32x32 Square)

struct AbraRefreshToolbarButton: View {
    @ObservedObject var store: AbraStore
    let action: () -> Void

    @State private var hovered = false
    @State private var rotationDegrees: Double = 0
    @State private var showDoneCheck = false
    @State private var doneResetTask: DispatchWorkItem?

    var body: some View {
        Button {
            action()
        } label: {
            ZStack {
                if showDoneCheck && !store.isRefreshing {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(AbraTheme.ink)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(hovered || store.isRefreshing ? AbraTheme.ink : AbraTheme.ink2)
                        .rotationEffect(.degrees(rotationDegrees))
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .frame(width: 32, height: 32)
            .background(
                Circle()
                    .fill(hovered ? AbraTheme.fillSubtle : AbraTheme.card.opacity(0.001))
            )
            .overlay(
                Circle()
                    .strokeBorder(hovered ? AbraTheme.hairlineStrong : AbraTheme.hairline, lineWidth: 1)
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!store.engineReady)
        .opacity(store.engineReady ? 1.0 : 0.45)
        .help("Refresh (⌘R)")
        .accessibilityLabel("Refresh")
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.16), value: hovered)
        .animation(.snappy(duration: 0.18), value: showDoneCheck)
        .onAppear {
            if store.isRefreshing {
                startSpin()
            }
        }
        .onDisappear {
            doneResetTask?.cancel()
            doneResetTask = nil
        }
        .onChange(of: store.isRefreshing) { _, refreshing in
            if refreshing {
                startSpin()
            } else {
                withAnimation(.easeOut(duration: 0.22)) {
                    let nextTurn = (floor(rotationDegrees / 360.0) + 1.0) * 360.0
                    rotationDegrees = nextTurn
                }
            }
        }
        .onChange(of: store.refreshCompletedNonce) { _, _ in
            guard !store.isRefreshing else { return }
            doneResetTask?.cancel()
            showDoneCheck = true
            let task = DispatchWorkItem {
                showDoneCheck = false
            }
            doneResetTask = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: task)
        }
    }

    private func startSpin() {
        doneResetTask?.cancel()
        showDoneCheck = false
        withAnimation(.linear(duration: 0.55).repeatForever(autoreverses: false)) {
            rotationDegrees += 360
        }
    }
}
