import Foundation
import Accelerate
import os

/// Owns L+R biquad cascades and a preamp scalar. The audio thread calls `process` on
/// every input callback; the main thread calls `configure`, `updateBand`, `setPreamp`
/// to publish parameter changes.
///
/// Parameter passing: pending coefficients live behind an `os_unfair_lock` that the
/// audio thread acquires with `trylock`. If contended (UI is mid-update), the audio
/// thread keeps using the previous coefficients for one callback — worst case ~10 ms
/// of latency on a slider drag, which is below the threshold of perception.
final class EQProcessor {
    static let sectionCount = 20

    private let cascadeL: BiquadCascade
    private let cascadeR: BiquadCascade

    private var lock = os_unfair_lock()
    /// Flat coefficient buffer: 5 doubles per section, contiguous (b0,b1,b2,a1,a2 × N).
    private var pendingCoefficients: [Double]
    private var coefficientsDirty: Bool = false
    private var pendingPreampLinear: Float = 1.0
    /// Snapshot of preamp the audio thread is currently using; mutated only there.
    private var preampLinear: Float = 1.0

    /// A/B slot mode: when non-empty, the audio thread reads coefficients and
    /// preamp from these per-slot buffers instead of the regular `pendingCoefficients`
    /// path. The main thread populates them via `loadSlots(...)` and flips the
    /// active slot via `setActiveSlot(...)`.
    private var slotCoefficients: [[Double]] = []
    private var slotPreampsLinear: [Float] = []
    private var pendingActiveSlot: Int = 0
    /// Sentinel −1 forces the audio thread to apply slot 0 on the first callback
    /// after `loadSlots(...)`, even though `pendingActiveSlot` is already 0.
    private var appliedActiveSlot: Int = -1

    /// Post-cascade output multiplier (0 = silent, 1 = normal). Used by the
    /// comparison flow to insert a brief silence around blind-trial slot swaps
    /// so the swap itself is inaudible. Applied AFTER the biquad cascades so
    /// the IIR delay lines keep running on real audio — unmute resumes
    /// artifact-free.
    private var pendingMuteLinear: Float = 1.0
    private var muteLinear: Float = 1.0

    private var pendingIsMono: Bool = false
    private var isMono: Bool = false
    private var pendingIsChannelSwap: Bool = false
    private var isChannelSwap: Bool = false
    private var pendingBalanceL: Float = 1.0
    private var pendingBalanceR: Float = 1.0
    private var balanceL: Float = 1.0
    private var balanceR: Float = 1.0
    private var pendingIsCrossfeed: Bool = false
    private var isCrossfeed: Bool = false
    private var pendingCrossfeedStrength: Float = 0.50
    private var crossfeedStrength: Float = 0.50
    private var pendingCrossfeedType: OutputSelectionPreferences.CrossfeedType = .bauer
    private var crossfeedType: OutputSelectionPreferences.CrossfeedType = .bauer
    private var crossfeedStateL: Float = 0.0
    private var crossfeedStateR: Float = 0.0

    // Pre-calculated coefficients & delays
    private var cachedCrossfeedAlphaBauer: Float = 0.0874
    private var cachedCrossfeedAlphaMeier: Float = 0.0815
    private var cachedCrossfeedAlphaChuMoy: Float = 0.0874
    private var cachedDelaySamplesBauer: Int = 13
    private var cachedDelaySamplesChuMoy: Int = 10

    // Pre-allocated circular ring buffers for ITD delay (128 elements, zero audio-thread allocation)
    private var crossfeedDelayL = [Float](repeating: 0, count: 128)
    private var crossfeedDelayR = [Float](repeating: 0, count: 128)
    private var crossfeedDelayIndex: Int = 0

    static let identityFlatCoefficients: [Double] = {
        var identity: [Double] = []
        identity.reserveCapacity(5 * EQProcessor.sectionCount)
        for _ in 0..<EQProcessor.sectionCount {
            let c = BiquadCoefficients.identity
            identity.append(contentsOf: [c.0, c.1, c.2, c.3, c.4])
        }
        return identity
    }()

