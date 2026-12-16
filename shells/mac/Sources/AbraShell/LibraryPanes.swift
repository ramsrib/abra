// LibraryPanes.swift — History (list + inspector with audio playback, Copy, and
// Correct), Dictionary (native Table + add-rule popover), and Memory (native
// Table with relative dates, multi-select, and confirmed bulk Forget).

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
                SearchFieldRepresentable(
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
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(AbraTheme.cardRaised)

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
        List(selection: $selectedId) {
            ForEach(filteredClips) { clip in
                VStack(alignment: .leading, spacing: 5) {
                    Text(clip.displayText)
                        .font(.system(size: 13))
                        .foregroundStyle(AbraTheme.ink)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        if !clip.project.isEmpty {
                            Text(clip.project)
                                .fontWeight(.medium)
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
                .padding(.vertical, 6)
                .tag(clip.clipId)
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
                .padding(.vertical, 6)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(AbraTheme.card)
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

// MARK: - Dictionary Pane (Native Table + Add Popover)

struct DictionaryPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
    @State private var selection: Set<String> = []
    @State private var sortOrder = [KeyPathComparator(\DictRule.heard)]
    @State private var showAddPopover = false
    @State private var newHeard = ""
    @State private var newReplacement = ""
    @State private var dictError: String? = nil

    private var rows: [DictRule] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? store.dictRules : store.dictRules.filter {
            $0.heard.lowercased().contains(q) || $0.replacement.lowercased().contains(q)
        }
        return filtered.sorted(using: sortOrder)
    }

    private var deletableSelected: [DictRule] {
        rows.filter { selection.contains($0.id) && !$0.builtin }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SearchFieldRepresentable(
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
            .padding(.vertical, 10)
            .background(AbraTheme.cardRaised)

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
                Table(rows, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("Heard", value: \.heard) { rule in
                        Text(rule.heard)
                            .foregroundStyle(rule.builtin ? AbraTheme.ink3 : AbraTheme.ink)
                    }
                    TableColumn("Replace with", value: \.replacement) { rule in
                        Text(rule.replacement)
                            .fontWeight(rule.builtin ? .regular : .semibold)
                            .foregroundStyle(rule.builtin ? AbraTheme.ink2 : AbraTheme.ink)
                    }
                    TableColumn("Source") { rule in
                        Text(rule.builtin ? "Built-in" : "You")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(rule.builtin ? AbraTheme.ink3 : AbraTheme.ink2)
                    }
                    .width(min: 72, ideal: 92, max: 112)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .scrollContentBackground(.hidden)
                .background(AbraTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(AbraTheme.hairline, lineWidth: 1)
                )
                .padding(16)
                .background(AbraTheme.canvas)
                .contextMenu(forSelectionType: DictRule.ID.self) { ids in
                    let targets = rows.filter { ids.contains($0.id) && !$0.builtin }
                    if !targets.isEmpty {
                        Button("Delete \(targets.count == 1 ? "Rule" : "\(targets.count) Rules")", role: .destructive) {
                            deleteSelected(targets)
                        }
                    }
                }
                .onDeleteCommand {
                    if !deletableSelected.isEmpty {
                        deleteSelected(deletableSelected)
                    }
                }
            }
        }
    }

    private var addRulePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add dictionary rule")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AbraTheme.ink)
            TextField("Heard (e.g. ctu)", text: $newHeard)
                .textFieldStyle(.roundedBorder)
            TextField("Replace with (e.g. CPU)", text: $newReplacement)
                .textFieldStyle(.roundedBorder)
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

// MARK: - Memory Pane (Native Table)

struct MemoryPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
    @State private var selection: Set<Int> = []
    @State private var sortOrder = [KeyPathComparator(\MemoryEntry.count, order: .reverse)]
    @State private var confirmForgetIds: Set<Int> = []
    @State private var showForgetConfirm = false
    @State private var errorMessage: String? = nil

    private var rows: [MemoryEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? store.memoryEntries : store.memoryEntries.filter {
            $0.heard.lowercased().contains(q)
                || $0.corrected.lowercased().contains(q)
                || $0.contextHint.lowercased().contains(q)
        }
        return filtered.sorted(using: sortOrder)
    }

    private var visibleSelection: Set<Int> {
        let visibleIds = Set(rows.map(\.id))
        return selection.intersection(visibleIds)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SearchFieldRepresentable(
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
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(AbraTheme.cardRaised)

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
                Table(rows, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("Heard", value: \.heard) { entry in
                        Text(entry.heard)
                            .foregroundStyle(AbraTheme.ink2)
                    }
                    TableColumn("Replace with", value: \.corrected) { entry in
                        Text(entry.corrected)
                            .fontWeight(.semibold)
                            .foregroundStyle(AbraTheme.ink)
                    }
                    TableColumn("Project", value: \.contextHint) { entry in
                        Text(entry.contextHint.isEmpty ? "—" : entry.contextHint)
                            .foregroundStyle(AbraTheme.ink2)
                    }
                    .width(min: 70, ideal: 96, max: 130)
                    TableColumn("Uses", value: \.count) { entry in
                        Text("\(entry.count)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AbraTheme.ink2)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 44, ideal: 54, max: 68)
                    TableColumn("Last seen", value: \.lastSeenAt) { entry in
                        Text(formatMemoryDate(entry.lastSeenAt))
                            .font(.system(size: 12, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AbraTheme.ink3)
                            .help(String(entry.lastSeenAt.prefix(19)))
                    }
                    .width(min: 70, ideal: 86, max: 108)
                    TableColumn("Learned from", value: \.source) { entry in
                        Text(prettySource(entry.source))
                            .font(.system(size: 12))
                            .foregroundStyle(AbraTheme.ink3)
                    }
                    .width(min: 80, ideal: 96, max: 118)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .scrollContentBackground(.hidden)
                .background(AbraTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(AbraTheme.hairline, lineWidth: 1)
                )
                .padding(16)
                .background(AbraTheme.canvas)
                .contextMenu(forSelectionType: MemoryEntry.ID.self) { ids in
                    let targets = ids.intersection(Set(rows.map(\.id)))
                    if !targets.isEmpty {
                        Button("Forget \(targets.count == 1 ? "Correction" : "\(targets.count) Corrections")", role: .destructive) {
                            requestForget(targets)
                        }
                    }
                }
                .onDeleteCommand {
                    if !visibleSelection.isEmpty { requestForget(visibleSelection) }
                }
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
