// MainWindow.swift — Unified 2026 macOS sidebar window built with AppKit
// NSSplitViewController + unified toolbar + sidebar-tracking separator +
// real NSApp.mainMenu (Edit ⌘C/⌘V/⌘Z, View ⌘1–⌘7 / ⌘F / ⌘R, Window).

import AppKit
import Combine
import SwiftUI

private struct DetailTopInsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 52
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct DetailRootView: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft
    @State private var topInset: CGFloat = 52

    private var detailSubtitle: String {
        switch store.selectedPane {
        case .review:
            let n = max(store.status.flaggedCount, store.reviewTotal)
            if n == 0 { return "All caught up" }
            if store.reviewedThisSession > 0 {
                return "\(n) to review · \(store.reviewedThisSession) done"
            }
            return "\(n) to review"
        case .history:
            let n = max(store.recentTotal, store.recentClips.count)
            return n > 0 ? "\(n) clips" : ""
        case .dictionary:
            return "\(store.dictRules.count) rules"
        case .memory:
            return "\(store.memoryEntries.count) learned"
        case .general:
            return "Push-to-talk hotkey, recording feedback, and system behavior"
        case .speech:
            return "Local speech recognition and optional transcript refinement"
        case .learning:
            return "Background review, on-device voice adaptation, and memory"
        }
    }

    private var usesTitlebarStrip: Bool { topInset >= 44 }

    @ViewBuilder
    private var detailHeaderBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(store.selectedPane.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(AbraTheme.ink)
                    .lineLimit(1)
                if !detailSubtitle.isEmpty {
                    Text(detailSubtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(AbraTheme.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .allowsHitTesting(false)

            Spacer(minLength: 12)

            if !store.selectedPane.isSettings {
                AbraRefreshToolbarButton(store: store) {
                    store.onRefreshAll?()
                }
            }
        }
        .padding(.horizontal, 16)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !usesTitlebarStrip {
                detailHeaderBar
                    .frame(height: 44)
                    .background(AbraTheme.canvas)
                Rectangle().fill(AbraTheme.hairline).frame(height: 1)
            }

            Group {
                switch store.selectedPane {
                case .history:
                    HistoryPane(store: store)
                case .review:
                    ReviewPane(store: store)
                case .dictionary:
                    DictionaryPane(store: store)
                case .memory:
                    MemoryPane(store: store)
                case .general:
                    GeneralSettingsPane(store: store, draft: draft)
                case .speech:
                    SpeechSettingsPane(store: store, draft: draft)
                case .learning:
                    LearningSettingsPane(store: store, draft: draft)
                }
            }
            .id(store.selectedPane)
            .transition(.opacity)
            .animation(.easeOut(duration: 0.14), value: store.selectedPane)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AbraTheme.canvas.ignoresSafeArea())
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: DetailTopInsetKey.self, value: geo.safeAreaInsets.top)
            }
        )
        .onPreferenceChange(DetailTopInsetKey.self) { inset in
            topInset = inset
        }
        .overlay(alignment: .top) {
            if usesTitlebarStrip {
                ZStack(alignment: .top) {
                    if store.selectedPane.isSettings {
                        // Modern macOS progressive frosted scroll-edge veil: keeps the
                        // edge-to-edge translucent depth as cards scroll underneath while
                        // preventing scrolled text from colliding with the pane title/subtitle.
                        let feather: CGFloat = 16
                        ZStack {
                            Rectangle().fill(.ultraThinMaterial)
                            Rectangle().fill(AbraTheme.canvas.opacity(0.82))
                        }
                        .frame(height: topInset + feather)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black, location: topInset / (topInset + feather)),
                                    .init(color: .black.opacity(0.45), location: (topInset + feather * 0.45) / (topInset + feather)),
                                    .init(color: .clear, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .allowsHitTesting(false)
                    }

                    detailHeaderBar
                        .frame(height: topInset)
                }
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .tint(AbraTheme.ink)
    }
}

