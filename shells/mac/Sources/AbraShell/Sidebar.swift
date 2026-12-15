// Sidebar.swift — Native macOS sidebar navigation for the unified abra window.
// Deliberately never paints a custom background so macOS vibrancy renders natively.
// Uses explicit semantic icon foregrounds for high Light & Dark contrast.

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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineStatusFooter(store: store)
        }
    }

    @ViewBuilder
    private func sidebarRow(_ pane: Pane, badge: Int = 0, dirty: Bool = false) -> some View {
        let selected = store.selectedPane == pane
        HStack(spacing: 8) {
            Image(systemName: pane.icon)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.72))
                .frame(width: 18, alignment: .center)
            Text(pane.title)
                .foregroundStyle(.primary)
            if dirty {
                Spacer(minLength: 4)
                Circle()
                    .fill(Color.primary.opacity(0.65))
                    .frame(width: 6, height: 6)
                    .accessibilityLabel("Unsaved changes")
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
                HStack(spacing: 6) {
                    if store.errorMessage != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Text("Engine error")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } else if !store.engineReady {
                        ProgressView()
                            .controlSize(.mini)
                        Text(store.engineStateLabel)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("abra")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(store.isDevBuild ? "\(store.appVersion) dev" : store.appVersion)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
            }
        }
    }
}
