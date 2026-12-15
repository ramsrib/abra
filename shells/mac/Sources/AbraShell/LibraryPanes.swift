// LibraryPanes.swift — History (dense list + inspector with audio playback and
// Fix & Teach), Dictionary (native Table + add-rule popover), and Memory
// (native Table with multi-select and delete).

import AppKit
import SwiftUI

// MARK: - History Pane (List + Inspector)

struct HistoryPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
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
                    placeholder: "Search recent dictations",
                    focusNonce: store.selectedPane == .history ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 260)

                Spacer()

                if let msg = statusMessage {
                    Label(msg, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    let total = max(store.recentTotal, store.recentClips.count)
                    Text("\(total) \(total == 1 ? "clip" : "clips")")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if let err = errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    Text(err).font(.callout).foregroundStyle(.primary)
                    Spacer()
                    Button("Dismiss") { errorMessage = nil }.buttonStyle(.borderless).font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06))
                Divider()
            }

            if filteredClips.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 36))
                        .foregroundStyle(.tertiary)
                    Text(searchText.isEmpty ? "No dictations recorded yet" : "No matching dictations")
                        .font(.title3.weight(.semibold))
                    Text("Hold \(store.hotkey.shortLabel) to dictate. Every clip shows up here for playback, copy, or correction.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    historyListColumn
                        .frame(minWidth: 300, idealWidth: 350, maxWidth: 440)
                    historyInspectorColumn
                        .frame(minWidth: 360, maxWidth: .infinity)
                }
            }
        }
        .onAppear { ensureSelection() }
        .onDisappear { store.audioPlayer.stop() }
        .onChange(of: store.recentClips) { _ in ensureSelection() }
        .onChange(of: selectedId) { _ in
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
                VStack(alignment: .leading, spacing: 4) {
                    Text(clip.displayText)
                        .font(.body)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        if !clip.project.isEmpty {
                            Text(clip.project)
                            Text("·")
                        }
                        if !clip.relativeAge.isEmpty {
                            Text(clip.relativeAge)
                            Text("·")
                        }
                        Text(String(format: "%.1fs", clip.durationS))
                        Spacer(minLength: 4)
                        if !clip.corrected.isEmpty {
                            Text("corrected")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        } else if clip.repaired {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .tag(clip.clipId)
            }

            if store.recentNextCursor != nil {
                HStack {
                    Text("Showing \(store.recentClips.count) of \(max(store.recentTotal, store.recentClips.count))")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Load more") { store.onLoadMoreHistory?() }
                        .controlSize(.small)
                }
                .padding(.vertical, 6)
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private var historyInspectorColumn: some View {
        if let clip = selectedClip {
            let isEditing = editingClipId == clip.clipId
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 6) {
                        if !clip.relativeAge.isEmpty { Text("\(clip.relativeAge) ago") }
                        if !clip.project.isEmpty {
                            if !clip.relativeAge.isEmpty { Text("·") }
                            Text(clip.project)
                        }
                        Text("·")
                        Text("Clip #\(clip.clipId)")
                        if !clip.corrected.isEmpty {
                            Label("Corrected", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                        Spacer()
                        Text("\(clip.totalMs) ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)

                    if !clip.audioPath.isEmpty {
                        ClipAudioPlayerBar(
                            player: store.audioPlayer,
                            audioPath: clip.audioPath,
                            fallbackDuration: clip.durationS
                        )
                    }

                    if isEditing {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(clip.corrected.isEmpty ? "Correct transcript" : "Edit correction")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            MultiLineEditor(text: $editDraft, minHeight: 96)
                            Text("Saving updates correction memory immediately and marks this clip verified for voice adaptation.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(clip.displayText)
                            .font(.system(size: 15))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

                        if !clip.corrected.isEmpty && clip.corrected != clip.finalText {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Original paste")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(clip.finalText)
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if clip.repaired && clip.rawText != clip.finalText {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Raw local STT")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(clip.rawText)
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 10) {
                        if isEditing {
                            Button("Cancel") {
                                editingClipId = nil
                                editDraft = ""
                            }
                            .keyboardShortcut(.cancelAction)
                            .disabled(savingEdit)

                            Spacer()

                            Button(savingEdit ? "Saving…" : "Save Correction") {
                                submitCorrection(clip)
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(savingEdit || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } else {
                            Button {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(clip.displayText, forType: .string)
                                copiedClipId = clip.clipId
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                    if copiedClipId == clip.clipId { copiedClipId = nil }
                                }
                            } label: {
                                Label(
                                    copiedClipId == clip.clipId ? "Copied" : "Copy",
                                    systemImage: copiedClipId == clip.clipId ? "checkmark" : "doc.on.doc"
                                )
                            }

                            Spacer()

                            Button {
                                editingClipId = clip.clipId
                                editDraft = clip.displayText
                            } label: {
                                Label(
                                    clip.corrected.isEmpty ? "Correct…" : "Edit Correction…",
                                    systemImage: "pencil"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .controlSize(.large)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.bar)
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
                    placeholder: "Filter dictionary rules",
                    focusNonce: store.selectedPane == .dictionary ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 240)

                Spacer()

                if !deletableSelected.isEmpty {
                    Button(role: .destructive) {
                        deleteSelected(deletableSelected)
                    } label: {
                        Label("Delete (\(deletableSelected.count))", systemImage: "trash")
                    }
                    .controlSize(.regular)
                }

                Button {
                    showAddPopover = true
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
                    addRulePopover
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if let err = dictError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    Text(err).font(.callout).foregroundStyle(.primary)
                    Spacer()
                    Button("Dismiss") { dictError = nil }.buttonStyle(.borderless).font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06))
                Divider()
            }

            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Heard", value: \.heard) { rule in
                    Text(rule.heard)
                        .foregroundStyle(rule.builtin ? .secondary : .primary)
                }
                TableColumn("Replacement", value: \.replacement) { rule in
                    Text(rule.replacement)
                        .fontWeight(rule.builtin ? .regular : .medium)
                        .foregroundStyle(rule.builtin ? .secondary : .primary)
                }
                TableColumn("Source") { rule in
                    Text(rule.builtin ? "Built-in" : "You")
                        .font(.callout)
                        .foregroundStyle(rule.builtin ? .tertiary : .secondary)
                }
                .width(min: 70, ideal: 90, max: 110)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: false))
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

    private var addRulePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add dictionary rule")
                .font(.headline)
            TextField("Heard (e.g. ctu)", text: $newHeard)
                .textFieldStyle(.roundedBorder)
            TextField("Should be (e.g. CPU)", text: $newReplacement)
                .textFieldStyle(.roundedBorder)
                .onSubmit { addRule() }
            HStack {
                Text(store.dictPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Button("Cancel") { showAddPopover = false }
                Button("Add") { addRule() }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        newHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || newReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
            }
        }
        .padding(16)
        .frame(width: 320)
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SearchFieldRepresentable(
                    text: $searchText,
                    placeholder: "Filter learned corrections",
                    focusNonce: store.selectedPane == .memory ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 240)

                Spacer()

                if !selection.isEmpty {
                    Button(role: .destructive) {
                        deleteIds(selection)
                    } label: {
                        Label("Forget (\(selection.count))", systemImage: "trash")
                    }
                } else {
                    Text("\(store.memoryEntries.count) learned")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if let err = errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    Text(err).font(.callout).foregroundStyle(.primary)
                    Spacer()
                    Button("Dismiss") { errorMessage = nil }.buttonStyle(.borderless).font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06))
                Divider()
            }

            if store.memoryEntries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "brain")
                        .font(.system(size: 36))
                        .foregroundStyle(.tertiary)
                    Text("No learned corrections yet")
                        .font(.title3.weight(.semibold))
                    Text("Approve items in Review, correct clips in History, or edit pasted prompts in Temple — abra learns automatically.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(rows, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("Heard", value: \.heard) { entry in
                        Text(entry.heard)
                    }
                    TableColumn("Corrected", value: \.corrected) { entry in
                        Text(entry.corrected)
                            .fontWeight(.medium)
                            .foregroundStyle(.primary)
                    }
                    TableColumn("Project", value: \.contextHint) { entry in
                        Text(entry.contextHint.isEmpty ? "—" : entry.contextHint)
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 70, ideal: 100, max: 140)
                    TableColumn("Seen", value: \.count) { entry in
                        Text("×\(entry.count)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 48, ideal: 58, max: 72)
                    TableColumn("Last seen", value: \.lastSeenAt) { entry in
                        Text(String(entry.lastSeenAt.prefix(10)))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 84, ideal: 96, max: 120)
                    TableColumn("Source", value: \.source) { entry in
                        Text(prettySource(entry.source))
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                    }
                    .width(min: 76, ideal: 92, max: 120)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .contextMenu(forSelectionType: MemoryEntry.ID.self) { ids in
                    if !ids.isEmpty {
                        Button("Forget \(ids.count == 1 ? "Correction" : "\(ids.count) Corrections")", role: .destructive) {
                            deleteIds(ids)
                        }
                    }
                }
                .onDeleteCommand {
                    if !selection.isEmpty { deleteIds(selection) }
                }
            }
        }
    }

    private func prettySource(_ raw: String) -> String {
        switch raw {
        case "user_edit": return "Edit"
        case "teacher_approved": return "Review"
        default: return raw.replacingOccurrences(of: "_", with: " ").capitalized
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
