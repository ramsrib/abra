// Sidebar.swift — Native macOS sidebar navigation for the unified abra window.
// Deliberately never paints a custom background so macOS vibrancy (and Tahoe
// floating glass) renders natively.

import AppKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        List(selection: Binding<Pane?>(
            get: { store.selectedPane },
            set: { if let p = $0 { store.selectedPane = p } }
        )) {
            Section("Library") {
                sidebarRow(.history)
                sidebarRow(.review, badge: store.status.flaggedCount)
                sidebarRow(.dictionary)
                sidebarRow(.memory)
            }

            Section("Settings") {
                sidebarRow(.general, dirty: draft.isDirty(for: .general))
                sidebarRow(.speech, dirty: draft.isDirty(for: .speech))
                sidebarRow(.learning, dirty: draft.isDirty(for: .learning))
            }
        }
        .listStyle(.sidebar)
        .listItemTint(.monochrome)
        .tint(Color(nsColor: .secondaryLabelColor))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineStatusFooter(store: store)
        }
    }

    @ViewBuilder
    private func sidebarRow(_ pane: Pane, badge: Int = 0, dirty: Bool = false) -> some View {
        HStack(spacing: 6) {
            Label(pane.title, systemImage: pane.icon)
            if dirty {
                Spacer(minLength: 4)
                Circle()
                    .fill(Color.primary.opacity(0.55))
                    .frame(width: 6, height: 6)
            }
        }
        .badge(badge)
        .tag(pane)
    }
}

private struct EngineStatusFooter: View {
    @ObservedObject var store: AbraStore

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if store.needsEngineRestart {
                Button {
                    store.needsEngineRestart = false
                    store.onRestartEngine?()
                } label: {
                    Label("Restart Engine", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 7) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(store.isDevBuild ? "\(store.appVersion) dev" : store.appVersion)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
            }
        }
    }

    private var dotColor: Color {
        if store.errorMessage != nil { return Color.primary.opacity(0.9) }
        if !store.engineReady { return Color.primary.opacity(0.35) }
        return Color.primary.opacity(0.65)
    }

    private var statusText: String {
        if store.errorMessage != nil { return "Engine error" }
        if !store.engineReady { return store.engineStateLabel }
        return "Engine ready"
    }
}
