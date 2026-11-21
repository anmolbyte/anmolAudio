import AppKit
import SwiftUI
import OSLog

private let bootLog = Logger(subsystem: "app.anmol.anmolAudio", category: "Boot")
private let launchLog = Logger(subsystem: "app.anmol.anmolAudio", category: "Launch")

@main
struct anmolAudioApp: App {
    @NSApplicationDelegateAdaptor(anmolAudioAppDelegate.self) private var appDelegate
    @StateObject private var outputPreferences: OutputSelectionPreferences
    @StateObject private var inputPreferences: InputSelectionPreferences
    @StateObject private var deviceManager: DeviceManager
    @StateObject private var syncSettings: PresetSyncSettings
    @StateObject private var presetStore: PresetStore
    @StateObject private var presetCatalog = PresetCatalog()
    @StateObject private var engine = EQEngine()
    @StateObject private var excludedAppsStore = ExcludedAppsStore()
    @StateObject private var devicePresetMemory = DevicePresetMemory()
    @StateObject private var burnInTracker = BurnInTracker()
    @StateObject private var outputVolumeMonitor: OutputVolumeMonitor
    @StateObject private var balanceLockManager: BalanceLockManager
    @StateObject private var voipMonitor = VoIPMonitor()
    @StateObject private var appVolumeStore = AppVolumeStore()

