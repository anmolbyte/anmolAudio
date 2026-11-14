import SwiftUI
import AppKit

/// Clean audio mark for anmolAudio. Uses standard SF Symbols rather than
/// cartoon faces/logos for a sleek, native macOS utility feel.

struct anmolAudioMark: View {
    var face: Bool = false
    var filled: Bool = true
    var primary: Color = .accentColor
    var accent: Color = .secondary

    var body: some View {
        Image(systemName: filled ? "waveform" : "waveform.slash")
            .resizable()
            .scaledToFit()
            .foregroundStyle(primary)
            .padding(4)
    }
}

extension anmolAudioMark {
    /// Standalone speaker glyph mirroring the output volume. Absolutely no logo or brand mark.
    @MainActor
    static func statusBarVolumeImage(
        filled: Bool,
        volume: Float,
        isMuted: Bool,
        pointSize: CGFloat = 18
    ) -> NSImage {
        let symbol: String = switch (isMuted, filled) {
        case (true, true):   "speaker.slash.fill"
        case (true, false):  "speaker.slash"
        case (false, true):  "speaker.wave.3.fill"
        case (false, false): "speaker.wave.3"
        }
        let fixedWidth: CGFloat = 24
        let renderer = ImageRenderer(
            content: Image(systemName: symbol, variableValue: isMuted ? nil : Double(volume))
                .font(.system(size: pointSize * 0.8))
                .foregroundStyle(.black)
                .frame(width: fixedWidth, height: pointSize, alignment: .center)
        )
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2.0
        if let image = renderer.nsImage {
            image.isTemplate = true
            return image
        }
        let targetSize = NSSize(width: fixedWidth, height: pointSize)
        let config = NSImage.SymbolConfiguration(pointSize: pointSize * 0.8, weight: .regular)
        if let base = NSImage(systemSymbolName: isMuted ? "speaker.slash" : "speaker.wave.3", accessibilityDescription: "Volume")?.withSymbolConfiguration(config) {
            let canvas = NSImage(size: targetSize, flipped: false) { rect in
                let origin = NSPoint(
                    x: (rect.width - base.size.width) / 2.0,
                    y: (rect.height - base.size.height) / 2.0
                )
                base.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1.0)
                return true
            }
            canvas.isTemplate = true
            return canvas
        }
        let fallback = NSImage(size: targetSize)
        fallback.isTemplate = true
        return fallback
    }

    @MainActor
    static func statusBarImage(filled: Bool, pointSize: CGFloat = 18) -> NSImage {
        statusBarVolumeImage(filled: filled, volume: 1.0, isMuted: false, pointSize: pointSize)
    }
}
