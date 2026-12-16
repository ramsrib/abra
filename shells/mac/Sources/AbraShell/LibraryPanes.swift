// LibraryPanes.swift — High-contrast monochrome History (custom list +
// inspector with audio playback, Copy, and Correct), Dictionary, and Memory
// panes sharing a fixed 52pt toolbar bar (zero layout jump on selection or
// pane switching) and custom hover/selection tables with zero blue highlights.

import AppKit
import SwiftUI

// MARK: - History Pane (List + Inspector)

struct HistoryPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
    @State private var searchDebounce: DispatchWorkItem? = nil
    @State private var selectedId: Int? = nil
    @State private var editingClipId: Int? = nil
    @State private var editDraft = ""
    @State private var savingEdit = false
    @State private var copiedClipId: Int? = nil
    @State private var statusMessage: String? = nil
    @State private var errorMessage: String? = nil
    @FocusState private var listFocused: Bool

    private var filteredClips: [RecentClipItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.recentClips }
        return store.recentClips.filter {
            $0.displayText.lowercased().contains(q)
                || $0.rawText.lowercased().contains(q)
                || $0.project.lowercased().contains(q)
        }
    }

    private var selectedClip: RecentClipItem? {
        guard let selectedId else { return filteredClips.first }
        return filteredClips.first { $0.clipId == selectedId }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AbraSearchField(
                    text: $searchText,
                    placeholder: "Search",
                    focusNonce: store.selectedPane == .history ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 240)

                Spacer()

                if let msg = statusMessage {
                    HStack(spacing: 6) {
                        AbraStatusDot(style: .solid, size: 6)
                        Text(msg)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AbraTheme.ink)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(AbraTheme.cardRaised)
            .animation(.snappy(duration: 0.16), value: statusMessage)

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

            if let err = errorMessage {
                HStack(spacing: 8) {
                    AbraStatusDot(style: .warning, size: 7)
                    Text(err).font(.system(size: 12.5, weight: .medium)).foregroundStyle(AbraTheme.ink)
                    Spacer()
                    Button("Dismiss") { errorMessage = nil }
                        .buttonStyle(AbraGhostButtonStyle(compact: true))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(AbraTheme.cardRaised)
                Rectangle().fill(AbraTheme.hairline).frame(height: 1)
            }

            if filteredClips.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: searchText.isEmpty ? "waveform" : "magnifyingglass")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(AbraTheme.ink2)
                    Text(searchText.isEmpty ? "No dictations recorded yet" : "No matching dictations")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AbraTheme.ink)
                    if searchText.isEmpty {
                        Text("Hold \(store.hotkey.shortLabel) to dictate. Every clip shows up here for playback, copy, or correction.")
                            .font(.system(size: 13))
                            .foregroundStyle(AbraTheme.ink2)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)
                    } else {
                        Button("Clear search") { searchText = "" }
                            .buttonStyle(AbraSecondaryButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AbraTheme.canvas)
            } else {
                HSplitView {
                    historyListColumn
                        .frame(minWidth: 270, idealWidth: 320, maxWidth: 400)
                    historyInspectorColumn
                        .frame(minWidth: 330, maxWidth: .infinity)
                }
            }
        }
        .onAppear { ensureSelection() }
        .onDisappear {
            searchDebounce?.cancel()
            store.audioPlayer.stop()
        }
        .onChange(of: store.recentClips) { ensureSelection() }
        .onChange(of: searchText) { _, newQuery in
            searchDebounce?.cancel()
            let q = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let work = DispatchWorkItem {
                store.onSearchHistory?(q)
            }
            searchDebounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
            ensureSelection()
        }
        .onChange(of: selectedId) {
            store.audioPlayer.stop()
            if editingClipId != selectedId {
                editingClipId = nil
                editDraft = ""
            }
        }
    }

    private var historyListColumn: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(filteredClips) { clip in
                        HistoryListRow(
                            clip: clip,
                            selected: selectedClip?.clipId == clip.clipId
                        ) {
                            listFocused = true
                            withAnimation(.snappy(duration: 0.14)) {
                                selectedId = clip.clipId
                            }
                        }
                        .id(clip.clipId)
                    }

                    if store.recentNextCursor != nil {
                        HStack {
                            Text("Showing \(store.recentClips.count) of \(max(store.recentTotal, store.recentClips.count))")
                                .font(.system(size: 12, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(AbraTheme.ink3)
                            Spacer()
                            Button("Load more") { store.onLoadMoreHistory?() }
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
            .focused($listFocused)
            .onKeyPress(.upArrow) {
                moveHistorySelection(delta: -1, proxy: proxy)
                return .handled
            }
            .onKeyPress(.downArrow) {
                moveHistorySelection(delta: 1, proxy: proxy)
                return .handled
            }
        }
    }

    private func moveHistorySelection(delta: Int, proxy: ScrollViewProxy) {
        guard !filteredClips.isEmpty else { return }
        let curId = selectedClip?.clipId
        let curIdx = curId.flatMap { id in filteredClips.firstIndex { $0.clipId == id } } ?? 0
        let nextIdx = min(max(curIdx + delta, 0), filteredClips.count - 1)
        let targetId = filteredClips[nextIdx].clipId
        withAnimation(.snappy(duration: 0.14)) {
            selectedId = targetId
            proxy.scrollTo(targetId)
        }
    }

    @ViewBuilder
    private var historyInspectorColumn: some View {
        if let clip = selectedClip {
            let isEditing = editingClipId == clip.clipId
            let debugTooltip = "Clip #\(clip.clipId) · \(clip.totalMs) ms"

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 6) {
                        if !clip.relativeAge.isEmpty { Text("\(clip.relativeAge) ago") }
                        if !clip.project.isEmpty {
                            if !clip.relativeAge.isEmpty { Text("·") }
                            Text(clip.project)
                                .fontWeight(.medium)
                                .foregroundStyle(AbraTheme.ink)
                        }
                        if !clip.corrected.isEmpty {
                            Text("·")
                            Text("Edited")
                                .fontWeight(.semibold)
                                .foregroundStyle(AbraTheme.ink)
                        }
                        Spacer()
                        Text(String(format: "%.1fs", clip.durationS))
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                    }
                    .font(.system(size: 12.5))
                    .foregroundStyle(AbraTheme.ink2)
                    .help(debugTooltip)

                    if !clip.audioPath.isEmpty {
                        ClipAudioPlayerBar(
                            player: store.audioPlayer,
                            audioPath: clip.audioPath,
                            fallbackDuration: clip.durationS
                        )
                    }

                    if isEditing {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(clip.corrected.isEmpty ? "CORRECT TRANSCRIPT" : "EDIT CORRECTION")
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.8)
                                .foregroundStyle(AbraTheme.ink3)
                            MultiLineEditor(text: $editDraft, minHeight: 104)
                            Text("Saving updates correction memory and marks this clip verified for voice adaptation.")
                                .font(.system(size: 12))
                                .foregroundStyle(AbraTheme.ink3)
                        }
                    } else {
                        Text(clip.displayText)
                            .font(.system(size: 15))
                            .foregroundStyle(AbraTheme.ink)
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .abraCard(radius: 12)

                        if !clip.corrected.isEmpty && clip.corrected != clip.finalText {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("PASTED")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .tracking(0.8)
                                    .foregroundStyle(AbraTheme.ink3)
                                Text(clip.finalText)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(AbraTheme.ink2)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.top, 2)
                        }

                        if clip.repaired && clip.rawText != clip.finalText {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("RAW TRANSCRIPT")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .tracking(0.8)
                                    .foregroundStyle(AbraTheme.ink3)
                                Text(clip.rawText)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(AbraTheme.ink2)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.top, 2)
                        }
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
                                editingClipId = nil
                                editDraft = ""
                            }
                            .buttonStyle(AbraGhostButtonStyle())
                            .keyboardShortcut(.cancelAction)
                            .disabled(savingEdit)

                            Spacer()

                            Button {
                                submitCorrection(clip)
                            } label: {
                                HStack(spacing: 7) {
                                    Text(savingEdit ? "Saving…" : "Save Correction")
                                    AbraKeycap(label: "⌘↩")
                                }
                            }
                            .buttonStyle(AbraPrimaryButtonStyle())
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(savingEdit || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } else {
                            Button {
                                editingClipId = clip.clipId
                                editDraft = clip.displayText
                            } label: {
                                Text(clip.corrected.isEmpty ? "Correct…" : "Edit Correction…")
                            }
                            .buttonStyle(AbraSecondaryButtonStyle())

                            Spacer()

                            Button {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(clip.displayText, forType: .string)
                                copiedClipId = clip.clipId
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                    if copiedClipId == clip.clipId { copiedClipId = nil }
                                }
                            } label: {
                                Text(copiedClipId == clip.clipId ? "Copied" : "Copy")
                            }
                            .buttonStyle(AbraPrimaryButtonStyle())
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(AbraTheme.cardRaised)
                }
            }
        }
    }

    private func ensureSelection() {
        if let selectedId, filteredClips.contains(where: { $0.clipId == selectedId }) { return }
        selectedId = filteredClips.first?.clipId
    }

    private func submitCorrection(_ clip: RecentClipItem) {
        let trimmed = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !savingEdit else { return }
        savingEdit = true
        errorMessage = nil
        store.onCorrectClip?(clip.clipId, trimmed) { err in
            savingEdit = false
            if let err {
                errorMessage = err
            } else {
                editingClipId = nil
                editDraft = ""
                statusMessage = "Saved & updated memory"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    statusMessage = nil
                }
            }
        }
    }
}