    private(set) var sampleRate: Double = 48_000

    // Hangover-protected silence gate for the audio thread.
    // When input is digital silence, allows 30 blocks (~300 ms @ 512 frames)
    // for the IIR biquad resonant tails to ring down naturally to zero.
    // Once decayed, we flush denormals and bypass DSP processing completely
    // until non-zero audio arrives, eliminating 32 biquads per channel on silence.
    private var consecutiveSilentBlocks: Int = 0
    private let silentHangoverBlocks: Int = 30

    init() {
        // Build initial passthrough cascades so the audio thread can run even before the
        // first configure() call lands.
        let identityFlat = Self.identityFlatCoefficients
        self.cascadeL = BiquadCascade(sectionCount: EQProcessor.sectionCount, initialCoefficients: identityFlat)
        self.cascadeR = BiquadCascade(sectionCount: EQProcessor.sectionCount, initialCoefficients: identityFlat)
        self.pendingCoefficients = identityFlat
    }

    // MARK: - Main-thread API

    /// Configure all bands + preamp from a preset for the given sample rate. Coefficients
    /// are pushed atomically; the next audio callback will pick them up.
    func configure(preset: EQPreset, sampleRate: Double, enableEQ: Bool = true, enablePreamp: Bool = true) {
        self.sampleRate = sampleRate
        updateCrossfeedParameters(sampleRate: sampleRate)
        let flat = enableEQ ? Self.flatCoefficients(for: preset, sampleRate: sampleRate) : Self.identityFlatCoefficients
        let safePreamp = enablePreamp ? preset.preamp : 0.0
        publish(coefficients: flat, preampDB: safePreamp)
    }

    /// Recompute a single band's coefficients and republish. Cheap; called on slider drag.
    func updateBand(index: Int, band: EQBand) {
        guard (0..<EQProcessor.sectionCount).contains(index) else { return }
        os_unfair_lock_lock(&lock)
        let base = index * 5
        let c = BiquadCoefficients.make(type: band.type, frequency: band.frequency, gainDB: band.gain, q: band.q, sampleRate: sampleRate)
        pendingCoefficients[base + 0] = c.0
        pendingCoefficients[base + 1] = c.1
        pendingCoefficients[base + 2] = c.2
        pendingCoefficients[base + 3] = c.3
        pendingCoefficients[base + 4] = c.4
        coefficientsDirty = true
        os_unfair_lock_unlock(&lock)
    }

    func setPreamp(dB: Float) {
        // Preamp only ever attenuates; clamp to 0 dB ceiling to prevent digital clipping/blasts
        let safeDB = min(0.0, dB)
        let linear = pow(10.0, safeDB / 20.0)
        os_unfair_lock_lock(&lock)
        pendingPreampLinear = linear
        os_unfair_lock_unlock(&lock)
    }

    func setChannelRouting(isMono: Bool, isChannelSwap: Bool) {
        os_unfair_lock_lock(&lock)
        pendingIsMono = isMono
        pendingIsChannelSwap = isChannelSwap
        os_unfair_lock_unlock(&lock)
    }

    /// Sets stereo pan balance between -1.0 (full Left) and +1.0 (full Right). 0.0 is Center.
    func setPan(_ pan: Float) {
        let clamped = max(-1.0, min(1.0, pan))
        let l: Float
        let r: Float
        if abs(clamped) < 0.001 {
            l = 1.0
            r = 1.0
        } else if clamped < 0 {
            l = 1.0
            r = max(0.0, 1.0 + clamped)
        } else {
            l = max(0.0, 1.0 - clamped)
            r = 1.0
        }
        os_unfair_lock_lock(&lock)
        pendingBalanceL = l
        pendingBalanceR = r
        os_unfair_lock_unlock(&lock)
    }

