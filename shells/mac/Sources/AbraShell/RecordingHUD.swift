// RecordingHUD.swift — Floating non-activating recording pill with live mic waveform.
// Appears near bottom-center of the active screen after the combo grace window,
// never steals focus, and never intercepts clicks.

import AppKit
import SwiftUI

struct RecordingHUDView: View {
    @ObservedObject var store: AbraStore

    var body: some View {
        Group {
            switch store.hudPhase {
            case .hidden:
                EmptyView()
            case .recording:
                HStack(spacing: 8) {
                    HStack(spacing: 2.5) {
                        ForEach(0..<5, id: \.self) { idx in
                            Capsule()
                                .fill(AbraTheme.chalk)
                                .frame(width: 2.5, height: max(4, store.hudLevels[idx] * 14))
                                .animation(.easeOut(duration: 0.08), value: store.hudLevels[idx])
                        }
                    }
                    .frame(height: 14)

                    if store.hudLiveCommitted.isEmpty && store.hudLivePartial.isEmpty {
                        Text("Listening")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(AbraTheme.chalk)
                    } else {
                        liveTranscriptLabel
                            .frame(maxWidth: 420, alignment: .leading)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6.5)
                .background(pillBackground)
            case .handsFree:
                HStack(spacing: 8) {
                    Circle()
                        .fill(AbraTheme.chalk)
                        .frame(width: 6, height: 6)

                    HStack(spacing: 2.5) {
                        ForEach(0..<5, id: \.self) { idx in
                            Capsule()
                                .fill(AbraTheme.chalk)
                                .frame(width: 2.5, height: max(4, store.hudLevels[idx] * 14))
                                .animation(.easeOut(duration: 0.08), value: store.hudLevels[idx])
                        }
                    }
                    .frame(height: 14)

                    if store.hudLiveCommitted.isEmpty && store.hudLivePartial.isEmpty {
                        HStack(spacing: 4) {
                            Text("Hands-free")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(AbraTheme.chalk)
                            Text("·")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(AbraTheme.chalk.opacity(0.45))
                            Text("\(store.hotkey.shortLabel) to stop")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(AbraTheme.chalk.opacity(0.58))
                        }
                    } else {
                        liveTranscriptLabel
                            .frame(maxWidth: 420, alignment: .leading)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6.5)
                .background(pillBackground)
            case .wakeEngaged:
                HStack(spacing: 8) {
                    Text(store.effectiveWakeWord)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(AbraTheme.obsidian)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AbraTheme.chalk, in: Capsule(style: .circular))

                    HStack(spacing: 2.5) {
                        ForEach(0..<5, id: \.self) { idx in
                            Capsule()
                                .fill(AbraTheme.chalk)
                                .frame(width: 2.5, height: max(4, store.hudLevels[idx] * 14))
                                .animation(.easeOut(duration: 0.08), value: store.hudLevels[idx])
                        }
                    }
                    .frame(height: 14)

                    if store.hudLiveCommitted.isEmpty && store.hudLivePartial.isEmpty {
                        HStack(spacing: 4) {
                            Text("Listening")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(AbraTheme.chalk)
                            Text("·")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(AbraTheme.chalk.opacity(0.45))
                            Text("\(store.hotkey.shortLabel) to sleep")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(AbraTheme.chalk.opacity(0.58))
                        }
                    } else {
                        liveTranscriptLabel
                            .frame(maxWidth: 420, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(pillBackground)
            case .action(let icon, let label):
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(AbraTheme.chalk)
                    Text(label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(AbraTheme.chalk)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(pillBackground)
            case .processing(let label):
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                        .colorScheme(.dark)
                    Text(label)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(AbraTheme.chalk)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6.5)
                .background(pillBackground)
            case .done(let summary):
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AbraTheme.chalk)
                    Text(summary)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(AbraTheme.chalk)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(pillBackground)
            case .error(let message):
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AbraTheme.chalk)
                    Text(message)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(AbraTheme.chalk)
                }
                .frame(maxWidth: 280)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(pillBackground)
            }
        }
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6) // matches bottom edge inset so the pill sits cleanly near the bottom bezel
    }

    private var liveTranscriptLabel: some View {
        let committed = store.hudLiveCommitted
        let partial = store.hudLivePartial
        var attr = AttributedString()
        if !committed.isEmpty {
            var c = AttributedString(committed)
            c.foregroundColor = AbraTheme.chalk
            attr.append(c)
        }
        if !partial.isEmpty {
            if !committed.isEmpty {
                var sp = AttributedString(" ")
                sp.foregroundColor = AbraTheme.chalk
                attr.append(sp)
            }
            var p = AttributedString(partial)
            p.foregroundColor = AbraTheme.chalk.opacity(0.62)
            attr.append(p)
        }
        return Text(attr)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .truncationMode(.head)
    }

    private var pillBackground: some View {
        let shape = Capsule(style: .circular)
        return shape
            .fill(AbraTheme.obsidian)
            .overlay(
                shape
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.32), radius: 14, y: 6)
    }
}

@MainActor
final class RecordingHUDController {
    private let store: AbraStore
    private let panel: NSPanel
    private let hosting: NSHostingView<RecordingHUDView>
    private var hideWork: DispatchWorkItem?
    private var levelTimer: DispatchSourceTimer?
    private var lastLevelProvider: (() -> Float)?
    private var lockedScreen: NSScreen?

