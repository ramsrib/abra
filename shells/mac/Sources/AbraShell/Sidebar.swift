// Sidebar.swift — High-contrast monochrome sidebar navigation for the unified
// abra window, sharing the exact ink/card/badge visual language of MenuBarPopover.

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
            Section {
                sidebarRow(.history)
                sidebarRow(.review, badge: store.status.flaggedCount)
                sidebarRow(.dictionary)
                sidebarRow(.memory)
            } header: {
                sectionLabel("Library")
            }

            Section {
                sidebarRow(.general, dirty: draft.isDirty(for: .general))
                sidebarRow(.speech, dirty: draft.isDirty(for: .speech))
                sidebarRow(.learning, dirty: draft.isDirty(for: .learning))
            } header: {
                sectionLabel("Settings")
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EngineStatusFooter(store: store)
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(AbraTheme.ink3)
    }

    @ViewBuilder
    private func sidebarRow(_ pane: Pane, badge: Int = 0, dirty: Bool = false) -> some View {
        let selected = store.selectedPane == pane
        HStack(spacing: 9) {
            Image(systemName: pane.icon)
                .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? AbraTheme.ink : AbraTheme.ink2)
                .frame(width: 18, alignment: .center)
            Text(pane.title)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? AbraTheme.ink : AbraTheme.ink2)
            Spacer(minLength: 4)
            if badge > 0 {
                AbraCountBadge(count: badge)
            } else if dirty {
                Circle()
                    .fill(AbraTheme.ink)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel("Unsaved changes")
            }
        }
        .padding(.vertical, 2)
        .tag(pane)
    }
}

private struct EngineStatusFooter: View {
    @ObservedObject var store: AbraStore

    var body: some View {
        VStack(spacing: 0) {
            if store.needsEngineRestart {
                Button {
                    store.needsEngineRestart = false
                    store.onRestartEngine?()
                } label: {
                    Label("Restart Engine", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AbraPrimaryButtonStyle(compact: true))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 8) {
                    if store.errorMessage != nil {
                        AbraStatusDot(style: .warning, size: 7)
                        Text("Engine error")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AbraTheme.ink)
                            .lineLimit(1)
                    } else if !store.engineReady {
                        ProgressView()
                            .controlSize(.mini)
                        Text(store.engineStateLabel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AbraTheme.ink2)
                            .lineLimit(1)
                    } else {
                        AbraStatusDot(style: .solid, size: 6.5)
                        Text("abra")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AbraTheme.ink)
                    }
                    Spacer(minLength: 4)
                    Text(store.isDevBuild ? "\(store.appVersion) dev" : "v\(store.appVersion)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(AbraTheme.ink3)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .abraCard(radius: 9)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
        }
    }
}
