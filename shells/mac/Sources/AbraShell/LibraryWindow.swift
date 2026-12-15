// LibraryWindow.swift — Native 4-tab window for History, Dictionary,
// Correction Memory, and Shadow Teacher Review queue.
// Uses proper multi-line wrapping TextEditor (never single-line horizontal scroll)
// and colored inline diffs for fast scanning.

import AppKit
import SwiftUI

/// Multi-line wrapping text editor styled like a crisp native macOS rounded field.
private struct MultiLineEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 68

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 12.5))
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(minHeight: minHeight, maxHeight: 120)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
            )
    }
}

/// Render `abra-review` inline diff markers (`[old -> new]`, `[-del]`, `[+add]`)
/// into a clean color-coded AttributedString for quick visual scanning.
private func styledDiffText(_ diff: String) -> Text {
    let pattern = try? NSRegularExpression(pattern: #"\[([^\[\]]+)\]"#)
    let ns = diff as NSString
    let fullRange = NSRange(location: 0, length: ns.length)
    guard let matches = pattern?.matches(in: diff, range: fullRange), !matches.isEmpty else {
        return Text(diff)
    }

    var result = Text("")
    var cursor = 0
    for m in matches {
        if m.range.location > cursor {
            let plain = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            result = result + Text(plain)
        }
        let inner = ns.substring(with: m.range(at: 1))
        if let arrow = inner.range(of: " -> ") {
            let oldPart = String(inner[..<arrow.lowerBound])
            let newPart = String(inner[arrow.upperBound...])
            result = result
                + Text(oldPart).strikethrough().foregroundColor(.red.opacity(0.85))
                + Text(" ")
                + Text(newPart).bold().foregroundColor(.green)
        } else if inner.hasPrefix("-") {
            let del = String(inner.dropFirst())
            result = result + Text(del).strikethrough().foregroundColor(.red.opacity(0.85))
        } else if inner.hasPrefix("+") {
            let add = String(inner.dropFirst())
            result = result + Text(add).bold().foregroundColor(.green)
        } else {
            result = result + Text("[\(inner)]")
        }
        cursor = m.range.location + m.range.length
    }
    if cursor < ns.length {
        result = result + Text(ns.substring(from: cursor))
    }
    return result
}

struct LibraryView: View {
    @ObservedObject var store: AbraStore
    @State private var searchText = ""
    @State private var historySearch = ""
    @State private var copiedClipId: Int?
    @State private var editingClipId: Int?
    @State private var editDraft = ""
    @State private var savingEdit = false
    @State private var historyBanner: String?
    @State private var newHeard = ""
    @State private var newReplacement = ""
    @State private var dictError: String?
    @State private var libraryError: String?
    @State private var editingReviewIds: Set<Int> = []
    @State private var reviewEdits: [Int: String] = [:]
    @State private var busyReviewIds: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            // Top segmented tab bar
            HStack(spacing: 12) {
                Picker("", selection: $store.selectedLibraryTab) {
                    Text("History").tag(LibraryTab.history)
                    Text("Dictionary (\(store.dictRules.count))").tag(LibraryTab.dictionary)
                    Text("Memory (\(store.memoryEntries.count))").tag(LibraryTab.memory)
                    Text(store.reviewItems.isEmpty
                         ? "Review"
                         : "Review (\(store.reviewItems.count))").tag(LibraryTab.review)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 480)

                Spacer()

                Button {
                    store.onRefreshAll?()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Refresh")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(Color.primary.opacity(0.025))

            Divider()

            if let err = libraryError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.system(size: 11.5))
                    Spacer()
                    Button("Dismiss") { libraryError = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12))
            }

            Group {
                switch store.selectedLibraryTab {
                case .history:
                    historyPane
                case .dictionary:
                    dictionaryPane
                case .memory:
                    memoryPane
                case .review:
                    reviewPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, idealWidth: 700, minHeight: 460, idealHeight: 540)
    }

    // MARK: History Tab

    private var filteredHistory: [RecentClipItem] {
        let q = historySearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.recentClips }
        return store.recentClips.filter {
            $0.displayText.lowercased().contains(q)
                || $0.rawText.lowercased().contains(q)
                || $0.project.lowercased().contains(q)
        }
    }

    private var historyPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                TextField("Search recent dictations…", text: $historySearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                Spacer()
                if let banner = historyBanner {
                    Text(banner)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            Divider()

            if filteredHistory.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text(store.recentClips.isEmpty ? "No dictations recorded yet" : "No matching dictations")
                        .font(.system(size: 13.5, weight: .medium))
                    Text("Hold \(store.hotkey.shortLabel) to dictate. You can copy or fix & teach any recent clip here.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(filteredHistory) { clip in
                            historyCard(clip)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func historyCard(_ clip: RecentClipItem) -> some View {
        let isEditing = editingClipId == clip.clipId
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("#\(clip.clipId)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(String(format: "%.1fs · %dms", clip.durationS, clip.totalMs))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                if clip.repaired {
                    Label("repaired", systemImage: "sparkles")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                if !clip.corrected.isEmpty {
                    Text("taught")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.green.opacity(0.14), in: Capsule())
                }
                if !clip.project.isEmpty {
                    Text(clip.project)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                }
                Spacer()
                if !isEditing {
                    Button {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(clip.displayText, forType: .string)
                        copiedClipId = clip.clipId
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            if copiedClipId == clip.clipId { copiedClipId = nil }
                        }
                    } label: {
                        Label(copiedClipId == clip.clipId ? "Copied" : "Copy",
                              systemImage: copiedClipId == clip.clipId ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        editingClipId = clip.clipId
                        editDraft = clip.displayText
                    } label: {
                        Label("Fix & Teach", systemImage: "pencil")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if isEditing {
                MultiLineEditor(text: $editDraft, minHeight: 68)

                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") {
                        editingClipId = nil
                        editDraft = ""
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Button(savingEdit ? "Saving…" : "Save & Teach") {
                        submitHistoryCorrection(clip)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(savingEdit || editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Text(clip.displayText)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if clip.repaired && clip.rawText != clip.finalText {
                    Text("Raw STT: \(clip.rawText)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func submitHistoryCorrection(_ clip: RecentClipItem) {
        let trimmed = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !savingEdit else { return }
        savingEdit = true
        libraryError = nil
        store.onCorrectClip?(clip.clipId, trimmed) { err in
            savingEdit = false
            if let err {
                libraryError = err
            } else {
                editingClipId = nil
                editDraft = ""
                historyBanner = "Saved & updated memory"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    historyBanner = nil
                }
            }
        }
    }

    // MARK: Dictionary Tab

    private var filteredRules: [DictRule] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.dictRules }
        return store.dictRules.filter {
            $0.heard.lowercased().contains(q) || $0.replacement.lowercased().contains(q)
        }
    }

    private var dictionaryPane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TextField("Heard (e.g. ctu)", text: $newHeard)
                        .textFieldStyle(.roundedBorder)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Should be (e.g. CPU)", text: $newReplacement)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addRule() }
                    Button("Add Rule") { addRule() }
                        .buttonStyle(.borderedProminent)
                        .disabled(newHeard.trimmingCharacters(in: .whitespaces).isEmpty
                                  || newReplacement.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let dictError {
                    Text(dictError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                TextField("Filter rules…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                Spacer()
                Text(store.dictPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 8)

            Divider()

            List {
                ForEach(filteredRules) { rule in
                    HStack(spacing: 12) {
                        Text(rule.heard)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(rule.builtin ? .secondary : .primary)
                            .frame(minWidth: 160, alignment: .leading)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Text(rule.replacement)
                            .font(.system(size: 12.5))
                            .foregroundStyle(rule.builtin ? .secondary : .primary)
                        Spacer()
                        if rule.builtin {
                            Text("built-in")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        } else {
                            Button {
                                store.onRemoveDictRule?(rule.heard) { err in
                                    dictError = err
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .padding(5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Remove rule")
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .listStyle(.inset)
        }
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
            }
        }
    }

    // MARK: Memory Tab

    private var memoryPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Corrections learned automatically from your edits and reviews. Fed dynamically into live repair.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            Divider()

            if store.memoryEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "brain")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("No learned corrections yet")
                        .font(.system(size: 13.5, weight: .medium))
                    Text("Use Fix & Teach in History or edit pasted prompts in Temple — abra learns automatically.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(store.memoryEntries) { entry in
                        HStack(spacing: 10) {
                            Text(entry.heard)
                                .font(.system(size: 12.5, weight: .medium))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Text(entry.corrected)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                            Spacer()
                            if !entry.contextHint.isEmpty {
                                Text(entry.contextHint)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.secondary.opacity(0.1), in: Capsule())
                            }
                            Text("×\(entry.count)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Button {
                                libraryError = nil
                                store.onDeleteMemory?(entry.id) { err in
                                    libraryError = err
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .padding(5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Forget this correction")
                        }
                        .padding(.vertical, 3)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: Review Tab

    private var reviewPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Clips where the Shadow Teacher heard something different. Approving teaches memory.db and adds verified data for LoRA.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            Divider()

            if store.reviewItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 28))
                        .foregroundStyle(.green.opacity(0.8))
                    Text("Review queue is clear")
                        .font(.system(size: 13.5, weight: .medium))
                    Text("Run `make teacher` (or `abra-teacher`) anytime to audit recent unreviewed clips.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(store.reviewItems) { item in
                            reviewCard(item)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func reviewCard(_ item: ReviewItem) -> some View {
        let isEditing = editingReviewIds.contains(item.clipId)
        let isBusy = busyReviewIds.contains(item.clipId)
        let draftBinding = Binding<String>(
            get: { reviewEdits[item.clipId] ?? item.teacherText },
            set: { reviewEdits[item.clipId] = $0 }
        )
        return VStack(alignment: .leading, spacing: 10) {
            // Card header
            HStack(spacing: 8) {
                Text("Clip #\(item.clipId)")
                    .font(.system(size: 12, weight: .semibold))
                Text(String(format: "%.1fs", item.durationS))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                if !item.project.isEmpty {
                    Text(item.project)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                }
                Spacer()
                if !item.teacherModel.isEmpty {
                    Text(item.teacherModel)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }

            // Color-coded inline diff (scans in half a second)
            styledDiffText(item.diff)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))

            if isEditing {
                MultiLineEditor(text: draftBinding, minHeight: 72)
            }

            // Action bar
            HStack(spacing: 8) {
                Button(isEditing ? "Cancel Edit" : "Edit…") {
                    if isEditing {
                        editingReviewIds.remove(item.clipId)
                        reviewEdits.removeValue(forKey: item.clipId)
                    } else {
                        reviewEdits[item.clipId] = item.teacherText
                        editingReviewIds.insert(item.clipId)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(isBusy)

                Spacer()

                Button("Reject") {
                    decide(item, decision: "reject", custom: nil)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(isBusy)

                let edited = (reviewEdits[item.clipId] ?? item.teacherText)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let isCustom = isEditing && !edited.isEmpty
                    && edited != item.teacherText.trimmingCharacters(in: .whitespacesAndNewlines)
                Button(isCustom ? "Save Edit" : "Approve") {
                    decide(item, decision: isCustom ? "edit" : "approve", custom: isCustom ? edited : nil)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || (isEditing && edited.isEmpty))
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func decide(_ item: ReviewItem, decision: String, custom: String?) {
        guard !busyReviewIds.contains(item.clipId) else { return }
        libraryError = nil
        busyReviewIds.insert(item.clipId)
        store.onReviewDecide?(item.clipId, decision, custom) { err in
            busyReviewIds.remove(item.clipId)
            if let err {
                libraryError = err
            } else {
                editingReviewIds.remove(item.clipId)
                reviewEdits.removeValue(forKey: item.clipId)
            }
        }
    }
}

@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate {
    private let store: AbraStore
    private var window: NSWindow?
    var onVisibilityChanged: (() -> Void)?

    init(store: AbraStore) {
        self.store = store
    }

    var isVisible: Bool { window?.isVisible == true }

    func show(tab: LibraryTab) {
        store.selectedLibraryTab = tab
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 540),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            w.title = "abra Library"
            w.minSize = NSSize(width: 640, height: 460)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.contentView = NSHostingView(rootView: LibraryView(store: store))
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        onVisibilityChanged?()
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onVisibilityChanged?()
        }
    }
}
