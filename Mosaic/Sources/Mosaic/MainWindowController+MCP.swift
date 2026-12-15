import WebKit
import Foundation

extension MainWindowController: MCPBrowserHost {
	func mcpLiveWebView(for tabID: UUID) -> WKWebView? {
		guard let session = pool.session(for: tabID), session.runtimeState.sleepState != .suspended, session.webView.isInteractivePage else { return nil }
		return session.webView
	}

	func mcpReadyWebView(for tabID: UUID) async -> WKWebView? {
		guard let tab = store.tabs[id: tabID] else { return nil }
		let session = ensureTabSession(for: tab, activate: store.activeTabID == tabID)
		await session.waitUntilReady()
		guard pool.session(for: tabID) === session, session.webView.isInteractivePage else { return nil }
		return session.webView
	}

	func mcpDataStore(spaceID: UUID?) -> WKWebsiteDataStore? {
		let space = spaceID == nil ? store.activeSpace : spaceID.flatMap { store.spaces[id: $0] }
		return space.map { pool.runtime.dataStore(for: $0.profileID, isPrivate: false) }
	}

	func mcpOpenAgentTab(url: URL, spaceID: UUID?) -> TabRecord? {
		openTab(url: url, kind: .agent, in: spaceID, select: false)?.tab
	}

	func mcpNavigateTab(_ tabID: UUID, to url: URL) {
		loadURL(url, in: tabID, ensureLoaded: true)
	}

	func mcpCloseTab(_ tabID: UUID) {
		guard store.tabs[id: tabID]?.kind == .agent else { return }
		closeTab(tabID, forceDelete: true, confirmBeforeUnload: false)
	}

	func mcpFocusTab(_ tabID: UUID) {
		guard store.tabs[id: tabID] != nil else { return }
		focusTabForDialog(tabID)
		present(activate: true)
	}
}
