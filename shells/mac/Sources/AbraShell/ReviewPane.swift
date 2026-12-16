// ReviewPane.swift — Scalable Shadow Teacher triage queue (works cleanly at
// 2 items and at 500+): dense list + focused inspector with inline WAV audio
// playback, keyboard triage (J/K, A, R, E, Space, ⌘Z Undo), and safe bulk preview.

import AppKit
import SwiftUI

// MARK: - Shared UI primitives (used by ReviewPane and LibraryPanes)

struct MultiLineEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 96

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 14))
            .foregroundStyle(AbraTheme.ink)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: minHeight, maxHeight: 220)
            .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1)
            )
    }
}

struct ClipAudioPlayerBar: View {
    @ObservedObject var player: ClipAudioPlayer
    let audioPath: String
    let fallbackDuration: Double

    private static let barHeights: [CGFloat] = [
        0.34, 0.58, 0.42, 0.78, 0.92, 0.64, 0.48, 0.85,
        0.52, 0.36, 0.72, 0.96, 0.68, 0.44, 0.82, 0.60,
        0.38, 0.76, 0.90, 0.56, 0.46, 0.80, 0.66, 0.40,
        0.70, 0.88, 0.54, 0.36, 0.62, 0.74, 0.48, 0.32,
    ]

    private var isActive: Bool { player.playingPath == audioPath }
    private var isPlaying: Bool { isActive && player.isPlaying }
    private var duration: Double {
        let d = isActive ? player.duration : fallbackDuration
        return max(0.01, d)
    }
    private var current: Double {
        isActive ? min(player.currentTime, duration) : 0
    }
    private var fraction: Double {
        min(max(current / duration, 0), 1)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                player.toggle(path: audioPath)
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(AbraTheme.invInk)
                    .frame(width: 28, height: 28)
                    .background(AbraTheme.invFill, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isPlaying ? "Pause (Space)" : "Play recording (Space)")

            GeometryReader { geo in
                let bars = Self.barHeights
                let playedIdx = Int((Double(bars.count) * fraction).rounded(.down))
                HStack(alignment: .center, spacing: 2.5) {
                    ForEach(0..<bars.count, id: \.self) { idx in
                        let isPlayed = isActive && idx <= playedIdx && current > 0
                        Capsule()
                            .fill(isPlayed ? AbraTheme.ink : AbraTheme.fillMid)
                            .frame(maxWidth: .infinity)
                            .frame(height: max(4, bars[idx] * 18))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = Double(value.location.x / max(1, geo.size.width))
                            player.seek(path: audioPath, fraction: frac)
                        }
                )
            }
            .frame(height: 22)

            Text("\(formatClock(current)) / \(formatClock(duration))")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(AbraTheme.ink2)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .abraCard(radius: 10)
    }

    private func formatClock(_ t: Double) -> String {
        let secs = max(0, Int(t.rounded(.down)))
        return String(format: "%d:%02d", secs / 60, secs % 60)
    }
}

// MARK: - Review Sort Mode

enum ReviewSortMode: String, CaseIterable, Identifiable {
    case newest = "Newest"
    case oldest = "Oldest"
    case smallestDiff = "Fewest changes"
    case longestClip = "Longest"

    var id: String { rawValue }
}

// MARK: - Review Pane

struct ReviewPane: View {
    @ObservedObject var store: AbraStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var searchText = ""
    @State private var selectedProject = ""   // "" = All projects
    @State private var sortMode: ReviewSortMode = .newest
    @State private var selection: Set<Int> = []
    @State private var lastAnchorId: Int? = nil
    @State private var rangeEndpointId: Int? = nil
    @State private var editingClipId: Int? = nil
    @State private var editDraft: String = ""
    @State private var showComparison = false
    @State private var showTeacherHelp = false
    @State private var busyIds: Set<Int> = []
    @State private var isBulkBusy = false
    @State private var bulkExcludedIds: Set<Int> = []
    @State private var pendingBulkBatch: [ReviewItem] = []
    @State private var confirmBulkApprove = false
    @State private var confirmBulkReject = false
    @State private var errorBanner: String? = nil
    @State private var keyMonitor: Any? = nil
    @FocusState private var editorFocused: Bool
    @FocusState private var queueFocused: Bool

