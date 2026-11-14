import AppKit
import SwiftUI

/// Catalog-enabled built-ins first, then the user's own presets.
@MainActor
func visiblePresets(catalog: PresetCatalog, store: PresetStore) -> [EQPreset] {
    catalog.enabledPresets + store.presets
}

/// True when a preset is one anmolAudio owns rather than the user: the bundled
/// Flat preset, or a preset the catalog is vending. Those are read-only — the
/// editor's Tweak… flow is how you get an editable copy.
@MainActor
func isReadOnlyPreset(_ preset: EQPreset, catalog: PresetCatalog, store: PresetStore) -> Bool {
    if store.isBundledFlat(preset) || preset.id == EQPreset.clarityBoostID { return true }
    guard catalog.isBuiltIn(preset.id) else { return false }
    return !store.presets.contains { $0.id == preset.id }
}

/// Resolves the effective preset for a device, taking into account closed-lid (clamshell) mode
/// for built-in speakers when enabled, and normal per-device preset memory otherwise.
@MainActor
func resolvedPreset(
    for device: AudioDevice?,
    isLidClosed: Bool,
    outputPreferences: OutputSelectionPreferences,
    presetCatalog: PresetCatalog,
    presetStore: PresetStore,
    devicePresetMemory: DevicePresetMemory
) -> EQPreset? {
    guard let device else { return nil }
    let visible = visiblePresets(catalog: presetCatalog, store: presetStore)

    // Base preset chosen by the user for this device
    let basePreset: EQPreset = {
        if let lastID = devicePresetMemory.lastPresetID(for: device.uid),
           lastID != EQPreset.clarityBoostID,
           let preset = visible.first(where: { $0.id == lastID }) {
            return preset
        }
        if let macbookPreset = visible.first(where: { $0.name.localizedCaseInsensitiveContains("Macbook") }) {
            return macbookPreset
        }
        if let flat = visible.first(where: { $0.id == EQPreset.flatID }) {
            return flat
        }
        return visible.first ?? EQPreset.flat
    }()

    // Clamshell mode check: strictly for built-in speakers when the lid is closed
    if (device.transportType == .builtIn || device.uid == "BuiltInSpeakerDevice") && isLidClosed && outputPreferences.isClosedLidEQEnabled(for: device.uid) {
        let mode = outputPreferences.closedLidEQMode(for: device.uid)
        let resolvedAddon = {
            basePreset.applyingClarityBoostAddon(
                treble: outputPreferences.clarityTrebleGain(for: device.uid),
                boxiness: outputPreferences.clarityBoxinessGain(for: device.uid),
                presence: outputPreferences.clarityPresenceGain(for: device.uid),
                preamp: outputPreferences.clarityPreampDelta(for: device.uid)
            )
        }
        switch mode {
        case .clarityBoost:
            // Addon on top of the original equalizer
            return resolvedAddon()
        case .custom:
            // Standalone custom preset
            if let customID = outputPreferences.closedLidCustomPresetID(for: device.uid),
               let custom = visible.first(where: { $0.id == customID }) {
                return custom
            }
            return resolvedAddon()
        }
    }

    // Normal device preset recall (lid open or closed-lid EQ disabled)
    return basePreset
}

/// Build the dropdown's row list: built-ins (catalog + bundled Flat) above a
/// separator, user presets below, alphabetical within each section. Shared by
/// the editor and the menu bar so both dropdowns look the same.
@MainActor
func sortedPresetItems(
    presets: [EQPreset],
    catalog: PresetCatalog,
    store: PresetStore
) -> [FixedWidthPopUp.Item] {
    var builtIns: [EQPreset] = []
    var customs: [EQPreset] = []
    for preset in presets {
        if isReadOnlyPreset(preset, catalog: catalog, store: store) {
            builtIns.append(preset)
        } else {
            customs.append(preset)
        }
    }
    let byName: (EQPreset, EQPreset) -> Bool = {
        $0.menuLabel.localizedCaseInsensitiveCompare($1.menuLabel) == .orderedAscending
    }
    builtIns.sort(by: byName)
    customs.sort(by: byName)

    var items: [FixedWidthPopUp.Item] = builtIns.map {
        .init(id: $0.id.uuidString, title: $0.menuLabel)
    }
    if !builtIns.isEmpty && !customs.isEmpty {
        items.append(.init(id: "__anmolAudio_section_divider__", title: "", isSeparator: true))
    }
    items.append(contentsOf: customs.map {
        .init(id: $0.id.uuidString, title: $0.menuLabel)
    })
    return items
}

