// MenuBarPopover.swift — Calm, monochromatic native macOS menu bar popover.
// Relies on native NSPopover vibrancy (no painted opaque background), concise
// 3-step typography, fixed-height action rows (zero layout jerk), and direct
// access to Copy Last Dictation, History, Review, and Settings.

import AppKit
import SwiftUI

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
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.primary.opacity(disabled ? 0.32 : 0.78))
                    .frame(width: 16, alignment: .center)
                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.primary.opacity(disabled ? 0.38 : 1.0))
                Spacer()
                trailing()
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hovered && !disabled ? Color.primary.opacity(0.10) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { over in hovered = over }
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var store: AbraStore
    @State private var copiedLast = false
    @State private var cardHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
                .padding(.horizontal, 8)
                .padding(.top, 2)
                .padding(.bottom, 8)

            if let err = store.errorMessage {
                statusBanner(icon: "exclamationmark.triangle.fill", text: err)
                    .padding(.bottom, 8)
            } else if !store.engineReady {
                statusBanner(icon: "hourglass", text: store.engineStateLabel)
                    .padding(.bottom, 8)
            }

            modelSummaryCard
                .padding(.bottom, 8)

            menuDivider

            VStack(spacing: 1) {
                PopoverActionRow(
                    icon: copiedLast ? "checkmark" : "doc.on.doc",
                    title: copiedLast ? "Copied to Clipboard" : "Copy Last Dictation",
                    disabled: (store.latestClip ?? store.recentClips.first) == nil
                ) {
                    copyLastClip()
                } trailing: {
                    EmptyView()
                }

                PopoverActionRow(icon: "clock.arrow.circlepath", title: "History…") {
                    store.onOpenPane?(.history)
                } trailing: {
                    EmptyView()
                }

                PopoverActionRow(icon: "text.badge.checkmark", title: "Review…") {
                    store.onOpenPane?(.review)
                } trailing: {
                    if store.status.flaggedCount > 0 {
                        Text("\(store.status.flaggedCount)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                PopoverActionRow(icon: "gearshape", title: "Settings…") {
                    store.onOpenPane?(.general)
                } trailing: {
                    Text("⌘,")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.secondary)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.vertical, 4)

            menuDivider

            PopoverActionRow(icon: "power", title: "Quit abra") {
                store.onQuit?()
            } trailing: {
                Text("⌘Q")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .keyboardShortcut("q", modifiers: .command)
            .padding(.top, 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(width: 272)
    }

    private var menuDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(height: 1)
            .padding(.horizontal, 4)
    }

    // MARK: Header

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text("abra")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            if store.isDevBuild {
                Text("DEV")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.09), in: Capsule())
            }
            Spacer()
            Text("Hold \(store.hotkey.shortLabel)")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)
        }
    }

    private func statusBanner(icon: String, text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: Clickable Model Summary (opens Models settings)

    private var modelSummaryCard: some View {
        Button {
            store.onOpenPane?(.speech)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(store.engineReady ? store.status.shortSttName : "Loading model…")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                }

                HStack(spacing: 7) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(cleanupSummary)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(cardHovered ? 0.08 : 0.045),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { over in cardHovered = over }
        .help("Open Models settings")
    }

    private var cleanupSummary: String {
        guard store.engineReady else { return "—" }
        let prov = store.status.repairProvider.lowercased()
        if prov.isEmpty || prov == "none" { return "On-device only" }
        switch prov {
        case "groq": return "AI cleanup · Groq"
        case "gemini": return "AI cleanup · Gemini"
        case "anthropic": return "AI cleanup · Anthropic"
        case "openai_compat": return "AI cleanup · Custom"
        default: return "AI cleanup · \(prov.capitalized)"
        }
    }

    private func copyLastClip() {
        guard let last = store.latestClip ?? store.recentClips.first else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(last.displayText, forType: .string)
        copiedLast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            copiedLast = false
        }
    }
}
