// MainWindow.swift — Unified 2026 macOS sidebar window built with AppKit
// NSSplitViewController + unified toolbar + sidebar-tracking separator +
// real NSApp.mainMenu (Edit ⌘C/⌘V/⌘Z, View ⌘1–⌘7 / ⌘F / ⌘R, Window).

import AppKit
import Combine
import SwiftUI

struct DetailRootView: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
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
        .background(AbraTheme.canvas)
        .tint(AbraTheme.ink)
    }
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
    private static let refreshItemId = NSToolbarItem.Identifier("abra.main.refresh")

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

    private func makeWindow() -> NSWindow {
        let split = NSSplitViewController()

        let sidebarVC = NSHostingController(rootView: SidebarView(store: store, draft: draft).tint(AbraTheme.ink))
        sidebarVC.sizingOptions = []
        let sideItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sideItem.minimumThickness = 206
        sideItem.maximumThickness = 250
        sideItem.canCollapse = false
        sideItem.allowsFullHeightLayout = true
        sideItem.titlebarSeparatorStyle = .none

        let detailVC = NSHostingController(rootView: DetailRootView(store: store, draft: draft))
        detailVC.sizingOptions = []
        let detailItem = NSSplitViewItem(viewController: detailVC)
        detailItem.minimumThickness = 600
        detailItem.titlebarSeparatorStyle = .automatic

        split.addSplitViewItem(sideItem)
        split.addSplitViewItem(detailItem)
        split.splitView.autosaveName = "abra.main.split"

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.contentViewController = split
        w.setContentSize(NSSize(width: 960, height: 640))
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .visible
        w.toolbarStyle = .unified

        let tb = NSToolbar(identifier: Self.toolbarId)
        tb.delegate = self
        tb.displayMode = .iconOnly
        w.toolbar = tb
        self.toolbar = tb

        w.minSize = NSSize(width: 820, height: 540)
        w.setFrameAutosaveName("abra.main.window")
        w.tabbingMode = .disallowed
        w.isReleasedWhenClosed = false
        w.delegate = self
        split.splitView.setPosition(212, ofDividerAt: 0)
        w.center()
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
        w.title = store.selectedPane.isSettings ? "" : store.selectedPane.title
        switch store.selectedPane {
        case .review:
            let n = max(store.status.flaggedCount, store.reviewTotal)
            if n == 0 {
                w.subtitle = "All caught up"
            } else if store.reviewedThisSession > 0 {
                w.subtitle = "\(n) to review · \(store.reviewedThisSession) done"
            } else {
                w.subtitle = "\(n) to review"
            }
        case .history:
            let n = max(store.recentTotal, store.recentClips.count)
            w.subtitle = n > 0 ? "\(n) clips" : ""
        case .dictionary:
            w.subtitle = "\(store.dictRules.count) rules"
        case .memory:
            w.subtitle = "\(store.memoryEntries.count) learned"
        default:
            w.subtitle = ""
        }
        syncRefreshToolbarItem()
    }

    private func syncRefreshToolbarItem() {
        guard let tb = toolbar else { return }
        let wantRefresh = !store.selectedPane.isSettings
        let idx = tb.items.firstIndex { $0.itemIdentifier == Self.refreshItemId }
        if wantRefresh && idx == nil {
            tb.insertItem(withItemIdentifier: Self.refreshItemId, at: tb.items.count)
        } else if !wantRefresh, let idx {
            tb.removeItem(at: idx)
        }
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        store.selectedPane.isSettings
            ? [.sidebarTrackingSeparator, .flexibleSpace]
            : [.sidebarTrackingSeparator, .flexibleSpace, Self.refreshItemId]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, .flexibleSpace, Self.refreshItemId]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == Self.refreshItemId else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = "Refresh"
        item.toolTip = "Refresh (⌘R)"
        let host = NSHostingView(
            rootView: AbraRefreshToolbarButton(store: store) { [weak self] in
                self?.refreshAction(nil)
            }
        )
        host.frame = NSRect(x: 0, y: 0, width: 30, height: 30)
        item.view = host
        return item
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
