import AppKit
import WebKit
import WebKitSPI

extension MainWindowController: ExtensionBrowserHost {
	func extensionHostWindow() -> NSWindow? {
		window
	}

	func extensionWebView(for tabID: UUID) -> WKWebView? {
		pool.webView(for: tabID)
	}

	func extensionActivateTab(_ tabID: UUID) {
		store.selectTab(tabID)
	}

	func extensionCloseTab(_ tabID: UUID) {
		closeTab(tabID, forceDelete: true, confirmBeforeUnload: false)
	}

	func extensionSetPinned(_ pinned: Bool, tabID: UUID) {
		store.setTabKind(tabID, kind: pinned ? .pinned : .today)
	}

	func extensionLoadURL(_ url: URL, in tabID: UUID) {
		loadURL(url, in: tabID)
	}

	func extensionPopupAnchor(for _: UUID) -> NSView? {
		sidebarController.extensionAnchorView
	}

	func extensionSetMuted(_ muted: Bool, tabID: UUID) {
		setMuted(tabID, isMuted: muted)
	}

	func extensionTabInfo(for tabID: UUID) -> ExtensionTabInfo? {
		guard let tab = store.tabs[id: tabID] else { return nil }
		let runtime = store.runtimeState(for: tabID)
		return ExtensionTabInfo(
			title: tab.title, urlString: tab.url,
			isPinned: tab.kind == .pinned || tab.kind == .favorite,
			isPlayingAudio: runtime.isAudioPlaying, isMuted: tab.isMuted,
			isLoading: pool.webView(for: tabID)?.isLoading ?? false
		)
	}

	func extensionTabIDs(for profileID: UUID) -> [UUID] {
		store.tabs(for: profileID).map(\.id)
	}

	func extensionTabIndex(of tabID: UUID, for profileID: UUID) -> Int? {
		guard store.tabs[id: tabID]?.profileID == profileID else { return nil }
		return store.tabIndexInProfile(for: tabID)
	}

	func extensionActiveTabID(for profileID: UUID) -> UUID? {
		store.activeTab?.profileID == profileID ? store.activeTabID : nil
	}

	func extensionOpenTab(url: URL?, profileID: UUID, activate: Bool, pinned: Bool) -> UUID? {
		let targetURL = url ?? store.searchEngine(for: profileID).homeURL
		return openTab(
			url: targetURL, kind: pinned ? .pinned : .today,
			in: store.preferredSpace(for: profileID)?.id, select: activate
		)?.tab.id
	}

	func openExtensionSidebar(for extensionID: UUID) {
		guard let extensionManager,
		      let profileID = store.activeProfile?.id,
		      let handle = extensionManager.sidebarHandle(for: extensionID, profileID: profileID, activeTabID: store.activeTabID) else { return }
		extensionSidebarPanel.present(handle: handle, fallbackTitle: extensionManager.installed[id: extensionID]?.name ?? "Side Panel")
		extensionSidebarWidthConstraint?.update(offset: 340)
		extensionSidebarLeadingConstraint?.update(offset: SidebarContainerController.viewportBezel)
	}

	func closeExtensionSidebar() {
		extensionSidebarPanel.closePanel()
		extensionSidebarWidthConstraint?.update(offset: 0)
		extensionSidebarLeadingConstraint?.update(offset: 0)
	}
}
