import SwiftUI
import OSLog

private let log = Logger(subsystem: "app.anmol.anmolAudio", category: "MenuBarView")

struct MenuBarView: View {
    @ObservedObject var engine: EQEngine
    @ObservedObject var deviceManager: DeviceManager
    @ObservedObject var presetStore: PresetStore
    @ObservedObject var presetCatalog: PresetCatalog
    @ObservedObject var devicePresetMemory: DevicePresetMemory
    @ObservedObject var appVolumeStore: AppVolumeStore
    @ObservedObject var outputPreferences: OutputSelectionPreferences
    @ObservedObject var inputPreferences: InputSelectionPreferences

    @Environment(\.openWindow) private var openWindow

    @State private var selectedPresetID: UUID?
    @AppStorage("disableTransparency") private var disableTransparency: Bool = false
    @State private var runningAudioApps: [AudioProcessInfo.App] = []
    @State private var isAppVolumesExpanded: Bool = true
    @State private var peakLevels: [String: Float] = [:]
    @State private var meterTimer: Timer? = nil
    @State private var processListListener: AudioProcessListChangeListener?
    @State private var hoveredAppBundleID: String? = nil
    /// TCC state, lazily read at body time so the first popover open after
    /// onboarding doesn't briefly render the pre-consent gate.
    ///
    /// `@State` defaults are evaluated once when SwiftUI first constructs
    /// the view — for MenuBarExtra that's at app launch, well before the
    /// user finishes onboarding. Storing the eager preflight() result
    /// there captures the pre-grant state, and the `.task` refresh fires
    /// only AFTER the first render, producing a one-frame "Setup needed"
    /// flash whenever a freshly-granted user opens the popover for the
    /// first time. Storing `nil` and falling back to a fresh preflight in
    /// the body computed property means every first render sees the
    /// current TCC state; the `.task` path still updates the stored value
    /// so subsequent renders are cheap and external revokes still flip
    /// the UI on the next reopen.
    @State private var permissionState: AudioCapturePermission.Status?

    private var currentPermission: AudioCapturePermission.Status {
        permissionState ?? AudioCapturePermission.preflight()
    }
    /// Top-ranked suggestion for the current output, or nil if none matches
    /// confidently / the user has dismissed it / it's already enabled.
    @State private var suggestion: PresetSuggester.Match?
    /// All ranked suggestions for the current output. Used by the "Choose
    /// another" popover; never includes entries the user already has enabled.
    @State private var suggestionAlternatives: [PresetSuggester.Match] = []
    @State private var showingAlternatives: Bool = false
    /// Set transiently when the "Suggest preset for this device…" action is
    /// invoked but the matcher returned nothing for the current device. The
    /// banner area shows a one-line "No close matches for X" notice and the
    /// notice auto-clears after a few seconds so the menu bar doesn't hold
    /// stale state.
    @State private var noMatchesNotice: String?

    private var visiblePresets: [EQPreset] {
        anmolAudio.visiblePresets(catalog: presetCatalog, store: presetStore)
    }

    /// Quit handler that fades audio to silence before terminating. We
    /// route both Quit buttons through this rather than calling
    /// `NSApp.terminate(nil)` directly because the app-delegate
    /// `applicationShouldTerminate` path is unreliable on some macOS
    /// versions (Cmd+Q on a MenuBarExtra app sometimes bypasses it), and
    /// the explicit `engine.stop { terminate }` here is a known-good
    /// path that doesn't depend on the delegate firing.
    private func quitApp() {
        if engine.isRunning {
            engine.stop { NSApp.terminate(nil) }
        } else {
            NSApp.terminate(nil)
        }
    }

    var body: some View {
        Group {
            if currentPermission == .authorized {
                authorizedBody
            } else {
                permissionGate
            }
        }
        .background(disableTransparency ? Color(NSColor.windowBackgroundColor) : Color.clear)
    }