    init(store: AbraStore) {
        self.store = store
        self.hosting = NSHostingView(rootView: RecordingHUDView(store: store))
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 52),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.canHide = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = hosting
        self.panel = p
    }

    func showRecording(levelProvider: @escaping () -> Float) {
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        lockedScreen = resolveCurrentScreen()
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        store.hudPhase = .recording
        presentPanel()
        startMeter(levelProvider: levelProvider)
    }

    func showHandsFree(levelProvider: @escaping () -> Float) {
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        lockedScreen = resolveCurrentScreen()
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        store.hudPhase = .handsFree
        presentPanel()
        startMeter(levelProvider: levelProvider)
    }

    func showWakeEngaged(levelProvider: @escaping () -> Float) {
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        lockedScreen = resolveCurrentScreen()
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        store.hudPhase = .wakeEngaged
        presentPanel()
        startMeter(levelProvider: levelProvider)
    }

    func showWakePreview(partial: String, levelProvider: @escaping () -> Float) {
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        let alreadyShowing: Bool
        if case .wakeEngaged = store.hudPhase {
            alreadyShowing = true
        } else {
            alreadyShowing = false
        }
        if alreadyShowing && store.hudLiveCommitted == "" && store.hudLivePartial == partial {
            return
        }
        if !alreadyShowing {
            lockedScreen = resolveCurrentScreen()
            store.hudPhase = .wakeEngaged
            startMeter(levelProvider: levelProvider)
        }
        store.hudLiveCommitted = ""
        store.hudLivePartial = partial
        presentPanel()
    }

    func updateLiveTranscript(committed: String, partial: String) {
        guard store.hudEnabled else { return }
        switch store.hudPhase {
        case .recording, .handsFree, .wakeEngaged: break
        default: return
        }
        guard store.hudLiveCommitted != committed || store.hudLivePartial != partial else { return }
        store.hudLiveCommitted = committed
        store.hudLivePartial = partial
        presentPanel()
    }

    func clearLiveTranscript() {
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        switch store.hudPhase {
        case .handsFree, .wakeEngaged:
            presentPanel()
        default:
            break
        }
    }

    func showAction(icon: String, label: String, returnToHandsFree: Bool = false) {
        let shouldReturnContinuous = returnToHandsFree && (store.handsFreeActive || store.wakeState == .engaged)
        if !shouldReturnContinuous { stopMeter() }
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        store.hudPhase = .action(icon: icon, label: label)
        presentPanel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreContinuousOrHide(returnToContinuous: returnToHandsFree)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }

    func showProcessing(repairActive: Bool) {
        showProcessing(label: repairActive ? "Polishing…" : "Transcribing…")
    }

    func showProcessing(label: String) {
        stopMeter()
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        store.hudPhase = .processing(label: label)
        presentPanel()
    }

    func showDone(summary: String) {
        stopMeter()
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        guard store.hudEnabled else { return }
        store.hudPhase = .done(summary: summary)
        presentPanel()
        scheduleHide(after: 0.75)
    }

    func showError(_ message: String, returnToHandsFree: Bool = false) {
        stopMeter()
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        guard store.hudEnabled else { return }
        hideWork?.cancel()
        hideWork = nil
        store.hudPhase = .error(message: message)
        presentPanel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreContinuousOrHide(returnToContinuous: returnToHandsFree)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    private func restoreContinuousOrHide(returnToContinuous: Bool) {
        if returnToContinuous && store.handsFreeActive {
            store.hudPhase = .handsFree
            presentPanel()
            if levelTimer == nil, let provider = lastLevelProvider {
                startMeter(levelProvider: provider)
            }
        } else if returnToContinuous && store.wakeState == .engaged {
            store.hudPhase = .wakeEngaged
            presentPanel()
            if levelTimer == nil, let provider = lastLevelProvider {
                startMeter(levelProvider: provider)
            }
        } else {
            hide()
        }
    }

    func hide() {
        stopMeter()
        hideWork?.cancel()
        hideWork = nil
        lockedScreen = nil
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        store.hudPhase = .hidden
        panel.orderOut(nil)
    }

    private func startMeter(levelProvider: @escaping () -> Float) {
        stopMeter()
        lastLevelProvider = levelProvider
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(8))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.store.pushLevel(levelProvider())
        }
        levelTimer = timer
        timer.resume()
    }

    private func stopMeter() {
        levelTimer?.cancel()
        levelTimer = nil
        store.hudLevels = [0.16, 0.16, 0.16, 0.16, 0.16]
    }

    private func presentPanel() {
        guard let screen = targetScreen() else { return }
        hosting.layoutSubtreeIfNeeded()
        let fit = hosting.fittingSize
        let width = max(120, ceil(fit.width))
        let height = max(36, ceil(fit.height))
        let vf = screen.visibleFrame
        let x = round(vf.midX - width / 2)
        // Visible capsule sits 12pt above visibleFrame.minY (6pt panel offset + 6pt bottom shadow padding),
        // giving a small margin off the bottom bezel / Dock while staying below chat inputs.
        let y = vf.minY + 6
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    private func targetScreen() -> NSScreen? {
        if let locked = lockedScreen, NSScreen.screens.contains(locked) {
            return locked
        }
        return resolveCurrentScreen()
    }

    private func resolveCurrentScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func scheduleHide(after delay: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
