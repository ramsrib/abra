// ReviewPane.swift — Scalable Shadow Teacher triage queue (works cleanly at
// 2 items and at 500+): dense 56pt list + focused inspector with inline WAV
// audio playback, keyboard triage (J/K, A, R, E, Space, ⌘Z Undo), and safe
// multi-select bulk preview.

import AppKit
import SwiftUI

// MARK: - Shared UI primitives (used by ReviewPane and LibraryPanes)

struct SearchFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var focusNonce: Int

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.controlSize = .regular
        return field
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            if focusNonce > 0 {
                DispatchQueue.main.async {
                    nsView.window?.makeFirstResponder(nsView)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, initialNonce: focusNonce)
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        @Binding var text: String
        var lastFocusNonce: Int

        init(text: Binding<String>, initialNonce: Int) {
            self._text = text
            self.lastFocusNonce = initialNonce
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            if text != field.stringValue {
                text = field.stringValue
            }
        }
    }
}

struct MultiLineEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 88

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: minHeight, maxHeight: 200)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.separator, lineWidth: 1)
            )
    }
}

struct ClipAudioPlayerBar: View {
    @ObservedObject var player: ClipAudioPlayer
    let audioPath: String
    let fallbackDuration: Double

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
        HStack(spacing: 10) {
            Button {
                player.toggle(path: audioPath)
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isPlaying ? "Pause (Space)" : "Play clip audio (Space)")

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                        .frame(height: 5)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(5, geo.size.width * fraction), height: 5)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = Double(value.location.x / max(1, geo.size.width))
                            player.seek(path: audioPath, fraction: frac)
                        }
                )
            }
            .frame(height: 20)

            Text("\(formatClock(current)) / \(formatClock(duration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 68, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    private func formatClock(_ t: Double) -> String {
        let secs = max(0, Int(t.rounded(.down)))
        return String(format: "%d:%02d", secs / 60, secs % 60)
    }
}

struct KeycapBadge: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.tertiary, lineWidth: 0.75))
    }
}

// MARK: - Review Sort Mode

enum ReviewSortMode: String, CaseIterable, Identifiable {
    case newest = "Newest"
    case oldest = "Oldest"
    case smallestDiff = "Smallest change first"
    case longestClip = "Longest clip"

    var id: String { rawValue }
}

// MARK: - Review Pane

struct ReviewPane: View {
    @ObservedObject var store: AbraStore

    @State private var searchText = ""
    @State private var selectedProject = ""   // "" = All projects
    @State private var sortMode: ReviewSortMode = .newest
    @State private var selection: Set<Int> = []
    @State private var editingClipId: Int? = nil
    @State private var editDraft: String = ""
    @State private var busyIds: Set<Int> = []
    @State private var bulkExcludedIds: Set<Int> = []
    @State private var confirmBulkApprove = false
    @State private var errorBanner: String? = nil
    @State private var keyMonitor: Any? = nil
    @FocusState private var editorFocused: Bool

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

    private var selectedItems: [ReviewItem] {
        let byId = Dictionary(uniqueKeysWithValues: filteredItems.map { ($0.clipId, $0) })
        return filteredItems.compactMap { selection.contains($0.clipId) ? byId[$0.clipId] : nil }
    }

    private var singleSelected: ReviewItem? {
        selectedItems.count == 1 ? selectedItems[0] : nil
    }

    private var totalRemaining: Int {
        max(store.status.flaggedCount, store.reviewTotal, store.reviewItems.count)
    }

    private var sessionProgress: Double {
        let denom = store.reviewedThisSession + totalRemaining
        guard denom > 0 else { return 0 }
        return Double(store.reviewedThisSession) / Double(denom)
    }

