import SwiftUI
import AppKit

struct AppIconView: View {
    let bundleID: String
    var size: CGFloat = 24

    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
            } else {
                Image(systemName: "app.fill")
                    .resizable()
                    .foregroundStyle(.tertiary)
            }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
        .onAppear {
            if icon == nil, let cached = AudioProcessInfo.cachedIcon(forBundleID: bundleID) {
                icon = cached
            }
        }
        .task(id: bundleID) {
            if icon == nil {
                if let cached = AudioProcessInfo.cachedIcon(forBundleID: bundleID) {
                    self.icon = cached
                } else {
                    let resolved = await AudioProcessInfo.iconAsync(forBundleID: bundleID)
                    if !Task.isCancelled {
                        self.icon = resolved
                    }
                }
            }
        }
    }
}