private struct HistoryListRow: View {
    let clip: RecentClipItem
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
                    Text(clip.displayText)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(AbraTheme.ink)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        if !clip.project.isEmpty {
                            Text(clip.project)
                                .fontWeight(.medium)
                                .foregroundStyle(selected ? AbraTheme.ink2 : AbraTheme.ink3)
                            Text("·")
                        }
                        if !clip.relativeAge.isEmpty {
                            Text(clip.relativeAge)
                            Text("·")
                        }
                        Text(String(format: "%.1fs", clip.durationS))
                        Spacer(minLength: 4)
                        if !clip.corrected.isEmpty {
                            Text("EDITED")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(AbraTheme.ink2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(AbraTheme.fillSubtle, in: RoundedRectangle(cornerRadius: 4))
                        }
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

// MARK: - Shared Monochrome Sortable Table Header Button

private struct SortableColumnHeader: View {
    let title: String
    let active: Bool
    let ascending: Bool
    var alignment: Alignment = .leading
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.75)
                    .foregroundStyle(active || hovered ? AbraTheme.ink : AbraTheme.ink3)
                if active {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AbraTheme.ink)
                }
                if alignment == .leading { Spacer(minLength: 0) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

// MARK: - Dictionary Pane (Custom Monochrome Sortable Table + Fixed 52pt Bar)

private enum DictSortField { case heard, replacement, source }

struct DictionaryPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
    @State private var selection: Set<String> = []
    @State private var lastAnchorId: String? = nil
    @State private var sortField: DictSortField = .heard
    @State private var sortAscending: Bool = true
    @State private var showAddPopover = false
    @State private var newHeard = ""
    @State private var newReplacement = ""
    @State private var dictError: String? = nil
    @FocusState private var tableFocused: Bool

    private var rows: [DictRule] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? store.dictRules : store.dictRules.filter {
            $0.heard.lowercased().contains(q) || $0.replacement.lowercased().contains(q)
        }
        return filtered.sorted { a, b in
            let ord: ComparisonResult
            switch sortField {
            case .heard:
                ord = a.heard.localizedCaseInsensitiveCompare(b.heard)
            case .replacement:
                ord = a.replacement.localizedCaseInsensitiveCompare(b.replacement)
            case .source:
                if a.builtin != b.builtin {
                    ord = !a.builtin ? .orderedAscending : .orderedDescending
                } else {
                    ord = a.heard.localizedCaseInsensitiveCompare(b.heard)
                }
            }
            if ord != .orderedSame {
                return sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending)
            }
            return a.id < b.id
        }
    }

    private var deletableSelected: [DictRule] {
        rows.filter { selection.contains($0.id) && !$0.builtin }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Fixed 52pt toolbar bar (matches History, Review, Memory pixel-for-pixel)
            HStack(spacing: 10) {
                AbraSearchField(
                    text: $searchText,
                    placeholder: "Search",
                    focusNonce: store.selectedPane == .dictionary ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 240)

                Spacer()

                if !deletableSelected.isEmpty {
                    Button {
                        deleteSelected(deletableSelected)
                    } label: {
                        Label("Delete (\(deletableSelected.count))", systemImage: "trash")
                    }
                    .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                Button {
                    showAddPopover = true
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .buttonStyle(AbraPrimaryButtonStyle(compact: true))
                .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
                    addRulePopover
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(AbraTheme.cardRaised)
            .animation(.snappy(duration: 0.16), value: deletableSelected.count)

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

            if let err = dictError {
                HStack(spacing: 8) {
                    AbraStatusDot(style: .warning, size: 7)
                    Text(err).font(.system(size: 12.5, weight: .medium)).foregroundStyle(AbraTheme.ink)
                    Spacer()
                    Button("Dismiss") { dictError = nil }
                        .buttonStyle(AbraGhostButtonStyle(compact: true))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(AbraTheme.cardRaised)
                Rectangle().fill(AbraTheme.hairline).frame(height: 1)
            }

            if rows.isEmpty && !searchText.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(AbraTheme.ink2)
                    Text("No matching rules")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AbraTheme.ink)
                    Button("Clear search") { searchText = "" }
                        .buttonStyle(AbraSecondaryButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AbraTheme.canvas)
            } else {
                VStack(spacing: 0) {
                    // Fixed 36pt column header bar
                    HStack(spacing: 12) {
                        Spacer().frame(width: 11)
                        SortableColumnHeader(
                            title: "Heard",
                            active: sortField == .heard,
                            ascending: sortAscending
                        ) { toggleSort(.heard) }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        SortableColumnHeader(
                            title: "Replace with",
                            active: sortField == .replacement,
                            ascending: sortAscending
                        ) { toggleSort(.replacement) }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        SortableColumnHeader(
                            title: "Source",
                            active: sortField == .source,
                            ascending: sortAscending,
                            alignment: .trailing
                        ) { toggleSort(.source) }
                        .frame(width: 96, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(AbraTheme.cardRaised)

                    Rectangle().fill(AbraTheme.hairline).frame(height: 1)

                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(rows) { rule in
                                    DictTableRow(
                                        rule: rule,
                                        selected: selection.contains(rule.id),
                                        onSelect: { handleRowClick(rule.id) }
                                    )
                                    .id(rule.id)
                                    .contextMenu {
                                        let targets = selection.contains(rule.id)
                                            ? deletableSelected
                                            : (rule.builtin ? [] : [rule])
                                        if !targets.isEmpty {
                                            Button(
                                                "Delete \(targets.count == 1 ? "Rule" : "\(targets.count) Rules")",
                                                role: .destructive
                                            ) {
                                                deleteSelected(targets)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(6)
                        }
                        .background(AbraTheme.card)
                        .onChange(of: lastAnchorId) { _, id in
                            if let id {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    proxy.scrollTo(id)
                                }
                            }
                        }
                    }
                }
                .abraCard(radius: 12)
                .focusable()
                .focusEffectDisabled()
                .focused($tableFocused)
                .onKeyPress(.upArrow) {
                    moveDictSelection(delta: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    moveDictSelection(delta: 1)
                    return .handled
                }
                .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { press in
                    guard tableFocused, !showAddPopover, press.modifiers.isEmpty, !deletableSelected.isEmpty else {
                        return .ignored
                    }
                    deleteSelected(deletableSelected)
                    return .handled
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AbraTheme.canvas)
            }
        }
    }

    private func toggleSort(_ field: DictSortField) {
        withAnimation(.snappy(duration: 0.14)) {
            if sortField == field { sortAscending.toggle() }
            else { sortField = field; sortAscending = true }
        }
    }

    private func moveDictSelection(delta: Int) {
        guard !rows.isEmpty else { return }
        let curId = lastAnchorId ?? selection.first
        let curIdx = curId.flatMap { id in rows.firstIndex { $0.id == id } } ?? (delta > 0 ? -1 : rows.count)
        let nextIdx = min(max(curIdx + delta, 0), rows.count - 1)
        let targetId = rows[nextIdx].id
        withAnimation(.snappy(duration: 0.14)) {
            selection = [targetId]
            lastAnchorId = targetId
        }
    }

    private func handleRowClick(_ id: String) {
        tableFocused = true
        let mods = NSEvent.modifierFlags
        withAnimation(.snappy(duration: 0.14)) {
            if mods.contains(.command) {
                if selection.contains(id) { selection.remove(id) }
                else { selection.insert(id) }
                lastAnchorId = id
            } else if mods.contains(.shift),
                      let anchor = lastAnchorId,
                      let aIdx = rows.firstIndex(where: { $0.id == anchor }),
                      let bIdx = rows.firstIndex(where: { $0.id == id }) {
                let lo = min(aIdx, bIdx)
                let hi = max(aIdx, bIdx)
                selection = Set(rows[lo...hi].map(\.id))
            } else {
                selection = selection == [id] ? [] : [id]
                lastAnchorId = id
            }
        }
    }

    private var addRulePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add dictionary rule")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            TextField("", text: $newHeard, prompt: Text("Heard (e.g. ctu)").foregroundStyle(AbraTheme.ink3))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(AbraTheme.ink)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
            TextField("", text: $newReplacement, prompt: Text("Replace with (e.g. CPU)").foregroundStyle(AbraTheme.ink3))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(AbraTheme.ink)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                .onSubmit { addRule() }
            HStack {
                Spacer()
                Button("Cancel") { showAddPopover = false }
                    .buttonStyle(AbraGhostButtonStyle(compact: true))
                Button("Add") { addRule() }
                    .buttonStyle(AbraPrimaryButtonStyle(compact: true))
                    .disabled(
                        newHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || newReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
            }
        }
        .padding(16)
        .frame(width: 300)
        .background(AbraTheme.canvas)
    }

    private func addRule() {
        let h = newHeard.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = newReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !r.isEmpty else { return }
        dictError = nil
        store.onAddDictRule?(h, r) { err in
            if let err {
                dictError = err
            } else {
                newHeard = ""
                newReplacement = ""
                showAddPopover = false
            }
        }
    }

    private func deleteSelected(_ rules: [DictRule]) {
        dictError = nil
        for r in rules {
            store.onRemoveDictRule?(r.heard) { err in
                if let err { dictError = err }
            }
        }
        selection.subtract(rules.map(\.id))
    }
}

private struct DictTableRow: View {
    let rule: DictRule
    let selected: Bool
    let onSelect: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Capsule()
                    .fill(selected ? AbraTheme.ink : Color.clear)
                    .frame(width: 3, height: 18)

                Text(rule.heard)
                    .font(.system(size: 13))
                    .foregroundStyle(rule.builtin ? (selected ? AbraTheme.ink2 : AbraTheme.ink3) : AbraTheme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(rule.replacement)
                    .font(.system(size: 13, weight: rule.builtin ? .regular : .semibold))
                    .foregroundStyle(rule.builtin ? (selected ? AbraTheme.ink : AbraTheme.ink2) : AbraTheme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(rule.builtin ? "Built-in" : "You")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(selected ? AbraTheme.ink2 : (rule.builtin ? AbraTheme.ink3 : AbraTheme.ink2))
                    .frame(width: 96, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        selected
                            ? AbraTheme.fillMid
                            : (hovered ? AbraTheme.fillSubtle : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        selected ? AbraTheme.hairlineStrong : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.13), value: hovered)
        .animation(.snappy(duration: 0.14), value: selected)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }
}

// MARK: - Memory Pane (Custom Monochrome Sortable Table + Fixed 52pt Bar)

private enum MemorySortField { case heard, corrected, project, count, lastSeen, source }

struct MemoryPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
    @State private var selection: Set<Int> = []
    @State private var lastAnchorId: Int? = nil
    @State private var sortField: MemorySortField = .count
    @State private var sortAscending: Bool = false
    @State private var confirmForgetIds: Set<Int> = []
    @State private var showForgetConfirm = false
    @State private var errorMessage: String? = nil
    @FocusState private var tableFocused: Bool

    private var rows: [MemoryEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? store.memoryEntries : store.memoryEntries.filter {
            $0.heard.lowercased().contains(q)
                || $0.corrected.lowercased().contains(q)
                || $0.contextHint.lowercased().contains(q)
        }
        return filtered.sorted { a, b in
            let ord: ComparisonResult
            switch sortField {
            case .heard:
                ord = a.heard.localizedCaseInsensitiveCompare(b.heard)
            case .corrected:
                ord = a.corrected.localizedCaseInsensitiveCompare(b.corrected)
            case .project:
                ord = a.contextHint.localizedCaseInsensitiveCompare(b.contextHint)
            case .count:
                if a.count != b.count {
                    ord = a.count < b.count ? .orderedAscending : .orderedDescending
                } else {
                    ord = a.heard.localizedCaseInsensitiveCompare(b.heard)
                }
            case .lastSeen:
                ord = a.lastSeenAt.compare(b.lastSeenAt)
            case .source:
                ord = a.source.compare(b.source)
            }
            if ord != .orderedSame {
                return sortAscending ? (ord == .orderedAscending) : (ord == .orderedDescending)
            }
            return a.id < b.id
        }
    }

    private var visibleSelection: Set<Int> {
        let visibleIds = Set(rows.map(\.id))
        return selection.intersection(visibleIds)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Fixed 52pt toolbar bar — Forget button fades in without shifting table below
            HStack(spacing: 10) {
                AbraSearchField(
                    text: $searchText,
                    placeholder: "Search",
                    focusNonce: store.selectedPane == .memory ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 240)

                Spacer()

                if !visibleSelection.isEmpty {
                    Button {
                        requestForget(visibleSelection)
                    } label: {
                        Label("Forget (\(visibleSelection.count))", systemImage: "trash")
                    }
                    .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            .background(AbraTheme.cardRaised)
            .animation(.snappy(duration: 0.16), value: visibleSelection.count)

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

            if let err = errorMessage {
                HStack(spacing: 8) {
                    AbraStatusDot(style: .warning, size: 7)
                    Text(err).font(.system(size: 12.5, weight: .medium)).foregroundStyle(AbraTheme.ink)
                    Spacer()
                    Button("Dismiss") { errorMessage = nil }
                        .buttonStyle(AbraGhostButtonStyle(compact: true))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(AbraTheme.cardRaised)
                Rectangle().fill(AbraTheme.hairline).frame(height: 1)
            }

            if store.memoryEntries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(AbraTheme.ink2)
                    Text("No learned corrections yet")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AbraTheme.ink)
                    Text("Approve items in Review, correct clips in History, or edit pasted prompts in Temple — abra learns automatically.")
                        .font(.system(size: 13))
                        .foregroundStyle(AbraTheme.ink2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AbraTheme.canvas)
            } else if rows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(AbraTheme.ink2)
                    Text("No matching corrections")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AbraTheme.ink)
                    Button("Clear search") { searchText = "" }
                        .buttonStyle(AbraSecondaryButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AbraTheme.canvas)
            } else {
                VStack(spacing: 0) {
                    // Exact same 36pt header bar as DictionaryPane (zero jump when switching!)
                    HStack(spacing: 12) {
                        Spacer().frame(width: 11)
                        SortableColumnHeader(
                            title: "Heard",
                            active: sortField == .heard,
                            ascending: sortAscending
                        ) { toggleSort(.heard) }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        SortableColumnHeader(
                            title: "Replace with",
                            active: sortField == .corrected,
                            ascending: sortAscending
                        ) { toggleSort(.corrected) }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        SortableColumnHeader(
                            title: "Project",
                            active: sortField == .project,
                            ascending: sortAscending
                        ) { toggleSort(.project) }
                        .frame(width: 88, alignment: .leading)

                        SortableColumnHeader(
                            title: "Uses",
                            active: sortField == .count,
                            ascending: sortAscending,
                            alignment: .trailing
                        ) { toggleSort(.count) }
                        .frame(width: 52, alignment: .trailing)

                        SortableColumnHeader(
                            title: "Seen",
                            active: sortField == .lastSeen,
                            ascending: sortAscending,
                            alignment: .trailing
                        ) { toggleSort(.lastSeen) }
                        .frame(width: 64, alignment: .trailing)

                        SortableColumnHeader(
                            title: "Source",
                            active: sortField == .source,
                            ascending: sortAscending,
                            alignment: .trailing
                        ) { toggleSort(.source) }
                        .frame(width: 86, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(AbraTheme.cardRaised)

                    Rectangle().fill(AbraTheme.hairline).frame(height: 1)

                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(rows) { entry in
                                    MemoryTableRow(
                                        entry: entry,
                                        dateText: formatMemoryDate(entry.lastSeenAt),
                                        sourceText: prettySource(entry.source),
                                        selected: selection.contains(entry.id),
                                        onSelect: { handleRowClick(entry.id) }
                                    )
                                    .id(entry.id)
                                    .contextMenu {
                                        let targets = selection.contains(entry.id)
                                            ? visibleSelection
                                            : [entry.id]
                                        if !targets.isEmpty {
                                            Button(
                                                "Forget \(targets.count == 1 ? "Correction" : "\(targets.count) Corrections")",
                                                role: .destructive
                                            ) {
                                                requestForget(targets)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(6)
                        }
                        .background(AbraTheme.card)
                        .onChange(of: lastAnchorId) { _, id in
                            if let id {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    proxy.scrollTo(id)
                                }
                            }
                        }
                    }
                }
                .abraCard(radius: 12)
                .focusable()
                .focusEffectDisabled()
                .focused($tableFocused)
                .onKeyPress(.upArrow) {
                    moveMemorySelection(delta: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    moveMemorySelection(delta: 1)
                    return .handled
                }
                .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { press in
                    guard tableFocused, !showForgetConfirm, press.modifiers.isEmpty, !visibleSelection.isEmpty else {
                        return .ignored
                    }
                    requestForget(visibleSelection)
                    return .handled
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AbraTheme.canvas)
            }
        }
        .confirmationDialog(
            "Forget \(confirmForgetIds.count) learned \(confirmForgetIds.count == 1 ? "correction" : "corrections")?",
            isPresented: $showForgetConfirm,
            titleVisibility: .visible
        ) {
            Button("Forget", role: .destructive) {
                deleteIds(confirmForgetIds)
                confirmForgetIds.removeAll()
            }
            Button("Cancel", role: .cancel) {
                confirmForgetIds.removeAll()
            }
        } message: {
            Text("These phrases will no longer be suggested during AI cleanup.")
        }
    }

    private func toggleSort(_ field: MemorySortField) {
        withAnimation(.snappy(duration: 0.14)) {
            if sortField == field { sortAscending.toggle() }
            else {
                sortField = field
                sortAscending = (field != .count && field != .lastSeen)
            }
        }
    }

    private func moveMemorySelection(delta: Int) {
        guard !rows.isEmpty else { return }
        let curId = lastAnchorId ?? visibleSelection.first
        let curIdx = curId.flatMap { id in rows.firstIndex { $0.id == id } } ?? (delta > 0 ? -1 : rows.count)
        let nextIdx = min(max(curIdx + delta, 0), rows.count - 1)
        let targetId = rows[nextIdx].id
        withAnimation(.snappy(duration: 0.14)) {
            selection = [targetId]
            lastAnchorId = targetId
        }
    }

    private func handleRowClick(_ id: Int) {
        tableFocused = true
        let mods = NSEvent.modifierFlags
        withAnimation(.snappy(duration: 0.14)) {
            if mods.contains(.command) {
                if selection.contains(id) { selection.remove(id) }
                else { selection.insert(id) }
                lastAnchorId = id
            } else if mods.contains(.shift),
                      let anchor = lastAnchorId,
                      let aIdx = rows.firstIndex(where: { $0.id == anchor }),
                      let bIdx = rows.firstIndex(where: { $0.id == id }) {
                let lo = min(aIdx, bIdx)
                let hi = max(aIdx, bIdx)
                selection = Set(rows[lo...hi].map(\.id))
            } else {
                selection = selection == [id] ? [] : [id]
                lastAnchorId = id
            }
        }
    }

    private func formatMemoryDate(_ raw: String) -> String {
        guard !raw.isEmpty else { return "—" }
        let age = formatRelativeAge(raw)
        return age.isEmpty ? String(raw.prefix(10)) : age
    }

    private func prettySource(_ raw: String) -> String {
        switch raw {
        case "user_edit": return "Your edit"
        case "teacher_approved": return "Review"
        default: return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private func requestForget(_ ids: Set<Int>) {
        if ids.count > 1 {
            confirmForgetIds = ids
            showForgetConfirm = true
        } else {
            deleteIds(ids)
        }
    }

    private func deleteIds(_ ids: Set<Int>) {
        errorMessage = nil
        for id in ids {
            store.onDeleteMemory?(id) { err in
                if let err { errorMessage = err }
            }
        }
        selection.subtract(ids)
    }
}

private struct MemoryTableRow: View {
    let entry: MemoryEntry
    let dateText: String
    let sourceText: String
    let selected: Bool
    let onSelect: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Capsule()
                    .fill(selected ? AbraTheme.ink : Color.clear)
                    .frame(width: 3, height: 18)

                Text(entry.heard)
                    .font(.system(size: 13))
                    .foregroundStyle(AbraTheme.ink2)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(entry.corrected)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AbraTheme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(entry.contextHint.isEmpty ? "—" : entry.contextHint)
                    .font(.system(size: 12.5))
                    .foregroundStyle(AbraTheme.ink2)
                    .lineLimit(1)
                    .frame(width: 88, alignment: .leading)

                Text("\(entry.count)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(AbraTheme.ink2)
                    .frame(width: 52, alignment: .trailing)

                Text(dateText)
                    .font(.system(size: 12, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(selected ? AbraTheme.ink2 : AbraTheme.ink3)
                    .help(String(entry.lastSeenAt.prefix(19)))
                    .frame(width: 64, alignment: .trailing)

                Text(sourceText)
                    .font(.system(size: 12))
                    .foregroundStyle(selected ? AbraTheme.ink2 : AbraTheme.ink3)
                    .lineLimit(1)
                    .frame(width: 86, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        selected
                            ? AbraTheme.fillMid
                            : (hovered ? AbraTheme.fillSubtle : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        selected ? AbraTheme.hairlineStrong : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.13), value: hovered)
        .animation(.snappy(duration: 0.14), value: selected)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }
}