    var body: some View {
        VStack(spacing: 0) {
            stickyHeader

            if !store.engineReady {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(store.engineStateLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.45))
                Divider()
            }

            if let err = errorBanner {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(nsColor: .systemRed))
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(Color(nsColor: .systemRed))
                    Spacer()
                    Button("Dismiss") { errorBanner = nil }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color(nsColor: .systemRed).opacity(0.08))
                Divider()
            }

            if store.reviewItems.isEmpty {
                emptyAllCaughtUp
            } else if filteredItems.isEmpty {
                emptyNoMatches
            } else {
                HSplitView {
                    queueListColumn
                        .frame(minWidth: 300, idealWidth: 350, maxWidth: 440)
                    inspectorColumn
                        .frame(minWidth: 360, maxWidth: .infinity)
                }
                .opacity(store.engineReady ? 1 : 0.55)
            }
        }
        .onAppear {
            ensureSelectionValid()
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
            store.audioPlayer.stop()
        }
        .onChange(of: store.reviewItems) { _ in
            ensureSelectionValid()
        }
        .onChange(of: selection) { _ in
            store.audioPlayer.stop()
            bulkExcludedIds.removeAll()
            if let editing = editingClipId, !selection.contains(editing) {
                editingClipId = nil
                editDraft = ""
                editorFocused = false
            }
        }
        .confirmationDialog(
            "Approve \(bulkApproveCandidates.count) clips?",
            isPresented: $confirmBulkApprove,
            titleVisibility: .visible
        ) {
            Button("Approve \(bulkApproveCandidates.count) Clips", role: .none) {
                runBulkDecision("approve")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Approved transcripts update correction memory and become verified training data for your local LoRA adapter.")
        }
    }

    // MARK: Sticky Filter & Session Header

    private var stickyHeader: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SearchFieldRepresentable(
                    text: $searchText,
                    placeholder: "Search diffs",
                    focusNonce: store.selectedPane == .review ? store.focusSearchNonce : 0
                )
                .frame(maxWidth: 230)

                Picker("Project", selection: $selectedProject) {
                    Text("All projects (\(totalRemaining))").tag("")
                    ForEach(store.reviewProjects.filter { !$0.name.isEmpty }) { p in
                        Text("\(p.name) (\(p.count))").tag(p.name)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 165)

                Picker("Sort", selection: $sortMode) {
                    ForEach(ReviewSortMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 165)

                Spacer(minLength: 8)

                Text("\(store.reviewedThisSession) reviewed · \(totalRemaining) left")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            // 2pt progress hairline across the pane
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.08))
                    if sessionProgress > 0 {
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * sessionProgress)
                            .animation(.easeOut(duration: 0.2), value: sessionProgress)
                    }
                }
            }
            .frame(height: 2)
        }
    }

    // MARK: Dense Queue List Column

    private var queueListColumn: some View {
        List(selection: $selection) {
            ForEach(filteredItems) { item in
                reviewListRow(item)
                    .tag(item.clipId)
            }

            if store.reviewNextCursor != nil {
                HStack {
                    Text("Showing \(store.reviewItems.count) of \(totalRemaining)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Load more") {
                        store.onLoadMoreReview?()
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 6)
            }
        }
        .listStyle(.inset)
    }

    private func reviewListRow(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.snippetAttributed)
                .font(.body)
                .lineLimit(2)
                .truncationMode(.tail)

            HStack(spacing: 5) {
                if !item.project.isEmpty {
                    Text(item.project)
                }
                if !item.project.isEmpty && !item.relativeAge.isEmpty {
                    Text("·")
                }
                if !item.relativeAge.isEmpty {
                    Text(item.relativeAge)
                }
                Text("·")
                Text(String(format: "%.1fs", item.durationS))
                Spacer(minLength: 4)
                Text("\(item.changedWords) \(item.changedWords == 1 ? "word" : "words")")
                    .foregroundStyle(.tertiary)
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .frame(minHeight: 52, alignment: .leading)
    }

    // MARK: Inspector Column

    @ViewBuilder
    private var inspectorColumn: some View {
        ZStack(alignment: .bottom) {
            if selectedItems.count > 1 {
                bulkInspector(selectedItems)
            } else if let item = singleSelected {
                singleInspector(item)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("Select a clip to review")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("Use ↑ / ↓ or J / K to move through the queue.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let undo = store.lastReviewUndo {
                undoToast(undo)
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.lastReviewUndo)
    }

    private func singleInspector(_ item: ReviewItem) -> some View {
        let isEditing = editingClipId == item.clipId
        let isBusy = busyIds.contains(item.clipId) || !store.engineReady

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Metadata row
                HStack(spacing: 6) {
                    if !item.relativeAge.isEmpty {
                        Text("\(item.relativeAge) ago")
                    }
                    if !item.project.isEmpty {
                        if !item.relativeAge.isEmpty { Text("·") }
                        Text(item.project)
                    }
                    Text("·")
                    Text("Clip #\(item.clipId)")
                    Spacer()
                    if !item.teacherModel.isEmpty {
                        Text(item.teacherModel)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                // Inline audio player (only when WAV file is on disk)
                if !item.audioPath.isEmpty {
                    ClipAudioPlayerBar(
                        player: store.audioPlayer,
                        audioPath: item.audioPath,
                        fallbackDuration: item.durationS
                    )
                }

                // Focused inline diff card
                Text(item.diffAttributed)
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

                // Before / After reference rows
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("You pasted")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(item.finalText)
                            .font(.body)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Teacher heard")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(item.teacherText)
                            .font(.body)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Edit transcript")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        MultiLineEditor(text: $editDraft, minHeight: 92)
                            .focused($editorFocused)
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
                            cancelEdit()
                        }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isBusy)

                        Spacer()

                        Button {
                            submitSingle(item, decision: "edit", custom: editDraft)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Save Edit")
                                KeycapBadge(label: "⌘↩")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(isBusy || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button {
                            submitSingle(item, decision: "reject", custom: nil)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Reject")
                                KeycapBadge(label: "R")
                            }
                        }
                        .disabled(isBusy)

                        Button {
                            beginEdit(item)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Edit")
                                KeycapBadge(label: "E")
                            }
                        }
                        .disabled(isBusy)

                        Spacer()

                        Button {
                            submitSingle(item, decision: "approve", custom: nil)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Approve")
                                Text("A")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .strokeBorder(.primary.opacity(0.35), lineWidth: 0.75)
                                    )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)
                    }
                }
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
            }
        }
    }

    // MARK: Multi-Select Bulk Preview Inspector

    private var bulkApproveCandidates: [ReviewItem] {
        Array(selectedItems.filter { !bulkExcludedIds.contains($0.clipId) }.prefix(100))
    }

    private func bulkInspector(_ items: [ReviewItem]) -> some View {
        let capped = Array(items.prefix(100))
        let included = capped.filter { !bulkExcludedIds.contains($0.clipId) }
        let estCorrections = included.reduce(0) { $0 + max(1, $1.changedWords) }

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(items.count) selected")
                    .font(.title3.weight(.semibold))
                Text("Teaches ~\(estCorrections) word changes · approved clips become verified training data for your local LoRA adapter.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if items.count > 100 {
                    Text("Batch actions apply to the first 100 selected clips at a time.")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
            }
            .padding(20)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(capped) { item in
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
                                Text(item.snippetAttributed)
                                    .font(.body)
                                    .lineLimit(2)
                                Text("\(item.project.isEmpty ? "Clip #\(item.clipId)" : item.project) · \(item.changedWords)w")
                                    .font(.caption.monospacedDigit())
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

            Divider()

            HStack(spacing: 10) {
                Button("Reject \(included.count)") {
                    runBulkDecision("reject")
                }
                .disabled(included.isEmpty || !store.engineReady)

                Spacer()

                Button("Approve \(included.count)…") {
                    confirmBulkApprove = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(included.isEmpty || !store.engineReady)
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }

    private func undoToast(_ undo: ReviewSessionUndo) -> some View {
        HStack(spacing: 10) {
            Text(undo.actionLabel)
                .font(.callout)
            Button("Undo ⌘Z") {
                store.onReviewUndo?(undo.clipId) { err in
                    if let err { errorBanner = err }
                }
            }
            .buttonStyle(.borderless)
            .font(.callout.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
    }

    // MARK: Empty States

    private var emptyAllCaughtUp: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 40))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color(nsColor: .systemGreen))
            Text("All caught up")
                .font(.title3.weight(.semibold))
            Text("\(store.status.verifiedClipCount) verified clips · Approved clips teach memory and train your local LoRA adapter.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Text(verbatim: "Run abra-teacher (or make teacher) anytime to audit recent unreviewed clips.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private var emptyNoMatches: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 32))
                .foregroundStyle(.tertiary)
            Text("No matches")
                .font(.title3.weight(.semibold))
            Button("Clear filters") {
                searchText = ""
                selectedProject = ""
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions & Keyboard Triage

    private func ensureSelectionValid() {
        let visibleIds = Set(filteredItems.map(\.clipId))
        let kept = selection.intersection(visibleIds)
        if !kept.isEmpty {
            if kept != selection { selection = kept }
            return
        }
        if let first = filteredItems.first {
            selection = [first.clipId]
        } else {
            selection = []
        }
    }

    private func nextSelectionId(removing idsToRemove: Set<Int>) -> Int? {
        let currentList = filteredItems
        guard let firstIdx = currentList.firstIndex(where: { idsToRemove.contains($0.clipId) }) else {
            return currentList.first(where: { !idsToRemove.contains($0.clipId) })?.clipId
        }
        // Prefer the next item below; otherwise fall back to the one above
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
        guard !busyIds.contains(item.clipId), store.engineReady else { return }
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
                editingClipId = nil
                editDraft = ""
                editorFocused = false
                withAnimation(.easeOut(duration: 0.18)) {
                    selection = nextId.map { [$0] } ?? []
                }
            }
        }
    }

    private func runBulkDecision(_ decision: String) {
        let targets = bulkApproveCandidates
        guard !targets.isEmpty, store.engineReady else { return }
        errorBanner = nil
        store.audioPlayer.stop()
        let ids = Set(targets.map(\.clipId))
        let nextId = nextSelectionId(removing: ids)
        let payload: [[String: Any]] = targets.map { ["clip_id": $0.clipId, "decision": decision] }
        busyIds.formUnion(ids)
        store.onReviewDecideBatch?(payload) { err, _ in
            busyIds.subtract(ids)
            if let err {
                errorBanner = err
            } else {
                bulkExcludedIds.removeAll()
                withAnimation(.easeOut(duration: 0.18)) {
                    selection = nextId.map { [$0] } ?? []
                }
            }
        }
    }

    private func moveSelection(delta: Int) {
        let list = filteredItems
        guard !list.isEmpty else { return }
        guard let cur = singleSelected,
              let idx = list.firstIndex(where: { $0.clipId == cur.clipId }) else {
            selection = [list[0].clipId]
            return
        }
        let target = min(max(idx + delta, 0), list.count - 1)
        selection = [list[target].clipId]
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

            // Never hijack typing inside TextEditor or NSSearchField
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
                if let item = singleSelected, !item.audioPath.isEmpty {
                    store.audioPlayer.toggle(path: item.audioPath)
                    return nil
                }
                return event
            case "a":
                if let item = singleSelected {
                    submitSingle(item, decision: "approve", custom: nil)
                    return nil
                }
                return event
            case "r":
                if let item = singleSelected {
                    submitSingle(item, decision: "reject", custom: nil)
                    return nil
                }
                return event
            case "e":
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
