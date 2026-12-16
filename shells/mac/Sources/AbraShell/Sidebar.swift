// Sidebar.swift — Crisp, top-aligned monochrome sidebar on a single x=20 rail
// matching the creamy "Ink & Paper / Obsidian & Chalk" content surface.
// Uses a plain VStack (never ScrollView) so visual layout and mouse hit-testing
// remain pixel-locked under a full-size content view window.

import AppKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section("Library") {
                SidebarItemRow(
                    pane: .history,
                    selected: store.selectedPane == .history,
                    badge: 0,
                    dirty: false
                ) { select(.history) }

                SidebarItemRow(
                    pane: .review,
                    selected: store.selectedPane == .review,
                    badge: store.status.flaggedCount,
                    dirty: false
                ) { select(.review) }

                SidebarItemRow(
                    pane: .dictionary,
                    selected: store.selectedPane == .dictionary,
                    badge: 0,
                    dirty: false
                ) { select(.dictionary) }

                SidebarItemRow(
                    pane: .memory,
                    selected: store.selectedPane == .memory,
                    badge: 0,
                    dirty: false
                ) { select(.memory) }
            }

            section("Settings") {
                SidebarItemRow(
                    pane: .general,
                    selected: store.selectedPane == .general,
                    badge: 0,
                    dirty: draft.isDirty(for: .general)
                ) { select(.general) }

                SidebarItemRow(
                    pane: .speech,
                    selected: store.selectedPane == .speech,
                    badge: 0,
                    dirty: draft.isDirty(for: .speech)
                ) { select(.speech) }

                SidebarItemRow(
                    pane: .learning,
                    selected: store.selectedPane == .learning,
                    badge: 0,
                    dirty: draft.isDirty(for: .learning)
                ) { select(.learning) }
            }
            .padding(.top, 18)

            Spacer(minLength: 0)

            EngineStatusFooter(store: store)
        }
        .padding(.top, 10) // safe area already clears the unified toolbar / traffic lights
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AbraTheme.sidebar.ignoresSafeArea())
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.upArrow) {
            movePane(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            movePane(delta: 1)
            return .handled
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder _ rows: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AbraTheme.ink3)
                .frame(height: 22, alignment: .leading)
                .padding(.leading, 20)

            VStack(alignment: .leading, spacing: 2) {
                rows()
            }
            .padding(.horizontal, 10)
        }
    }

    private func movePane(delta: Int) {
        let all = Pane.allCases
        guard let idx = all.firstIndex(of: store.selectedPane) else { return }
        let next = min(max(idx + delta, 0), all.count - 1)
        select(all[next])
    }

    private func select(_ pane: Pane) {
        store.selectedPane = pane
    }
}

private struct SidebarItemRow: View {
    let pane: Pane
    let selected: Bool
    let badge: Int
    let dirty: Bool
    let action: () -> Void

    @Environment(\.controlActiveState) private var activeState
    @State private var hovered = false

    private var isActiveWindow: Bool { activeState != .inactive }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: pane.icon)
                    .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(
                        selected
                            ? (isActiveWindow ? AbraTheme.ink : AbraTheme.ink2)
                            : (hovered ? AbraTheme.ink2 : AbraTheme.ink3)
                    )
                    .frame(width: 18, alignment: .center)

                Text(pane.title)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(
                        selected && isActiveWindow ? AbraTheme.ink : AbraTheme.ink2
                    )
                    .lineLimit(1)

                Spacer(minLength: 4)

                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(
                            selected && isActiveWindow ? AbraTheme.ink2 : AbraTheme.ink3
                        )
                } else if dirty {
                    Circle()
                        .fill(isActiveWindow ? AbraTheme.ink : AbraTheme.ink3)
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityLabel("Unsaved changes")
                }
            }
            .padding(.horizontal, 10) // 10pt outer + 10pt inner = x=20 rail
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
            .background {
                let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                if selected {
                    shape
                        .fill(AbraTheme.sidebarSelection)
                        .overlay(shape.strokeBorder(AbraTheme.hairline, lineWidth: 1))
                } else if hovered {
                    shape.fill(AbraTheme.fillSubtle)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) {
                hovered = h
            }
        }
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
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
                    statusGlyph
                        .frame(width: 18, alignment: .center)

                    Text(statusText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 8)

                    Text(store.isDevBuild ? "\(store.appVersion) dev" : "v\(store.appVersion)")
                        .monospacedDigit()
                }
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(AbraTheme.ink3)
                .padding(.horizontal, 20)
                .frame(height: 40)
            }
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if store.errorMessage != nil {
            AbraStatusDot(style: .warning, size: 6)
        } else if !store.engineReady {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
        } else {
            Circle()
                .fill(AbraTheme.ink2.opacity(0.85))
                .frame(width: 5.5, height: 5.5)
        }
    }

    private var statusText: String {
        if store.errorMessage != nil {
            return "Engine error"
        } else if !store.engineReady {
            return store.engineStateLabel
        } else {
            return "Ready"
        }
    }
}
