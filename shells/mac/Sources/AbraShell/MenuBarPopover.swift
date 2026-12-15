// MenuBarPopover.swift — High-contrast, native macOS Control-Center-style popover.
// Uses crisp solid badges, full-width hoverable action rows with icons + chevrons/shortcuts,
// and an opaque-backed surface so text stays sharp over bright wallpapers.

import AppKit
import SwiftUI

/// Full-width macOS menu row with crisp hover highlight, icon, title, and optional trailing badge/chevron.
private struct PopoverActionRow<Trailing: View>: View {
    let icon: String
    let title: String
    var disabled: Bool = false
    let action: () -> Void
    @ViewBuilder let trailing: () -> Trailing
    @State private var hovered = false

    init(
        icon: String,
        title: String,
        disabled: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.icon = icon
        self.title = title
        self.disabled = disabled
        self.action = action
        self.trailing = trailing
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(disabled ? 0.32 : 0.88))
                    .frame(width: 18, alignment: .center)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(disabled ? 0.38 : 1.0))
                Spacer()
                trailing()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(hovered && !disabled ? Color.primary.opacity(0.11) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { over in hovered = over }
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var store: AbraStore
    @State private var copiedLast = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if let err = store.errorMessage {
                bannerRow(icon: "exclamationmark.triangle.fill", color: .red, text: err)
            } else if !store.engineReady {
                bannerRow(icon: "hourglass", color: .accentColor, text: store.engineStateLabel)
            }

            engineCard

            if let toast = store.toastMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                    Text(toast)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            }

            hotkeyRow

            Divider().opacity(0.35)

            VStack(spacing: 2) {
                PopoverActionRow(
                    icon: copiedLast ? "checkmark" : "doc.on.doc",
                    title: copiedLast ? "Copied to Clipboard" : "Copy Last Dictation",
                    disabled: store.recentClips.isEmpty
                ) {
                    copyLastClip()
                } trailing: {
                    if copiedLast {
                        Text("✓")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.green)
                    }
                }

                PopoverActionRow(icon: "clock.arrow.circlepath", title: "History & Teach") {
                    store.onOpenLibrary?(.history)
                } trailing: {
                    chevron
                }

                PopoverActionRow(
                    icon: "books.vertical",
                    title: store.status.flaggedCount > 0 ? "Review & Library" : "Library"
                ) {
                    store.onOpenLibrary?(store.status.flaggedCount > 0 ? .review : .dictionary)
                } trailing: {
                    HStack(spacing: 6) {
                        if store.status.flaggedCount > 0 {
                            Text("\(store.status.flaggedCount) to review")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color(red: 0.88, green: 0.44, blue: 0.05), in: Capsule())
                        } else if store.status.memoryCount > 0 {
                            Text("\(store.status.memoryCount) learned")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.75))
                        }
                        chevron
                    }
                }

                PopoverActionRow(icon: "gearshape", title: "Settings…") {
                    store.onOpenSettings?()
                } trailing: {
                    Text("⌘,")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.55))
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            Divider().opacity(0.35)

            PopoverActionRow(icon: "power", title: "Quit abra") {
                store.onQuit?()
            } trailing: {
                Text("⌘Q")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.55))
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(12)
        .frame(width: 292)
        // Subtle opaque backing prevents vibrant glass from washing out over bright wallpapers
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.78))
    }

    // MARK: Header

    private var headerRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 9, height: 9)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
            Text("abra")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.primary)
            Text(store.appVersion)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.68))
            if store.isDevBuild {
                Text("DEV")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(red: 0.85, green: 0.42, blue: 0.05), in: Capsule())
            }
            Spacer()
            Text("Hold \(store.hotkey.shortLabel)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.65))
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var statusDotColor: Color {
        if store.errorMessage != nil { return Color(red: 0.90, green: 0.25, blue: 0.22) }
        if !store.engineReady { return Color(red: 0.88, green: 0.55, blue: 0.05) }
        if case .recording = store.hudPhase { return .red }
        return Color(red: 0.16, green: 0.72, blue: 0.34)
    }

    private func bannerRow(icon: String, color: Color, text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(color.opacity(0.35), lineWidth: 0.75)
        )
    }

    // MARK: Engine Status Card

    private var engineCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.78))
                    .frame(width: 16)
                Text(store.engineReady ? store.status.shortSttName : "Loading model…")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !store.status.sttAdapter.isEmpty {
                    solidBadge("LoRA", bg: Color.purple)
                }
                Spacer()
                if store.streamingEnabled && store.status.sttBackend != "http" {
                    solidBadge("Stream", bg: Color.accentColor)
                }
            }

            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.72))
                    .frame(width: 16)
                Text(store.engineReady ? store.status.shortRepairName : "—")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
    }

    private func solidBadge(_ text: String, bg: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(bg, in: Capsule())
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.primary.opacity(0.45))
    }

    // MARK: Hotkey Row

    private var hotkeyRow: some View {
        HStack(spacing: 8) {
            Text("Hotkey")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.78))
            Spacer()
            Picker("", selection: $store.hotkey) {
                ForEach(Hotkey.allCases) { choice in
                    Text(choice.shortLabel).tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 186)
        }
        .padding(.horizontal, 4)
    }

    private func copyLastClip() {
        guard let last = store.recentClips.first else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(last.displayText, forType: .string)
        copiedLast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            copiedLast = false
        }
    }
}