    /// Sets headphone crossfeed state, strength (0.0 to 1.0), and algorithm type.
    func setCrossfeed(enabled: Bool, strength: Float, type: OutputSelectionPreferences.CrossfeedType = .bauer) {
        os_unfair_lock_lock(&lock)
        pendingIsCrossfeed = enabled
        pendingCrossfeedStrength = max(0.0, min(1.0, strength))
        pendingCrossfeedType = type
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Audio-thread entry

    /// Apply preamp + biquad cascades in place on left/right Float32 buffers. Picks up
    /// any pending parameter changes via `trylock` so the audio thread never blocks.
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        if os_unfair_lock_trylock(&lock) {
            if !slotCoefficients.isEmpty {
                // A/B slot mode: switch coefficients + preamp if the active slot
                // changed (or on first apply after loadSlots, signalled by the −1
                // sentinel in appliedActiveSlot). The IIR delay line is preserved
                // across the swap so the transition is click-free for non-pathological
                // preset pairs — same property the editor's preset-switch already relies on.
                if pendingActiveSlot != appliedActiveSlot {
                    if pendingActiveSlot >= 0 && pendingActiveSlot < slotCoefficients.count {
                        let coeffs = slotCoefficients[pendingActiveSlot]
                        cascadeL.setCoefficients(coeffs)
                        cascadeR.setCoefficients(coeffs)
                        appliedActiveSlot = pendingActiveSlot
                    }
                }
                if pendingActiveSlot >= 0 && pendingActiveSlot < slotPreampsLinear.count {
                    preampLinear = slotPreampsLinear[pendingActiveSlot]
                }
                coefficientsDirty = false
            } else {
                if coefficientsDirty {
                    cascadeL.setCoefficients(pendingCoefficients)
                    cascadeR.setCoefficients(pendingCoefficients)
                    coefficientsDirty = false
                }
                preampLinear = pendingPreampLinear
            }
            muteLinear = pendingMuteLinear
            isMono = pendingIsMono
            isChannelSwap = pendingIsChannelSwap
            balanceL = pendingBalanceL
            balanceR = pendingBalanceR
            isCrossfeed = pendingIsCrossfeed
            crossfeedStrength = pendingCrossfeedStrength
            crossfeedType = pendingCrossfeedType
            os_unfair_lock_unlock(&lock)
        }

        var peakL: Float = 0
        var peakR: Float = 0
        vDSP_maxmgv(left, 1, &peakL, vDSP_Length(frames))
        vDSP_maxmgv(right, 1, &peakR, vDSP_Length(frames))
        let isSilent = max(peakL, peakR) < 1e-7

        if isSilent {
            if consecutiveSilentBlocks < silentHangoverBlocks {
                consecutiveSilentBlocks += 1
                var gain = preampLinear
                if gain != 1.0 {
                    vDSP_vsmul(left, 1, &gain, left, 1, vDSP_Length(frames))
                    vDSP_vsmul(right, 1, &gain, right, 1, vDSP_Length(frames))
                }
                cascadeL.process(left, frames: frames)
                cascadeR.process(right, frames: frames)

                if isChannelSwap {
                    for i in 0..<frames {
                        let tmp = left[i]
                        left[i] = right[i]
                        right[i] = tmp
                    }
                }
                applyCrossfeed(left: left, right: right, frames: frames)
                if isMono {
                    vDSP_vadd(left, 1, right, 1, left, 1, vDSP_Length(frames))
                    var half: Float = 0.5
                    vDSP_vsmul(left, 1, &half, left, 1, vDSP_Length(frames))
                    memcpy(right, left, frames * MemoryLayout<Float>.size)
                }

                var outL = muteLinear * balanceL
                var outR = muteLinear * balanceR
                if outL != 1.0 {
                    vDSP_vsmul(left, 1, &outL, left, 1, vDSP_Length(frames))
                }
                if outR != 1.0 {
                    vDSP_vsmul(right, 1, &outR, right, 1, vDSP_Length(frames))
                }
                if consecutiveSilentBlocks == silentHangoverBlocks {
                    cascadeL.reset()
                    cascadeR.reset()
                    resetCrossfeed()
                }
            } else {
                // Steady-state silence: input is 0 and delay lines are 0.
                // Left and right are already 0 from the tap. Skip biquad cascade completely.
                return
            }
        } else {
            consecutiveSilentBlocks = 0
            var gain = preampLinear
            if gain != 1.0 {
                vDSP_vsmul(left, 1, &gain, left, 1, vDSP_Length(frames))
                vDSP_vsmul(right, 1, &gain, right, 1, vDSP_Length(frames))
            }
            cascadeL.process(left, frames: frames)
            cascadeR.process(right, frames: frames)

            if isChannelSwap {
                for i in 0..<frames {
                    let tmp = left[i]
                    left[i] = right[i]
                    right[i] = tmp
                }
            }
            applyCrossfeed(left: left, right: right, frames: frames)
            if isMono {
                vDSP_vadd(left, 1, right, 1, left, 1, vDSP_Length(frames))
                var half: Float = 0.5
                vDSP_vsmul(left, 1, &half, left, 1, vDSP_Length(frames))
                memcpy(right, left, frames * MemoryLayout<Float>.size)
            }

            // Post-cascade mute & stereo pan. Scaling here (rather than zeroing the pre-cascade
            // gain) means the IIR delay lines keep running on real audio, so unmute
            // is glitch-free — the cascades have been computing as usual the whole time.
            var outL = muteLinear * balanceL
            var outR = muteLinear * balanceR
            if outL != 1.0 {
                vDSP_vsmul(left, 1, &outL, left, 1, vDSP_Length(frames))
            }
            if outR != 1.0 {
                vDSP_vsmul(right, 1, &outR, right, 1, vDSP_Length(frames))
            }
        }
    }

