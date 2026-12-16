import AppKit
import WebKit

@MainActor
struct WebViewHandoff {
	let webView: MosaicWebView?
	let url: URL
	let title: String?
	let sourceProfileID: UUID
	let targetSpaceID: UUID?
}

@MainActor
class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
	enum SiteDataScope { case cookies, cache }

	private static let cacheWebsiteDataTypes: Set<String> = [
		WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
		WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeServiceWorkerRegistrations,
	]

	let backgroundView = SpaceTintBackgroundView()
	let viewportView = ConcentricViewportView()
	let pageOverlay = PageOverlayView()
	let findBar = FindBarView()
	private var _commandPalette: CommandPaletteController?
	private(set) var toastView: ToastView?

	var commandPalette: CommandPaletteController {
		if let existing = _commandPalette {
			return existing
		}
		let palette = CommandPaletteController()
		palette.onSelect = { [weak self] kind, openInNewTab in self?.handlePaletteSelection(kind, openInNewTab: openInNewTab) }
		palette.onPreconnect = { [weak self] origin in
			guard let self, self.activeTargetStore?.isPrivate != true, let profileID = self.activeTargetProfileID else { return }
			self.paletteRuntime?.preconnect(to: origin, using: self.preconnectTargetWebView, profileID: profileID)
		}
		palette.onCancel = { [weak self] in self?.handlePaletteCancel() }
		_commandPalette = palette
		return palette
	}

	override init(window: NSWindow?) {
		super.init(window: window)
		window?.contentView = backgroundView
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	var activeTargetWebView: MosaicWebView? {
		nil
	}

	var preconnectTargetWebView: MosaicWebView? {
		activeTargetWebView
	}

	var paletteRuntime: MosaicEngineRuntime? {
		nil
	}

	var activeTargetFindBar: FindBarView? {
		findBar
	}

	var activeTargetStore: BrowserStore? {
		nil
	}

	var activeTargetProfileID: UUID? {
		nil
	}

	var persistentProfileID: UUID? {
		activeTargetProfileID
	}

	var activePageURL: URL? {
		activeTargetWebView?.displayedURL
	}

	var closeConfirmationDelegates: [MosaicWebViewDelegate] {
		[]
	}

	func windowShouldClose(_ sender: NSWindow) -> Bool {
		let delegates = closeConfirmationDelegates.filter { !$0.canSkipBeforeUnloadCheck }
		guard !delegates.isEmpty else { return true }
		Task { @MainActor [weak sender] in
			guard let sender, await MosaicWebViewDelegate.confirmAllUnload(of: delegates) else { return }
			sender.close()
		}
		return false
	}

	func showToast(_ title: String, shareURL: URL? = nil, dwell: Duration? = ToastView.dwellDuration) {
		let view = toastView ?? {
			let toast = ToastView()
			backgroundView.addSubview(toast)
			toast.snp.makeConstraints { $0.top.trailing.equalToSuperview().inset(14) }
			toastView = toast
			return toast
		}()
		view.show(title, shareURL: shareURL, dwell: dwell)
	}

	func dismissToast(animated: Bool = false) {
		toastView?.dismiss(animated: animated)
	}

	var isCommandPaletteVisible: Bool {
		_commandPalette?.isVisible ?? false
	}

	func dismissCommandPalette(restoreFocus: Bool = true) {
		_commandPalette?.dismiss(restoreFocus: restoreFocus)
	}

	func cancelCommandPalette() {
		_commandPalette?.handleKeyCommand(#selector(NSResponder.cancelOperation(_:)))
	}

	func navigatePaletteURL(_: URL, openInNewTab _: Bool) {}
	func openExternalAppURL(_ url: URL) {
		commandPalette.externalAppOpener.open(url)
	}

	func activatePaletteTab(_ tabID: UUID) {
		activeTargetStore?.selectTab(tabID)
	}

	func handlePaletteCancel() {}
	func didHandlePaletteSelection() {}

	private func handlePaletteSelection(_ kind: PaletteItemKind, openInNewTab: Bool) {
		switch kind {
			case let .openURL(url), let .search(_, url):
				navigatePaletteURL(url, openInNewTab: openInNewTab)
			case let .openExternalApp(url):
				openExternalAppURL(url)
			case let .reloadCurrentTab(url):
				if let webView = activeTargetWebView {
					webView.reload()
				} else {
					navigatePaletteURL(url, openInNewTab: false)
				}
			case let .switchToTab(tabID):
				activatePaletteTab(tabID)
			case let .command(cmd):
				NSApp.sendAction(cmd.selector, to: nil, from: cmd.probeItem())
		}
		didHandlePaletteSelection()
	}

	func applyWindowTheme(
		tint: NSColor, accent: NSColor, extraBackgrounds: [SpaceTintBackgroundView] = [],
		grainOpacity: Float? = nil, emptyViewportFill: NSColor? = nil,
		animatedDuration: CFTimeInterval = 0, applyAppearance: Bool = true
	) {
		for bg in [backgroundView] + extraBackgrounds {
			bg.applyTheme(base: tint, accent: accent, grainOpacity: grainOpacity, animatedDuration: animatedDuration)
		}
		CATransaction.withoutAnimation {
			let dark = tint.isDarkTint
			let hairline = NSColor.color(alpha: 0.08, dark: dark).cgColor
			viewportView.applyChrome(borderColor: hairline, isDark: dark)
			for extra in extraBackgrounds {
				extra.layer?.borderColor = hairline
			}
		}
		if activeTargetWebView == nil {
			let fill = emptyViewportFill ?? SpacePalette.emptyViewportFill(for: tint)
			viewportView.setBackgroundColor(fill.cgColor, animatedDuration: animatedDuration)
		}
		pageOverlay.applyPalette(SpacePalette(tint: tint, accent: accent))
		if applyAppearance {
			tint.applyAppearance(to: window)
		}
	}

	func clearSiteData(_ scope: SiteDataScope, in webView: MosaicWebView?) {
		guard let webView else { return }
		let types: Set<String> = scope == .cookies ? [WKWebsiteDataTypeCookies] : Self.cacheWebsiteDataTypes
		let host = webView.displayedURL?.normalizedHost ?? ""
		let dataStore = webView.configuration.websiteDataStore
		let runtime = paletteRuntime
		Task { @MainActor [weak webView] in
			let matching = await dataStore.dataRecords(ofTypes: types).filter {
				let name = $0.displayName.lowercased()
				return !name.isEmpty && !host.isEmpty && (host == name || host.hasSuffix(".\(name)") || name.hasSuffix(".\(host)"))
			}
			if !matching.isEmpty {
				await dataStore.removeData(ofTypes: types, for: matching)
			}
			if scope == .cache {
				runtime?.clearWebProcessCache()
			}
			webView?.reloadFromOrigin()
		}
	}

	private func savePageAs() {
		activeTargetWebView?.savePageAs(in: window)
	}

	private func printPage() {
		activeTargetWebView?.printPage(in: window)
	}

	private func adjustZoom(delta: Double?) {
		guard let webView = activeTargetWebView else { return }
		webView.pageZoom = delta.map { max(0.5, min(3.0, webView.pageZoom + $0)) } ?? 1.0
		if let host = webView.url?.normalizedHost, let profileID = activeTargetProfileID {
			activeTargetStore?.setPageZoom(webView.pageZoom, for: host, profileID: profileID)
		}
	}

	@objc func performPageAction(_ sender: Any?) {
		guard let action = PageAction(sender: sender) else { return }
		handlePageAction(action, sender: sender)
	}

	func handlePageAction(_ action: PageAction, sender _: Any?) {
		switch action {
			case .reload: activeTargetWebView?.reload()
			case .hardReload: activeTargetWebView?.reloadFromOrigin()
			case .stopLoading: activeTargetWebView?.stopLoading()
			case .clearCookies: clearSiteData(.cookies, in: activeTargetWebView)
			case .clearCache: clearSiteData(.cache, in: activeTargetWebView)
			case .savePageAs: savePageAs()
			case .printPage: printPage()
			case .goBack: activeTargetWebView?.goBack()
			case .goForward: activeTargetWebView?.goForward()
			case .findInPage:
				dismissCommandPalette(restoreFocus: false)
				activeTargetFindBar?.present(for: activeTargetWebView)
			case .findNext: activeTargetFindBar?.findNext()
			case .findPrevious: activeTargetFindBar?.findPrevious()
			case .zoomIn: adjustZoom(delta: 0.1)
			case .zoomOut: adjustZoom(delta: -0.1)
			case .resetZoom: adjustZoom(delta: nil)
			case .viewSource: activeTargetWebView?.showPageSource()
			case .toggleInspector: activeTargetWebView?.toggleInspector()
			case .inspectElements: activeTargetWebView?.inspectElements()
			case .showJSConsole: activeTargetWebView?.showJavaScriptConsole()
			case .showNetworkInspector: activeTargetWebView?.showNetworkInspector()
			case .togglePiP: activeTargetWebView?.togglePictureInPicture()
			case .copyURL:
				guard let url = activePageURL else { return }
				NSPasteboard.copyString(url.absoluteString)
				showToast("Copied Current URL", shareURL: url)
			case .translatePage:
				activeTargetWebView?.translation.toggleFromMenu()
			case .focusAddress, .expandToTab: break
		}
	}

	func validatePageAction(_ action: PageAction) -> Bool {
		let webView = activeTargetWebView
		return switch action {
			case .reload, .hardReload, .clearCookies, .clearCache, .savePageAs, .printPage, .findInPage,
			     .zoomIn, .zoomOut, .viewSource, .toggleInspector, .inspectElements, .showJSConsole,
			     .showNetworkInspector, .togglePiP:
				webView != nil
			case .stopLoading: webView?.isLoading == true
			case .resetZoom: webView.map { abs($0.pageZoom - 1.0) > 0.001 } ?? false
			case .goBack: webView?.canGoBack == true
			case .goForward: webView?.canGoForward == true
			case .findNext, .findPrevious: activeTargetFindBar?.hasActiveSearch == true
			case .copyURL: activePageURL != nil
			case .translatePage: webView?.url?.isHTTPOrHTTPS == true && webView?.pageError == nil
			case .focusAddress, .expandToTab: false
		}
	}

	func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
		if menuItem.action == PageAction.selector, let action = PageAction(sender: menuItem) {
			if action == .translatePage {
				menuItem.title = activeTargetWebView?.translation.state.contextMenuTitle ?? "Translate Page"
			}
			return validatePageAction(action)
		}
		return true
	}
}
