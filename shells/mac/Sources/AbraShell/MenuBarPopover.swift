// MenuBarPopover.swift — Compact 300pt native SwiftUI menu bar popover.
// Shows engine status, active STT/Repair badges, recent dictations with
// 1-click Copy + inline Fix/Teach, Hotkey picker, and Library/Settings/Quit.

import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var store: AbraStore
    @State private var copiedClipId: Int?
    @State private var editingClipId: Int?
    @State private var editDraft: String = ""
    @State private var savingEdit = false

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

            recentSection

            Divider().opacity(0.5)

            hotkeyRow

            Divider().opacity(0.5)

            footerRow
        }
        .padding(13)
        .frame(width: 304)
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
            Button {
                store.onRefreshAll?()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Refresh status")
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

    // MARK: Recent Dictations

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Recent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Hold \(store.hotkey.shortLabel) to dictate")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            if store.recentClips.isEmpty {
                Text("No dictations yet.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else {
                VStack(spacing: 6) {
                    ForEach(store.recentClips.prefix(3)) { clip in
                        recentClipCard(clip)
                    }
                }
            }
        }
    }

    private func recentClipCard(_ clip: RecentClipItem) -> some View {
        let isEditing = editingClipId == clip.clipId
        return VStack(alignment: .leading, spacing: 5) {
            if isEditing {
                TextField("Corrected text", text: $editDraft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .lineLimit(2...4)
                    .onSubmit { submitCorrection(clip) }

                HStack(spacing: 6) {
                    Spacer()
                    Button("Cancel") {
                        editingClipId = nil
                        editDraft = ""
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Button(savingEdit ? "Saving…" : "Teach") {
                        submitCorrection(clip)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(savingEdit || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Text(clip.displayText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    Text("\(clip.totalMs)ms")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    if clip.repaired {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .help("Repaired by LLM")
                    }
                    if !clip.corrected.isEmpty {
                        Text("taught")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.green)
                    }
                    if !clip.project.isEmpty {
                        Text(clip.project)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        copyText(clip)
                    } label: {
                        Image(systemName: copiedClipId == clip.clipId ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5))
                            .foregroundStyle(copiedClipId == clip.clipId ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy transcript")

                    Button {
                        editingClipId = clip.clipId
                        editDraft = clip.displayText
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Fix & teach abra")
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func copyText(_ clip: RecentClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(clip.displayText, forType: .string)
        copiedClipId = clip.clipId
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if copiedClipId == clip.clipId { copiedClipId = nil }
        }
    }

    private func submitCorrection(_ clip: RecentClipItem) {
        let trimmed = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !savingEdit else { return }
        savingEdit = true
        store.onCorrectClip?(clip.clipId, trimmed) { err in
            savingEdit = false
            if let err {
                store.showToast(err)
            } else {
                editingClipId = nil
                editDraft = ""
            }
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
            .frame(width: 196)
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