private final class HairlineSplitView: NSSplitView {
    override var dividerColor: NSColor { NSColor(AbraTheme.hairline) }
    override var dividerThickness: CGFloat { 1 }
}

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private let store: AbraStore
    let draft: SettingsDraft
    private var window: NSWindow?
    private var toolbar: NSToolbar?
    private var cancellables: Set<AnyCancellable> = []
    private var menuInstalled = false
    var onVisibilityChanged: (() -> Void)?

    private static let toolbarId = NSToolbar.Identifier("abra.main.toolbar")
    private static let frameAutosaveName = "abra.main.window.v2"

    init(store: AbraStore) {
        self.store = store
        self.draft = SettingsDraft(store: store)
        super.init()
    }

    var isVisible: Bool { window?.isVisible == true }

    func show(pane: Pane) {
        store.selectedPane = pane
        installMainMenuIfNeeded()
        if window == nil {
            let w = makeWindow()
            window = w
            bindTitleUpdates()
        }
        updateWindowChrome()
        window?.makeKeyAndOrderFront(nil)
        onVisibilityChanged?()
    }

    func focusIfVisible() {
        guard let w = window, w.isVisible else { return }
        w.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let split = NSSplitViewController()
        let customSplit = HairlineSplitView()
        customSplit.isVertical = true
        customSplit.dividerStyle = .thin
        split.splitView = customSplit

        let sidebarVC = NSHostingController(rootView: SidebarView(store: store, draft: draft).tint(AbraTheme.ink))
        sidebarVC.sizingOptions = []
        let sideItem = NSSplitViewItem(viewController: sidebarVC)
        sideItem.minimumThickness = 220
        sideItem.maximumThickness = 220
        sideItem.canCollapse = false

        let detailVC = NSHostingController(rootView: DetailRootView(store: store, draft: draft))
        detailVC.sizingOptions = []
        let detailItem = NSSplitViewItem(viewController: detailVC)
        detailItem.minimumThickness = 640

        split.addSplitViewItem(sideItem)
        split.addSplitViewItem(detailItem)

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.toolbarStyle = .unified
        w.titlebarSeparatorStyle = .automatic

        // 1. Attach toolbar before contentViewController & final frame sizing so
        // the unified titlebar height is fixed before the window frame is applied.
        let tb = NSToolbar(identifier: Self.toolbarId)
        tb.delegate = self
        tb.displayMode = .iconOnly
        w.toolbar = tb
        self.toolbar = tb

        // 2. Attach split controller and minimum content dimensions.
        w.contentViewController = split
        w.contentMinSize = NSSize(width: 860, height: 560)
        w.delegate = self

        // 3. Clean up legacy v1 frame/split keys once, restore v2 if present,
        // otherwise default to a balanced 3:2 frame (1080x720 clamped to screen).
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame abra.main.window")
        UserDefaults.standard.removeObject(forKey: "NSSplitView Subview Frames abra.main.split")
        if !w.setFrameUsingName(Self.frameAutosaveName) {
            let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let width = max(860, min(1080, visible.width - 80))
            let height = max(560, min(720, visible.height - 80))
            w.setFrame(NSRect(origin: .zero, size: NSSize(width: width, height: height)), display: false)
            w.center()
        }
        w.setFrameAutosaveName(Self.frameAutosaveName)
        return w
    }

    private func bindTitleUpdates() {
        store.$selectedPane
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.store.audioPlayer.stop()
                self?.updateWindowChrome()
            }
            .store(in: &cancellables)

        store.$status
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWindowChrome() }
            .store(in: &cancellables)

        store.$reviewTotal
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWindowChrome() }
            .store(in: &cancellables)

        store.$reviewedThisSession
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWindowChrome() }
            .store(in: &cancellables)

        store.$recentTotal
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWindowChrome() }
            .store(in: &cancellables)
    }

    private func updateWindowChrome() {
        guard let w = window else { return }
        w.title = "abra — \(store.selectedPane.title)"
        w.subtitle = ""
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace]
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        store.audioPlayer.stop()
        DispatchQueue.main.async { [weak self] in
            self?.onVisibilityChanged?()
        }
    }

    // MARK: Real macOS Main Menu (enables ⌘V/⌘C/⌘A/⌘Z in text fields + ⌘1–⌘7)

    private func installMainMenuIfNeeded() {
        guard !menuInstalled else { return }
        menuInstalled = true

        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "abra")
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenu(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit abra", action: #selector(quitMenu(_:)), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        let undoItem = NSMenuItem(title: "Undo", action: #selector(undoAction(_:)), keyEquivalent: "z")
        undoItem.target = self
        editMenu.addItem(undoItem)
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View menu (⌘1–⌘7 pane navigation, ⌘F Find, ⌘R Refresh)
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        for (idx, pane) in Pane.allCases.enumerated() {
            let item = NSMenuItem(
                title: pane.title,
                action: #selector(selectPaneMenu(_:)),
                keyEquivalent: "\(idx + 1)"
            )
            item.tag = idx
            item.target = self
            viewMenu.addItem(item)
        }
        viewMenu.addItem(.separator())
        let findItem = NSMenuItem(title: "Find…", action: #selector(findAction(_:)), keyEquivalent: "f")
        findItem.target = self
        viewMenu.addItem(findItem)
        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshAction(_:)), keyEquivalent: "r")
        refreshItem.target = self
        viewMenu.addItem(refreshItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window menu
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openSettingsMenu(_ sender: Any?) {
        show(pane: .general)
    }

    @objc private func quitMenu(_ sender: Any?) {
        store.onQuit?()
    }

    @objc private func selectPaneMenu(_ sender: NSMenuItem) {
        let all = Pane.allCases
        guard sender.tag >= 0 && sender.tag < all.count else { return }
        store.selectedPane = all[sender.tag]
    }

    @objc private func findAction(_ sender: Any?) {
        store.focusSearchNonce += 1
    }

    @objc private func refreshAction(_ sender: Any?) {
        store.onRefreshAll?()
    }

    @objc private func undoAction(_ sender: Any?) {
        if window?.firstResponder is NSTextView {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: sender)
            return
        }
        if store.selectedPane == .review, let undo = store.lastReviewUndo {
            store.onReviewUndo?(undo.clipId, undo.reviewedAt) { _ in }
            return
        }
        NSApp.sendAction(Selector(("undo:")), to: nil, from: sender)
    }
}