    // MARK: - Helpers

    func reset() {
        os_unfair_lock_lock(&lock)
        cascadeL.reset()
        cascadeR.reset()
        resetCrossfeed()
        consecutiveSilentBlocks = 0
        os_unfair_lock_unlock(&lock)
    }

    private func publish(coefficients: [Double], preampDB: Float) {
        // Preamp only ever attenuates; clamp to 0 dB ceiling to prevent digital clipping/blasts
        let safeDB = min(0.0, preampDB)
        let linear = pow(10.0, safeDB / 20.0)
        os_unfair_lock_lock(&lock)
        pendingCoefficients = coefficients
        coefficientsDirty = true
        pendingPreampLinear = linear
        // Atomically exit slot mode (comparison/bypass) if active so coefficients
        // and preamp switch simultaneously with zero intermediate states
        slotCoefficients = []
        slotPreampsLinear = []
        pendingActiveSlot = 0
        appliedActiveSlot = -1
        pendingMuteLinear = 1.0
        consecutiveSilentBlocks = 0
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - A/B comparison slot mode

    enum Slot: Int { case a = 0, b = 1 }

    /// True when `loadSlots(...)` has been called and `exitSlotMode()` has not.
    var isInSlotMode: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return !slotCoefficients.isEmpty
    }

    /// Pre-compute both presets' coefficients on the main thread and stash them
    /// behind the lock. `extraGainDB*` is folded into each slot's preamp so the
    /// audio-thread switch is a single scalar copy.
    func loadSlots(
        presetA: EQPreset, presetB: EQPreset,
        sampleRate: Double,
        extraGainDBA: Float, extraGainDBB: Float
    ) {
        self.sampleRate = sampleRate
        updateCrossfeedParameters(sampleRate: sampleRate)
        let coeffA = Self.flatCoefficients(for: presetA, sampleRate: sampleRate)
        let coeffB = Self.flatCoefficients(for: presetB, sampleRate: sampleRate)
        let safePreampA = min(0.0, presetA.preamp + extraGainDBA)
        let safePreampB = min(0.0, presetB.preamp + extraGainDBB)
        let preampA = pow(10.0, safePreampA / 20.0)
        let preampB = pow(10.0, safePreampB / 20.0)

        os_unfair_lock_lock(&lock)
        slotCoefficients = [coeffA, coeffB]
        slotPreampsLinear = [preampA, preampB]
        pendingActiveSlot = 0
        appliedActiveSlot = -1   // force the audio thread to apply slot 0 next callback
        coefficientsDirty = false // suppress any stale regular-path publish
        os_unfair_lock_unlock(&lock)
    }

