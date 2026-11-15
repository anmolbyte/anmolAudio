import SwiftUI

/// An EarTrumpet-style sleek line slider matching the app volume sliders:
/// - 4 pt thin track with 15% opacity
/// - 4 pt fill track with 30% opacity
/// - 4x14 vertical capsule thumb
/// - Support for unipolar and bipolar (center zero) ranges
/// - Optional magnetic notches and step increments
/// - Full support for Double and Float bindings
/// - Adapts smoothly to .controlSize(.mini)
struct SleekSlider: View {
    private let getVal: () -> Double
    private let setVal: (Double) -> Void
    let range: ClosedRange<Double>
    let step: Double?
    let notch: Double?
    let isBipolar: Bool
    let isMuted: Bool
    var customThumbHeight: CGFloat? = nil
    var customTrackHeight: CGFloat? = nil
    let onEditingChanged: ((Bool) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @State private var isDragging: Bool = false
    @State private var hasBrokenThroughNotch: Bool = false

    init(
        value: Binding<Double>,
        in range: ClosedRange<Double> = 0.0...1.0,
        step: Double? = nil,
        notch: Double? = nil,
        isBipolar: Bool = false,
        isMuted: Bool = false,
        thumbHeight: CGFloat? = nil,
        trackHeight: CGFloat? = nil,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self.getVal = { value.wrappedValue }
        self.setVal = { value.wrappedValue = $0 }
        self.range = range
        self.step = step
        self.notch = notch
        self.isBipolar = isBipolar
        self.isMuted = isMuted
        self.customThumbHeight = thumbHeight
        self.customTrackHeight = trackHeight
        self.onEditingChanged = onEditingChanged
    }

    init(
        value: Binding<Float>,
        in range: ClosedRange<Float> = 0.0...1.0,
        step: Float? = nil,
        notch: Float? = nil,
        isBipolar: Bool = false,
        isMuted: Bool = false,
        thumbHeight: CGFloat? = nil,
        trackHeight: CGFloat? = nil,
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self.getVal = { Double(value.wrappedValue) }
        self.setVal = { value.wrappedValue = Float($0) }
        self.range = Double(range.lowerBound)...Double(range.upperBound)
        self.step = step.map { Double($0) }
        self.notch = notch.map { Double($0) }
        self.isBipolar = isBipolar
        self.isMuted = isMuted
        self.customThumbHeight = thumbHeight
        self.customTrackHeight = trackHeight
        self.onEditingChanged = onEditingChanged
    }

    private var effectiveTrackHeight: CGFloat {
        if let h = customTrackHeight { return h }
        return controlSize == .mini ? 3 : 4
    }

    private var effectiveThumbHeight: CGFloat {
        if let h = customThumbHeight { return h }
        return controlSize == .mini ? 11 : 14
    }

    private var effectiveFrameHeight: CGFloat {
        return controlSize == .mini ? 16 : 20
    }

    var body: some View {
        GeometryReader { geometry in
            let width = max(4, geometry.size.width)
            let height = geometry.size.height
            let curVal = max(range.lowerBound, min(range.upperBound, getVal()))
            let span = max(0.00001, range.upperBound - range.lowerBound)
            let fraction = CGFloat((curVal - range.lowerBound) / span)
            let trackSpan = max(1, width - 4)
            let thumbX = 2 + fraction * trackSpan
            let trackH = effectiveTrackHeight
            let thumbH = effectiveThumbHeight

            ZStack(alignment: .leading) {
                // 1. Background Track Line (EarTrumpet sleek line)
                Capsule()
                    .fill(Color.primary.opacity(0.15))
                    .frame(height: trackH)

                // 2. Bipolar center or notch dividers & Fill
                if isBipolar {
                    let zeroFrac = CGFloat(max(0, min(1, (0.0 - range.lowerBound) / span)))
                    let zeroX = 2 + zeroFrac * trackSpan
                    Rectangle()
                        .fill(Color.primary.opacity(0.35))
                        .frame(width: 1.5, height: thumbH * 0.55)
                        .position(x: zeroX, y: height / 2)

                    if !isMuted {
                        let fillW = abs(thumbX - zeroX)
                        if fillW > 0.5 {
                            let fillX = min(thumbX, zeroX) + fillW / 2
                            Capsule()
                                .fill(Color.primary.opacity(0.30))
                                .frame(width: fillW, height: trackH)
                                .position(x: fillX, y: height / 2)
                        }
                    }
                } else {
                    if let n = notch {
                        let notchFrac = CGFloat(max(0, min(1, (n - range.lowerBound) / span)))
                        let notchX = 2 + notchFrac * trackSpan
                        Rectangle()
                            .fill(Color.primary.opacity(0.35))
                            .frame(width: 1.5, height: thumbH * 0.55)
                            .position(x: notchX, y: height / 2)
                    }

                    if !isMuted && thumbX > 0.5 {
                        Capsule()
                            .fill(Color.primary.opacity(0.30))
                            .frame(width: thumbX, height: trackH)
                            .position(x: thumbX / 2, y: height / 2)
                    }
                }

                // 3. EarTrumpet Vertical Pill Thumb (Flat, no shadow)
                Capsule()
                    .fill(Color.primary)
                    .frame(width: 4, height: thumbH)
                    .position(x: thumbX, y: height / 2)
            }
            .frame(height: height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled else { return }
                        if !isDragging {
                            isDragging = true
                            hasBrokenThroughNotch = false
                            onEditingChanged?(true)
                        }
                        updateValue(location: gesture.location.x, trackWidth: width)
                    }
                    .onEnded { _ in
                        guard isEnabled else { return }
                        isDragging = false
                        hasBrokenThroughNotch = false
                        onEditingChanged?(false)
                    }
            )
        }
        .frame(height: effectiveFrameHeight)
        .opacity(isEnabled ? 1.0 : 0.4)
    }

    private func updateValue(location: CGFloat, trackWidth: CGFloat) {
        let trackSpan = max(1, trackWidth - 4)
        let clampedX = max(0, min(trackSpan, location - 2))
        let fraction = Double(clampedX / trackSpan)
        let span = range.upperBound - range.lowerBound
        var raw = range.lowerBound + fraction * span

        if let n = notch {
            let snapRange = 0.03 * span
            if abs(raw - n) < snapRange {
                if !hasBrokenThroughNotch {
                    raw = n
                    setVal(raw)
                    return
                }
            } else {
                hasBrokenThroughNotch = true
            }
        }

        if let st = step, st > 0 {
            raw = range.lowerBound + (round((raw - range.lowerBound) / st) * st)
        }

        let finalVal = max(range.lowerBound, min(range.upperBound, raw))
        setVal(finalVal)
    }
}
