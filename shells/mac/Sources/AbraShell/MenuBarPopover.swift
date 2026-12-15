// MenuBarPopover.swift — Compact 276pt native SwiftUI menu bar popover.
// Keeps the menu bar quiet and private (no transcripts shown on screen):
// engine status, 1-click Copy Last / History, hotkey switcher, Library, Settings, Quit.

import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var store: AbraStore
    @State private var copiedLast = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerRow

            if let err = store.errorMessage {
                bannerRow(icon: "exclamationmark.triangle.fill", color: .orange, text: err)
            } else if !store.engineReady {
                bannerRow(icon: "hourglass", color: .secondary, text: store.engineStateLabel)
            }

            engineCard

            if let toast = store.toastMessage {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(2)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
            }

            quickActionsRow

            Divider().opacity(0.5)

            hotkeyRow

            Divider().opacity(0.5)

            footerRow
        }
        .padding(13)
        .frame(width: 278)
    }

    // MARK: Header

    private var headerRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)
            Text("abra")
                .font(.system(size: 14, weight: .semibold))
            Text(store.appVersion)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            if store.isDevBuild {
                Text("DEV")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
            Spacer()
            Text("Hold \(store.hotkey.shortLabel)")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
    }

    private var statusDotColor: Color {
        if store.errorMessage != nil { return .orange }
        if !store.engineReady { return .yellow }
        if case .recording = store.hudPhase { return .red }
        return .green
    }

    private func bannerRow(icon: String, color: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(2)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: Engine Card

    private var engineCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                Text(store.engineReady ? store.status.shortSttName : "Loading model…")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if !store.status.sttAdapter.isEmpty {
                    pillTag("LoRA", color: .purple)
                }
                Spacer()
                if store.streamingEnabled && store.status.sttBackend != "http" {
                    pillTag("Stream", color: .blue)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                Text(store.engineReady ? store.status.shortRepairName : "—")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if store.status.flaggedCount > 0 {
                    Button {
                        store.onOpenLibrary?(.review)
                    } label: {
                        pillTag("\(store.status.flaggedCount) review", color: .orange)
                    }
                    .buttonStyle(.plain)
                    .help("Open flagged Shadow Teacher diffs")
                } else if store.status.memoryCount > 0 {
                    Button {
                        store.onOpenLibrary?(.memory)
                    } label: {
                        pillTag("\(store.status.memoryCount) learned", color: .green)
                    }
                    .buttonStyle(.plain)
                    .help("View learned corrections")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
        )
    }

    private func pillTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: Quick Actions (no private text exposed in popover)

    private var quickActionsRow: some View {
        HStack(spacing: 7) {
            Button {
                copyLastClip()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: copiedLast ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(copiedLast ? .green : .primary)
                    Text(copiedLast ? "Copied" : "Copy Last")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.recentClips.isEmpty)
            .help(store.recentClips.isEmpty ? "No recent dictation" : "Copy last dictation to clipboard")

            Button {
                store.onOpenLibrary?(.history)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11))
                    Text("History & Teach")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Browse recent dictations, copy, or fix & teach abra")
        }
    }

    private func copyLastClip() {
        guard let last = store.recentClips.first else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(last.displayText, forType: .string)
        copiedLast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
            copiedLast = false
        }
    }

    // MARK: Hotkey & Footer

    private var hotkeyRow: some View {
        HStack(spacing: 8) {
            Text("Hotkey")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Picker("", selection: $store.hotkey) {
                ForEach(Hotkey.allCases) { choice in
                    Text(choice.shortLabel).tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 184)
        }
    }

    private var footerRow: some View {
        HStack(spacing: 6) {
            Button {
                store.onOpenLibrary?(store.status.flaggedCount > 0 ? .review : .dictionary)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "books.vertical")
                        .font(.system(size: 11))
                    Text("Library")
                        .font(.system(size: 11.5, weight: .medium))
                    if store.status.flaggedCount > 0 {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                store.onOpenSettings?()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                    Text("Settings")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(",", modifiers: .command)

            Spacer()

            Button {
                store.onQuit?()
            } label: {
                Text("Quit")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}