    /// Pre-consent popover. Replaces the full control set so the user can't
    /// land on a functional-looking power button / picker stack that just
    /// bounces them to the onboarding window. A single primary action brings
    /// the onboarding window forward (it was already opened by the launch
    /// coordinator, but may have been closed via "Not now" or ⌘W).
    private var permissionGate: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                anmolAudioMark()
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text("anmolAudio").font(.headline)
                    Text("Setup needed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Text("anmolAudio needs permission to capture system audio before it can apply EQ. Continue the setup to grant it.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Continue setup\u{2026}") {
                    dismissMenuBarWindow()
                    openWindow(id: "onboarding")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .help("Open the welcome window to grant audio-capture permission")

                Spacer()

                Button("Quit anmolAudio") { quitApp() }
                    .audioShortcut(AudioShortcuts.quit)
            }
        }
        .padding(14)
        .frame(width: 340)
        .task {
            // Pick up a late grant — if the user finished the onboarding
            // flow while the popover was closed, the next reopen needs to
            // flip into the authorized body.
            permissionState = AudioCapturePermission.preflight()
        }
    }

    private var authorizedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if suggestion != nil {
                suggestionBanner
            } else if let deviceName = noMatchesNotice {
                noMatchesBanner(deviceName: deviceName)
            }

            statusRow

            Divider()

            inputPicker
            outputPicker
            presetPicker
            presetActionsRow

            Divider()

            deviceQuickTogglesRow
            crossfeedSection

            if !runningAudioApps.isEmpty {
                Divider()
                appVolumesSection
            }

            Divider()

            HStack {
                Button {
                    dismissMenuBarWindow()
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Image(systemName: "gearshape")
                        .imageScale(.medium)
                }
                .buttonStyle(.borderless)
                .audioShortcut(AudioShortcuts.openSettings)

                Button {
                    dismissMenuBarWindow()
                    openWindow(id: "shortcuts")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Image(systemName: "keyboard")
                        .imageScale(.medium)
                }
                .buttonStyle(.borderless)
                .audioShortcut(AudioShortcuts.showShortcuts)

                Spacer()

                Button("Quit anmolAudio") { quitApp() }
                    .audioShortcut(AudioShortcuts.quit)
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(hiddenShortcuts)
        .onAppear {
            handleAppear()
        }
        .onDisappear {
            handleDisappear()
        }
        .onChange(of: isAppVolumesExpanded) { _, expanded in
            if expanded {
                startMetering()
            } else {
                stopMetering()
            }
        }
        .onChange(of: selectedPresetID) { oldValue, newValue in
            applySelectedPreset()
            // Per-device memory: only persist a preset choice when the user
            // changes the picker (oldValue != nil). Skip the nil → first-value
            // transition in `wireUp()` so the suggestion banner can still tell
            // a "first time we've seen this device" from "user picked Flat".
            if oldValue != nil,
               let id = newValue,
               let device = deviceManager.selectedOutput {
                let isClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
                if (device.transportType == .builtIn || device.uid == "BuiltInSpeakerDevice") && isClosed && outputPreferences.isClosedLidEQEnabled(for: device.uid) {
                    if outputPreferences.closedLidEQMode(for: device.uid) == .custom {
                        outputPreferences.setClosedLidCustomPresetID(id, for: device.uid)
                    } else {
                        // In Clarity Boost addon mode, picking a preset updates the base preset
                        devicePresetMemory.setLastPresetID(id, for: device.uid)
                    }
                } else {
                    devicePresetMemory.setLastPresetID(id, for: device.uid)
                }
            }
        }
        .onChange(of: deviceManager.isLidClosed) { _, _ in
            autoRecallPreset(for: deviceManager.selectedOutput)
        }
        .onChange(of: outputPreferences.knownDevices) { _, _ in
            autoRecallPreset(for: deviceManager.selectedOutput)
        }
        .onAppear {
            autoRecallPreset(for: deviceManager.selectedOutput)
        }
        .onChange(of: engine.currentPreset) { _, new in
            // Engine changed preset externally. Keep the dropdown in sync if matching a known preset.
            if let id = new?.id, visiblePresets.contains(where: { $0.id == id }), id != selectedPresetID {
                selectedPresetID = id
            }
        }
        .onChange(of: deviceManager.selectedOutput) { oldDevice, newDevice in
            // Implicit memory for the OUTGOING device: if we never wrote one
            // (because the user hadn't explicitly picked a preset while on it
            // — wireUp's nil→Flat init deliberately skips the write), claim
            // the currently active preset as its default. Without this, a
            // user who launches on A, switches to B and picks something
            // there, then comes back to A, would see B's preset stuck on A
            // because A's slot was never populated.
            if let old = oldDevice,
               let id = selectedPresetID,
               devicePresetMemory.lastPresetID(for: old.uid) == nil {
                devicePresetMemory.setLastPresetID(id, for: old.uid)
            }
            autoRecallPreset(for: newDevice)
            // Clear any stale "no close matches" notice — it was for the
            // previous device and would be misleading after the switch.
            noMatchesNotice = nil
            reevaluateSuggestion()
        }
        .onReceive(presetCatalog.$entries) { _ in reevaluateSuggestion() }
        .onReceive(presetCatalog.$enabledIDs) { _ in reevaluateSuggestion() }
    }

    // MARK: - Shortcuts

    /// Hidden buttons that carry the popover's keyboard bindings. The preset
    /// picker's "New preset\u{2026} / Suggest\u{2026} / Add more\u{2026}" actions live inside a
    /// custom `NSPopUpButton` bridge (`FixedWidthPopUp`) whose menu items can't
    /// accept SwiftUI `.keyboardShortcut(...)`. Mounting zero-sized invisible
    /// Buttons in a `.background` keeps them in the popover's responder chain
    /// so the shortcuts fire while the popover is key, without affecting layout.
    private var hiddenShortcuts: some View {
        VStack(spacing: 0) {
            Button {
                createNewPresetAndOpenEditor()
            } label: { EmptyView() }
                .audioShortcut(AudioShortcuts.newPreset)

            Button {
                triggerManualSuggestion()
            } label: { EmptyView() }
                .audioShortcut(AudioShortcuts.suggest)
                .disabled(deviceManager.selectedOutput == nil)

            Button {
                dismissMenuBarWindow()
                openWindow(id: "library")
                NSApp.activate(ignoringOtherApps: true)
            } label: { EmptyView() }
                .audioShortcut(AudioShortcuts.openLibrary)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: - Sections


    // MARK: - Suggestion banner

    private var suggestionBanner: some View {
        Group {
            if let match = suggestion {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Detected \(deviceManager.selectedOutput?.name ?? "device")")
                        .font(.callout.bold())
                        .lineLimit(1)
                    Text("Apply this preset measured for your headphones?")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(match.entry.name)
                            .font(.callout)
                            .lineLimit(1)
                        Text(sourceLabel(for: match.entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Button("Apply") { applySuggestion(match) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .help("Enable this preset and apply it now")
                        Button("Choose another") {
                            showingAlternatives = true
                        }
                        .controlSize(.small)
                        .help("See other catalog matches for this device")
                        .popover(isPresented: $showingAlternatives, arrowEdge: .bottom) {
                            alternativesPopover
                        }
                        Spacer(minLength: 0)
                        Button("Not now") { dismissSuggestion() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .controlSize(.small)
                            .help("Dismiss this suggestion for the current device")
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                )
            }
        }
    }

    private var alternativesPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Matches for \(deviceManager.selectedOutput?.name ?? "this device")")
                .font(.callout.bold())
            if suggestionAlternatives.isEmpty {
                Text("No other close matches.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(suggestionAlternatives, id: \.entry.id) { match in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(match.entry.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text(sourceLabel(for: match.entry))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Button("Apply") {
                            showingAlternatives = false
                            applySuggestion(match)
                        }
                        .controlSize(.small)
                        .help("Enable and apply this preset")
                    }
                }
            }
            Divider()
            Button("Browse all presets…") {
                showingAlternatives = false
                dismissMenuBarWindow()
                openWindow(id: "library")
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(.link)
            .controlSize(.small)
            .audioShortcutHelp(AudioShortcuts.openLibrary, label: "Open the full preset library")
        }
        .padding(12)
        .frame(width: 280)
    }

    private func sourceLabel(for entry: CatalogEntry) -> String {
        if let rig = entry.rig { return "\(entry.measurer) · \(rig)" }
        return entry.measurer
    }

    /// Single-line "no matches" feedback shown when the user manually invokes
    /// "Suggest preset for this device…" but the matcher finds nothing.
    /// Without this the action would be silently no-op.
    private func noMatchesBanner(deviceName: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text("No close matches for \(deviceName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    /// Press-and-hold bypass button. Wraps a real `NSButton` via
    /// `NSViewRepresentable` so press/release edges come from overriding
    /// `mouseDown(with:)` on the NSButton subclass — NSButton's internal
    /// tracking loop blocks until the user releases the mouse, so
    /// `super.mouseDown` returning is the mouse-up signal. SwiftUI gestures
    /// don't give reliable down/up edges at this granularity.
    private var bypassButton: some View {
        let canBypass = engine.isRunning && !engine.isInComparisonMode
        return BypassNativeButton(
            systemSymbolName: "waveform.slash",
            accessibilityLabel: engine.isBypassed ? "Bypassing" : "Bypass",
            isActive: engine.isBypassed,
            isEnabled: canBypass,
            onPressChange: { pressed in
                if pressed {
                    if canBypass { engine.setBypassed(true) }
                } else {
                    // Always release on press-up so the button can't get
                    // wedged on if state changed (e.g. comparison started)
                    // mid-press.
                    engine.setBypassed(false)
                }
            }
        )
        .fixedSize()
        .audioShortcutHelp(AudioShortcuts.bypassHold, label: "Hold to bypass (swap to Flat). Global shortcut")
    }

    /// Compact action row sitting directly under the Preset picker so the
    /// three preset-adjacent actions (edit, A/B compare, bypass) cluster with
    /// the preset they act on rather than living far down the popover.
    private var presetActionsRow: some View {
        HStack(spacing: 4) {
            // Indent past the "Preset" label so the buttons sit under the
            // picker, aligned to the picker's left edge.
            Spacer().frame(width: labelColumnWidth + 8)
            Button {
                dismissMenuBarWindow()
                openWindow(id: "editor")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .audioShortcut(AudioShortcuts.openEditor)

            Button {
                dismissMenuBarWindow()
                openWindow(id: "ab")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Text("A/B")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .audioShortcut(AudioShortcuts.openAB)

            bypassButton

            Spacer()
        }
    }

    @ViewBuilder
    private func quickToggleButton(
        title: String,
        systemImage: String,
        isActive: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        if isActive {
            Button(action: action) {
                HStack(spacing: 3) {
                    Image(systemName: systemImage)
                    Text(title)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help(helpText)
        } else {
            Button(action: action) {
                HStack(spacing: 3) {
                    Image(systemName: systemImage)
                    Text(title)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(helpText)
        }
    }

    @ViewBuilder
    private var deviceQuickTogglesRow: some View {
        if let current = deviceManager.selectedOutput {
            let isMono = outputPreferences.isMonoDownmix(for: current.uid)
            let isSwap = outputPreferences.isChannelSwap(for: current.uid)
            let isXfeed = outputPreferences.isCrossfeedEnabled(for: current.uid)

            HStack(spacing: 6) {
                quickToggleButton(
                    title: "Mono",
                    systemImage: "point.filled.topleft.point.curved.to.point.filled.bottomright.up",
                    isActive: isMono,
                    helpText: "Dual-mono downmix for \(current.name)"
                ) {
                    outputPreferences.setIsMonoDownmix(!isMono, for: current.uid)
                    engine.updateChannelRouting()
                }

                quickToggleButton(
                    title: "Swap L/R",
                    systemImage: "arrow.left.arrow.right",
                    isActive: isSwap,
                    helpText: "Invert stereo channels for \(current.name)"
                ) {
                    outputPreferences.setIsChannelSwap(!isSwap, for: current.uid)
                    engine.updateChannelRouting()
                }

                quickToggleButton(
                    title: "Crossfeed",
                    systemImage: "headphones",
                    isActive: isXfeed,
                    helpText: "Toggle \(outputPreferences.crossfeedType(for: current.uid).title) crossfeed for \(current.name)"
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        outputPreferences.setIsCrossfeedEnabled(!isXfeed, for: current.uid)
                        engine.updateChannelRouting()
                    }
                }

                Spacer()
            }
        }
    }

    @ViewBuilder
    private var crossfeedSection: some View {
        if let current = deviceManager.selectedOutput,
           outputPreferences.isCrossfeedEnabled(for: current.uid) {
            let currentType = outputPreferences.crossfeedType(for: current.uid)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    HStack(spacing: 4) {
                        Image(systemName: "headphones")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                        Text("Crossfeed")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }

                    Spacer()

                    // Algorithm Selector Dropdown
                    Menu {
                        ForEach(OutputSelectionPreferences.CrossfeedType.allCases) { type in
                            Button {
                                outputPreferences.setCrossfeedType(type, for: current.uid)
                                engine.updateChannelRouting()
                            } label: {
                                HStack {
                                    Text(type.title)
                                    if type == currentType {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(currentType.shortTitle)
                                .font(.caption2.weight(.medium))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(currentType.detail)

                    // Entry field with percentage
                    HStack(spacing: 2) {
                        TextField(
                            "",
                            value: Binding(
                                get: { Int(round(outputPreferences.crossfeedStrength(for: current.uid) * 100)) },
                                set: { newVal in
                                    let clamped = max(0, min(100, newVal))
                                    outputPreferences.setCrossfeedStrength(Float(clamped) / 100.0, for: current.uid)
                                    engine.updateChannelRouting()
                                }
                            ),
                            format: .number
                        )
                        .textFieldStyle(.plain)
                        .font(.caption.monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 32)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color(NSColor.controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 4))

                        Text("%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Text("Subtle")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)

                    SleekSlider(
                        value: Binding(
                            get: { Double(outputPreferences.crossfeedStrength(for: current.uid)) },
                            set: {
                                outputPreferences.setCrossfeedStrength(Float($0), for: current.uid)
                                engine.updateChannelRouting()
                            }
                        ),
                        in: 0.0...1.0
                    )

                    Text("Strong")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private var appVolumesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: $isAppVolumesExpanded) {
                VStack(spacing: 6) {
                    ForEach(runningAudioApps) { app in
                        let isBypassed = engine.effectiveExcludedBundleIDs.contains(app.bundleID)
                        let volume = appVolumeStore.volume(for: app.bundleID)
                        let isMuted = appVolumeStore.isMuted(for: app.bundleID)
                        let isHovered = (hoveredAppBundleID == app.bundleID)

                        HStack(spacing: 8) {
                            // App Icon with instant hover tooltip
                            AppIconView(bundleID: app.bundleID, size: 22)
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    withAnimation(.easeInOut(duration: 0.12)) {
                                        if hovering {
                                            hoveredAppBundleID = app.bundleID
                                        } else if hoveredAppBundleID == app.bundleID {
                                            hoveredAppBundleID = nil
                                        }
                                    }
                                }
                                .overlay(alignment: .topLeading) {
                                    if isHovered {
                                        Text(app.displayName)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3.5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .fill(Color(nsColor: .windowBackgroundColor))
                                                    .shadow(color: Color.black.opacity(0.28), radius: 3, x: 0, y: 1.5)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .stroke(Color.primary.opacity(0.15), lineWidth: 0.75)
                                            )
                                            .fixedSize()
                                            .offset(y: -24)
                                            .allowsHitTesting(false)
                                            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .bottomLeading)))
                                    }
                                }

                            Button {
                                appVolumeStore.toggleMute(for: app.bundleID)
                            } label: {
                                Image(systemName: isMuted ? "speaker.slash.fill" : (volume == 0 ? "speaker.fill" : "speaker.wave.2.fill"))
                                    .foregroundStyle(isMuted ? .red : (isBypassed ? .secondary : (volume > 1.0 ? .orange : .primary)))
                                    .frame(width: 18)
                            }
                            .buttonStyle(.plain)
                            .disabled(isBypassed)
                            .help(isMuted ? "Unmute \(app.displayName)" : "Mute \(app.displayName)")

                            HStack(spacing: 6) {
                                EarTrumpetSlider(
                                    volume: Binding(
                                        get: { volume },
                                        set: { appVolumeStore.setVolume($0, for: app.bundleID) }
                                    ),
                                    peakLevel: peakLevels[app.bundleID] ?? 0.0,
                                    isMuted: isMuted,
                                    isBypassed: isBypassed
                                )
                                .help("\(app.displayName): \(Int(round(volume * 100)))%")

                                EditablePercentageLabel(
                                    volume: Binding(
                                        get: { volume },
                                        set: { appVolumeStore.setVolume($0, for: app.bundleID) }
                                    ),
                                    isMuted: isMuted,
                                    isBypassed: isBypassed
                                )
                            }
                        }
                        .zIndex(isHovered ? 999 : 0)
                    }
                }
                .padding(.top, 4)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption)
                    Text("App Volumes")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(runningAudioApps.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }
            }
        }
    }

    /// Label column width shared by Preset/Output/Status rows so the right-hand
    /// controls line up cleanly. Picked to fit "Preset" / "Output" / "Status" at
    /// the body font without truncation.
    private let labelColumnWidth: CGFloat = 56

    /// Track tint for a slider whose control is switched off. A muted grey —
    /// `.secondary` reads almost white against the dark popover, so we use a
    /// fixed mid grey that recedes and clearly differs from the accent fill
    /// shown when the control is on.
    private let offTrackTint = Color(white: 0.4)

    /// Width of the dropdown chrome. `Picker` (NSPopUpButton) ignores `.frame`,
    /// so we use `Menu` instead and constrain its label — Menu *does* honor it.
    private let pickerWidth: CGFloat = 232

    private var presetPicker: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("Preset")
                    .frame(width: labelColumnWidth, alignment: .leading)
                FixedWidthPopUp(
                    width: pickerWidth,
                    selection: Binding(
                        get: { selectedPresetID?.uuidString ?? "" },
                        set: { uuidString in
                            // Route through userPickedPreset so an explicit
                            // dropdown selection is recorded as a real
                            // interaction — that's what marks the suggestion
                            // banner as handled for this device.
                            if let id = UUID(uuidString: uuidString) {
                                userPickedPreset(id)
                            }
                        }
                    ),
                    items: anmolAudio.sortedPresetItems(
                        presets: visiblePresets,
                        catalog: presetCatalog,
                        store: presetStore
                    ),
                    actions: presetPickerActions(),
                    onAction: { actionID in
                        switch actionID {
                        case "new":
                            createNewPresetAndOpenEditor()
                        case "library":
                            dismissMenuBarWindow()
                            openWindow(id: "library")
                            NSApp.activate(ignoringOtherApps: true)
                        case "suggest":
                            triggerManualSuggestion()
                        default:
                            break
                        }
                    }
                )
                .help("Pick a preset \u{2022} \u{2318}N new \u{2022} \u{2318}D suggest \u{2022} \u{2318}L library")
            }

            let isLidClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
            if let dev = deviceManager.selectedOutput,
               (dev.transportType == .builtIn || dev.uid == "BuiltInSpeakerDevice"),
               isLidClosed && outputPreferences.isClosedLidEQEnabled(for: dev.uid) && outputPreferences.closedLidEQMode(for: dev.uid) == .clarityBoost {
                HStack(spacing: 4) {
                    Spacer().frame(width: labelColumnWidth + 8)
                    Text("+ Clarity Boost active (Lid closed)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    /// Dropdown action list. "Suggest preset for this device…" is only
    /// offered when a device is selected — the matcher needs a device name
    /// to run against.
    private func presetPickerActions() -> [FixedWidthPopUp.Action] {
        var result: [FixedWidthPopUp.Action] = [
            .init(id: "new", title: "New preset…")
        ]
        if deviceManager.selectedOutput != nil {
            result.append(.init(id: "suggest", title: "Suggest preset for this device…"))
        }
        result.append(.init(id: "library", title: "Add more presets…"))
        return result
    }

    /// Create a fully custom preset, select it, and open the editor on it.
    /// Mirrors the editor's New preset… so both entry points produce the same
    /// shape (10 log-spaced bands at 0 dB, no parent).
    private func createNewPresetAndOpenEditor() {
        let preset = EQPreset.blank(name: presetStore.uniqueName(based: "New Preset"))
        presetStore.add(preset)
        selectedPresetID = preset.id
        engine.apply(preset: preset)
        dismissMenuBarWindow()
        openWindow(id: "editor")
        NSApp.activate(ignoringOtherApps: true)
    }

    private var inputPicker: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("Input")
                    .frame(width: labelColumnWidth, alignment: .leading)
                FixedWidthPopUp(
                    width: pickerWidth - 34,
                    selection: Binding(
                        get: { deviceManager.selectedInput?.uid ?? "" },
                        set: { uid in
                            guard let device = deviceManager.inputDevices.first(where: { $0.uid == uid }) else { return }
                            if deviceManager.isLidClosed && (device.transportType == .builtIn || device.uid == "BuiltInMicrophoneDevice") {
                                return
                            }
                            deviceManager.selectedInput = device
                        }
                    ),
                    items: deviceManager.inputDevices.map { device in
                        let isUnavailable = deviceManager.isLidClosed && (device.transportType == .builtIn || device.uid == "BuiltInMicrophoneDevice")
                        let title = isUnavailable ? "\(device.name) (Lid closed)" : device.name
                        return .init(id: device.uid, title: title, isEnabled: !isUnavailable)
                    }
                )
                .disabled(deviceManager.inputDevices.isEmpty)
                .help("Pick the system audio input device")

                // Supreme Mic Mute button
                Button {
                    let next = !inputPreferences.isSupremeMicMuted
                    inputPreferences.isSupremeMicMuted = next
                    if let dev = deviceManager.selectedInput {
                        CoreAudioInputVolume.setMuted(next, for: dev.id)
                    }
                } label: {
                    Image(systemName: inputPreferences.isSupremeMicMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(inputPreferences.isSupremeMicMuted ? Color.red : Color.primary)
                        .frame(width: 24, height: 24)
                        .background(inputPreferences.isSupremeMicMuted ? Color.red.opacity(0.18) : Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(inputPreferences.isSupremeMicMuted ? Color.red.opacity(0.4) : Color.secondary.opacity(0.18), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help(inputPreferences.isSupremeMicMuted ? "Supreme Mic Mute is ON (persists across device switches). Click to unmute." : "Supreme Mic Mute. Mutes active microphone and persists across device switches.")
            }

            // Input Volume Slider Row
            if let dev = deviceManager.selectedInput {
                let liveVol = CoreAudioInputVolume.scalar(for: dev.id) ?? inputPreferences.lastVolume(for: dev.uid) ?? 1.0
                HStack(spacing: 8) {
                    Image(systemName: inputPreferences.isSupremeMicMuted ? "mic.slash" : "mic")
                        .font(.caption2)
                        .foregroundStyle(inputPreferences.isSupremeMicMuted ? .red : .secondary)
                        .frame(width: labelColumnWidth, alignment: .leading)

                    SleekSlider(
                        value: Binding(
                            get: { Double(liveVol) },
                            set: { newVal in
                                let clamped = Float(newVal)
                                CoreAudioInputVolume.setScalar(clamped, for: dev.id)
                                inputPreferences.setLastVolume(clamped, for: dev.uid)
                            }
                        ),
                        in: 0.0...1.0,
                        isMuted: inputPreferences.isSupremeMicMuted
                    )
                    .disabled(inputPreferences.isSupremeMicMuted)

                    Text("\(Int(round(liveVol * 100)))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                }
            }
        }
    }

    private var outputPicker: some View {
        HStack(spacing: 8) {
            Text("Output")
                .frame(width: labelColumnWidth, alignment: .leading)
            FixedWidthPopUp(
                width: pickerWidth,
                selection: Binding(
                    get: { deviceManager.selectedOutput?.uid ?? "" },
                    set: { uid in
                        deviceManager.selectedOutput = deviceManager.outputDevices.first { $0.uid == uid }
                    }
                ),
                items: deviceManager.outputDevices.map { device in
                    let isClamshell = (deviceManager.isLidClosed || ClamshellMonitor.isLidClosed) && (device.transportType == .builtIn || device.uid == "BuiltInSpeakerDevice")
                    let title = isClamshell ? "\(device.name) (Lid closed)" : device.name
                    return .init(id: device.uid, title: title)
                }
            )
            .disabled(deviceManager.outputDevices.isEmpty)
            .help("Pick the audio device anmolAudio plays to")
        }
    }

    private var statusRow: some View {
        HStack(alignment: .center, spacing: 6) {
            Text("Status")
                .foregroundStyle(.secondary)
                .frame(width: labelColumnWidth, alignment: .leading)
            Text(engine.isRunning ? "Running" : engine.statusMessage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
            Button {
                if engine.isRunning { engine.stopUserInitiated() } else { startEngine() }
            } label: {
                Image(systemName: engine.isRunning ? "power.circle.fill" : "power.circle")
                    .foregroundStyle(engine.isRunning ? Color.green : Color.secondary)
                    .imageScale(.large)
            }
            .buttonStyle(.plain)
            .audioShortcutHelp(AudioShortcuts.toggleEngine,
                               label: engine.isRunning ? "Turn engine off" : "Turn engine on")
            .keyboardShortcut(AudioShortcuts.toggleEngine.key, modifiers: AudioShortcuts.toggleEngine.modifiers)
        }
        .font(.callout)
    }

    // MARK: - Actions

    private func wireUp() {
        if selectedPresetID == nil {
            let isClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
            let dev = deviceManager.selectedOutput
            let isClarityActive = dev != nil && (dev!.transportType == .builtIn || dev!.uid == "BuiltInSpeakerDevice") && isClosed && outputPreferences.isClosedLidEQEnabled(for: dev!.uid) && outputPreferences.closedLidEQMode(for: dev!.uid) == .clarityBoost

            let targetPreset: EQPreset? = {
                if isClarityActive, let dev {
                    if let lastID = devicePresetMemory.lastPresetID(for: dev.uid),
                       let p = visiblePresets.first(where: { $0.id == lastID }) {
                        return p
                    }
                }
                return anmolAudio.resolvedPreset(
                    for: dev,
                    isLidClosed: isClosed,
                    outputPreferences: outputPreferences,
                    presetCatalog: presetCatalog,
                    presetStore: presetStore,
                    devicePresetMemory: devicePresetMemory
                )
            }()
            if let targetPreset {
                selectedPresetID = targetPreset.id
            } else if let currentID = engine.currentPreset?.id,
                      visiblePresets.contains(where: { $0.id == currentID }) {
                selectedPresetID = currentID
            } else {
                selectedPresetID = visiblePresets.first?.id
            }
        }
    }

    /// Switch to the preset the user previously selected with `device`, if any
    /// and it's currently visible. No-op when we'd just be re-asserting the
    /// current selection.
    private func autoRecallPreset(for device: AudioDevice?) {
        guard let device else { return }
        let isClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
        let isClarityActive = (device.transportType == .builtIn || device.uid == "BuiltInSpeakerDevice") && isClosed && outputPreferences.isClosedLidEQEnabled(for: device.uid) && outputPreferences.closedLidEQMode(for: device.uid) == .clarityBoost

        let targetID: UUID? = {
            if isClarityActive {
                return devicePresetMemory.lastPresetID(for: device.uid)
            }
            let targetPreset = anmolAudio.resolvedPreset(
                for: device,
                isLidClosed: isClosed,
                outputPreferences: outputPreferences,
                presetCatalog: presetCatalog,
                presetStore: presetStore,
                devicePresetMemory: devicePresetMemory
            )
            return targetPreset?.id
        }()
        guard let finalID = targetID,
              selectedPresetID != finalID
        else { return }
        selectedPresetID = finalID
    }

    /// Recompute the suggestion banner for the current output. Suppressed when
    /// the user has explicitly dismissed it for this device (Not now / Apply /
    /// picked a preset from the dropdown), or when a confident match is
    /// already enabled in their library. NOTE: we deliberately do NOT gate on
    /// `lastPresetID != nil` — the implicit memory claim on output toggle
    /// would otherwise dismiss the banner after a single A→B→A round-trip.
    /// "Has memory" is for recall; "has dismissed" is for the banner.
    private func reevaluateSuggestion() {
        guard let device = deviceManager.selectedOutput else {
            suggestion = nil
            suggestionAlternatives = []
            return
        }
        if devicePresetMemory.isSuggestionDismissed(for: device.uid) {
            suggestion = nil
            suggestionAlternatives = []
            return
        }
        let deviceName = device.name
        let entries = presetCatalog.entries
        let enabled = presetCatalog.enabledIDs

        Task.detached(priority: .userInitiated) {
            let matches = PresetSuggester.suggestions(
                forDevice: deviceName,
                in: entries
            )
            await MainActor.run {
                // If ANY confident match is already enabled, treat this as a device the
                // user has already curated and stay quiet — don't second-guess them.
                if matches.contains(where: { enabled.contains($0.entry.id) }) {
                    self.suggestion = nil
                    self.suggestionAlternatives = []
                    return
                }
                self.suggestion = matches.first
                self.suggestionAlternatives = Array(matches.dropFirst())
            }
        }
    }

    /// Called from the preset dropdown's Binding.set when the USER explicitly
    /// picks a preset. Distinct from the .onChange observer because that
    /// observer also fires for auto-recall and engine-driven syncs, and we
    /// only want to mark the suggestion banner as "handled" on real user
    /// intent. The .onChange path still writes per-device memory.
    private func userPickedPreset(_ id: UUID) {
        selectedPresetID = id
        applySelectedPreset(id: id)
        if let device = deviceManager.selectedOutput {
            devicePresetMemory.dismissSuggestion(for: device.uid)
            devicePresetMemory.setLastPresetID(id, for: device.uid)
        }
    }

    /// Magic button: clears the dismissed flag for the current device and
    /// surfaces remaining unenabled matches. Differs from the auto path
    /// (`reevaluateSuggestion`), which stays silent once ANY match is
    /// enabled — the manual path is the user explicitly asking "what else
    /// fits?", so already-adopted matches are filtered out rather than
    /// suppressing the banner entirely. If nothing's left we surface a
    /// brief "No close matches" notice so the click isn't silent —
    /// auto-clears after a few seconds.
    private func triggerManualSuggestion() {
        guard let device = deviceManager.selectedOutput else { return }
        devicePresetMemory.clearDismissedSuggestion(for: device.uid)
        noMatchesNotice = nil
        let deviceName = device.name
        let entries = presetCatalog.entries
        let enabled = presetCatalog.enabledIDs

        Task.detached(priority: .userInitiated) {
            let matches = PresetSuggester.suggestions(
                forDevice: deviceName,
                in: entries
            )
            await MainActor.run {
                let remaining = matches.filter { !enabled.contains($0.entry.id) }
                if let first = remaining.first {
                    self.suggestion = first
                    self.suggestionAlternatives = Array(remaining.dropFirst())
                    return
                }
                self.suggestion = nil
                self.suggestionAlternatives = []
                self.noMatchesNotice = deviceName
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if self.noMatchesNotice == deviceName {
                        self.noMatchesNotice = nil
                    }
                }
            }
        }
    }

    /// Enable the catalog entry, wait for the network fetch to land, then
    /// select it. Pinning the device UID up-front guards against the user
    /// switching outputs while the fetch is in flight — in that case we leave
    /// the preset enabled in the library but don't activate it.
    ///
    /// Memory is written EAGERLY (before enable) so the reevaluation triggered
    /// by enable()'s @Published change sees a populated slot and doesn't
    /// resurface the banner. The catalog persists enabledIDs and retries on
    /// next launch, so a stale memory pointer (fetch failed, never hydrated)
    /// is fine — autoRecallPreset's `visiblePresets.contains` guard prevents
    /// us from acting on it.
    private func applySuggestion(_ match: PresetSuggester.Match) {
        let entryID = match.entry.id
        let pinnedDeviceUID = deviceManager.selectedOutput?.uid
        if let uid = pinnedDeviceUID {
            devicePresetMemory.setLastPresetID(entryID, for: uid)
            // Apply counts as "handled" alongside Not now and explicit picks
            // so the banner doesn't bounce back on next open.
            devicePresetMemory.dismissSuggestion(for: uid)
        }
        suggestion = nil
        suggestionAlternatives = []
        Task { @MainActor in
            presetCatalog.enable(entryID)
            if let task = presetCatalog.ensureHydrated(id: entryID) {
                _ = try? await task.value
            }
            guard presetCatalog.hydratedPresets[entryID] != nil else { return }
            guard deviceManager.selectedOutput?.uid == pinnedDeviceUID else { return }
            selectedPresetID = entryID
        }
    }

    private func dismissSuggestion() {
        guard let device = deviceManager.selectedOutput else {
            suggestion = nil
            return
        }
        devicePresetMemory.dismissSuggestion(for: device.uid)
        suggestion = nil
        suggestionAlternatives = []
    }

    private func applySelectedPreset(id: UUID? = nil) {
        guard let targetID = id ?? selectedPresetID,
              let preset = visiblePresets.first(where: { $0.id == targetID }) else { return }
        let isClosed = deviceManager.isLidClosed || ClamshellMonitor.isLidClosed
        let effectivePreset: EQPreset = {
            if let dev = deviceManager.selectedOutput,
               (dev.transportType == .builtIn || dev.uid == "BuiltInSpeakerDevice"),
               isClosed && outputPreferences.isClosedLidEQEnabled(for: dev.uid) && outputPreferences.closedLidEQMode(for: dev.uid) == .clarityBoost {
                return preset.applyingClarityBoostAddon(
                    treble: outputPreferences.clarityTrebleGain(for: dev.uid),
                    boxiness: outputPreferences.clarityBoxinessGain(for: dev.uid),
                    presence: outputPreferences.clarityPresenceGain(for: dev.uid),
                    preamp: outputPreferences.clarityPreampDelta(for: dev.uid)
                )
            }
            return preset
        }()
        if engine.currentPreset?.id == effectivePreset.id { return }
        engine.apply(preset: effectivePreset)
    }

    private func startEngine() {
        guard let output = deviceManager.selectedOutput else {
            engine.reportStartFailure("Pick an output device first")
            return
        }
        // Permission decision tree, driven by the live TCC state — not a
        // "have we ever shown the explainer" flag, because that misses the
        // case where TCC was reset externally (tccutil, system update) and
        // a fresh OS prompt is about to fire. We want our pre-prompt copy
        // in front of the user every time the OS dialog is coming, even if
        // they've seen it before.
        switch AudioCapturePermission.preflight() {
        case .authorized:
            applySelectedPreset()
            engine.startUserInitiated(output: output)
        case .unknown:
            // OS is about to prompt — show the welcome copy first so the
            // user understands what "audio input" means in our context.
            presentOnboarding()
        case .denied:
            // preflight says denied, but it can be stale. Ask the real
            // source of truth before deciding which dialog (or none) to
            // show — ensureAuthorized() returns true silently if the OS
            // would actually permit the capture.
            if AudioCapturePermission.ensureAuthorized() {
                applySelectedPreset()
                engine.start(output: output)
            } else {
                presentOnboarding()
            }
        }
    }

    private func presentOnboarding() {
        dismissMenuBarWindow()
        openWindow(id: "onboarding")
        NSApp.activate(ignoringOtherApps: true)
    }

    /// MenuBarExtra(.window) has no programmatic dismiss API. The popover is the
    /// key window at the moment the user clicks an item inside it, so capture it
    /// synchronously and hide it on the next runloop tick.
    ///
    /// IMPORTANT: call this BEFORE `openWindow(id:)`. SwiftUI sometimes makes the
    /// newly opened window key synchronously (especially on subsequent opens, after
    /// the window has been materialized once), which would cause this function to
    /// capture and order out the new window instead of the popover — manifesting
    /// as a "flash open then close" on the second open of any window.
    private func dismissMenuBarWindow() {
        let menuBarWindow = NSApp.keyWindow
        DispatchQueue.main.async {
            menuBarWindow?.orderOut(nil)
        }
    }

    private func handleAppear() {
        permissionState = AudioCapturePermission.preflight()
        wireUp()
        applySelectedPreset()
        reevaluateSuggestion()
        Task.detached(priority: .userInitiated) {
            let apps = AudioProcessInfo.runningAudioApps()
            await MainActor.run {
                self.runningAudioApps = apps
                if self.isAppVolumesExpanded {
                    self.startMetering()
                }
            }
        }
        processListListener = AudioProcessListChangeListener {
            Task.detached(priority: .userInitiated) {
                let apps = AudioProcessInfo.runningAudioApps()
                await MainActor.run {
                    self.runningAudioApps = apps
                }
            }
        }
    }

    private func handleDisappear() {
        stopMetering()
        hoveredAppBundleID = nil
        processListListener = nil
    }

    private func startMetering() {
        guard meterTimer == nil else { return }
        engine.setAppMeteringActive(true)
        let timer = Timer(timeInterval: 1.0 / 25.0, repeats: true) { [weak engine] _ in
            MainActor.assumeIsolated {
                guard let engine else { return }
                var newPeaks: [String: Float] = [:]
                var hasActiveSignal = false
                for app in self.runningAudioApps {
                    let p = engine.appPeakLevel(for: app.bundleID)
                    if p > 0.005 { hasActiveSignal = true }
                    newPeaks[app.bundleID] = p
                }
                // Skip re-rendering SwiftUI body when all apps are silent and peaks are already clear
                if hasActiveSignal || !self.peakLevels.isEmpty {
                    self.peakLevels = hasActiveSignal ? newPeaks : [:]
                }
            }
        }
        timer.tolerance = 0.010
        RunLoop.main.add(timer, forMode: .common)
        self.meterTimer = timer
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
        engine.setAppMeteringActive(false)
        peakLevels.removeAll()
    }

}

/// SwiftUI bridge around an `NSButton` subclass that emits press-down and
/// press-up callbacks. Using a real NSButton (rather than a SwiftUI
/// `Button` + custom `ButtonStyle`) guarantees the bezel matches the
/// surrounding default `Button`s exactly. Press tracking comes from
/// overriding `mouseDown(with:)` — NSButton's internal tracking loop
/// blocks until the mouse is released, so emitting `pressed=true` before
/// the super call and `pressed=false` after gives reliable down/up edges
/// without fighting SwiftUI's gesture priority.
private struct BypassNativeButton: NSViewRepresentable {
    let systemSymbolName: String
    let accessibilityLabel: String
    let isActive: Bool
    let isEnabled: Bool
    let onPressChange: (Bool) -> Void

    func makeNSView(context: Context) -> HoldNSButton {
        let button = HoldNSButton()
        button.bezelStyle = .rounded
        button.setButtonType(.momentaryPushIn)
        button.controlSize = .small
        button.imagePosition = .imageOnly
        button.title = ""
        button.image = NSImage(systemSymbolName: systemSymbolName, accessibilityDescription: accessibilityLabel)
        // Empty target/action: mouseDown/Up overrides do the work.
        button.target = nil
        button.action = nil
        return button
    }

    func updateNSView(_ button: HoldNSButton, context: Context) {
        // System-symbol NSImages have no .name(), so we can't cheaply diff —
        // just reassign. The symbol rarely changes anyway.
        button.image = NSImage(systemSymbolName: systemSymbolName, accessibilityDescription: accessibilityLabel)
        if button.isEnabled != isEnabled { button.isEnabled = isEnabled }
        button.onPressChange = onPressChange
        // `bezelColor` tints a `.rounded` NSButton bezel; combined with a
        // white content tint this gives a clearly "engaged" look while
        // staying within native NSButton chrome.
        button.bezelColor = isActive ? NSColor.systemBlue : nil
        button.contentTintColor = isActive ? NSColor.white : nil
    }
}

private final class HoldNSButton: NSButton {
    var onPressChange: ((Bool) -> Void)?
    /// Bezel/content colors to flash while the mouse is held. Applied
    /// synchronously around `super.mouseDown` because that call blocks the
    /// main runloop inside NSButton's tracking loop — so any SwiftUI-driven
    /// re-render (via `isActive` flowing through `updateNSView`) wouldn't
    /// land until release, leaving the press visually unconfirmed.
    var pressedBezelColor: NSColor? = .systemBlue
    var pressedContentTintColor: NSColor? = .white

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let savedBezel = bezelColor
        let savedTint = contentTintColor
        bezelColor = pressedBezelColor
        contentTintColor = pressedContentTintColor
        // Force AppKit to paint the new colors before we hand off to the
        // blocking tracking loop — otherwise the press feedback only
        // appears the instant the user releases.
        displayIfNeeded()
        onPressChange?(true)
        super.mouseDown(with: event)
        // super.mouseDown blocks inside NSButton's internal tracking loop
        // until the user releases; by the time control returns here, the
        // mouse is up.
        bezelColor = savedBezel
        contentTintColor = savedTint
        onPressChange?(false)
    }
}