    @State private var wasSuspendedForVoIP: Bool = false

    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                engine: engine,
                deviceManager: deviceManager,
                presetStore: presetStore,
                presetCatalog: presetCatalog,
                devicePresetMemory: devicePresetMemory,
                appVolumeStore: appVolumeStore,
                outputPreferences: outputPreferences,
                inputPreferences: inputPreferences
            )
        } label: {
            MenuBarLabel(
                engine: engine,
                deviceManager: deviceManager,
                outputPreferences: outputPreferences,
                presetStore: presetStore,
                presetCatalog: presetCatalog,
                devicePresetMemory: devicePresetMemory,
                burnInTracker: burnInTracker,
                outputVolumeMonitor: outputVolumeMonitor,
                balanceLockManager: balanceLockManager,
                excludedAppsStore: excludedAppsStore,
                appVolumeStore: appVolumeStore,
                voipMonitor: voipMonitor
            )
        }
        .menuBarExtraStyle(.window)
        .onChange(of: voipMonitor.isInputActive, initial: false) { _, active in
            switch outputPreferences.callHandlingMode {
            case .bypassCallAudio:
                // Call audio (avconferenced, FaceTime, Zoom) is bypassed
                // directly to hardware in ProcessTapInput, so background music keeps full EQ
                // and call audio has native echo cancellation.
                break
            case .flattenEQKeepPreamp:
                engine.setCallMode(active: active)
            case .pauseDuringCalls:
                if active {
                    if engine.isRunning {
                        wasSuspendedForVoIP = true
                        engine.stop()
                    }
                } else {
                    if wasSuspendedForVoIP {
                        wasSuspendedForVoIP = false
                        if let output = deviceManager.selectedOutput {
                            engine.start(output: output)
                        }
                    }
                }
            }
        }
        .onChange(of: voipMonitor.activeMicBundleIDs, initial: false) { _, _ in
            engine.handleCallAudioStateChanged()
        }
        // Global ⌘, command so Settings opens regardless of which window is
        // key — including when the menu bar popover is closed.
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings\u{2026}") {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",", modifiers: [.command])
            }
            // AppKit synthesizes a "anmolAudio Help" item that opens a bundled
            // help book. Lurar doesn't ship one, so picking it produced
            // "Help isn't available for anmolAudio" (#144). Point the menu at the
            // documentation on the website instead, and offer the issue
            // tracker next to it since that's the other thing people reach
            // for from this menu.
            CommandGroup(replacing: .help) {
                Button("anmolAudio Help") { openHelpURL(Self.helpURL) }
                    .keyboardShortcut("?", modifiers: [.command])
                    .help("Open anmolAudio's documentation")
                Button("Frequently Asked Questions") { openHelpURL(Self.faqURL) }
                Divider()
                Button("Report an Issue\u{2026}") { openHelpURL(Self.issuesURL) }
            }
            // Global \u{2318}/ \u{2014} surfaces the cheat sheet from any focused
            // window so enthusiasts can browse the full hotkey list without
            // hunting through tooltips.
            CommandGroup(after: .help) {
                Button("Keyboard Shortcuts") {
                    openWindow(id: "shortcuts")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut("/", modifiers: [.command])
            }
        }

        Window("anmolAudio EQ Editor", id: "editor") {
            EQEditorView(
                engine: engine,
                presetStore: presetStore,
                presetCatalog: presetCatalog
            )
            .frame(minWidth: 720, minHeight: 460)
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Preset Library", id: "library") {
            PresetLibraryView(catalog: presetCatalog)
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Compare Presets", id: "ab") {
            ABComparisonView(
                engine: engine,
                presetStore: presetStore,
                presetCatalog: presetCatalog
            )
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Welcome to anmolAudio", id: "onboarding") {
            OnboardingPermissionView(
                engine: engine,
                deviceManager: deviceManager,
                presetCatalog: presetCatalog,
                devicePresetMemory: devicePresetMemory
            )
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Keyboard Shortcuts", id: "shortcuts") {
            ShortcutsView()
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        Window("Settings", id: "settings") {
            SettingsView(
                syncSettings: syncSettings,
                presetStore: presetStore,
                presetCatalog: presetCatalog,
                devicePresetMemory: devicePresetMemory,
                excludedAppsStore: excludedAppsStore,
                outputPreferences: outputPreferences,
                inputPreferences: inputPreferences,
                burnInTracker: burnInTracker,
                deviceManager: deviceManager,
                engine: engine,
                appVolumeStore: appVolumeStore,
                balanceLockManager: balanceLockManager
            )
        }
        .defaultSize(width: 660, height: 675)
        .windowResizability(.contentMinSize)
        .commandsRemoved()
    }

    // MARK: - Help menu destinations

    /// Landing page and documentation.
    private static let helpURL = URL(string: "https://github.com/anmolbyte/anmolAudio#readme")!
    private static let faqURL = URL(string: "https://github.com/anmolbyte/anmolAudio#faq")!
    private static let issuesURL = URL(string: "https://github.com/anmolbyte/anmolAudio/issues")!

    /// Open a help destination in the user's browser. anmolAudio runs as an
    /// `LSUIElement`, so it isn't necessarily the active app when the menu
    /// item fires — `NSWorkspace.open` hands focus to the browser either way.
    private func openHelpURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    init() {
        if let idx = CommandLine.arguments.firstIndex(of: "--crash-guard") {
            let parentPID = CommandLine.arguments.indices.contains(idx + 1) ? (pid_t(CommandLine.arguments[idx + 1]) ?? 0) : 0
            let mute = CommandLine.arguments.contains("--mute")
            let pause = CommandLine.arguments.contains("--pause")
            CrashGuard.runWatchdogLoop(parentPID: parentPID, muteOnCrash: mute, pauseOnCrash: pause)
            exit(0)
        }

        bootLog.info("[anmolAudio] Booted: Process Tap + vDSP biquad EQ + HAL output (no AVAudioEngine)")
        LurarMigration.migrateUserDefaultsIfNeeded()
        // DeviceManager needs the user's output preferences (last-used UID,
        // follow mode) at init time so its first refresh restores the right
        // device. Construct prefs eagerly and share the same instance with
        // the @StateObject wrapper.
        let prefs = OutputSelectionPreferences()
        let inPrefs = InputSelectionPreferences()
        _outputPreferences = StateObject(wrappedValue: prefs)
        _inputPreferences = StateObject(wrappedValue: inPrefs)
        _deviceManager = StateObject(wrappedValue: DeviceManager(preferences: prefs, inputPreferences: inPrefs))
        _balanceLockManager = StateObject(wrappedValue: BalanceLockManager(preferences: prefs))
        _outputVolumeMonitor = StateObject(wrappedValue: OutputVolumeMonitor(preferences: prefs))
        // PresetStore needs the sync settings at init time so it can pick the
        // right backing location (local vs iCloud) before its first read. We
        // construct both eagerly here and share the same instance.
        let settings = PresetSyncSettings()
        let store = PresetStore(syncSettings: settings)
        _syncSettings = StateObject(wrappedValue: settings)
        _presetStore = StateObject(wrappedValue: store)
        // Migration is synchronous and one-shot: move any in-file built-ins into the
        // network catalog. The catalog kicks off its own async index refresh in its init.
        store.migrateLegacyBuiltInsIfNeeded(into: _presetCatalog.wrappedValue)
        // Note: the global ⌥B hotkey is wired up by `EQEngine.init()` itself,
        // not here. App-level `@StateObject` wrappedValue accesses during init
        // can hit a transient instance that SwiftUI discards before binding the
        // persistent storage, so anything we'd schedule from this scope would
        // run against a dead engine. The same caveat applies to wiring
        // excluded apps, and the app delegate's engine reference — that happens from
        // `MenuBarLabel.task` (see `runLaunchCoordinator`'s call site) where
        // the persistent engine is guaranteed.
    }
}

