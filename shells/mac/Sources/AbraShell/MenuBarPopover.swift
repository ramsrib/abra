// MenuBarPopover.swift — High-contrast monochrome menu bar popover sharing the
// exact "Ink & Paper / Obsidian & Chalk" surfaces, cards, badges, and keycaps
// of the Main Window.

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
                    .font(.system(size: 13, weight: hovered && !disabled ? .medium : .regular))
                    .foregroundStyle(disabled ? AbraTheme.ink3 : (hovered ? AbraTheme.ink : AbraTheme.ink2))
                    .frame(width: 17, alignment: .center)
                Text(title)
                    .font(.system(size: 13, weight: hovered && !disabled ? .medium : .regular))
                    .foregroundStyle(disabled ? AbraTheme.ink3 : AbraTheme.ink)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovered && !disabled ? AbraTheme.fillSubtle : Color.clear)
            )
            .animation(.snappy(duration: 0.14), value: hovered)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
                .padding(.horizontal, 9)
                .padding(.top, 2)
                .padding(.bottom, 10)

            if let err = store.errorMessage {
                statusBanner(icon: "exclamationmark.triangle.fill", text: err)
                    .padding(.bottom, 10)
            } else if !store.engineReady {
                statusBanner(icon: "hourglass", text: store.engineStateLabel)
                    .padding(.bottom, 10)
            }

            // Always show wake listening state independently so a live mic is never hidden behind another banner.
            if store.wakeState == .engaged {
                statusBanner(icon: "waveform.circle.fill", text: "Awake · Listening (say \"go to sleep\" or tap \(store.hotkey.shortLabel))")
                    .padding(.bottom, 10)
            } else if store.wakeState == .standby {
                statusBanner(icon: "ear", text: "Wake standby · Say \"Hey \(store.effectiveWakeWord)\"")
                    .padding(.bottom, 10)
            }

            modelSummaryCard
                .padding(.bottom, 10)

            menuDivider

            VStack(spacing: 2) {
                if (store.tinyAsrLoaded && store.handsFreeEnabled) || store.handsFreeActive {
                    PopoverActionRow(
                        icon: store.handsFreeActive ? "stop.circle.fill" : "waveform.circle",
                        title: store.handsFreeActive ? "Stop Hands-Free" : "Start Hands-Free"
                    ) {
                        store.onToggleHandsFree?()
                    } trailing: {
                        AbraKeycap(label: store.handsFreeActive ? store.hotkey.shortLabel : "2× \(store.hotkey.shortLabel)")
                    }
                }

                if store.tinyAsrLoaded || store.wakeState != .off {
                    PopoverActionRow(
                        icon: store.wakeState == .off ? "ear" : (store.wakeState == .engaged ? "moon.zzz" : "ear.fill"),
                        title: store.wakeState == .off
                            ? "Start Wake Standby"
                            : (store.wakeState == .engaged ? "Return to Standby" : "Stop Wake Standby")
                    ) {
                        store.onToggleWakeStandby?()
                    } trailing: {
                        if store.wakeState == .off {
                            AbraKeycap(label: "Hey \(store.effectiveWakeWord)")
                        } else if store.wakeState == .standby {
                            Text("On-device")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(AbraTheme.ink3)
                        } else {
                            AbraKeycap(label: store.hotkey.shortLabel)
                        }
                    }
                }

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
                        AbraCountBadge(count: store.status.flaggedCount)
                    }
                }

                PopoverActionRow(icon: "gearshape", title: "Settings…") {
                    store.onOpenPane?(.general)
                } trailing: {
                    AbraKeycap(label: "⌘,")
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.vertical, 6)

            menuDivider

            PopoverActionRow(icon: "power", title: "Quit abra") {
                store.onQuit?()
            } trailing: {
                AbraKeycap(label: "⌘Q")
            }
            .keyboardShortcut("q", modifiers: .command)
            .padding(.top, 6)
        }
        .padding(12)
        .frame(width: 280)
        .background(AbraTheme.canvas)
    }

    private var menuDivider: some View {
        Rectangle()
            .fill(AbraTheme.hairline)
            .frame(height: 1)
    }

    // MARK: Header

    private var headerRow: some View {
        HStack(spacing: 7) {
            AbraStatusDot(
                style: store.errorMessage != nil ? .warning : (store.engineReady ? .solid : .ring),
                size: 7
            )
            Text("abra")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            if store.isDevBuild {
                Text("DEV")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(AbraTheme.invInk)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(AbraTheme.invFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Text("v\(store.appVersion)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(AbraTheme.ink3)
            }
            Spacer()
            HStack(spacing: 4) {
                Text("Hold")
                    .font(.system(size: 11))
                    .foregroundStyle(AbraTheme.ink3)
                AbraKeycap(label: store.hotkey.shortLabel)
            }
        }
    }

    private func statusBanner(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(AbraTheme.ink)
                .lineLimit(2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .abraCard(radius: 9, raised: true)
    }

    // MARK: Clickable Model Summary Card (opens Models settings)

    private var modelSummaryCard: some View {
        Button {
            store.onOpenPane?(.speech)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AbraTheme.ink)
                    .frame(width: 28, height: 28)
                    .background(AbraTheme.fillSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(store.engineReady ? store.status.shortSttName : "Loading model…")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(AbraTheme.ink)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        AbraStatusDot(style: hasRefinement ? .solid : .ring, size: 5.5)
                        Text(refinementSummary)
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(AbraTheme.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(cardHovered ? AbraTheme.ink : AbraTheme.ink3)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .abraCard(radius: 10, raised: cardHovered)
            .animation(.snappy(duration: 0.14), value: cardHovered)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { over in cardHovered = over }
        .help("Open Models settings")
    }

    private var hasRefinement: Bool {
        let prov = store.status.repairProvider.lowercased()
        return store.engineReady && !prov.isEmpty && prov != "none"
    }

    private var refinementSummary: String {
        guard store.engineReady else { return "Starting…" }
        let prov = store.status.repairProvider.lowercased()
        if prov.isEmpty || prov == "none" { return "Refinement off" }
        switch prov {
        case "groq": return "Refined by Groq"
        case "gemini": return "Refined by Gemini"
        case "anthropic": return "Refined by Anthropic"
        case "openai_compat":
            return (store.status.repairIsLocal && store.status.repairFallbackProvider.isEmpty)
                ? "Refined locally"
                : "Refined by Custom"
        default: return "Refined by \(prov.capitalized)"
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
