import AppKit
import SwiftUI
import Observation

enum MosaicSettingsTab: String, CaseIterable, Hashable, Sendable {
	case general, profiles, links, extensions, ai, advanced

	var metadata: (title: String, symbol: String) {
		switch self {
			case .general: ("General", "gearshape")
			case .profiles: ("Profiles", "person")
			case .links: ("Links", "macwindow.on.rectangle")
			case .extensions: ("Extensions", "puzzlepiece.extension")
			case .ai: ("AI", "sparkles")
			case .advanced: ("Advanced", "slider.horizontal.3")
		}
	}

	var toolbarID: NSToolbarItem.Identifier {
		NSToolbarItem.Identifier(rawValue)
	}
}

@MainActor @Observable
final class MosaicSettingsSelection {
	var tab: MosaicSettingsTab = .general
}

@MainActor
final class MosaicSettingsWindowController: NSWindowController, NSToolbarDelegate {
	private static let defaultFrame = NSRect(x: 0, y: 0, width: 684, height: 650)
	private static let toolbarIdentifiers = MosaicSettingsTab.allCases.map(\.toolbarID)
	private let selection = MosaicSettingsSelection()

	init(
		store: BrowserStore,
		adblockManager: AdblockManager,
		extensionManager: ExtensionManager,
		mcpController: MCPBridgeController
	) {
		let window = NSWindow(
			contentRect: Self.defaultFrame,
			styleMask: [.titled, .closable, .miniaturizable, .resizable],
			backing: .buffered,
			defer: false
		)
		window.minSize = NSSize(width: 620, height: 460)
		window.isReleasedWhenClosed = false
		window.toolbarStyle = .preference
		super.init(window: window)

		let toolbar = NSToolbar(identifier: NSToolbar.Identifier("MosaicSettingsToolbar"))
		toolbar.displayMode = .iconAndLabel
		toolbar.allowsUserCustomization = false
		toolbar.autosavesConfiguration = false
		toolbar.delegate = self
		window.toolbar = toolbar
		selectTab(selection.tab)

		let hosting = NSHostingController(
			rootView: MosaicSettingsView(
				store: store,
				adblockManager: adblockManager,
				extensionManager: extensionManager,
				mcpController: mcpController,
				selection: selection
			)
		)
		hosting.sizingOptions = []
		window.contentViewController = hosting
		window.setFrame(Self.defaultFrame, display: false)
		window.restoreAutosavedFrame(named: "MosaicSettingsWindow")
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func show(tab: MosaicSettingsTab? = nil) {
		if let tab {
			selectTab(tab)
		}
		present()
	}

	func selectTab(_ tab: MosaicSettingsTab) {
		selection.tab = tab
		window?.title = tab.metadata.title
		window?.toolbar?.selectedItemIdentifier = tab.toolbarID
	}

	@objc private func selectTabFromToolbar(_ sender: NSToolbarItem) {
		if let tab = MosaicSettingsTab(rawValue: sender.itemIdentifier.rawValue) {
			selectTab(tab)
		}
	}

	func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
		Self.toolbarIdentifiers
	}

	func toolbarAllowedItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
		Self.toolbarIdentifiers
	}

	func toolbarSelectableItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
		Self.toolbarIdentifiers
	}

	func toolbar(_: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar _: Bool) -> NSToolbarItem? {
		guard let tab = MosaicSettingsTab(rawValue: itemIdentifier.rawValue) else { return nil }
		let item = NSToolbarItem(itemIdentifier: itemIdentifier)
		item.label = tab.metadata.title
		item.paletteLabel = tab.metadata.title
		item.image = NSImage(systemSymbolName: tab.metadata.symbol, accessibilityDescription: tab.metadata.title)
		item.target = self
		item.action = #selector(selectTabFromToolbar(_:))
		return item
	}
}