    private var filteredItems: [ReviewItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = store.reviewItems.filter { item in
            if !selectedProject.isEmpty && item.project != selectedProject {
                return false
            }
            if !q.isEmpty {
                let inFinal = item.finalText.lowercased().contains(q)
                let inTeacher = item.teacherText.lowercased().contains(q)
                let inProj = item.project.lowercased().contains(q)
                if !inFinal && !inTeacher && !inProj { return false }
            }
            return true
        }
        switch sortMode {
        case .newest:
            return base.sorted { $0.clipId > $1.clipId }
        case .oldest:
            return base.sorted { $0.clipId < $1.clipId }
        case .smallestDiff:
            return base.sorted {
                if $0.changedWords != $1.changedWords { return $0.changedWords < $1.changedWords }
                return $0.clipId > $1.clipId
            }
        case .longestClip:
            return base.sorted {
                if $0.durationS != $1.durationS { return $0.durationS > $1.durationS }
                return $0.clipId > $1.clipId
            }
        }
    }

    private var effectiveSelection: Set<Int> {
        let visibleIds = Set(filteredItems.map(\.clipId))
        let kept = selection.intersection(visibleIds)
        if !kept.isEmpty { return kept }
        if let first = filteredItems.first { return [first.clipId] }
        return []
    }

    private var selectedItems: [ReviewItem] {
        let active = effectiveSelection
        return filteredItems.filter { active.contains($0.clipId) }
    }

    private var singleSelected: ReviewItem? {
        selectedItems.count == 1 ? selectedItems[0] : nil
    }

    // Single source of truth for bulk preview, counts, confirmation, and submission.
    private var bulkPreviewItems: [ReviewItem] {
        Array(selectedItems.prefix(100))
    }

    private var bulkIncludedItems: [ReviewItem] {
        bulkPreviewItems.filter { !bulkExcludedIds.contains($0.clipId) }
    }

    private var totalRemaining: Int {
        max(store.status.flaggedCount, store.reviewTotal, store.reviewItems.count)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                filterBar

                if !store.engineReady {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(store.engineStateLabel)
                            .font(.system(size: 12.5))
                            .foregroundStyle(AbraTheme.ink2)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(AbraTheme.cardRaised)
                    Rectangle().fill(AbraTheme.hairline).frame(height: 1)
                }

                if let err = errorBanner {
                    HStack(spacing: 8) {
                        AbraStatusDot(style: .warning, size: 7)
                        Text(err)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AbraTheme.ink)
                        Spacer()
                        Button("Dismiss") { errorBanner = nil }
                            .buttonStyle(AbraGhostButtonStyle(compact: true))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(AbraTheme.cardRaised)
                    Rectangle().fill(AbraTheme.hairline).frame(height: 1)
                }

                if store.reviewItems.isEmpty {
                    emptyAllCaughtUp
                } else if filteredItems.isEmpty {
                    emptyNoMatches
                } else {
                    HSplitView {
                        queueListColumn
                            .frame(minWidth: 270, idealWidth: 320, maxWidth: 400)
                        inspectorColumn
                            .frame(minWidth: 330, maxWidth: .infinity)
                    }
                    .opacity(store.engineReady ? 1 : 0.55)
                }
            }

