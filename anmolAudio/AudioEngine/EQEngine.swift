import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import Combine
import OSLog

private let log = Logger(subsystem: "app.anmol.anmolAudio", category: "EQEngine")

@MainActor
final class EQEngine: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    /// True while audio is actually flowing — the tap is delivering buffers and
    /// the output peak is above the silence floor. Distinct from `isRunning`,
    /// which only means the chain is built and driving the DAC (it stays true
    /// through a paused track, when the engine is pushing silence). Observers
    /// that care about real playback rather than engine uptime — e.g.
    /// `BurnInTracker` — gate on this. Re-derived on the engine's periodic
    /// diagnostic tick; see `pollPlayback`.
    @Published private(set) var isPlayingAudio: Bool = false
    @Published private(set) var statusMessage: String = "Idle"
    @Published private(set) var currentPreset: EQPreset?

    /// True ONLY when the user explicitly turned off the engine (via power button or hotkey).
    /// False on cold launch, sleep, or transient errors.
    @Published var isUserStopped: Bool = false
    private var wasRunningBeforeSleep: Bool = false
    /// Retains the last valid preset configuration so restarts never lose the user's preamp or EQ.
    private var lastConfiguredPreset: EQPreset?
    /// Retains the last targeted output device so wake/retry/autostart can restore it even if activeOutput is temporarily nil.
    private var lastTargetOutput: AudioDevice?
    /// True while the EQ is running the A/B comparison slot mode (two presets
    /// pre-loaded, toggling between them). Editor sliders watch this to gate
    /// per-band edits — those calls no-op against the processor while slot
    /// mode is active, but the UI shouldn't pretend the slider is live.
    @Published private(set) var isInComparisonMode: Bool = false
    /// True while bypass is active: the EQ is in slot mode with the user's
    /// current preset in slot A and the bundled `Flat` preset in slot B, and
    /// slot B is selected — so audio still flows through anmolAudio but the
    /// cascades produce a flat response (modulo loudness-match attenuation).
    /// Exits by routing through `apply(preset:)` so the cascades return to a
    /// coherent single-preset state.
    @Published private(set) var isBypassed: Bool = false

    // Signal flow:
    //   ProcessTap (system audio, excl. own process, at tapSR)
    //     → EQProcessor (DSP at tapSR)
    //     → analyzer + clip meter
    //     → StereoResampler (tapSR → halSR)
    //     → ring buffer (halSR)
    //     → HALOutput AU (client format pinned at halSR) → DAC
    //
    // halSR is locked to the output device's nominal rate at engine start and
    // never changes for the lifetime of the run. When the tap rate changes
    // (a hi-res streaming app switching tracks), only the resampler and DSP
    // coefficients reconfigure — the tap, the ring buffer, and the HAL AU
    // keep running. That's what makes track switches seamless.
    //
    // Process Taps (macOS 14.2+) capture system output at the HAL layer without going
    // through an input device, so the orange microphone privacy indicator stays off.
    private let tapInput = ProcessTapInput()
    private let eqProcessor = EQProcessor()
    let spectrumAnalyzer = SpectrumAnalyzer()
    let clipMeter = ClipMeter()
    private let ringBuffer = StereoFloatRingBuffer(capacityFrames: 96_000) // ~2 s @ 48k stereo
    private lazy var halOutput = HALOutput(ringBuffer: ringBuffer)
    /// Lazily created the first time `fullStart` runs (we need to know halSR
    /// to size the converter's output format). Rebuilt only when halSR
    /// changes, which is rare — output device's nominal rate doesn't move
    /// once we've pinned it.
    private var resampler: StereoResampler?

    /// Owned here so it's retained for the engine's (i.e. the app's) lifetime
    /// without relying on SwiftUI @State binding semantics. Created lazily
    /// via `wireUpBypassHotkey()` after the App's StateObject machinery has
    /// finished setting up.
    private var bypassHotkey: BypassHotkey?

    /// Tap's current native rate. Updates on every soft reconfig.
    @Published private(set) var activeSampleRate: Double?
    /// HAL Output's pinned client-format rate for the current run. Set once
    /// in `fullStart` (from the output device's nominal rate at that moment)
    /// and held until the engine stops or the user picks a different output
    /// device with a different preferred rate. `activeSampleRate` ≠ this is
    /// the steady state during hi-res streaming.
    private(set) var halSampleRate: Double?
    /// Output device the engine is currently driving, or nil when idle.
    /// Published so observers (e.g. `BurnInTracker`) can react to rebinds
    /// without polling.
    @Published private(set) var activeOutput: AudioDevice?

    /// User's per-app exclusion list. Read at tap-creation time in `fullStart`
    /// and after every change via `reEnumerateTapTargets`. Weak because the
    /// store is owned by the App (same lifetime as the engine, so this is just
    /// to avoid a retain cycle, not to handle real teardown).
    weak var excludedAppsStore: ExcludedAppsStore?
    weak var outputPreferences: OutputSelectionPreferences?
    weak var appVolumeStore: AppVolumeStore?
    weak var voipMonitor: VoIPMonitor?

    private var lastEffectiveExcludedBundleIDs: Set<String> = []

    var effectiveExcludedBundleIDs: Set<String> {
        var set = excludedAppsStore?.excludedBundleIDs ?? []
        guard let outputPreferences else { return set }

        let activeUID = activeOutput?.uid ?? ""
        let deviceBypassesCallAudio = outputPreferences.bypassCallAudioToDAC(for: activeUID)
        
        let activeMics = voipMonitor?.activeMicBundleIDs ?? []
        let registeredVoip = VoIPAppsStore.shared.voipBundleIDs
        let ownBundleID = Bundle.main.bundleIdentifier ?? "app.anmol.anmolAudio"
        let allCallApps = registeredVoip.union(activeMics).filter { $0 != ownBundleID && $0 != "app.anmol.anmolAudio" }

        // Dedicated macOS call audio daemons (no GUI, active during telephony)
        let dedicatedCallDaemons: Set<String> = [
            "com.apple.avconferenced",
            "com.apple.telephonyutilities.callservicesd",
            "com.apple.TelephonyUtilities"
        ]
        if deviceBypassesCallAudio {
            set.formUnion(dedicatedCallDaemons)
        }

        for bid in allCallApps {
            if dedicatedCallDaemons.contains(bid) { continue }
            let policy = VoIPAppsStore.shared.callPolicy(for: bid)
            let isActivelyUsingMic = activeMics.contains(bid)
            
            switch policy {
            case .alwaysBypass:
                // Dedicated call apps (Zoom, FaceTime) that should always bypass to DAC
                set.insert(bid)
            case .alwaysEQ:
                // Forced to stay in EQ tap
                break
            case .inherit:
                // Dynamic call detection: ONLY bypass when the app is actively on a call (using mic)
                // AND the active device policy is set to bypass to DAC!
                if isActivelyUsingMic && deviceBypassesCallAudio {
                    set.insert(bid)
                }
            case .none:
                // Dynamic fallback for any app not marked as a call app that opens a microphone:
                if isActivelyUsingMic && deviceBypassesCallAudio {
                    set.insert(bid)
                }
            }
        }
        return set
    }

    /// Evaluates if active call exclusions changed and updates call mode DSP.
    func handleCallAudioStateChanged() {
        guard isRunning else { return }
        let newExcluded = effectiveExcludedBundleIDs
        if newExcluded != lastEffectiveExcludedBundleIDs {
            log.info("Call audio exclusion set changed: \(newExcluded.count) apps bypassed. Rebuilding tap.")
            lastEffectiveExcludedBundleIDs = newExcluded
            reEnumerateTapTargets()
        }
        updateCallModeDSP()
    }

    /// Configures live DSP (EQ and Preamp) accounting for call state and per-device call settings.
    func updateCallModeDSP() {
        guard isRunning, let preset = effectivePreset else { return }
        let activeUID = activeOutput?.uid ?? ""
        let isCallActive = (voipMonitor?.isInputActive == true)
        let isCallInEQ = isCallActive && (outputPreferences?.aecDucking(for: activeUID) == true)

        let eqOn = isCallInEQ ? (outputPreferences?.enableEQDuringCalls(for: activeUID) ?? true) : true
        let preampOn = isCallInEQ ? (outputPreferences?.enablePreampDuringCalls(for: activeUID) ?? true) : true

        eqProcessor.configure(
            preset: preset,
            sampleRate: activeSampleRate ?? 48_000,
            enableEQ: eqOn,
            enablePreamp: preampOn
        )
    }

    // Tap-side sample-rate listener. Fires on every tap-rate change (hi-res
    // track switches when the listening DAC tracks the system default) and
    // triggers a soft reconfigure that keeps the chain running. There's a
    // diagnostic-only listener on the output side too — it logs device-rate
    // moves so we can correlate them with audible artifacts, but it doesn't
    // act on them. The HAL Output AU's internal SRC handles device-rate
    // changes; we're keeping the listener purely to surface what's happening.
    private var inputRateListener: AudioDevicePropertyListener?
    private var outputRateListener: AudioDevicePropertyListener?
    /// Watches `kAudioHardwarePropertyProcessObjectList`. A process tap's
    /// target list is fixed when the tap is created, so an app that registers
    /// with Core Audio after the engine started isn't captured — its audio
    /// goes straight to the DAC, which reads as "anmolAudio is bypassed" until the
    /// user stops and starts the engine by hand (#144). This listener is how
    /// we notice; `refreshTapTargetsIfNeeded` decides whether to act.
    private var processListListener: AudioProcessListChangeListener?
    private var untappedProcessWatcher: UntappedProcessWatcher?
    private var pendingTapTargetCheck: DispatchWorkItem?
    /// Earliest time an automatic tap rebuild may run. Keeps a burst of
    /// process-list churn (a browser spinning up media processes) from
    /// turning into a burst of rebuilds.
    private var tapRefreshCooldownUntil: Date = .distantPast
    private var pendingRestart: DispatchWorkItem?
    private var restartCooldownUntil: Date = .distantPast
    /// Periodic tick while running (see `diagnosticInterval`). Dumps
    /// ring-buffer state (underruns, drift, rate mismatches) *and* drives
    /// playback detection (`pollPlayback`) off the same wakeup, so detection
    /// adds no idle-CPU timer of its own.
    private var diagnosticTimer: Timer?
    /// Clip-meter frame count at the previous diagnostic tick. Compared
    /// against the next tick to tell whether the tap is still delivering
    /// buffers at all (playback detection — see `pollPlayback`).
    private var lastPlaybackFrames: UInt64 = 0
    /// Wall-clock time the output signal last crossed the silence floor while
    /// the tap was live. `isPlayingAudio` stays true for `playbackHangover`
    /// seconds past this so brief gaps between tracks don't stop the tally.
    private var lastSignalAt: Date = .distantPast

    /// Last-known nominal sample rate of the active output device. Used
    /// by the output-rate listener to tell a real device-rate move apart
    /// from a notification fired with no change (so the diagnostic log
    /// and the fade-mute trigger are both anchored to the right
    /// reference, not to our halSR pin).
    private var lastDeviceRate: Double = 0
    /// In-flight fade-in scheduled after a device-rate fade-mute. Tracked
    /// so that a second device-rate notification arriving during the
    /// mute window can cancel the pending un-mute and re-mute cleanly.
    private var pendingFadeInWork: DispatchWorkItem?
    /// In-flight teardown scheduled after a stop fade-out. Tracked so
    /// that a new start() arriving during the fade can finalize the
    /// pending teardown before rebuilding the chain.
    private var pendingStopWork: DispatchWorkItem?
    /// In-flight fade-in scheduled after the post-start mute hold.
    /// Tracked so a stop or rapid restart during the mute window can
    /// cancel it instead of unmuting a now-dead or rebuilt chain.
    private var pendingStartFadeInWork: DispatchWorkItem?

    /// Queued completions for in-flight stop() calls (e.g. app termination).
    /// Drained whenever teardown finishes synchronously or after fade.
    private var pendingStopCompletions: [() -> Void] = []
    /// In-flight retry scheduled after a transient setup failure during an auto-rebuild.
    private var pendingAutoRetryWork: DispatchWorkItem?
    private var autoRetryAttempt: Int = 0
    private static let maxAutoRetries: Int = 4

    /// User-defaults key for the "fade-mute on output device rate change"
    /// toggle (exposed in Settings → General). Defaults to `true` — the
    /// fade masks an audible artifact from the HAL Output AU's internal
    /// SRC re-tuning when the DAC's nominal rate changes mid-stream.
    static let muteOnDeviceRateChangeKey = "muteOnDeviceRateChange"

    /// User-defaults key for "capture apps that start after anmolAudio"
    /// (Settings → General). Defaults to `true` — without it, an app launched
    /// mid-session plays around anmolAudio until the engine is restarted.
    static let followNewAudioAppsKey = "followNewAudioApps"

    private static var followNewAudioAppsEnabled: Bool {
        UserDefaults.standard.object(forKey: followNewAudioAppsKey) as? Bool ?? true
    }

    init() {
        // Wire up the global ⌥B hotkey here, NOT from `anmolAudioApp.init`. Calling
        // methods on a `@StateObject`'s wrappedValue from an App's init operates
        // on a transient instance that SwiftUI later discards before binding the
        // persistent storage — anything async we scheduled there fires after the
        // throwaway is deallocated. Doing it from EQEngine's own init guarantees
        // `self` is the instance being constructed.
        wireUpBypassHotkey()
        ensureProcessListListener()
    }

    private func ensureProcessListListener() {
        guard processListListener == nil else { return }
        processListListener = AudioProcessListChangeListener { [weak self] in
            Task { @MainActor in
                self?.handleProcessListChange()
            }
        }
    }

    // MARK: - Lifecycle

    func startUserInitiated(output: AudioDevice) {
        isUserStopped = false
        cancelPendingAutoRetry()
        start(output: output)
    }

    func start(output: AudioDevice) {
        log.info("start output=\(output.name)/\(output.uid) prev=\(self.activeOutput?.uid ?? "nil") running=\(self.isRunning)")
        isUserStopped = false
        cancelPendingAutoRetry()

        // Fast no-op: if the engine is already running on this exact device instance (same UID and same AudioDeviceID),
        // do not touch the HAL output or process tap. Tearing down or rebinding
        // while audio is playing causes temporary unmuting and audio blasting.
        if isRunning, activeOutput?.uid == output.uid, activeOutput?.id == output.id, halOutput.deviceID == output.id {
            log.info("start: already running on \(output.name) (id=\(output.id)) — no-op")
            return
        }

        // If the engine is running but the output device changed (either a different device
        // or the same physical device replugged/woken with a new AudioDeviceID), we MUST do a full restart.
        // The process tap rides a private aggregate whose MainSubDevice is bound to this device.
        // When hardware disconnects or reconnects, CoreAudio invalidates the aggregate's subdevice;
        // rebinding just HALOutput leaves a dead tap in place, causing total silence.
        if isRunning {
            log.info("Output device changed (\(self.activeOutput?.name ?? "none") id=\(self.activeOutput?.id ?? 0) → \(output.name) id=\(output.id)); forcing full tap rebuild.")
            fullStart(output: output)
            return
        }

        fullStart(output: output)
    }

    private func rebindOutput(output: AudioDevice) -> Bool {
        // Cancel any pending restart from a previous SR notification — picking
        // a new output device supersedes it. The fade-out that notification
        // armed is undone by the fade-in below.
        pendingRestart?.cancel()
        pendingRestart = nil
        do {
            // The new device may support a different max rate than the one
            // we pinned. If so, bail to fullStart so the resampler can be
            // rebuilt for the new output rate.
            let newMaxRate = Self.preferredHalSR(for: output.id) ?? halSampleRate ?? 0
            guard let pinnedHalSR = halSampleRate, abs(newMaxRate - pinnedHalSR) < 0.5 else {
                log.info("rebindOutput: device max rate differs (\(self.halSampleRate ?? 0) → \(newMaxRate)); falling back to full restart")
                return false
            }
            try halOutput.stop()
            guard let clientFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: pinnedHalSR,
                channels: 2,
                interleaved: false
            ) else {
                return false
            }
            try halOutput.start(deviceID: output.id, clientFormat: clientFormat)

            activeOutput = output
            log.info("Engine output rebound: → \(output.name) @ \(Int(pinnedHalSR)) Hz (halSR unchanged)")
            // Restore unity gain (a no-op if a fade-out wasn't in flight). Use
            // a short ramp so the first samples on the new device get the same
            // soft entry as a full restart.
            ringBuffer.setOutputGain(1, rampFrames: Int(Self.fadeInSeconds * pinnedHalSR))
            restartCooldownUntil = Date().addingTimeInterval(0.5)
            return true
        } catch {
            log.error("rebindOutput failed: \(String(describing: error))")
            try? halOutput.stop()
            return false
        }
    }

    /// Pick the HAL Output AU's pinned client rate for the given device.
    /// Strategy: pin to the device's *current nominal* rate, NOT its maximum.
    ///
    /// The earlier design pinned to the device max (capped at 192 kHz) on the
    /// theory that our resampler should "only ever upsample." But upsampling
    /// every buffer to 192 kHz with a long mastering-quality filter — plus
    /// moving 4× the samples through the ring buffer and HAL render callback —
    /// is the *expensive* direction, and it runs continuously even on silence.
    /// That was the dominant contributor to high idle CPU (issue #101).
    ///
    /// Pinning to the current rate makes the common case (tap 48k → hal 48k) a
    /// 1:1 passthrough with no SRC cost at all. If the device rate later moves
    /// (a hi-res app switching tracks on a DAC that follows the system
    /// default), the HAL Output AU's own internal SRC bridges halSR → device
    /// rate; we don't re-pin mid-run. Falls back to the max supported rate
    /// (capped at 192 kHz) only if the nominal rate can't be read.
    private static func preferredHalSR(for deviceID: AudioDeviceID) -> Double? {
        if let nominal = try? CoreAudioSampleRate.nominal(for: deviceID), nominal > 0 {
            return nominal
        }
        let ranges = CoreAudioSampleRate.available(for: deviceID)
        if let m = ranges.map(\.upperBound).max(), m > 0 {
            return min(m, 192_000)
        }
        return nil
    }

    private func fullStart(output: AudioDevice) {
        lastTargetOutput = output
        // Snapshot pre-teardown state so we can decide further down whether the
        // HAL Output AU needs to bounce. Bouncing costs ~tens of ms of AU
        // init + a DAC re-lock click on many devices; skipping it when the
        // client format is unchanged turns a tap-only rebuild (excluded-apps
        // toggle, same-rate spurious notification) into a near-silent
        // transition.
        let previousHalSampleRate = halSampleRate
        let halWasRunning = (halOutput.deviceID != 0)

        // If a fade-then-stop was in flight, finalize it synchronously so the
        // pending teardown work won't fire later and tear down our brand-new
        // chain. (A start arriving during the fade window should rebuild
        // cleanly, not race against the scheduled stop.)
        if pendingStopWork != nil {
            finishStopSynchronously()
        }

        tearDownListeners()
        // Clear playback state across the rebuild; the diagnostic-timer poll
        // re-derives it once samples flow again, so a failed start leaves
        // `isPlayingAudio` false rather than stuck at its pre-teardown value.
        isPlayingAudio = false
        lastSignalAt = .distantPast
        // Do NOT call tapInput.stop() here upfront — tapInput.prepare() performs
        // a seamless overlapping handoff (creating new taps before destroying old taps)
        // so Core Audio never un-mutes the apps to the DAC during rebuilds.
        // Snap the ring buffer's output gain to silence before the audio
        // chain starts producing samples. The fade-in below ramps from
        // 0 → 1; without this pre-mute, a cold start (currentGain == 1
        // from RingBuffer init) makes the ramp a no-op and the first
        // samples land at full amplitude — audible on quiet content.
        // Safe on the restart path too: gain is already near 0 from the
        // scheduleRestart fade-out, so this is at worst a no-op.
        ringBuffer.setOutputGain(0, rampFrames: 0)
        // Don't stop HALOutput yet — leaving it alive lets it keep pulling
        // (faded, then silent) samples through the teardown so the DAC stays
        // locked. We only stop it below if the new client format actually
        // requires it.

        // 0. Process Tap API requires the private TCC service kTCCServiceAudioCapture.
        //    Without it the tap silently delivers zero buffers. Prompt the user if
        //    not yet authorized.
        if !AudioCapturePermission.ensureAuthorized() {
            try? halOutput.stop()
            ringBuffer.reset()
            isRunning = false
            statusMessage = "Audio capture permission denied. Grant in System Settings → Privacy & Security."
            log.error("Engine start aborted: TCC audio capture not authorized")
            return
        }

        // 1. Create the process tap + aggregate device. The aggregate's nominal
        //    rate follows the tap (system audio rate). We do NOT conform the
        //    output device's rate to the tap — that's the whole point of the
        //    pinned-halSR design: the device runs at its own preferred rate,
        //    and the resampler bridges tapSR → halSR.
        let inputDeviceID: AudioDeviceID
        let tapSampleRate: Double
        let anchoredDeviceID: AudioDeviceID
        let anchoredDeviceUID: String
        do {
            let excludedBundleIDs = effectiveExcludedBundleIDs
            lastEffectiveExcludedBundleIDs = excludedBundleIDs
            let volumes = appVolumeStore?.volumes ?? [:]
            let prepared = try tapInput.prepare(
                outputDeviceUID: output.uid,
                outputDeviceID: output.id,
                excludedBundleIDs: excludedBundleIDs,
                appVolumes: volumes
            )
            inputDeviceID = prepared.deviceID
            tapSampleRate = prepared.sampleRate
            anchoredDeviceID = prepared.anchoredDeviceID
            anchoredDeviceUID = prepared.anchoredDeviceUID
            activeSampleRate = tapSampleRate
        } catch CoreAudioError.noProcessesToTap {
            try? tapInput.stop()
            try? halOutput.stop()
            ringBuffer.reset()
            isRunning = false
            statusMessage = "No apps to tap (all excluded or none running)"
            log.info("Tap setup skipped: no processes to tap")
            if !isUserStopped {
                scheduleAutoRetry(output: output)
            }
            return
        } catch {
            try? tapInput.stop()
            try? halOutput.stop()
            ringBuffer.reset()
            isRunning = false
            statusMessage = "Error: \(String(describing: error))"
            log.error("Tap setup failed: \(String(describing: error))")
            if !isUserStopped {
                scheduleAutoRetry(output: output)
            }
            return
        }

        // If aggregate creation fell back to another sub-device (e.g. system default or built-in speaker)
        // because the requested output device disconnected, synchronize the HAL output to match the anchored device.
        let targetOutput: AudioDevice
        if anchoredDeviceID != output.id {
            if let fallbackDev = CoreAudioDevices.all().first(where: { $0.id == anchoredDeviceID || $0.uid == anchoredDeviceUID }) {
                log.warning("Output device \(output.name) failed to anchor aggregate; fell back to \(fallbackDev.name)")
                targetOutput = fallbackDev
            } else {
                targetOutput = output
            }
        } else {
            targetOutput = output
        }
        lastTargetOutput = targetOutput

        // Pin halSR = device's *current nominal* rate (see `preferredHalSR`).
        // This keeps the steady-state pipeline at the device rate — typically
        // 48 kHz — so the resampler runs 1:1 (or not at all) instead of
        // upsampling every buffer to the device max. If a hi-res app later
        // moves the device rate mid-run, the HAL Output AU's internal SRC
        // bridges the halSR → device-rate gap; we don't re-pin.
        guard let halSR = Self.preferredHalSR(for: targetOutput.id) else {
            try? tapInput.stop()
            try? halOutput.stop()
            ringBuffer.reset()
            isRunning = false
            statusMessage = "Error: could not read output device sample rate"
            log.error("Could not read output device rate for \(targetOutput.name)")
            if !isUserStopped {
                scheduleAutoRetry(output: targetOutput)
            }
            return
        }
        self.halSampleRate = halSR

        // Decide whether to bounce HALOutput. Anything that changes the AU's
        // client format (halSR) or its bound device requires a full stop/init;
        // otherwise we can leave the AU running and just rebuild the tap
        // behind it. With pinned halSR, this is true for almost every restart.
        let outputUnchanged = (activeOutput?.uid == targetOutput.uid)
        let canKeepHAL = halWasRunning
            && outputUnchanged
            && previousHalSampleRate == halSR
        if !canKeepHAL {
            try? halOutput.stop()
        }
        ringBuffer.reset()

        // 2. Client format for the output side — at halSR, not tapSR.
        guard let clientFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: halSR,
            channels: 2,
            interleaved: false
        ) else {
            try? tapInput.stop()
            try? halOutput.stop()
            statusMessage = "Error: could not build client format"
            return
        }
        log.info("Client format: \(clientFormat)")

        // Build / re-use the resampler. A new instance is needed only when
        // halSR changes (different output device's preferred rate); otherwise
        // reconfigure the existing instance for the new tapSR.
        if resampler == nil || resampler?.outputSampleRate != halSR {
            resampler = StereoResampler(outputSampleRate: halSR)
        }
        resampler?.configure(inputSampleRate: tapSampleRate)
        resampler?.reset()
        guard let resampler else {
            try? tapInput.stop()
            try? halOutput.stop()
            statusMessage = "Error: could not build resampler"
            return
        }

        // 3. Push current preset into the EQ processor so coefficients are ready before
        //    the first input callback fires. Crossfeed and the spectrum analyzer are
        //    configured against the tap's native rate so their per-sample math (ITD
        //    delay, FFT bin → Hz mapping) is correct relative to what was captured.
        activeOutput = targetOutput
        if let preset = effectivePreset ?? lastConfiguredPreset {
            lastConfiguredPreset = preset
            let activeUID = targetOutput.uid
            let eqOn = outputPreferences?.enableEQ(for: activeUID) ?? true
            let preampOn = outputPreferences?.enablePreamp(for: activeUID) ?? true
            eqProcessor.configure(preset: preset, sampleRate: tapSampleRate, enableEQ: eqOn, enablePreamp: preampOn)
        } else {
            // Safety fallback: if no preset is available yet, maintain current DSP state rather than zeroing preamp
            log.warning("fullStart: No preset available to configure; maintaining current DSP state")
        }
        updateChannelRouting()
        eqProcessor.reset()
        spectrumAnalyzer.reset()
        spectrumAnalyzer.configure(sampleRate: tapSampleRate)
        clipMeter.reset()
        clipMeter.configure(sampleRate: tapSampleRate)

        // 4. Start the tap IOProc. Its callback runs on the audio thread:
        //    EQ → analyzer/clip-meter → SRC → ring buffer write.
        do {
            try tapInput.start { [eqProcessor, spectrumAnalyzer, clipMeter, ringBuffer, resampler] left, right, frames in
                eqProcessor.process(left: left, right: right, frames: frames)
                spectrumAnalyzer.submit(left: left, right: right, frames: frames)
                // Pre-output: this is the point at which we measure what the user
                // actually hears before the ring buffer hands it to the output device.
                clipMeter.submit(left: left, right: right, frames: frames)
                resampler.processIntoRingBuffer(left: left, right: right, frames: frames, ringBuffer: ringBuffer)
            }

            // 5. Start the output AU on the target device — unless it's
            //    still alive from the previous run.
            if !canKeepHAL {
                try halOutput.start(deviceID: targetOutput.id, clientFormat: clientFormat)
            }

            isRunning = true
            autoRetryAttempt = 0
            cancelPendingAutoRetry()
            log.info("Engine started: tap=\(Int(tapSampleRate)) Hz → \(targetOutput.name) @ \(Int(halSR)) Hz halBounced=\(!canKeepHAL)")

            // Hold the output muted for ~150 ms before fading in, then ramp
            // up over the standard fade-in window. On a cold engine start,
            // the system audio routing doesn't switch to our tap instantly:
            // for a brief window the same source audio is delivered to the
            // DAC twice — once via the still-active direct route, and once
            // via the tap → resampler → ring → HAL Output AU pipeline with
            // a small capture lag. That overlap is what produced the audible
            // "loops 10 ms back" artifact on startup. Holding silence past
            // the routing switch lets the direct route stop before we speak.
            scheduleStartupFadeIn(halSR: halSR)

            restartCooldownUntil = Date().addingTimeInterval(0.5)

            lastDeviceRate = (try? CoreAudioSampleRate.nominal(for: targetOutput.id)) ?? 0
            installListeners(inputDeviceID: inputDeviceID, outputDeviceID: targetOutput.id)
            startDiagnosticTimer()
        } catch {
            isRunning = false
            statusMessage = "Error: \(String(describing: error))"
            log.error("Engine start failed: \(String(describing: error))")
            try? tapInput.stop()
            try? halOutput.stop()
            if !isUserStopped {
                scheduleAutoRetry(output: targetOutput)
            }
        }
    }

    // Fade-in is longer than fade-out because there's usually a brief gap
    // between fullStart returning and the new tap's first IOProc callback
    // landing samples in the ring buffer. The ring buffer only advances the
    // ramp on real reads, but a longer target window keeps the rise gentle
    // even on slow first-callback devices.
    private static let fadeOutSeconds: Double = 0.010
    private static let fadeInSeconds: Double = 0.030

    // Used by stop() to fade the ring buffer to silence before tearing
    // down the audio chain. Longer than the restart fade-out because we
    // want the stop transition to be deliberately gentle, not just
    // glitch-suppressing.
    private static let stopFadeOutSeconds: Double = 0.040

    // Hold the output muted for this long after `fullStart` succeeds
    // before kicking off the regular fade-in. Masks the
    // tap-activation overlap window where audio briefly comes out the
    // DAC both via the direct route and via our pipeline. Tuned
    // empirically — the audible artifact a user reported was ~10 ms,
    // and 150 ms is a comfortable margin.
    private static let startupMuteHoldSeconds: Double = 0.150

    /// Schedule the fade-in to unity after `startupMuteHoldSeconds`. The
    /// ring buffer stays at gain 0 during the hold (snapped to 0 at the
    /// top of `fullStart`), so the audio thread emits silence while the
    /// system audio routing finishes switching from the direct route to
    /// our tap. A pending fade-in is cancellable so stop / restart paths
    /// can supersede it cleanly.
    private func scheduleStartupFadeIn(halSR: Double) {
        pendingFadeInWork?.cancel()
        pendingFadeInWork = nil
        pendingStartFadeInWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.isRunning else { return }
                let sr = self.halSampleRate ?? halSR
                self.ringBuffer.setOutputGain(1, rampFrames: Int(Self.fadeInSeconds * sr))
                self.pendingStartFadeInWork = nil
            }
        }
        pendingStartFadeInWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startupMuteHoldSeconds, execute: work)
    }

    /// Stop the engine, fading audio to silence before tearing down the
    /// audio chain so the DAC doesn't get cut mid-buffer. UI state
    /// (`isRunning`, `statusMessage`) updates eagerly; audio teardown
    /// happens after the fade completes. `completion` fires once the
    /// teardown is done — used by the app delegate to gate
    /// `applicationShouldTerminate`'s reply on the fade finishing.
    func stop(isUserInitiated: Bool = false, completion: (() -> Void)? = nil) {
        if isUserInitiated {
            isUserStopped = true
            cancelPendingAutoRetry()
        }
        if let completion {
            pendingStopCompletions.append(completion)
        }
        guard isRunning, halSampleRate != nil else {
            finishStopSynchronously()
            return
        }

        let sr = halSampleRate ?? 48000
        ringBuffer.setOutputGain(0, rampFrames: Int(Self.stopFadeOutSeconds * sr))

        // Tear down listeners and diagnostics eagerly so rate-change
        // notifications and any pending restart/fade-in work scheduled
        // before stop() was called can't fire fullStart() or unmute the
        // ring buffer mid-fade. The tap and HAL Output AU stay alive
        // until `finishStopSynchronously` runs after the fade.
        tearDownListeners()
        stopDiagnosticTimer()

        // Flip UI state immediately so the menu bar reflects "Stopped"
        // before the fade completes. The audio chain keeps running (now
        // ramping toward silence) until the deferred teardown.
        isRunning = false
        isPlayingAudio = false
        statusMessage = "Stopped"

        pendingStopWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    self?.drainPendingStopCompletions()
                    return
                }
                self.finishStopSynchronously()
            }
        }
        pendingStopWork = work
        // Small safety margin past the ramp duration so the audio thread
        // has actually consumed faded samples down to ~0 before we stop
        // the AU.
        let delay = Self.stopFadeOutSeconds + 0.015
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func stopUserInitiated(completion: (() -> Void)? = nil) {
        stop(isUserInitiated: true, completion: completion)
    }

    private func drainPendingStopCompletions() {
        let completions = pendingStopCompletions
        pendingStopCompletions.removeAll()
        for c in completions {
            c()
        }
    }

    /// Synchronously tear down listeners, the diagnostic timer, the tap,
    /// the HAL Output AU, and reset the ring buffer. Called either
    /// directly when the engine wasn't running, or from the deferred
    /// stop completion after the fade.
    private func finishStopSynchronously() {
        pendingStopWork?.cancel()
        pendingStopWork = nil
        tearDownListeners()
        stopDiagnosticTimer()
        try? tapInput.stop()
        try? halOutput.stop()
        ringBuffer.reset()
        if isInComparisonMode {
            eqProcessor.exitSlotMode()
            isInComparisonMode = false
        }
        if isBypassed {
            eqProcessor.exitSlotMode()
            isBypassed = false
        }
        activeOutput = nil
        activeSampleRate = nil
        halSampleRate = nil
        isRunning = false
        isPlayingAudio = false
        statusMessage = "Stopped"
        drainPendingStopCompletions()
    }

    // MARK: - Runtime change handling

    private func installListeners(inputDeviceID: AudioDeviceID, outputDeviceID: AudioDeviceID) {
        inputRateListener = AudioDevicePropertyListener(
            deviceID: inputDeviceID,
            selector: kAudioDevicePropertyNominalSampleRate
        ) { [weak self] in
            Task { @MainActor in
                self?.handleTapRateNotification(deviceID: inputDeviceID)
            }
        }
        // Output-device rate listener. The HAL Output AU's internal SRC
        // already bridges device-rate changes to our pinned halSR, so we
        // never tear the chain down here — but a hi-res-source DAC moving
        // from (say) 192 kHz to 44.1 kHz on a track change produces an
        // audible pitch transient as Core Audio's SRC re-tunes its
        // polyphase state. The handler fades the ring-buffer output to
        // silence for ~150 ms across the transition to mask that
        // artifact. Behavior is gated by the `muteOnDeviceRateChange`
        // user-defaults toggle.
        outputRateListener = AudioDevicePropertyListener(
            deviceID: outputDeviceID,
            selector: kAudioDevicePropertyNominalSampleRate
        ) { [weak self] in
            Task { @MainActor in
                self?.handleOutputRateNotification(deviceID: outputDeviceID)
            }
        }
        // Apps registering (or de-registering) with Core Audio.
        ensureProcessListListener()
        untappedProcessWatcher = UntappedProcessWatcher { [weak self] obj in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                log.info("Untapped process \(obj) started audio output; immediate fast-path tap refresh")
                self.pendingTapTargetCheck?.cancel()
                self.pendingTapTargetCheck = nil
                self.refreshTapTargetsIfNeeded(immediate: true)
            }
        }
        untappedProcessWatcher?.update(untapped: untappedProcessObjects())
    }

    // MARK: - Following apps that launch mid-session

    /// Debounce on process-list notifications for silent background processes:
    /// an app registers several process objects in quick succession as it warms up,
    /// and we want to look once they've settled.
    private static let tapTargetCheckDebounce: TimeInterval = 0.3
    /// Floor on the spacing between two automatic tap rebuilds.
    private static let tapRefreshMinInterval: TimeInterval = 3.0

    /// Inspects the process list as soon as Core Audio notifies us of a change.
    /// If an untapped process is already producing audio or is an urgent system
    /// preview service (QuickLook), it triggers an immediate 0ms fast-path rebuild.
    private func handleProcessListChange() {
        guard Self.followNewAudioAppsEnabled else { return }
        if !isRunning {
            guard !isUserStopped else { return }
            let all = (try? AudioProcessInfo.allProcessObjects()) ?? []
            let valid = all.filter { AudioProcessInfo.isValidProcessObject($0) }
            if !valid.isEmpty, let output = lastTargetOutput ?? CoreAudioDevices.defaultOutput() {
                log.info("Audio process detected while engine idle; autostarting engine on \(output.name)")
                autoRetryAttempt = 0
                cancelPendingAutoRetry()
                start(output: output)
            }
            return
        }
        let untapped = untappedProcessObjects()
        untappedProcessWatcher?.update(untapped: untapped)
        guard !untapped.isEmpty else { return }

        let audible = untapped.contains { AudioProcessInfo.isRunningOutput($0) }
        let isPreview = untapped.contains { obj in
            guard let bid = AudioProcessInfo.bundleID(for: obj)?.lowercased() else { return false }
            return bid.contains("quicklook") || bid.contains("preview")
        }

        if audible || isPreview {
            log.info("Urgent untapped process (audible=\(audible), preview=\(isPreview)); triggering instant tap rebuild")
            pendingTapTargetCheck?.cancel()
            pendingTapTargetCheck = nil
            refreshTapTargetsIfNeeded(immediate: true)
        } else {
            scheduleTapTargetCheck()
        }
    }

    private func scheduleTapTargetCheck() {
        pendingTapTargetCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshTapTargetsIfNeeded(immediate: false)
            }
        }
        pendingTapTargetCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tapTargetCheckDebounce, execute: work)
    }

    /// Rebuild the tap when audio-producing processes have appeared since it
    /// was created.
    ///
    /// Called from the process-list listener (debounced or fast-path) and from the
    /// diagnostic tick, which covers the case the listener can't see: a
    /// process that registered before the tap noticed it, then started
    /// playing later without any further list change.
    ///
    /// Rebuilding costs a short fade-out/in, so we don't do it for every app
    /// that merely shows up. We rebuild only while our own output is silent,
    /// where the gap is inaudible and Core Audio's temporary tap teardown
    /// cannot blast the user with unattenuated audio.
    private func refreshTapTargetsIfNeeded(immediate: Bool = false) {
        guard isRunning, Self.followNewAudioAppsEnabled else { return }
        if !immediate {
            guard Date() >= tapRefreshCooldownUntil else { return }
        }
        let untapped = untappedProcessObjects()
        untappedProcessWatcher?.update(untapped: untapped)
        guard !untapped.isEmpty else { return }

        let audible = untapped.contains { AudioProcessInfo.isRunningOutput($0) }
        let isPreview = untapped.contains { obj in
            guard let bid = AudioProcessInfo.bundleID(for: obj)?.lowercased() else { return false }
            return bid.contains("quicklook") || bid.contains("preview")
        }

        // If we are currently outputting audio, ONLY rebuild if the new process is actively
        // producing sound (to stop an un-attenuated volume blast). Never interrupt active listening for silent apps.
        // BUT if output is silent and idle, ALWAYS rebuild so newly opened apps (Spotify, etc.) are pre-tapped
        // BEFORE the user presses Play!
        if isPlayingAudio || !outputIsSilent {
            guard audible else { return }
        }

        let shouldBeImmediate = immediate || audible || isPreview
        tapRefreshCooldownUntil = Date().addingTimeInterval(shouldBeImmediate ? 1.0 : Self.tapRefreshMinInterval)
        log.info("Tap is missing \(untapped.count) process(es) (audible=\(audible), preview=\(isPreview)); rebuilding (immediate=\(shouldBeImmediate))")
        // force: the cooldown exists to damp restart loops from system events;
        // this path is already rate-limited by `tapRefreshCooldownUntil`, and
        // every rebuild strictly grows the target set, so it converges.
        scheduleRestart(reason: "audio process appeared after tap creation", force: true, immediate: shouldBeImmediate)
    }

    /// Process objects that exist now but weren't targets when the current tap
    /// was built — excluding our own process (its output is the EQ'd signal we
    /// just played) and anything on the user's exclusion list (deliberately
    /// untapped). Checks object-to-PID mapping to detect recycled AudioObjectIDs.
    private func untappedProcessObjects() -> [AudioObjectID] {
        let tapped = tapInput.tappedProcessObjects
        let tappedPIDs = tapInput.tappedProcessPIDMap
        guard let all = try? AudioProcessInfo.allProcessObjects() else { return [] }
        let excluded = effectiveExcludedBundleIDs
        let ownObject = try? AudioProcessInfo.processObject(for: getpid())
        return all.filter { obj in
            if let ownObject, obj == ownObject { return false }
            guard AudioProcessInfo.isValidProcessObject(obj),
                  let currentPID = AudioProcessInfo.pid(for: obj),
                  currentPID > 0 else {
                return false
            }
            if tapped.contains(obj) {
                if let recordedPID = tappedPIDs[obj], recordedPID == currentPID {
                    return false
                }
                log.info("AudioObjectID \(obj) recycled: previous pid=\(tappedPIDs[obj] ?? 0), new pid=\(currentPID)")
            }
            if !excluded.isEmpty,
               let bundleID = AudioProcessInfo.bundleID(for: obj),
               excluded.contains(bundleID) { return false }
            return true
        }
    }

    /// True when nothing audible is leaving the chain right now — the moment
    /// to take an optional rebuild's fade for free.
    private var outputIsSilent: Bool {
        let snapshot = clipMeter.snapshot()
        return max(snapshot.peakDBL, snapshot.peakDBR) <= Self.silenceFloorDB
    }

    /// Tap rate changed — the system default output (which the aggregate
    /// device tracks) is delivering samples at a new rate. Common path
    /// during hi-res streaming when the listening DAC *is* the system
    /// default: every track switch triggers this.
    ///
    /// With the pinned-halSR design this never restarts the audio chain —
    /// it reconfigures DSP coefficients and the resampler's input rate in
    /// place. The tap, the ring buffer, and the HAL Output AU all keep
    /// running, so the DAC stays locked and audio is continuous.
    private func handleTapRateNotification(deviceID: AudioDeviceID) {
        guard isRunning else { return }
        guard let actual = try? CoreAudioSampleRate.nominal(for: deviceID) else {
            log.info("Tap rate notification fired but rate read failed")
            return
        }
        if let active = activeSampleRate, abs(actual - active) < 0.5 {
            // Promoted to .info so it shows up under the default log
            // predicate — when investigating glitches we need to know
            // whether the listener fired at all.
            log.info("Tap rate notification fired but rate unchanged at \(Int(actual)) Hz — no reconfigure needed")
            return
        }
        softReconfigureForTapSR(actual)
    }

    /// The output device's nominal sample rate changed (or Core Audio
    /// fired a no-op notification — most often a track change in a
    /// hi-res streaming app reconfiguring the DAC). If the rate actually
    /// moved and the toggle is enabled, ride the resulting SRC-retune
    /// transient with a brief fade-mute on the ring buffer.
    private func handleOutputRateNotification(deviceID: AudioDeviceID) {
        guard isRunning else { return }
        let actual = (try? CoreAudioSampleRate.nominal(for: deviceID)) ?? -1
        let previous = lastDeviceRate
        if abs(actual - previous) < 0.5 {
            log.info("Output rate notification fired but device rate unchanged at \(Int(actual)) Hz")
            return
        }
        log.info("Output device rate moved: \(Int(previous)) Hz → \(Int(actual)) Hz (halSR pin unchanged; HAL Output AU bridging via internal SRC)")
        lastDeviceRate = actual

        let activeUID = activeOutput?.uid ?? ""
        let muteEnabled = outputPreferences?.muteOnRateChange(for: activeUID) ?? true
        if muteEnabled {
            scheduleDeviceRateFadeMute()
        }
    }

    // Fade-mute envelope used to mask the HAL Output AU's SRC retune
    // when the output device's nominal sample rate changes mid-stream.
    // Core Audio fires the listener *after* the device rate has already
    // changed, so by the time we mute, part of the SRC transient is
    // already in flight to the DAC. We compensate by muting fast (short
    // fade-out) and holding silence long enough that the SRC settles
    // completely before we restore.
    //
    // Total disturbance: 10 + 250 + 80 ≈ 340 ms, with 250 ms of full
    // silence in the middle. That's a noticeable pause on track changes,
    // but masks the audible pitch transient.
    private static let deviceRateFadeOutSeconds: Double = 0.010
    private static let deviceRateMuteHoldSeconds: Double = 0.250
    private static let deviceRateFadeInSeconds: Double = 0.080

    /// Quickly ramp the ring-buffer output to zero, then schedule a
    /// slower ramp back to unity after a brief hold. If another
    /// device-rate notification arrives while a fade-in is pending,
    /// cancel it and re-mute — back-to-back rate moves (e.g. 96 → 192
    /// → 44.1 across a single track change) stay continuously ducked
    /// until the device finally settles.
    private func scheduleDeviceRateFadeMute() {
        let sr = halSampleRate ?? 48000
        let totalMs = Int((Self.deviceRateFadeOutSeconds + Self.deviceRateMuteHoldSeconds + Self.deviceRateFadeInSeconds) * 1000)
        log.info("Device-rate fade-mute scheduled (~\(totalMs) ms total disturbance)")
        pendingStartFadeInWork?.cancel()
        pendingStartFadeInWork = nil
        pendingFadeInWork?.cancel()
        ringBuffer.setOutputGain(0, rampFrames: Int(Self.deviceRateFadeOutSeconds * sr))

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.isRunning else { return }
                let srNow = self.halSampleRate ?? 48000
                self.ringBuffer.setOutputGain(1, rampFrames: Int(Self.deviceRateFadeInSeconds * srNow))
                self.pendingFadeInWork = nil
            }
        }
        pendingFadeInWork = work
        let delay = Self.deviceRateFadeOutSeconds + Self.deviceRateMuteHoldSeconds
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Cadence of the combined diagnostic + playback-detection tick. Kept
    /// coarse (and paired with a wide tolerance below) because nothing it
    /// drives is time-critical: the burn-in tally is hours-scale and the
    /// `playbackHangover` is far longer than one tick.
    private static let diagnosticInterval: TimeInterval = 10.0

    private func startDiagnosticTimer() {
        stopDiagnosticTimer()
        ringBuffer.resetUnderrunCount()
        // Prime playback detection so the first tick measures advancement from
        // a clean baseline — the clip meter was just reset in `fullStart`.
        lastPlaybackFrames = clipMeter.snapshot().framesProcessed
        lastSignalAt = .distantPast
        let timer = Timer(timeInterval: Self.diagnosticInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pollPlayback()
                self.logDiagnosticSnapshot()
                // Backstop for apps that registered with Core Audio before the
                // tap was built but only started playing later — no process
                // list change fires for that, so the listener never sees it.
                self.refreshTapTargetsIfNeeded()
            }
        }
        // Neither job is time-critical (debug logging + a coarse playback
        // poll), so give the timer generous slack. macOS coalesces the wakeup
        // with other timers instead of scheduling it tightly, which is what
        // keeps a long-lived "just running" engine from nudging idle CPU.
        timer.tolerance = Self.diagnosticInterval * 0.5
        RunLoop.main.add(timer, forMode: .common)
        diagnosticTimer = timer
    }

    private func stopDiagnosticTimer() {
        diagnosticTimer?.invalidate()
        diagnosticTimer = nil
    }

    // MARK: - Playback detection

    /// Output peak below which we treat the signal as silence. Paused apps
    /// deliver digital zeros, which read at the meter's ~−120 dBFS floor, so
    /// the bar sits well below any real playback. We measure post-preamp
    /// (what the user actually hears).
    /// compensation can attenuate quiet music by tens of dB — −70 keeps that
    /// margin and still never mistakes true silence for playback.
    private static let silenceFloorDB: Float = -70
    /// Keep `isPlayingAudio` true for this long after the signal last crossed
    /// the floor, so gaps between tracks and brief quiet passages don't churn
    /// the flag (or the burn-in tally) off and back on. Must stay comfortably
    /// longer than `diagnosticInterval` (plus its tolerance) so a single tick
    /// reading a momentary dip can't drop the flag mid-playback.
    private static let playbackHangover: TimeInterval = 30

    /// Derive `isPlayingAudio` from the clip meter. Runs on the diagnostic
    /// timer's tick — no dedicated timer, so detection adds no idle-CPU
    /// wakeups. Signal counts as present only when the tap actually advanced
    /// its frame counter since the last tick *and* the output peak is above
    /// the silence floor — the frame check catches setups that stop the IOProc
    /// on pause (which would otherwise freeze the peak at its last, possibly
    /// loud, value). A hangover bridges brief dips so we don't flap.
    private func pollPlayback() {
        guard isRunning else {
            if isPlayingAudio { isPlayingAudio = false }
            return
        }
        let snap = clipMeter.snapshot()
        let tapAdvanced = snap.framesProcessed != lastPlaybackFrames
        lastPlaybackFrames = snap.framesProcessed
        if tapAdvanced && max(snap.peakDBL, snap.peakDBR) > Self.silenceFloorDB {
            lastSignalAt = Date()
        }
        let playing = Date().timeIntervalSince(lastSignalAt) <= Self.playbackHangover
        if playing != isPlayingAudio { isPlayingAudio = playing }
    }

    private func logDiagnosticSnapshot() {
        guard isRunning else { return }
        let snapshot = ringBuffer.underrunSnapshot()
        let hal = halSampleRate ?? 0
        let tap = activeSampleRate ?? 0
        let deviceRate = (activeOutput?.id).flatMap { try? CoreAudioSampleRate.nominal(for: $0) } ?? 0
        let availableMs = hal > 0 ? Double(snapshot.available) * 1000.0 / hal : 0
        if snapshot.reads > 0 {
            // Underrun → reader hit the empty edge of the ring; HAL got
            // zero-padded silence. Most likely cause of audible glitches.
            log.info("DIAG: tap=\(Int(tap)) Hz hal=\(Int(hal)) Hz device=\(Int(deviceRate)) Hz ringFill=\(snapshot.available)f (~\(String(format: "%.1f", availableMs)) ms) underruns=\(snapshot.reads) worst=\(snapshot.worstShortfall)f")
        } else {
            log.info("DIAG: tap=\(Int(tap)) Hz hal=\(Int(hal)) Hz device=\(Int(deviceRate)) Hz ringFill=\(snapshot.available)f (~\(String(format: "%.1f", availableMs)) ms)")
        }
        ringBuffer.resetUnderrunCount()
    }

    /// Apply a new tap sample rate without tearing the audio chain down.
    /// DSP modules update their coefficients while preserving filter state
    /// (one filter-length transient, inaudible); the resampler rebuilds its
    /// internal AudioConverter (briefly holds a lock the audio thread waits
    /// on — sub-millisecond in practice).
    private func softReconfigureForTapSR(_ newSR: Double) {
        log.info("Soft reconfig: tap \(self.activeSampleRate ?? 0) → \(newSR) Hz (halSR \(self.halSampleRate ?? 0) Hz)")
        activeSampleRate = newSR
        if let preset = effectivePreset {
            let activeUID = activeOutput?.uid ?? ""
            let eqOn = outputPreferences?.enableEQ(for: activeUID) ?? true
            let preampOn = outputPreferences?.enablePreamp(for: activeUID) ?? true
            eqProcessor.configure(preset: preset, sampleRate: newSR, enableEQ: eqOn, enablePreamp: preampOn)
        }
        spectrumAnalyzer.configure(sampleRate: newSR)
        clipMeter.configure(sampleRate: newSR)
        resampler?.configure(inputSampleRate: newSR)
    }

    private func tearDownListeners() {
        pendingRestart?.cancel()
        pendingRestart = nil
        pendingFadeInWork?.cancel()
        pendingFadeInWork = nil
        pendingStartFadeInWork?.cancel()
        pendingStartFadeInWork = nil
        pendingTapTargetCheck?.cancel()
        pendingTapTargetCheck = nil
        cancelPendingAutoRetry()
        inputRateListener = nil
        outputRateListener = nil
        untappedProcessWatcher?.stopAll()
        untappedProcessWatcher = nil
        // Note: processListListener stays retained via ensureProcessListListener()
        // so apps launching mid-session can wake an idle engine when !isUserStopped.
    }

    private func scheduleAutoRetry(output: AudioDevice) {
        cancelPendingAutoRetry()
        guard !isUserStopped else { return }
        guard autoRetryAttempt < Self.maxAutoRetries else {
            log.warning("Auto-retry limit reached (\(Self.maxAutoRetries) attempts). Waiting for manual restart or topology change.")
            return
        }

        autoRetryAttempt += 1
        let delay = min(Double(autoRetryAttempt) * 0.5, 3.0)
        log.info("Scheduling engine auto-retry (attempt \(self.autoRetryAttempt)/\(Self.maxAutoRetries)) in \(delay)s for \(output.name)")

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard !self.isUserStopped else { return }
                log.info("Executing engine auto-retry (attempt \(self.autoRetryAttempt))")
                self.fullStart(output: output)
            }
        }
        pendingAutoRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelPendingAutoRetry() {
        pendingAutoRetryWork?.cancel()
        pendingAutoRetryWork = nil
    }

    // MARK: - Sleep & Wake Handling

    func prepareForSleep() {
        log.info("System preparing for sleep (willSleepNotification)")
        guard isRunning else { return }
        wasRunningBeforeSleep = true
        // Synchronously mute and tear down audio chain before sleep so no deferred timers fire on wake
        ringBuffer.setOutputGain(0, rampFrames: 0)
        finishStopSynchronously()
    }

    func resumeFromWake(
        outputProvider: @escaping () -> AudioDevice?,
        startEngineOnLaunch: Bool,
        onBeforeStart: ((AudioDevice) -> Void)? = nil
    ) {
        log.info("System did wake from sleep (didWakeNotification), wasRunningBeforeSleep=\(self.wasRunningBeforeSleep), isUserStopped=\(self.isUserStopped)")
        pendingStopWork?.cancel()
        pendingStopWork = nil
        let shouldRestart = wasRunningBeforeSleep || (!isUserStopped && startEngineOnLaunch)
        wasRunningBeforeSleep = false
        guard shouldRestart else { return }

        // CoreAudio devices take a brief moment on wake to stabilize
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.isUserStopped else { return }
            guard !self.isRunning else {
                log.info("resumeFromWake: engine is already running (e.g. topology change started it) — no-op")
                return
            }
            if let output = outputProvider() ?? self.activeOutput ?? self.lastTargetOutput ?? CoreAudioDevices.defaultOutput() {
                log.info("Waking audio engine on \(output.name)")
                onBeforeStart?(output)
                self.start(output: output)
            }
        }
    }

    private func scheduleRestart(reason: String, force: Bool = false, immediate: Bool = false) {
        guard isRunning, activeOutput != nil else { return }
        if !force, Date() < restartCooldownUntil {
            log.info("Ignoring \(reason) during cooldown")
            return
        }
        log.info("Scheduling engine restart: \(reason) (immediate=\(immediate))")
        // Begin the fade-out *now*, not in the debounced work item. The
        // 150 ms debounce gives HALOutput plenty of callbacks to drain the
        // ramp before the actual teardown starts — by the time we reset the
        // ring buffer, the DAC has been hearing silence for a while.
        // Use halSampleRate (or activeSampleRate as fallback) since the ramp
        // frames are consumed at the HAL output rate.
        let sr = halSampleRate ?? activeSampleRate ?? 48_000
        ringBuffer.setOutputGain(0, rampFrames: Int(Self.fadeOutSeconds * sr))
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.isRunning, let output = self.activeOutput else { return }
                // SR changed: the input AU's client format is stale, so a fast-path
                // output-only rebind is not enough. Force a full teardown + rebuild.
                self.fullStart(output: output)
            }
        }
        pendingRestart = work
        if immediate || outputIsSilent {
            // When output is already silent or immediate rebuild is required,
            // there is no active audio to fade out — execute immediately to prevent un-attenuated audio leaks.
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
    }

    /// Rebuild the process tap so a changed exclusion list takes effect.
    /// Tap targets are fixed at tap-creation time — there's no way to add or
    /// remove a target on a live tap, so we tear down and rebuild via the
    /// existing debounced restart path. No-op when the engine is stopped.
    /// Bypasses `restartCooldownUntil` because this is user-initiated; the
    /// cooldown exists to suppress restart loops from system events.
    func reEnumerateTapTargets() {
        guard isRunning else { return }
        scheduleRestart(reason: "tap targets changed", force: true)
    }

    /// Update live gain for an app without tearing down or rebuilding the tap.
    func setLiveAppVolume(bundleID: String, gain: Float, isMuted: Bool) {
        tapInput.setLiveGain(bundleID: bundleID, gain: gain, isMuted: isMuted)
    }

    /// Toggle per-app audio metering. Kept false when UI is closed (0% background CPU).
    func setAppMeteringActive(_ active: Bool) {
        tapInput.isMeteringActive = active
    }

    /// Current peak level for an app (0.0 to 1.0+).
    func appPeakLevel(for bundleID: String) -> Float {
        tapInput.peakLevel(for: bundleID)
    }

    func reportStartFailure(_ message: String) {
        isRunning = false
        statusMessage = message
        log.error("Start blocked: \(message)")
    }

    // MARK: - Preset / band updates

    /// True while the editor is dragging a band/preamp slider or a curve
    /// badge. Per-tick `updateBand`/`setPreamp` calls still hit the DSP
    /// immediately, but the `currentPreset` mirror is staged in
    /// `liveEditPreset` and published once, in `endLiveEdit` — publishing on
    /// every mouse-move invalidated every view observing the engine (the
    /// editor window included) at drag rate, which made the sliders sluggish.
    private var isLiveEditing = false
    /// Pending `currentPreset` value accumulated during a live edit. Non-nil
    /// only between `beginLiveEdit` and `endLiveEdit` (when a preset is set).
    private var liveEditPreset: EQPreset?

    /// Freshest preset including any staged live-edit ticks. Internal readers
    /// that (re)configure the cascade mid-run must use this rather than
    /// `currentPreset`, which is intentionally stale during a drag.
    private var effectivePreset: EQPreset? { liveEditPreset ?? currentPreset }

    /// Bracket a continuous gesture (slider drag, curve-badge drag). Safe to
    /// call redundantly: `begin` is a no-op while a live edit is already open,
    /// and `end` is a no-op when none is.
    func beginLiveEdit() {
        guard !isLiveEditing else { return }
        isLiveEditing = true
        liveEditPreset = currentPreset
    }

    func endLiveEdit() {
        guard isLiveEditing else { return }
        isLiveEditing = false
        guard let pending = liveEditPreset else { return }
        liveEditPreset = nil
        if pending != currentPreset { currentPreset = pending }
    }

    func apply(preset: EQPreset) {
        if isInComparisonMode {
            // The user picked a preset somewhere (menu bar / editor dropdown) —
            // honour that by exiting comparison mode silently. The session view
            // observes `isInComparisonMode` and resets itself.
            eqProcessor.exitSlotMode()
            isInComparisonMode = false
        }
        if isBypassed {
            // Same idea for bypass: any explicit preset apply takes the engine
            // out of slot mode. Hold-to-bypass observers (the hotkey, the menu
            // bar Bypass toggle) watch `isBypassed` and reflect the new state.
            eqProcessor.exitSlotMode()
            isBypassed = false
        }
        currentPreset = preset
        lastConfiguredPreset = preset
        // An apply landing mid-drag (preset switch from the menu bar) must
        // not be clobbered by the staged copy when the drag ends.
        if isLiveEditing { liveEditPreset = preset }
        let activeUID = activeOutput?.uid ?? ""
        let eqOn = outputPreferences?.enableEQ(for: activeUID) ?? true
        let preampOn = outputPreferences?.enablePreamp(for: activeUID) ?? true
        eqProcessor.configure(preset: preset, sampleRate: activeSampleRate ?? 48_000, enableEQ: eqOn, enablePreamp: preampOn)
    }

    /// Reconfigures DSP bands, preamp, and channel routing when per-device settings change.
    func updateProcessingConfiguration() {
        updateCallModeDSP()
        updateChannelRouting()
    }

    /// Updates live mono downmix, channel swap, pan balance, and crossfeed in the EQ processor for the active output device.
    func updateChannelRouting() {
        guard let outputPreferences, let activeOutput else { return }
        let mono = outputPreferences.isMonoDownmix(for: activeOutput.uid)
        let swap = outputPreferences.isChannelSwap(for: activeOutput.uid)
        let pan = outputPreferences.pan(for: activeOutput.uid)
        let crossfeedOn = outputPreferences.isCrossfeedEnabled(for: activeOutput.uid)
        let crossfeedStrength = outputPreferences.crossfeedStrength(for: activeOutput.uid)
        let crossfeedType = outputPreferences.crossfeedType(for: activeOutput.uid)

        eqProcessor.setChannelRouting(isMono: mono, isChannelSwap: swap)
        eqProcessor.setPan(pan)
        eqProcessor.setCrossfeed(enabled: crossfeedOn, strength: crossfeedStrength, type: crossfeedType)
    }

    func updateBand(index: Int, band: EQBand) {
        // Per-band edits are gated in the editor UI while comparison is active,
        // but defend the audio path too: don't let a stray slider drag desync
        // from the playing slot. Same guard for bypass — slot A holds a frozen
        // snapshot of the preset at bypass-entry, so editing while bypassed
        // would silently desync `currentPreset` from what unbypass will play.
        guard !isInComparisonMode, !isBypassed else { return }
        eqProcessor.updateBand(index: index, band: band)
        if isLiveEditing {
            if liveEditPreset?.bands.indices.contains(index) == true {
                liveEditPreset?.bands[index] = band
            }
        } else if var p = currentPreset, p.bands.indices.contains(index) {
            p.bands[index] = band
            currentPreset = p
        }
    }

    func setPreamp(_ dB: Float) {
        guard !isInComparisonMode, !isBypassed else { return }
        eqProcessor.setPreamp(dB: dB)
        if isLiveEditing {
            liveEditPreset?.preamp = dB
        } else if var p = currentPreset {
            p.preamp = dB
            currentPreset = p
        }
    }

    // MARK: - A/B comparison

    /// Load two presets into the EQ's slot mode. `matchGain*` are dB attenuations
    /// (≤ 0) from `LoudnessMatcher` so neither preset has a perceived loudness
    /// advantage. Caller must ensure both presets are fully hydrated snapshots.
    func loadComparisonSlots(
        presetA: EQPreset,
        presetB: EQPreset,
        matchGainA: Float,
        matchGainB: Float
    ) {
        // Comparison and bypass share the slot infrastructure. Starting a
        // comparison takes ownership: the previous bypass slots are about to
        // be overwritten with comparison presets, so clear the flag so
        // observers don't think bypass is still in effect.
        if isBypassed { isBypassed = false }
        let sr = activeSampleRate ?? 48_000
        eqProcessor.loadSlots(
            presetA: presetA,
            presetB: presetB,
            sampleRate: sr,
            extraGainDBA: matchGainA,
            extraGainDBB: matchGainB
        )
        isInComparisonMode = true
    }

    func setComparisonSlot(_ slot: EQProcessor.Slot) {
        guard isInComparisonMode else { return }
        eqProcessor.setActiveSlot(slot)
    }

    /// Briefly mute the output (post-cascade) so the comparison flow can hide
    /// the audible swap between trials. Caller schedules the unmute.
    func setComparisonMute(_ muted: Bool) {
        guard isInComparisonMode else { return }
        eqProcessor.setMute(muted)
    }

    /// Leave comparison mode and re-publish the engine's `currentPreset` so the
    /// cascades are coherent with whatever the rest of the UI thinks is selected.
    func exitComparisonMode() {
        guard isInComparisonMode else { return }
        eqProcessor.exitSlotMode()
        isInComparisonMode = false
        if let preset = effectivePreset {
            eqProcessor.configure(preset: preset, sampleRate: activeSampleRate ?? 48_000)
        }
    }

    // MARK: - Bypass (EQ ↔ Flat)

    /// Idempotently install the global ⌥B hotkey. Called from EQEngine.init
    /// so it operates on the real, persisted engine instance (not a transient
    /// `@StateObject` wrappedValue throwaway). The BypassHotkey holds a weak
    /// reference back to the engine — no retain cycle.
    func wireUpBypassHotkey() {
        guard bypassHotkey == nil else { return }
        bypassHotkey = BypassHotkey(engine: self)
    }

    /// Apply or remove the Flat-preset bypass while the engine keeps running.
    /// Uses the same A/B slot infrastructure as comparison mode so the swap
    /// is sample-accurate and loudness-matched: enters slot mode with the
    /// user's current preset in slot A and the bundled Flat preset in slot B,
    /// then selects slot B. Exit goes back through `apply(preset:)` so the
    /// cascades return to the regular single-preset path.
    ///
    /// No-op when the engine isn't running, when there's no current preset,
    /// or when an A/B comparison session is in progress — the comparison
    /// owns slot mode for the duration of the session.
    func setBypassed(_ on: Bool) {
        if on == isBypassed { return }
        if isInComparisonMode { return }
        if on {
            guard isRunning, let preset = effectivePreset else { return }
            let flat = EQPreset.flat
            let (gA, gB) = LoudnessMatcher.equalAttenuationsDB(presetA: preset, presetB: flat)
            eqProcessor.loadSlots(
                presetA: preset,
                presetB: flat,
                sampleRate: activeSampleRate ?? 48_000,
                extraGainDBA: gA,
                extraGainDBB: gB
            )
            eqProcessor.setActiveSlot(.b)
            isBypassed = true
        } else if let preset = effectivePreset {
            // apply(preset:) handles `exitSlotMode` + `configure` + flag reset.
            apply(preset: preset)
        } else {
            eqProcessor.exitSlotMode()
            isBypassed = false
        }
    }

    /// Sets Call Mode during active VoIP calls when using `flattenEQKeepPreamp`.
    /// Flattens all biquad bands to prevent echo cancellation ducking, but retains
    /// the active preset's preamp scalar.
    func setCallMode(active: Bool) {
        guard isRunning, let preset = effectivePreset else { return }
        if active {
            let flat = EQPreset.flat
            eqProcessor.loadSlots(
                presetA: preset,
                presetB: flat,
                sampleRate: activeSampleRate ?? 48_000,
                extraGainDBA: 0,
                extraGainDBB: preset.preamp
            )
            eqProcessor.setActiveSlot(.b)
            log.info("Call mode activated: flat EQ with preserved preamp (\(preset.preamp) dB)")
        } else {
            eqProcessor.exitSlotMode()
            apply(preset: preset)
            log.info("Call mode deactivated: restored preset \(preset.name, privacy: .public)")
        }
    }
}