    /// Flip the active slot. Audio thread picks it up on the next callback
    /// (worst case ~one buffer of latency, ≈10 ms at 48 kHz / 512 frames).
    func setActiveSlot(_ slot: Slot) {
        os_unfair_lock_lock(&lock)
        pendingActiveSlot = slot.rawValue
        os_unfair_lock_unlock(&lock)
    }

    /// Leave slot mode. The cascades retain whichever slot was last applied
    /// until the engine publishes a new preset via `configure(...)`. Callers
    /// should immediately follow this with `configure(...)` to put the engine
    /// back into a coherent "single-preset" state.
    func exitSlotMode() {
        os_unfair_lock_lock(&lock)
        slotCoefficients = []
        slotPreampsLinear = []
        pendingActiveSlot = 0
        appliedActiveSlot = -1
        // Defensive: if a comparison session was mid-trial when something
        // exited slot mode externally, unmute so we don't leave the user with
        // silence.
        pendingMuteLinear = 1.0
        os_unfair_lock_unlock(&lock)
    }

    /// Dynamically update live preamp gain without touching active filter bands or recreating slots.
    func updateLivePreamp(dB: Float) {
        let safeDB = min(0.0, dB)
        let linear = pow(10.0, safeDB / 20.0)
        os_unfair_lock_lock(&lock)
        pendingPreampLinear = linear
        if !slotPreampsLinear.isEmpty && pendingActiveSlot >= 0 && pendingActiveSlot < slotPreampsLinear.count {
            // Also update active slot if slot mode is active
            slotPreampsLinear[pendingActiveSlot] = linear
        }
        os_unfair_lock_unlock(&lock)
    }

    /// Set post-cascade mute. `muted = true` produces silence on the next
    /// audio callback (worst-case ~one buffer of latency); `false` resumes.
    func setMute(_ muted: Bool) {
        os_unfair_lock_lock(&lock)
        pendingMuteLinear = muted ? 0.0 : 1.0
        os_unfair_lock_unlock(&lock)
    }

    /// Build the flat coefficient buffer the cascade expects, padding short
    /// presets with identity sections. Pure compute, no lock.
    private static func flatCoefficients(for preset: EQPreset, sampleRate: Double) -> [Double] {
        var flat: [Double] = []
        flat.reserveCapacity(5 * sectionCount)
        for i in 0..<sectionCount {
            let c: (Double, Double, Double, Double, Double)
            if i < preset.bands.count {
                let b = preset.bands[i]
                c = BiquadCoefficients.make(type: b.type, frequency: b.frequency, gainDB: b.gain, q: b.q, sampleRate: sampleRate)
            } else {
                c = BiquadCoefficients.identity
            }
            flat.append(contentsOf: [c.0, c.1, c.2, c.3, c.4])
        }
        return flat
    }

    private func resetCrossfeed() {
        crossfeedStateL = 0.0
        crossfeedStateR = 0.0
        for i in 0..<128 {
            crossfeedDelayL[i] = 0.0
            crossfeedDelayR[i] = 0.0
        }
        crossfeedDelayIndex = 0
    }