/// Intercepts `NSApp.terminate(_:)` (Cmd+Q, "Quit anmolAudio" menu item, or
/// any other route) so the engine can fade audio out before the process
/// dies. Without this, the HAL Output AU gets cut mid-buffer and the
/// DAC emits a click as macOS reroutes audio back to its default
/// destination.
@MainActor
final class anmolAudioAppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: anmolAudioAppDelegate?

    /// Set by `MenuBarLabel.task` once the persistent engine `@StateObject`
    /// is bound. Weak because the engine is owned by the SwiftUI app, not us.
    weak var engine: EQEngine?

    nonisolated override init() {
        super.init()
        MainActor.assumeIsolated {
            Self.shared = self
            launchLog.info("anmolAudioAppDelegate: created (NSApp.delegate adaptor instantiated)")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        CrashGuard.shared.signalCleanExit()
        let engineWired = (engine != nil)
        let engineRunning = engine?.isRunning ?? false
        launchLog.info("applicationShouldTerminate: engineWired=\(engineWired) engineRunning=\(engineRunning)")
        guard let engine, engine.isRunning else {
            return .terminateNow
        }
        engine.stop {
            launchLog.info("Engine stop completion fired; replying terminateLater = true")
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Always-rendered menu bar status icon. Doubles as the launch coordinator:
/// the `.task` modifier fires once when the status item materializes at app
/// launch (well before the user opens the popover), which is the earliest
/// safe point to touch the persistent `@StateObject` storage — see the note
/// in `anmolAudioApp.init()` about transient wrappedValue accesses during init.
private struct MenuBarLabel: View {
    @ObservedObject var engine: EQEngine
    @ObservedObject var deviceManager: DeviceManager
    @ObservedObject var outputPreferences: OutputSelectionPreferences
    // Preset stores are needed to resolve the right preset at autostart —
    // without this, `MenuBarView.task` (which mounts lazily when the
    // popover first opens) was the only thing applying a preset, so
    // audio passed through flat until the user touched the menu.
    @ObservedObject var presetStore: PresetStore
    @ObservedObject var presetCatalog: PresetCatalog
    @ObservedObject var devicePresetMemory: DevicePresetMemory
    @ObservedObject var burnInTracker: BurnInTracker
    @ObservedObject var outputVolumeMonitor: OutputVolumeMonitor
    @ObservedObject var balanceLockManager: BalanceLockManager
    @ObservedObject var excludedAppsStore: ExcludedAppsStore
    @ObservedObject var appVolumeStore: AppVolumeStore
    @ObservedObject var voipMonitor: VoIPMonitor

    @Environment(\.openWindow) private var openWindow

    /// `true` by default — the new flow assumes anmolAudio "just runs" once it has
    /// permission. Settings exposes a toggle for users who'd rather start it
    /// manually from the menu bar.
    @AppStorage("startEngineOnLaunch") private var startEngineOnLaunch: Bool = true

    /// Set when the launch coordinator wanted to autostart but no output
    /// device was selected yet (rare — DeviceManager.init picks one
    /// synchronously, but the "no audio devices at all" case is real). Cleared
    /// when a device shows up and we successfully start the engine.
    @State private var pendingAutostart: Bool = false

    /// One-shot gate for the launch coordinator. The label can rebuild when
    /// `engine.isRunning` flips, so without this we'd rerun the coordinator
    /// every toggle.
    @State private var didRunLaunchCoordinator: Bool = false

    /// Status item always tracks output volume with standard speaker glyphs — no logos or brand marks.
    private var statusImage: NSImage {
        anmolAudioMark.statusBarVolumeImage(
            filled: engine.isRunning,
            volume: outputVolumeMonitor.volume ?? 1.0,
            isMuted: outputVolumeMonitor.isMuted
        )
    }

    var body: some View {
        Image(nsImage: statusImage)
            .task {
                // Seed the volume monitor on the first device (onChange covers
                // later switches). Cheap no-op once bound.
                outputVolumeMonitor.rebind(to: deviceManager.selectedOutput)
                balanceLockManager.rebind(to: deviceManager.selectedOutput)
                engine.updateChannelRouting()
                guard !didRunLaunchCoordinator else { return }
                didRunLaunchCoordinator = true

                // Seed the persistent engine with output preferences, excluded apps, app volumes, and voip monitor
                engine.outputPreferences = outputPreferences
                engine.excludedAppsStore = excludedAppsStore
                engine.appVolumeStore = appVolumeStore
                engine.voipMonitor = voipMonitor
                voipMonitor.onActiveMicChange = { [weak e = engine] _ in
                    e?.handleCallAudioStateChanged()
                }
                voipMonitor.onCallStateChange = { [weak p = outputPreferences] isCallActive, isRinging in
                    guard let prefs = p, prefs.pauseMusicOnCall else { return }
                    let shouldPause: Bool
                    switch prefs.callPauseBehavior {
                    case .onAnswer:
                        shouldPause = isCallActive
                    case .onRing:
                        shouldPause = isCallActive || isRinging
                    }

                    if shouldPause {
                        MediaRemoteController.shared.pauseForCall()
                    } else {
                        if prefs.resumeMusicAfterCall {
                            MediaRemoteController.shared.resumeAfterCall()
                        } else {
                            MediaRemoteController.shared.clearCallPauseState()
                        }
                    }
                }
                excludedAppsStore.onChange = { [weak e = engine] in
                    e?.reEnumerateTapTargets()
                }
                VoIPAppsStore.shared.onChange = { [weak e = engine, weak vm = voipMonitor] in
                    e?.handleCallAudioStateChanged()
                    vm?.updateVoIPBundleIDs(VoIPAppsStore.shared.voipBundleIDs)
                }
                appVolumeStore.onConfigurationChange = nil
                appVolumeStore.onGainChange = { [weak e = engine] bundleID, gain, isMuted in
                    e?.setLiveAppVolume(bundleID: bundleID, gain: gain, isMuted: isMuted)
                }

                // Wire up onTopologyChange at launch so hardware changes (plug/unplug)
                // restart or adjust the engine even before the popover has ever been opened.
                deviceManager.onTopologyChange = { [weak e = engine, weak dm = deviceManager, weak pc = presetCatalog, weak ps = presetStore, weak dpm = devicePresetMemory, weak op = outputPreferences] in
                    guard let engine = e else { return }
                    guard !engine.isUserStopped else {
                        launchLog.info("onTopologyChange: engine is user-stopped, ignoring topology change")
                        return
                    }
                    guard let output = dm?.selectedOutput else {
                        engine.stop()
                        return
                    }
                    if let pc, let ps, let dpm, let op, let dm {
                        Self.applyPreset(for: output, engine: engine, presetCatalog: pc, presetStore: ps, devicePresetMemory: dpm, outputPreferences: op, isLidClosed: dm.isLidClosed)
                    }
                    engine.updateChannelRouting()
                    engine.start(output: output)
                }

                // Hand the app delegate a weak ref to the engine so it can
                // fade audio out on Cmd+Q before the process exits. We wire
                // it here rather than from `anmolAudioApp.init()` because the
                // engine `@StateObject`'s wrappedValue isn't guaranteed to
                // be the persistent instance during App init — see the note
                // in `anmolAudioApp.init()`.
                if let delegate = (NSApp.delegate as? anmolAudioAppDelegate) ?? anmolAudioAppDelegate.shared {
                    delegate.engine = engine
                    launchLog.info("App delegate engine reference wired")
                } else {
                    launchLog.error("Could not wire app delegate engine; NSApp.delegate is \(String(describing: NSApp.delegate))")
                }
                // Subscribe the burn-in counter to the engine's lifecycle.
                // Wired from this scope (not `anmolAudioApp.init`) for the same
                // reason as the delegate above: app-init `@StateObject`
                // wrappedValues can be transient throwaways, and Combine
                // subscriptions bound to a transient publisher silently
                // never observe the persistent engine.
                burnInTracker.observe(engine: engine)
                CrashGuard.shared.syncWithPreferences(
                    muteOnCrash: outputPreferences.muteOnCrash,
                    pauseOnCrash: outputPreferences.pauseOnCrash
                )
                runLaunchCoordinator()
            }
            .onChange(of: deviceManager.selectedOutput) { oldOut, newOut in
                let isSwitch = (oldOut != nil && oldOut?.uid != newOut?.uid)
                if let old = oldOut, let new = newOut, isSwitch {
                    if outputPreferences.autoPauseOnDeviceChange {
                        launchLog.info("Auto-pausing media playback on device change (\(old.name) -> \(new.name))")
                        MediaRemoteController.shared.pauseMedia()
                    }
                    if outputPreferences.autoMuteOnDeviceChange {
                        launchLog.info("Auto-muting device \(new.name) on device change")
                        CoreAudioVolume.setMuted(true, for: new.id)
                    }
                    if outputPreferences.pauseMusicOnCall && old.transportType == .bluetooth && new.transportType == .builtIn {
                        launchLog.info("Bluetooth headphones disconnected/switched; pausing media playback")
                        MediaRemoteController.shared.pauseForCall()
                    }
                }
                // Re-point the volume monitor and balance lock at the new device so listeners track the right output.
                outputVolumeMonitor.rebind(to: newOut, isDeviceSwitch: isSwitch)
                balanceLockManager.rebind(to: newOut)
                engine.updateChannelRouting()
                // Three cases:
                // 1. We were waiting for any device to materialize at launch
                //    (pendingAutostart) — start the engine on the first one
                //    that shows up and seed the preset.
                // 2. The engine is running and the user (or auto-follow)
                //    switched outputs — rebind to the new device so audio
                //    actually flows there. This used to live in MenuBarView
                //    only, which meant a closed-popover autoFollow swap (e.g.
                //    AirPods connecting during onboarding) updated the UI
                //    selection but kept playing through the old device.
                //    EQEngine.start handles same-device reentry cleanly,
                //    so duplicate fires from MenuBarView are no-ops.
                // 3. selectedOutput went nil — stop the engine; there's
                //    nothing to play through.
                if pendingAutostart, let out = newOut {
                    pendingAutostart = false
                    applyPreset(for: out)
                    engine.start(output: out)
                } else if let out = newOut, (engine.isRunning || (!engine.isUserStopped && startEngineOnLaunch)) {
                    applyPreset(for: out)
                    engine.start(output: out)
                } else if newOut == nil, engine.isRunning {
                    engine.stop()
                }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                launchLog.info("NSWorkspace.willSleepNotification received; pausing audio engine before sleep")
                engine.prepareForSleep()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                launchLog.info("NSWorkspace.didWakeNotification received; refreshing device topology and resuming engine")
                deviceManager.refresh(initial: false)
                engine.resumeFromWake(
                    outputProvider: { deviceManager.selectedOutput },
                    startEngineOnLaunch: startEngineOnLaunch
                ) { out in
                    Self.applyPreset(for: out, engine: engine, presetCatalog: presetCatalog, presetStore: presetStore, devicePresetMemory: devicePresetMemory, outputPreferences: outputPreferences, isLidClosed: deviceManager.isLidClosed)
                    engine.updateChannelRouting()
                }
            }
            .onChange(of: deviceManager.isLidClosed) { _, _ in
                guard let output = deviceManager.selectedOutput else { return }
                if output.transportType == .builtIn || output.uid == "BuiltInSpeakerDevice" {
                    applyPreset(for: output)
                }
            }
            .onChange(of: outputPreferences.knownDevices) { _, _ in
                let isClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
                guard let output = deviceManager.selectedOutput else { return }
                if (output.transportType == .builtIn || output.uid == "BuiltInSpeakerDevice") && isClosed {
                    applyPreset(for: output)
                }
            }
            .onChange(of: outputPreferences.callHandlingMode) { _, _ in
                engine.reEnumerateTapTargets()
            }
            .onChange(of: engine.isRunning, initial: true) { _, running in
                voipMonitor.setEngineRunning(running)
            }
    }

    private func runLaunchCoordinator() {
        switch AudioCapturePermission.preflight() {
        case .authorized:
            guard startEngineOnLaunch else {
                launchLog.info("Launch: authorized, but startEngineOnLaunch=false — staying idle")
                return
            }
            if let out = deviceManager.selectedOutput {
                launchLog.info("Launch: authorized + autostart on, starting engine on \(out.name, privacy: .public)")
                applyPreset(for: out)
                engine.start(output: out)
            } else {
                launchLog.info("Launch: authorized + autostart on, but no output device yet — deferring")
                pendingAutostart = true
            }
        case .unknown, .denied:
            launchLog.info("Launch: permission missing, opening onboarding window")
            openWindow(id: "onboarding")
        }
    }

    /// Push the user's selected preset into the engine at autostart or device switch.
    /// Resolution order: the per-device "last preset" memory wins, then the
    /// currently active preset (if already set and visible), then the first visible preset.
    private func applyPreset(for device: AudioDevice?) {
        let isClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
        Self.applyPreset(
            for: device ?? deviceManager.selectedOutput,
            engine: engine,
            presetCatalog: presetCatalog,
            presetStore: presetStore,
            devicePresetMemory: devicePresetMemory,
            outputPreferences: outputPreferences,
            isLidClosed: isClosed
        )
    }

    private static func applyPreset(
        for device: AudioDevice?,
        engine: EQEngine,
        presetCatalog: PresetCatalog,
        presetStore: PresetStore,
        devicePresetMemory: DevicePresetMemory,
        outputPreferences: OutputSelectionPreferences,
        isLidClosed: Bool
    ) {
        guard let preset = resolvedPreset(
            for: device,
            isLidClosed: isLidClosed,
            outputPreferences: outputPreferences,
            presetCatalog: presetCatalog,
            presetStore: presetStore,
            devicePresetMemory: devicePresetMemory
        ) else {
            launchLog.info("applyPreset: no resolvable preset")
            return
        }
        if engine.currentPreset?.id == preset.id && engine.currentPreset?.sameAudibleContent(as: preset) == true {
            return
        }
        engine.apply(preset: preset)
        launchLog.info("Applied preset for device \(device?.name ?? "unknown", privacy: .public): \(preset.name, privacy: .public) (lidClosed=\(isLidClosed))")
    }
}

// MARK: - Dock-icon presence

/// Dock-icon gate driven by actual `NSWindow` lifecycle, not SwiftUI's
/// `onAppear` / `onDisappear`. anmolAudio runs as an `LSUIElement` (menu-bar
/// only) app by default; any window scene that the user might want to
/// Cmd+Tab back to is registered here and gets a `willCloseNotification`
/// observer attached. The dock icon shows whenever at least one tracked
/// window is open, and goes back to menu-bar-only as soon as the last
/// one closes via the red button.
///
/// We can't lean on SwiftUI's `onDisappear` because a `Window` scene on
/// macOS keeps its view tree in memory after the user closes the window
/// — `onDisappear` doesn't reliably fire, so the icon would stick around
/// forever. Watching `NSWindow.willCloseNotification` is the actual event
/// the close button raises. `didBecomeKeyNotification` covers the reopen
/// path (SwiftUI reuses the same NSWindow instance when the user reopens
/// from the menu bar) without missing windows that come up in the
/// background.
@MainActor
final class DockPresence {
    static let shared = DockPresence()

    private var openWindows: Set<ObjectIdentifier> = []
    private var observerTokens: [ObjectIdentifier: [NSObjectProtocol]] = [:]

    private init() {}

    /// Called by `showsInDockWhileVisible()` once SwiftUI has the underlying
    /// `NSWindow`. Idempotent: repeated calls for the same window only
    /// attach observers once.
    func register(_ window: NSWindow) {
        let id = ObjectIdentifier(window)

        if observerTokens[id] == nil {
            let closeToken = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.markClosed(id)
                }
            }
            // Reopening a SwiftUI Window after a close reuses the same
            // NSWindow but doesn't necessarily re-run our SwiftUI hook —
            // catch the reopen via didBecomeKey, which fires when the
            // restored window becomes key.
            let keyToken = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.markOpen(id)
                }
            }
            observerTokens[id] = [closeToken, keyToken]
        }

        if window.isVisible && !window.isMiniaturized {
            markOpen(id)
        }
    }

    private func markOpen(_ id: ObjectIdentifier) {
        guard openWindows.insert(id).inserted else { return }
        updatePolicy()
    }

    private func markClosed(_ id: ObjectIdentifier) {
        if let tokens = observerTokens.removeValue(forKey: id) {
            tokens.forEach { NotificationCenter.default.removeObserver($0) }
        }
        guard openWindows.remove(id) != nil else { return }
        updatePolicy()
    }

    private func updatePolicy() {
        let policy: NSApplication.ActivationPolicy = openWindows.isEmpty ? .accessory : .regular
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if policy == .regular {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

extension View {
    /// Bring anmolAudio into the dock (and Cmd+Tab) while the hosting `NSWindow`
    /// is open. Attach to the root of any window scene the user might want
    /// to switch back to from another app. The actual show/hide bookkeeping
    /// happens in `DockPresence` via AppKit notifications — see the note
    /// there about why we can't use SwiftUI's `onDisappear` for the close
    /// path.
    func showsInDockWhileVisible() -> some View {
        background(DockPresenceWindowReader())
    }
}

/// Hands the underlying `NSWindow` to `DockPresence` once the SwiftUI view
/// has been mounted into a window. Stays transparent and zero-sized so it
/// doesn't affect layout.
private struct DockPresenceWindowReader: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // `nsView.window` is nil during makeNSView (view not yet attached)
        // and on the first updateNSView call before SwiftUI runs its
        // layout pass — defer to the next runloop tick so the lookup
        // succeeds reliably.
        DispatchQueue.main.async {
            if let window = nsView.window {
                DockPresence.shared.register(window)
            }
        }
    }
}