extension EQPreset {
    /// Display label used in preset dropdowns: name plus a disambiguating
    /// source suffix for catalog entries.
    var menuLabel: String {
        let suffix = sourceSuffix
        guard !suffix.isEmpty else { return name }
        if name.lowercased().hasSuffix(suffix.lowercased()) {
            return name
        }
        return "\(name) · \(suffix)"
    }

    /// Short disambiguating tag from `source`. anmolAudio's own user presets get
    /// no suffix; catalog entries surface their measurer/rig.
    var sourceSuffix: String {
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("anmolAudio") == .orderedSame || trimmed.caseInsensitiveCompare("Lurar") == .orderedSame {
            return ""
        }
        return trimmed
    }
}

/// NSPopUpButton wrapper used wherever we need a fixed-width preset/device
/// dropdown — SwiftUI's `Picker` ignores `.frame(width:)`.
struct FixedWidthPopUp: NSViewRepresentable {
    struct Item: Hashable {
        let id: String
        let title: String
        let isSeparator: Bool
        let isEnabled: Bool

        init(id: String, title: String, isSeparator: Bool = false, isEnabled: Bool = true) {
            self.id = id
            self.title = title
            self.isSeparator = isSeparator
            self.isEnabled = isEnabled
        }
    }

    /// Trailing menu entries that trigger a callback instead of changing the
    /// selection. Rendered below a separator at the bottom of the dropdown.
    final class Action: NSObject {
        let id: String
        let title: String
        init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    let width: CGFloat
    @Binding var selection: String
    let items: [Item]
    var actions: [Action] = []
    var onAction: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: width, height: 24), pullsDown: false)
        button.controlSize = .regular
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        // NSPopUpButton.addItem(withTitle:) silently drops items whose title
        // already exists in the menu (documented dedup). We populate via
        // menu.addItem directly to keep duplicate-name presets clickable, which
        // also means we own item enablement instead of leaning on the
        // autoenables-via-validateMenuItem heuristic.
        button.autoenablesItems = false
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self

        // Signature includes item titles, enablement, and action titles so toggling
        // actions on/off or enabling/disabling items rebuilds the menu. Separator items
        // are serialized to a sentinel so they participate in the comparison.
        var signature = items.map { $0.isSeparator ? "__sep__" : "\($0.title)_\($0.isEnabled)" }
        if !actions.isEmpty {
            signature.append("__sep__")
            signature.append(contentsOf: actions.map { "\($0.title)_true" })
        }
        let existing = button.itemArray.map { item in
            item.isSeparatorItem ? "__sep__" : "\(item.title)_\(item.isEnabled)"
        }
        if signature != existing {
            // Do not wipe out menu if user is actively interacting with it
            if button.cell?.isHighlighted == true {
                return
            }
            button.removeAllItems()
            for item in items {
                if item.isSeparator {
                    button.menu?.addItem(.separator())
                    continue
                }
                let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
                menuItem.representedObject = item.id
                menuItem.isEnabled = item.isEnabled
                button.menu?.addItem(menuItem)
            }
            if !actions.isEmpty {
                button.menu?.addItem(.separator())
                for action in actions {
                    let menuItem = NSMenuItem(title: action.title, action: nil, keyEquivalent: "")
                    menuItem.representedObject = action
                    menuItem.isEnabled = true
                    button.menu?.addItem(menuItem)
                }
            }
        }
        if let index = items.firstIndex(where: { !$0.isSeparator && $0.id == selection }) {
            if button.indexOfSelectedItem != index {
                button.selectItem(at: index)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }

    final class Coordinator: NSObject {
        var parent: FixedWidthPopUp
        init(_ parent: FixedWidthPopUp) { self.parent = parent }

        @objc func selectionChanged(_ sender: NSPopUpButton) {
            guard let represented = sender.selectedItem?.representedObject else { return }
            if let action = represented as? Action {
                // Restore the visible selection so the action title doesn't
                // stick as the displayed value.
                if let index = parent.items.firstIndex(where: { !$0.isSeparator && $0.id == parent.selection }) {
                    sender.selectItem(at: index)
                }
                parent.onAction?(action.id)
            } else if let id = represented as? String {
                parent.selection = id
            }
        }
    }
}
