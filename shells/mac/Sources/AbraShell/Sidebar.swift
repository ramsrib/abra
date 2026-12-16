// Sidebar.swift — Crisp high-contrast monochrome sidebar matching the creamy
// "Ink & Paper / Obsidian & Chalk" content surface, with elevated card-pill
// active selection, left ink indicator bar, and smooth hover highlights.

import AppKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        sectionLabel("Library")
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

                    VStack(alignment: .leading, spacing: 3) {
                        sectionLabel("Settings")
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
                }
                .padding(.horizontal, 10)
                .padding(.top, 20) // crisp clearance below native macOS traffic lights
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)

            EngineStatusFooter(store: store)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AbraTheme.sidebar)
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
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(AbraTheme.hairline)
                .frame(width: 1)
        }
    }

    private func movePane(delta: Int) {
        let all = Pane.allCases
        guard let idx = all.firstIndex(of: store.selectedPane) else { return }
        let next = min(max(idx + delta, 0), all.count - 1)
        select(all[next])
    }

    private func select(_ pane: Pane) {
        withAnimation(.snappy(duration: 0.16)) {
            store.selectedPane = pane
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.85)
            .foregroundStyle(AbraTheme.ink3)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
    }
}

private struct SidebarItemRow: View {
    let pane: Pane
    let selected: Bool
    let badge: Int
    let dirty: Bool
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Capsule()
                    .fill(selected ? AbraTheme.ink : Color.clear)
                    .frame(width: 3, height: 15)

                Image(systemName: pane.icon)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected || hovered ? AbraTheme.ink : AbraTheme.ink2)
                    .frame(width: 18, alignment: .center)

                Text(pane.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected || hovered ? AbraTheme.ink : AbraTheme.ink2)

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
            .padding(.leading, 5)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, minHeight: 33, maxHeight: 33, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        selected
                            ? AbraTheme.card
                            : (hovered ? AbraTheme.fillSubtle : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        selected
                            ? AbraTheme.hairlineStrong
                            : (hovered ? AbraTheme.hairline : Color.clear),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: selected && scheme == .light ? Color.black.opacity(0.055) : Color.clear,
                radius: 3,
                y: 1
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.15), value: hovered)
        .animation(.snappy(duration: 0.16), value: selected)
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