            if let undo = store.lastReviewUndo {
                undoToast(undo)
                    .padding(.bottom, store.reviewItems.isEmpty ? 20 : 66)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.lastReviewUndo)
        .onAppear {
            ensureSelectionValid()
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
            store.audioPlayer.stop()
        }
        .onChange(of: store.reviewItems) {
            ensureSelectionValid()
        }
        .onChange(of: searchText) {
            ensureSelectionValid()
        }
        .onChange(of: selectedProject) {
            ensureSelectionValid()
        }
        .onChange(of: selection) {
            store.audioPlayer.stop()
            bulkExcludedIds.removeAll()
            showComparison = false
            if let editing = editingClipId, !selection.contains(editing) {
                editingClipId = nil
                editDraft = ""
                editorFocused = false
            }
        }
        .confirmationDialog(
            "Approve \(pendingBulkBatch.count) clips?",
            isPresented: $confirmBulkApprove,
            titleVisibility: .visible
        ) {
            Button("Approve \(pendingBulkBatch.count) Clips") {
                runBulkDecision("approve", targets: pendingBulkBatch)
                pendingBulkBatch = []
            }
            Button("Cancel", role: .cancel) {
                pendingBulkBatch = []
            }
        } message: {
            Text("Approved transcripts update correction memory and become verified training data for voice adaptation.")
        }
        .confirmationDialog(
            "Reject \(pendingBulkBatch.count) clips?",
            isPresented: $confirmBulkReject,
            titleVisibility: .visible
        ) {
            Button("Reject \(pendingBulkBatch.count) Clips", role: .destructive) {
                runBulkDecision("reject", targets: pendingBulkBatch)
                pendingBulkBatch = []
            }
            Button("Cancel", role: .cancel) {
                pendingBulkBatch = []
            }
        } message: {
            Text("Rejected clips are dismissed from the review queue and won't be used for training.")
        }
    }

    // MARK: Compact Filter Bar

    private var filterBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AbraSearchField(
                    text: $searchText,
                    placeholder: "Search",
                    focusNonce: store.selectedPane == .review ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 240)

                Picker("Project", selection: $selectedProject) {
                    Text("All projects").tag("")
                    ForEach(store.reviewProjects.filter { !$0.name.isEmpty }) { p in
                        Text("\(p.name) (\(p.count))").tag(p.name)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .menuStyle(.borderlessButton)
                .fixedSize()

                Picker("Sort", selection: $sortMode) {
                    ForEach(ReviewSortMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer(minLength: 8)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(AbraTheme.cardRaised)

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)
        }
    }

    // MARK: Dense Queue List Column (Custom High-Contrast Monochrome Selection + Hover)

    private var queueListColumn: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(filteredItems) { item in
                        ReviewQueueRow(
                            item: item,
                            selected: effectiveSelection.contains(item.clipId),
                            onSelect: { handleRowClick(item.clipId) }
                        )
                        .id(item.clipId)
                    }

                    if store.reviewNextCursor != nil {
                        HStack {
                            Text("Showing \(store.reviewItems.count) of \(totalRemaining)")
                                .font(.system(size: 12, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(AbraTheme.ink3)
                            Spacer()
                            Button("Load more") {
                                store.onLoadMoreReview?()
                            }
                            .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                    }
                }
                .padding(10)
            }
            .background(AbraTheme.listTrack)
            .focusable()
            .focusEffectDisabled()
            .focused($queueFocused)
            .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
                let delta = press.key == .downArrow ? 1 : -1
                moveSelection(delta: delta, extendRange: press.modifiers.contains(.shift))
                return .handled
            }
            .onChange(of: rangeEndpointId) { _, id in
                if let id {
                    withAnimation(.easeOut(duration: 0.14)) {
                        proxy.scrollTo(id)
                    }
                }
            }
            .onChange(of: selection) { _, newSel in
                if newSel.count == 1, let id = newSel.first {
                    withAnimation(.easeOut(duration: 0.14)) {
                        proxy.scrollTo(id)
                    }
                }
            }
        }
    }

    private func handleRowClick(_ clipId: Int) {
        queueFocused = true
        let mods = NSEvent.modifierFlags
        let currentAnchor = lastAnchorId ?? effectiveSelection.first
        withAnimation(.snappy(duration: 0.14)) {
            if mods.contains(.command) {
                var next = effectiveSelection
                if next.contains(clipId) {
                    if next.count > 1 { next.remove(clipId) }
                } else {
                    next.insert(clipId)
                }
                selection = next
                lastAnchorId = clipId
                rangeEndpointId = clipId
            } else if mods.contains(.shift),
                      let anchor = currentAnchor,
                      let aIdx = filteredItems.firstIndex(where: { $0.clipId == anchor }),
                      let bIdx = filteredItems.firstIndex(where: { $0.clipId == clipId }) {
                let lo = min(aIdx, bIdx)
                let hi = max(aIdx, bIdx)
                selection = Set(filteredItems[lo...hi].map(\.clipId))
                lastAnchorId = anchor
                rangeEndpointId = clipId
            } else {
                selection = [clipId]
                lastAnchorId = clipId
                rangeEndpointId = clipId
            }
        }
    }

    // MARK: Inspector Column

    @ViewBuilder
    private var inspectorColumn: some View {
        if selectedItems.count > 1 {
            bulkInspector
        } else if let item = singleSelected {
            singleInspector(item)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "text.badge.checkmark")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("Select a clip to review")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func singleInspector(_ item: ReviewItem) -> some View {
        let isEditing = editingClipId == item.clipId
        let isBusy = busyIds.contains(item.clipId) || !store.engineReady
        let debugTooltip = [
            "Clip #\(item.clipId)",
            item.teacherModel.isEmpty ? nil : "Model: \(item.teacherModel)",
        ].compactMap { $0 }.joined(separator: " · ")

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Clean metadata line (clip ID and model live in tooltip)
                HStack(spacing: 6) {
                    if !item.relativeAge.isEmpty {
                        Text("\(item.relativeAge) ago")
                    }
                    if !item.project.isEmpty {
                        if !item.relativeAge.isEmpty { Text("·") }
                        Text(item.project)
                            .fontWeight(.medium)
                            .foregroundStyle(AbraTheme.ink)
                    }
                    Spacer()
                    Text(String(format: "%.1fs", item.durationS))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                }
                .font(.system(size: 12.5))
                .foregroundStyle(AbraTheme.ink2)
                .help(debugTooltip)

                // Inline audio player (only when WAV file is on disk)
                if !item.audioPath.isEmpty {
                    ClipAudioPlayerBar(
                        player: store.audioPlayer,
                        audioPath: item.audioPath,
                        fallbackDuration: item.durationS
                    )
                }

                if isEditing {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("EDIT TRANSCRIPT")
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(AbraTheme.ink3)
                        MultiLineEditor(text: $editDraft, minHeight: 112)
                            .focused($editorFocused)
                    }
                } else {
                    // Focused inline diff card (single source of truth)
                    Text(item.diffAttributed(isDark: colorScheme == .dark))
                        .font(.system(size: 15))
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .abraCard(radius: 12)

                    DisclosureGroup("Show pasted & suggested", isExpanded: $showComparison) {
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("PASTED")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .tracking(0.8)
                                    .foregroundStyle(AbraTheme.ink3)
                                Text(item.finalText)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(AbraTheme.ink2)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("SUGGESTED")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .tracking(0.8)
                                    .foregroundStyle(AbraTheme.ink3)
                                Text(item.teacherText)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(AbraTheme.ink)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .abraCard(radius: 10)
                        .padding(.top, 8)
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(AbraTheme.ink2)
                }
            }
            .padding(20)
        }
        .background(AbraTheme.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Rectangle().fill(AbraTheme.hairlineStrong).frame(height: 1)
                HStack(spacing: 10) {
                    if isEditing {
                        Button("Cancel") {
                            cancelEdit()
                        }
                        .buttonStyle(AbraGhostButtonStyle())
                        .keyboardShortcut(.cancelAction)
                        .disabled(isBusy)

                        Spacer()

                        Button {
                            submitSingle(item, decision: "edit", custom: editDraft)
                        } label: {
                            HStack(spacing: 7) {
                                Text("Save")
                                AbraKeycap(label: "⌘↩")
                            }
                        }
                        .buttonStyle(AbraPrimaryButtonStyle())
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(isBusy || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button {
                            submitSingle(item, decision: "reject", custom: nil)
                        } label: {
                            HStack(spacing: 7) {
                                Text("Reject")
                                AbraKeycap(label: "R")
                            }
                        }
                        .buttonStyle(AbraSecondaryButtonStyle())
                        .disabled(isBusy)

                        Button {
                            beginEdit(item)
                        } label: {
                            HStack(spacing: 7) {
                                Text("Edit")
                                AbraKeycap(label: "E")
                            }
                        }
                        .buttonStyle(AbraSecondaryButtonStyle())
                        .disabled(isBusy)

                        Spacer()

                        Button {
                            submitSingle(item, decision: "approve", custom: nil)
                        } label: {
                            HStack(spacing: 7) {
                                Text("Approve")
                                AbraKeycap(label: "A")
                            }
                        }
                        .buttonStyle(AbraPrimaryButtonStyle())
                        .disabled(isBusy)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(AbraTheme.cardRaised)
            }
        }
    }

    // MARK: Multi-Select Bulk Preview Inspector

    private var bulkInspector: some View {
        let preview = bulkPreviewItems
        let included = bulkIncludedItems
        let estCorrections = included.reduce(0) { $0 + max(1, $1.changedWords) }

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(included.count) of \(preview.count) selected")
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text("Teaches ~\(estCorrections) word changes · approved clips become verified training data for voice adaptation.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if selectedItems.count > 100 {
                    Text("Showing the first 100 of \(selectedItems.count) selected clips.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(preview) { item in
                        let isIncluded = !bulkExcludedIds.contains(item.clipId)
                        HStack(alignment: .top, spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { isIncluded },
                                set: { on in
                                    if on { bulkExcludedIds.remove(item.clipId) }
                                    else { bulkExcludedIds.insert(item.clipId) }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.checkbox)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.snippetAttributed(isDark: colorScheme == .dark))
                                    .font(.body)
                                    .lineLimit(2)
                                Text(item.project.isEmpty ? item.relativeAge : "\(item.project) · \(item.relativeAge)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(.quaternary.opacity(isIncluded ? 0.45 : 0.18), in: RoundedRectangle(cornerRadius: 8))
                        .opacity(isIncluded ? 1 : 0.55)
                    }
                }
                .padding(16)
            }

            Rectangle().fill(AbraTheme.hairlineStrong).frame(height: 1)

            HStack(spacing: 10) {
                Button("Reject \(included.count)…") {
                    pendingBulkBatch = included
                    confirmBulkReject = true
                }
                .buttonStyle(AbraSecondaryButtonStyle())
                .disabled(included.isEmpty || isBulkBusy || !store.engineReady)

                Spacer()

                Button(isBulkBusy ? "Applying…" : "Approve \(included.count)…") {
                    pendingBulkBatch = included
                    confirmBulkApprove = true
                }
                .buttonStyle(AbraPrimaryButtonStyle())
                .disabled(included.isEmpty || isBulkBusy || !store.engineReady)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(AbraTheme.cardRaised)
        }
        .background(AbraTheme.canvas)
    }

    private func undoToast(_ undo: ReviewSessionUndo) -> some View {
        HStack(spacing: 10) {
            Text(undo.actionLabel)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(AbraTheme.invInk)
            Button("Undo ⌘Z") {
                store.onReviewUndo?(undo.clipId, undo.reviewedAt) { err in
                    if let err { errorBanner = err }
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12.5, weight: .bold))
            .foregroundStyle(AbraTheme.invInk)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(AbraTheme.invFill, in: Capsule())
        .shadow(color: .black.opacity(0.24), radius: 12, y: 5)
    }

    // MARK: Empty States

    private var emptyAllCaughtUp: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(AbraTheme.ink2)
            Text("All caught up")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            Text("\(max(store.learning.verifiedClips, store.status.verifiedClipCount)) verified clips · Approved clips teach memory and improve voice adaptation.")
                .font(.system(size: 13))
                .foregroundStyle(AbraTheme.ink2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            Button("How review items appear") {
                showTeacherHelp = true
            }
            .buttonStyle(AbraGhostButtonStyle(compact: true))
            .popover(isPresented: $showTeacherHelp, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Background review")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AbraTheme.ink)
                    Text("Turn on “Review recordings automatically” in Personalization (or click Run now) to audit recent dictations. Only real word differences show up here.")
                        .font(.system(size: 12))
                        .foregroundStyle(AbraTheme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(width: 310)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AbraTheme.canvas)
        .padding(32)
    }

    private var emptyNoMatches: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(AbraTheme.ink2)
            Text("No matches")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            Button("Clear filters") {
                searchText = ""
                selectedProject = ""
            }
            .buttonStyle(AbraSecondaryButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AbraTheme.canvas)
    }

    // MARK: Actions & Keyboard Triage

    private func ensureSelectionValid() {
        let visibleIds = Set(filteredItems.map(\.clipId))
        let kept = selection.intersection(visibleIds)
        if !kept.isEmpty {
            if kept != selection { selection = kept }
            if let anchor = lastAnchorId, !kept.contains(anchor) {
                lastAnchorId = kept.first
            } else if lastAnchorId == nil {
                lastAnchorId = kept.first
            }
            if let end = rangeEndpointId, !kept.contains(end) {
                rangeEndpointId = lastAnchorId
            } else if rangeEndpointId == nil {
                rangeEndpointId = lastAnchorId
            }
            return
        }
        if let first = filteredItems.first {
            selection = [first.clipId]
            lastAnchorId = first.clipId
            rangeEndpointId = first.clipId
        } else {
            selection = []
            lastAnchorId = nil
            rangeEndpointId = nil
        }
    }

    private func nextSelectionId(removing idsToRemove: Set<Int>) -> Int? {
        let currentList = filteredItems
        guard let firstIdx = currentList.firstIndex(where: { idsToRemove.contains($0.clipId) }) else {
            return currentList.first(where: { !idsToRemove.contains($0.clipId) })?.clipId
        }
        for i in (firstIdx + 1)..<currentList.count {
            if !idsToRemove.contains(currentList[i].clipId) { return currentList[i].clipId }
        }
        for i in stride(from: firstIdx - 1, through: 0, by: -1) {
            if !idsToRemove.contains(currentList[i].clipId) { return currentList[i].clipId }
        }
        return nil
    }

    private func beginEdit(_ item: ReviewItem) {
        editDraft = item.teacherText.isEmpty ? item.finalText : item.teacherText
        editingClipId = item.clipId
        DispatchQueue.main.async { editorFocused = true }
    }

    private func cancelEdit() {
        editingClipId = nil
        editDraft = ""
        editorFocused = false
    }

    private func submitSingle(_ item: ReviewItem, decision: String, custom: String?) {
        guard !busyIds.contains(item.clipId), !isBulkBusy, store.engineReady else { return }
        let trimmedCustom = custom?.trimmingCharacters(in: .whitespacesAndNewlines)
        if decision == "edit", (trimmedCustom ?? "").isEmpty { return }
        errorBanner = nil
        store.audioPlayer.stop()
        busyIds.insert(item.clipId)
        let nextId = nextSelectionId(removing: [item.clipId])

        store.onReviewDecide?(item.clipId, decision, trimmedCustom) { err in
            busyIds.remove(item.clipId)
            if let err {
                errorBanner = err
            } else {
                if editingClipId == item.clipId {
                    editingClipId = nil
                    editDraft = ""
                    editorFocused = false
                }
                if selection == [item.clipId] {
                    withAnimation(.easeOut(duration: 0.18)) {
                        selection = nextId.map { [$0] } ?? []
                        lastAnchorId = nextId
                        rangeEndpointId = nextId
                    }
                }
            }
        }
    }

    private func runBulkDecision(_ decision: String, targets: [ReviewItem]) {
        guard !targets.isEmpty, !isBulkBusy, store.engineReady else { return }
        errorBanner = nil
        store.audioPlayer.stop()
        let targetIds = Set(targets.map(\.clipId))
        let nextId = nextSelectionId(removing: targetIds)
        let payload: [[String: Any]] = targets.map { ["clip_id": $0.clipId, "decision": decision] }
        isBulkBusy = true
        busyIds.formUnion(targetIds)

        store.onReviewDecideBatch?(payload) { err, succeededIds, failedIds in
            isBulkBusy = false
            busyIds.subtract(targetIds)
            if let err {
                errorBanner = err
            } else if !failedIds.isEmpty {
                errorBanner = "\(succeededIds.count) updated; \(failedIds.count) could not be updated."
                selection = failedIds
                lastAnchorId = failedIds.first
                rangeEndpointId = failedIds.first
            } else {
                bulkExcludedIds.removeAll()
                withAnimation(.easeOut(duration: 0.18)) {
                    selection = nextId.map { [$0] } ?? []
                    lastAnchorId = nextId
                    rangeEndpointId = nextId
                }
            }
        }
    }

    private func moveSelection(delta: Int, extendRange: Bool = false) {
        let list = filteredItems
        guard !list.isEmpty else { return }
        let active = effectiveSelection
        let anchorId = lastAnchorId ?? active.first ?? list[0].clipId
        let currentEndId = rangeEndpointId ?? anchorId
        guard let anchorIdx = list.firstIndex(where: { $0.clipId == anchorId }),
              let endIdx = list.firstIndex(where: { $0.clipId == currentEndId }) else {
            selection = [list[0].clipId]
            lastAnchorId = list[0].clipId
            rangeEndpointId = list[0].clipId
            return
        }
        let targetIdx = min(max(endIdx + delta, 0), list.count - 1)
        let targetId = list[targetIdx].clipId
        if extendRange {
            let lo = min(anchorIdx, targetIdx)
            let hi = max(anchorIdx, targetIdx)
            selection = Set(list[lo...hi].map(\.clipId))
            lastAnchorId = anchorId
            rangeEndpointId = targetId
        } else {
            selection = [targetId]
            lastAnchorId = targetId
            rangeEndpointId = targetId
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard store.selectedPane == .review,
                  event.window?.isKeyWindow == true,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            else { return event }

            // Esc exits edit mode cleanly even when TextEditor has focus
            if event.keyCode == 53, editingClipId != nil {
                cancelEdit()
                return nil
            }

            // Never hijack typing inside TextEditor or search/text fields
            if event.window?.firstResponder is NSTextView {
                return event
            }

            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case "j":
                moveSelection(delta: 1)
                return nil
            case "k":
                moveSelection(delta: -1)
                return nil
            case " ":
                guard !event.isARepeat else { return nil }
                // Let keyboard-focused controls (e.g. buttons) handle Space natively
                if event.window?.firstResponder is NSControl {
                    return event
                }
                if let item = singleSelected, !item.audioPath.isEmpty {
                    store.audioPlayer.toggle(path: item.audioPath)
                    return nil
                }
                return event
            case "a":
                guard !event.isARepeat, editingClipId == nil else { return nil }
                if let item = singleSelected {
                    submitSingle(item, decision: "approve", custom: nil)
                    return nil
                }
                return event
            case "r":
                guard !event.isARepeat, editingClipId == nil else { return nil }
                if let item = singleSelected {
                    submitSingle(item, decision: "reject", custom: nil)
                    return nil
                }
                return event
            case "e":
                guard !event.isARepeat, editingClipId == nil else { return nil }
                if let item = singleSelected {
                    beginEdit(item)
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

private struct ReviewQueueRow: View {
    let item: ReviewItem
    let selected: Bool
    let onSelect: () -> Void

    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                Capsule()
                    .fill(selected ? AbraTheme.ink : Color.clear)
                    .frame(width: 3, height: 34)

                VStack(alignment: .leading, spacing: 5) {
                    Text(item.snippetAttributed(isDark: scheme == .dark))
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .lineLimit(2)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        if !item.project.isEmpty {
                            Text(item.project)
                                .fontWeight(.medium)
                                .foregroundStyle(selected ? AbraTheme.ink2 : AbraTheme.ink3)
                        }
                        if !item.project.isEmpty && !item.relativeAge.isEmpty {
                            Text("·")
                        }
                        if !item.relativeAge.isEmpty {
                            Text(item.relativeAge)
                        }
                        Text("·")
                        Text(String(format: "%.1fs", item.durationS))
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(AbraTheme.ink3)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        selected
                            ? AbraTheme.card
                            : (hovered ? AbraTheme.card.opacity(0.65) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected
                            ? AbraTheme.hairlineStrong
                            : (hovered ? AbraTheme.hairline : Color.clear),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: selected && scheme == .light ? Color.black.opacity(0.055) : Color.clear,
                radius: 3,
                y: 1
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.14), value: hovered)
        .animation(.snappy(duration: 0.15), value: selected)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }
}