    private func updateCrossfeedParameters(sampleRate: Double) {
        let sr = Float(max(8000.0, sampleRate))
        cachedCrossfeedAlphaBauer = 1.0 - exp(-2.0 * .pi * 700.0 / sr)
        cachedCrossfeedAlphaMeier = 1.0 - exp(-2.0 * .pi * 650.0 / sr)
        cachedCrossfeedAlphaChuMoy = 1.0 - exp(-2.0 * .pi * 700.0 / sr)

        cachedDelaySamplesBauer = min(120, max(1, Int(round(0.000270 * sr))))
        cachedDelaySamplesChuMoy = min(120, max(1, Int(round(0.000200 * sr))))
    }

    private func applyCrossfeed(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        guard isCrossfeed && !isMono && crossfeedStrength > 0.001 else { return }

        switch crossfeedType {
        case .bauer:
            let alpha = cachedCrossfeedAlphaBauer
            let k: Float = crossfeedStrength * 0.35
            let directGain: Float = 1.0 - (k * 0.5)
            let delaySamples = cachedDelaySamplesBauer
            var stateL = crossfeedStateL
            var stateR = crossfeedStateR
            var dIdx = crossfeedDelayIndex

            for i in 0..<frames {
                let inL = left[i]
                let inR = right[i]

                stateL += alpha * (inL - stateL)
                stateR += alpha * (inR - stateR)

                crossfeedDelayL[dIdx] = stateL
                crossfeedDelayR[dIdx] = stateR

                let readIdx = (dIdx - delaySamples) & 127
                let delayedL = crossfeedDelayL[readIdx]
                let delayedR = crossfeedDelayR[readIdx]

                left[i] = directGain * inL + k * delayedR
                right[i] = directGain * inR + k * delayedL

                dIdx = (dIdx + 1) & 127
            }
            crossfeedStateL = stateL
            crossfeedStateR = stateR
            crossfeedDelayIndex = dIdx

        case .meier:
            // Jan Meier Corda: frequency-dependent crossfeed without delay,
            // with complementary shelving to preserve high-frequency air and prevent low-end summing bloat.
            let alpha = cachedCrossfeedAlphaMeier
            let k: Float = crossfeedStrength * 0.38
            let shelfComp: Float = k * 0.40
            var stateL = crossfeedStateL
            var stateR = crossfeedStateR

            for i in 0..<frames {
                let inL = left[i]
                let inR = right[i]

                stateL += alpha * (inL - stateL)
                stateR += alpha * (inR - stateR)

                let directL = inL - (shelfComp * stateL)
                let directR = inR - (shelfComp * stateR)

                left[i] = directL + (k * stateR)
                right[i] = directR + (k * stateL)
            }
            crossfeedStateL = stateL
            crossfeedStateR = stateR

        case .chuMoy:
            // Chu Moy / Linkwitz analog RC network emulation
            let alpha = cachedCrossfeedAlphaChuMoy
            let k: Float = crossfeedStrength * 0.32
            let directGain: Float = 1.0 - (k * 0.4)
            let delaySamples = cachedDelaySamplesChuMoy
            var stateL = crossfeedStateL
            var stateR = crossfeedStateR
            var dIdx = crossfeedDelayIndex

            for i in 0..<frames {
                let inL = left[i]
                let inR = right[i]

                stateL += alpha * (inL - stateL)
                stateR += alpha * (inR - stateR)

                crossfeedDelayL[dIdx] = stateL
                crossfeedDelayR[dIdx] = stateR

                let readIdx = (dIdx - delaySamples) & 127
                let delayedL = crossfeedDelayL[readIdx]
                let delayedR = crossfeedDelayR[readIdx]

                left[i] = directGain * inL + k * delayedR
                right[i] = directGain * inR + k * delayedL

                dIdx = (dIdx + 1) & 127
            }
            crossfeedStateL = stateL
            crossfeedStateR = stateR
            crossfeedDelayIndex = dIdx
        }
    }
}
