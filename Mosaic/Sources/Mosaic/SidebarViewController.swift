import AppKit
import SnapKit
import SwiftUI
import CoreImage
import SwiftNavigation
import CoreImage.CIFilterBuiltins

enum SidebarSwipeAction: Equatable, Sendable { case passThrough, beginFluidSwipe, switchSpace(delta: Int) }

struct SidebarSpaceSwipeTracker: Sendable {
	private enum AxisLock: Sendable { case undecided, horizontal, vertical }
	private var axisLock: AxisLock = .undecided
	private var accumulatedX: CGFloat = 0
	private var accumulatedY: CGFloat = 0
	private var lastDiscreteTriggerTime: TimeInterval = -.greatestFiniteMagnitude

	mutating func process(deltaX: CGFloat, deltaY: CGFloat, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase, timestamp: TimeInterval) -> SidebarSwipeAction {
		if phase.isEmpty, momentumPhase.isEmpty {
			guard abs(deltaX) > abs(deltaY) * 1.4, abs(deltaX) >= 1, timestamp - lastDiscreteTriggerTime > 0.35 else { return .passThrough }
			lastDiscreteTriggerTime = timestamp
			return .switchSpace(delta: deltaX > 0 ? -1 : 1)
		}
		guard momentumPhase.isEmpty else { return .passThrough }
		if phase.contains(.began) || phase.contains(.mayBegin) {
			reset()
		}
		if phase.contains(.cancelled) {
			reset(); return .passThrough
		}
		accumulatedX += deltaX
		accumulatedY += deltaY
		if axisLock == .undecided, abs(accumulatedX) + abs(accumulatedY) >= 6 {
			if abs(accumulatedX) > abs(accumulatedY) * 1.35 {
				axisLock = .horizontal
			} else if abs(accumulatedY) > abs(accumulatedX) * 1.15 {
				axisLock = .vertical
			}
		}
		let lockedHorizontal = axisLock == .horizontal
		if phase.contains(.ended) || lockedHorizontal {
			reset()
		}
		return lockedHorizontal ? .beginFluidSwipe : .passThrough
	}

	mutating func reset() {
		axisLock = .undecided; accumulatedX = 0; accumulatedY = 0
	}
}

@MainActor
final class SidebarViewController: NSViewController {
	private static let spacePageGap: CGFloat = 4
	private static let grayscaleFilter: CIFilter = {
		let f = CIFilter.colorControls()
		f.saturation = 0
		return f
	}()

	private struct SpaceChromeKey: Equatable {
		let id: UUID
		let profileID: UUID
		let name: String
		let iconName: String
		let tintHex: String
		let accentHex: String
	}

	@MainActor
	private final class SpaceTransition {
		let outgoing: SpacePageView
		let currentSpace: Space
		var neighbors: [(space: Space, page: SpacePageView, slot: CGFloat)] = []
		let splitFavorites: Bool
		let stride: CGFloat
		var isDragging = false
		var lastSample: (amount: CGFloat, time: CFTimeInterval, velocity: CGFloat)?

		init(outgoing: SpacePageView, currentSpace: Space, splitFavorites: Bool, stride: CGFloat) {
			self.outgoing = outgoing; self.currentSpace = currentSpace
			self.splitFavorites = splitFavorites; self.stride = stride
		}

		func applyOffset(_ offsetX: CGFloat, slideFavorites: Bool) {
			outgoing.setSlideOffset(offsetX, splitFavoritesOffset: splitFavorites ? (slideFavorites ? offsetX : 0) : nil)
			for item in neighbors {
				item.page.setSlideOffset(item.slot * stride + offsetX)
			}
		}

		func animateSettle(stripFrom: CGFloat, stripTo: CGFloat, favFrom: CGFloat, favTo: CGFloat, initialVelocity: CGFloat) {
			outgoing.animateSlide(
				from: stripFrom, to: stripTo,
				splitFavorites: splitFavorites ? (favFrom, favTo) : nil,
				initialVelocity: initialVelocity
			)
			for item in neighbors {
				let base = item.slot * stride
				item.page.animateSlide(from: base + stripFrom, to: base + stripTo, initialVelocity: initialVelocity)
			}
		}
	}

	let store: BrowserStore
	weak var host: MainWindowController?
	private let adblockManager: AdblockManager
	private let updater: AppUpdater?
	private let downloadManager: DownloadManager
	private var extensionManager: ExtensionManager? {
		host?.extensionManager
	}

	private let toolbarStack = NSStackView.make(.horizontal, spacing: 2, distribution: .fill)
	private var toolbarAligner = TrafficLightBarAligner(initialTop: 7, initialLeading: 82)
	private let sidebarToggleButton = HoverIconButton(cornerRadius: 8)
	private let backButton = HoverIconButton(cornerRadius: 8)
	private let forwardButton = HoverIconButton(cornerRadius: 8)
	private let reloadButton = HoverIconButton(cornerRadius: 8)

	private enum ActivePopoverKind { case siteControls, translation, other }

	private let addressContainer = ClickableView()
	private let addressBarLabel = AddressBarLabelView(style: .sidebar)
	private let addressOverlayStack = NSStackView.make(.horizontal, spacing: 2)
	private let pinnedExtensionsBar = PinnedExtensionsBarView()
	private let copyURLButton = HoverIconButton(cornerRadius: 6)
	private let siteControlsButton = HoverIconButton(cornerRadius: 6)
	private let progressBar = LoadingProgressBarView()

	private let spaceCarouselClipView = NSView()
	private var cachedPages: [UUID: SpacePageView] = [:]
	private var activePage: SpacePageView?
	private let spaceBarStack = NSStackView.make(.horizontal, spacing: 6)
	private var spaceBarItems: [(id: UUID, button: ClickableView, label: NSTextField)] = []
	private let addSpaceButton = HoverIconButton(cornerRadius: 8)
	private(set) lazy var downloadsTray = SidebarDownloadsTrayView(downloadManager: downloadManager, includePrivate: store.isPrivate)
	private let footerBackdrop = SidebarFooterBackdropView()
	private let agentPopover = SidebarAgentPopoverOverlay()
	private let updateHintView = SidebarUpdateHintView()
	private var footerAboveUpdateHintConstraint: Constraint?
	private lazy var footerHost: NSHostingView<SidebarFooterView> = {
		let hosting = NSHostingView(rootView: makeFooterView())
		hosting.sizingOptions = .intrinsicContentSize
		hosting.setContentHuggingPriority(.required, for: .vertical)
		return hosting
	}()

	private var activePopover: (popover: NSPopover, kind: ActivePopoverKind)?
	private var lastSpaceChrome: SpaceChromeKey?
	private var lastAddressURL: String?
	private var lastRowIndicators: [UUID: TabRowIndicator] = [:]
	private weak var toolbarWebView: MosaicWebView?
	private var toolbarObservations: [NSKeyValueObservation] = []
	private var currentPalette: SpacePalette = .defaultGraphite
	private var activeTransition: SpaceTransition?
	private var swipeTracker = SidebarSpaceSwipeTracker()

	var extensionAnchorView: NSView {
		addressContainer
	}

	var preventsHoverSidebarCollapse: Bool {
		downloadsTray.isInteracting || updateHintView.isInteracting || agentPopover.isVisible || activePopover?.popover.isShown == true || activeTransition?.isDragging == true || activePage?.isDraggingTab == true
	}

	var peekIndicators: [UUID: ActivePeekIndicator] = [:] {
		didSet {
			guard peekIndicators != oldValue else { return }
			let changed = Set(peekIndicators.keys).union(oldValue.keys).filter { peekIndicators[$0] != oldValue[$0] }
			markInactivePagesDirty()
			activePage?.refreshVisibleTabCells(matching: changed)
		}
	}

	init(store: BrowserStore, adblockManager: AdblockManager, updater: AppUpdater? = nil, downloadManager: DownloadManager = .shared) {
		self.store = store
		self.adblockManager = adblockManager
		self.updater = updater
		self.downloadManager = downloadManager
		super.init(nibName: nil, bundle: nil)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func loadView() {
		let container = NSView()
		container.wantsLayer = true
		view = container
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		setupChromeAndLayout()
		startObserving()
	}

	override func viewDidLayout() {
		super.viewDidLayout()
		updateAddressFadeMask()
		syncFooterBackdropAndInsets()
		toolbarAligner.align(in: view, barHeight: 32, minTop: 5, leadingGap: 10)
	}

	override func viewWillDisappear() {
		super.viewWillDisappear()
		dismissTransientUI()
		cancelSpaceTransition()
	}

	// MARK: - Public Controls & Popovers

	private func closeActivePopover() {
		guard let current = activePopover else { return }
		activePopover = nil
		current.popover.close()
	}

	func dismissTransientUI() {
		downloadsTray.dismiss(animated: false)
		agentPopover.dismiss(animated: false)
		closeActivePopover()
	}

	func triggerExtension(_ extensionID: UUID, profileID: UUID? = nil) {
		guard let pid = profileID ?? store.activeProfile?.id else { return }
		host?.showHoverSidebar()
		extensionManager?.triggerAction(for: extensionID, profileID: pid, activeTabID: store.activeTabID, relativeTo: addressContainer)
	}

	func togglePinnedTabsCollapsed() {
		guard !store.isPrivate, let space = store.activeSpace else { return }
		store.setPinnedExpanded(!space.isPinnedExpanded, for: space.id)
		activePage?.updateSpaceHeaderAppearance(animated: true)
		activePage?.reloadOutline()
	}

	func revealTabInSidebar(_ tabID: UUID) {
		guard let tab = store.tabs[id: tabID], let page = activePage else { return }
		if tab.kind == .favorite {
			page.scrollToTop(); return
		}
		var needsReload = false
		if tab.kind == .pinned, let spaceID = tab.spaceID {
			if store.spaces[id: spaceID]?.isPinnedExpanded == false {
				store.setPinnedExpanded(true, for: spaceID)
				page.updateSpaceHeaderAppearance()
				needsReload = true
			}
			for fid in page.folderAncestors(of: tab.folderID) where store.folders[id: fid]?.isExpanded == false {
				store.setFolderExpanded(fid, isExpanded: true)
				needsReload = true
			}
		}
		if needsReload {
			page.reloadOutline()
		}
		page.scrollTabIntoView(tabID)
	}

	func presentSpaceEditor(editing space: Space? = nil, relativeTo anchor: NSView? = nil) {
		guard !store.isPrivate else { return }
		host?.showHoverSidebar()
		closeActivePopover()
		let editor = SpaceEditorView(store: store, editingSpace: space) { [weak self] in self?.closeActivePopover() }
		let targetAnchor = anchor ?? (space == nil ? addSpaceButton : (activePage?.spaceHeaderRow ?? view))
		activePopover = (NSPopover.showSwiftUI(editor, of: targetAnchor, preferredEdge: .maxY, delegate: self), .other)
	}

	func promptNewFolder(parentFolderID: UUID? = nil) {
		guard !store.isPrivate else { return }
		NSAlert.promptText(title: "New Folder", placeholder: "Folder name", confirmTitle: "Create", in: view.window) { [weak self] in
			_ = self?.store.createFolder(name: $0, parentFolderID: parentFolderID)
		}
	}

	private func updateAddressField() {
		let urlString = toolbarWebView?.displayedURL?.absoluteString ?? host?.activePageURL?.absoluteString ?? store.activeTab?.url
		addressBarLabel.setHost(urlString.map { URLResolver.displayHost(for: $0) } ?? "")
		updateAddressOverlay()
	}

	// MARK: - Space Swipe & Real-View Carousel Transitions

	override func scrollWheel(with event: NSEvent) {
		if !handleSidebarScrollWheel(event) {
			super.scrollWheel(with: event)
		}
	}

	override func swipe(with event: NSEvent) {
		guard !store.isPrivate, store.spaces.count > 1, event.deltaX != 0 else { super.swipe(with: event); return }
		transitionToAdjacentSpace(delta: event.deltaX > 0 ? -1 : 1)
	}

	@discardableResult
	func handleSidebarScrollWheel(_ event: NSEvent) -> Bool {
		guard !store.isPrivate, store.spaces.count > 1 else { return false }
		if activeTransition?.isDragging == true {
			return true
		}
		switch swipeTracker.process(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, phase: event.phase, momentumPhase: event.momentumPhase, timestamp: event.timestamp) {
			case .passThrough: return false
			case .beginFluidSwipe:
				guard event.hasPreciseScrollingDeltas, event.phase == .began || event.phase == .changed, spaceCarouselClipView.bounds.width > 1 else { return false }
				beginInteractiveSpaceSwipe(with: event)
				return true
			case let .switchSpace(delta):
				transitionToAdjacentSpace(delta: delta)
				return true
		}
	}

	func transitionToSpace(at index: Int, animated: Bool = true) {
		if store.spaces.indices.contains(index) {
			transitionToSpace(store.spaces[index].id, animated: animated)
		}
	}

	func transitionToAdjacentSpace(delta: Int, animated: Bool = true) {
		if let target = store.adjacentSpace(delta: delta) {
			transitionToSpace(target.id, animated: animated)
		} else if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = activePage?.layer {
			layer.animateKeyframes("transform.translation.x", values: [0, (delta > 0 ? -1 : 1) * 18, 0], keyTimes: [0, 0.35, 1], duration: 0.24, key: "spaceEdgeBounce")
		}
	}

	func transitionToSpace(_ targetSpaceID: UUID, animated: Bool = true, pinSharedFavorites: Bool = true, revealTabID: UUID? = nil) {
		guard let current = store.activeSpace, current.id != targetSpaceID,
		      let fromIndex = store.spaces.index(id: current.id),
		      let toIndex = store.spaces.index(id: targetSpaceID),
		      let target = store.spaces[id: targetSpaceID] else { return }
		let canAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
			&& view.window?.isVisible == true && spaceCarouselClipView.bounds.width > 1
		let direction: CGFloat = toIndex > fromIndex ? -1 : 1
		guard canAnimate, let transition = beginSpaceTransition(current: current, candidateNeighbors: [target], pinSharedFavorites: pinSharedFavorites) else {
			cancelSpaceTransition()
			downloadsTray.dismiss(animated: false)
			store.selectSpace(targetSpaceID)
			if let revealTabID {
				activePage?.scrollTabIntoView(revealTabID)
			}
			return
		}
		mountTransitionNeighbor(target, slot: -direction, in: transition, revealTabID: revealTabID)
		commitSpaceSelection(targetSpaceID, themeDuration: 0.18, in: transition)
		settleTransition(transition, committedSpaceID: targetSpaceID, stripFrom: 0, stripTo: direction * transition.stride)
	}

	func cancelSpaceTransition() {
		finishSpaceTransition(committedSpaceID: nil)
		host?.endSpaceThemePreview()
		setSpaceBarAlphas()
	}

	private func beginSpaceTransition(current: Space, candidateNeighbors: [Space], pinSharedFavorites: Bool = true) -> SpaceTransition? {
		cancelSpaceTransition()
		guard let outgoing = activePage else { return nil }
		downloadsTray.dismiss(animated: false)
		let stride = spaceCarouselClipView.bounds.width + Self.spacePageGap
		let splitFavorites = pinSharedFavorites && !outgoing.favoritesGrid.isHidden && outgoing.favoritesGrid.bounds.height > 0
			&& candidateNeighbors.contains { $0.profileID == current.profileID }
		outgoing.beginTransition(activeTabID: store.activeTabID)
		let transition = SpaceTransition(outgoing: outgoing, currentSpace: current, splitFavorites: splitFavorites, stride: stride)
		activeTransition = transition
		return transition
	}

	private func cachedOrCreatePage(for space: Space, selectionOverride: SpacePageView.SelectionOverride = .live) -> SpacePageView {
		if let cached = cachedPages[space.id] {
			switch selectionOverride {
				case .live: cached.applySpace(space)
				case let .frozen(tabID): cached.prepareAsNeighbor(for: space, activeTabID: tabID)
			}
			return cached
		}
		let created = SpacePageView(space: space, store: store, sidebar: self, selectionOverride: selectionOverride)
		cachedPages[space.id] = created
		return created
	}

	private func mountTransitionNeighbor(_ space: Space, slot: CGFloat, in transition: SpaceTransition, revealTabID: UUID? = nil) {
		guard !transition.neighbors.contains(where: { $0.space.id == space.id }) else { return }
		let neighborActiveTab = revealTabID ?? store.resolvedActiveTabID(for: space)
		CATransaction.withoutAnimation {
			let page = cachedOrCreatePage(for: space, selectionOverride: .frozen(neighborActiveTab))
			page.frame = spaceCarouselClipView.bounds
			page.setSlideOffset(slot * transition.stride)
			page.appearance = NSAppearance(named: page.palette.isDark ? .darkAqua : .aqua)
			page.favoritesGrid.alphaValue = (transition.splitFavorites && space.profileID == transition.currentSpace.profileID) ? 0 : 1
			if page.superview !== spaceCarouselClipView {
				spaceCarouselClipView.addSubview(page)
			}
			page.layoutSubtreeIfNeeded()
			if let neighborActiveTab {
				page.scrollTabIntoView(neighborActiveTab)
			}
			transition.neighbors.append((space, page, slot))
		}
	}

	private func commitSpaceSelection(_ spaceID: UUID, themeDuration: CFTimeInterval, in transition: SpaceTransition) {
		host?.prepareAnimatedThemeTransition(duration: themeDuration)
		store.selectSpace(spaceID)
		if transition.splitFavorites, store.spaces[id: spaceID]?.profileID == transition.currentSpace.profileID {
			transition.outgoing.reloadFavorites(selectionOverride: .live)
		}
		NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
	}

	private func settleTransition(
		_ transition: SpaceTransition, committedSpaceID: UUID?,
		stripFrom: CGFloat, stripTo: CGFloat, favFrom: CGFloat = 0, favTo: CGFloat = 0, initialVelocity: CGFloat = 0
	) {
		CATransaction.begin()
		CATransaction.setCompletionBlock { [weak self, weak transition] in
			MainActor.assumeIsolated {
				guard let self, let transition, self.activeTransition === transition else { return }
				self.finishSpaceTransition(committedSpaceID: committedSpaceID)
			}
		}
		transition.animateSettle(stripFrom: stripFrom, stripTo: stripTo, favFrom: favFrom, favTo: favTo, initialVelocity: initialVelocity)
		CATransaction.commit()
	}

	private func finishSpaceTransition(committedSpaceID: UUID?) {
		guard let transition = activeTransition else { return }
		activeTransition = nil
		CATransaction.withoutAnimation {
			let winner = committedSpaceID.flatMap { id in transition.neighbors.first { $0.space.id == id }?.page }
			let keeper = winner ?? transition.outgoing
			for page in transition.neighbors.map(\.page) + [transition.outgoing] where page !== keeper {
				page.endTransition(refresh: false)
				page.removeFromSuperview()
			}
			if let winner {
				winner.endTransition(refresh: true)
				activePage = winner
			} else {
				let stayingOnOutgoing = store.activeSpace?.id == transition.outgoing.spaceID
				transition.outgoing.endTransition(refresh: stayingOnOutgoing)
				if let space = store.activeSpace, !stayingOnOutgoing {
					_ = ensureActivePage(for: space)
				}
			}
			setSpaceBarAlphas()
		}
	}

	private func beginInteractiveSpaceSwipe(with event: NSEvent) {
		guard let current = store.activeSpace, let index = store.spaces.index(id: current.id) else { return }
		let prev = index > 0 ? store.spaces[index - 1] : nil
		let next = index + 1 < store.spaces.count ? store.spaces[index + 1] : nil
		let candidates = [prev, next].compactMap(\.self)
		guard let transition = beginSpaceTransition(current: current, candidateNeighbors: candidates) else { return }
		let currentPalette = current.palette
		let prevPalette = prev?.palette
		let nextPalette = next?.palette
		let anyCrossesProfile = candidates.contains { $0.profileID != current.profileID }
		transition.isDragging = true
		transition.lastSample = (0, CACurrentMediaTime(), 0)

		event.trackSwipeEvent(options: [.clampGestureAmount], dampenAmountThresholdMin: next != nil ? -1 : 0, max: prev != nil ? 1 : 0) { [weak self, weak transition] amount, phase, isComplete, stop in
			MainActor.assumeIsolated {
				guard let self, let transition, self.activeTransition === transition, transition.isDragging else { stop.pointee = true; return }
				let now = CACurrentMediaTime()
				var velocity = transition.lastSample?.velocity ?? 0
				if let prevSample = transition.lastSample {
					let dt = now - prevSample.time
					velocity = dt > 0.001 && dt < 0.12 ? 0.65 * ((amount - prevSample.amount) / dt) + 0.35 * velocity : (dt >= 0.12 ? 0 : velocity)
				}
				transition.lastSample = (amount, now, velocity)

				let offsetX = amount * transition.stride
				let target: (space: Space, palette: SpacePalette, slot: CGFloat)? = if amount > 0, let prev, let prevPalette {
					(prev, prevPalette, -1)
				} else if amount < 0, let next, let nextPalette {
					(next, nextPalette, 1)
				} else {
					nil
				}
				if let target {
					self.mountTransitionNeighbor(target.space, slot: target.slot, in: transition)
				}
				let slideFav = target.map { $0.space.profileID != current.profileID } ?? anyCrossesProfile

				guard phase.contains(.ended) || phase.contains(.cancelled) || isComplete else {
					CATransaction.withoutAnimation {
						transition.applyOffset(offsetX, slideFavorites: slideFav)
						if let target {
							let p = min(1, abs(amount))
							self.host?.previewSpaceTheme(from: currentPalette, to: target.palette, fraction: p)
							self.setSpaceBarAlphas(source: current.id, target: target.space.id, fraction: p)
						} else {
							self.host?.endSpaceThemePreview()
							self.setSpaceBarAlphas()
						}
					}
					return
				}

				stop.pointee = true
				transition.isDragging = false
				transition.lastSample = nil
				let committed: Space? = phase.contains(.cancelled) ? nil
					: (prev != nil && ((amount > 0.30 && velocity > -0.8) || (amount > 0.06 && velocity > 1.1)) ? prev
						: (next != nil && ((amount < -0.30 && velocity < 0.8) || (amount < -0.06 && velocity < -1.1)) ? next : nil))
				if let committed {
					self.mountTransitionNeighbor(committed, slot: committed.id == prev?.id ? -1 : 1, in: transition)
				}
				let targetAmount: CGFloat = committed.map { $0.id == prev?.id ? 1 : -1 } ?? 0
				let targetOffset = targetAmount * transition.stride
				let remaining = targetAmount - amount

				if let committed {
					self.commitSpaceSelection(committed.id, themeDuration: 0.16, in: transition)
				} else {
					self.host?.endSpaceThemePreview(animatedDuration: 0.16); self.setSpaceBarAlphas()
				}

				guard abs(remaining) > 0.01 else {
					self.finishSpaceTransition(committedSpaceID: committed?.id)
					return
				}
				self.settleTransition(
					transition, committedSpaceID: committed?.id,
					stripFrom: offsetX, stripTo: targetOffset,
					favFrom: slideFav ? offsetX : 0,
					favTo: (committed.map { $0.profileID != current.profileID } ?? false) ? targetOffset : 0,
					initialVelocity: min(12, max(-8, velocity / remaining))
				)
			}
		}
	}

	private func setSpaceBarAlphas(source: UUID? = nil, target: UUID? = nil, fraction: CGFloat = 0) {
		let activeID = store.activeSpaceID
		for item in spaceBarItems {
			if let source, let target {
				item.label.alphaValue = item.id == source ? (1 - 0.55 * fraction) : (item.id == target ? (0.45 + 0.55 * fraction) : 0.45)
			} else {
				item.label.alphaValue = item.id == activeID ? 1.0 : 0.45
			}
		}
	}

	// MARK: - Reactive State & Chrome Updates

	private func markInactivePagesDirty(includeActive: Bool = false) {
		for page in cachedPages.values where includeActive || page !== activePage {
			page.isDirty = true
		}
	}

	private func ensureActivePage(for space: Space) -> SpacePageView {
		if let activePage, activePage.spaceID == space.id {
			activePage.refreshIfNeeded(for: space)
			return activePage
		}
		activePage?.removeFromSuperview()
		let page = cachedOrCreatePage(for: space)
		page.setBottomScrollInset(currentFooterScrollInset)
		page.frame = spaceCarouselClipView.bounds
		spaceCarouselClipView.addSubview(page)
		activePage = page
		return page
	}

	func bindToolbar(to webView: MosaicWebView?) {
		guard toolbarWebView !== webView || (webView != nil && toolbarObservations.isEmpty) else {
			updateAddressField()
			return
		}
		if toolbarWebView !== webView, activePopover?.kind == .translation {
			closeActivePopover()
		}
		toolbarWebView = webView
		toolbarObservations.removeAll()
		addressBarLabel.bindTranslation(to: webView)
		guard let webView else {
			backButton.isEnabled = false
			forwardButton.isEnabled = false
			reloadButton.setReloadIcon(isLoading: false)
			progressBar.update(isLoading: false, progress: 0)
			updateAddressField()
			return
		}
		backButton.isEnabled = webView.canGoBack
		forwardButton.isEnabled = webView.canGoForward
		reloadButton.setReloadIcon(isLoading: webView.isLoading)
		progressBar.update(isLoading: webView.isLoading, progress: webView.estimatedProgress)
		updateAddressField()
		toolbarObservations = [
			webView.observeOnMain(\.canGoBack) { [weak self] view, _, _ in self?.backButton.isEnabled = view.canGoBack },
			webView.observeOnMain(\.canGoForward) { [weak self] view, _, _ in self?.forwardButton.isEnabled = view.canGoForward },
			webView.observeOnMain(\.displayedURL) { [weak self] _, _, _ in self?.updateAddressField() },
		] + progressBar.bind(to: webView) { [weak self] in self?.reloadButton.setReloadIcon(isLoading: $0) }
	}

	private func startObserving() {
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			let key = SpaceChromeKey(id: space.id, profileID: space.profileID, name: space.name, iconName: space.iconName, tintHex: space.tintHex, accentHex: space.accentHex)
			guard self.lastSpaceChrome != key else { return }
			self.lastSpaceChrome = key
			let palette = space.palette
			self.currentPalette = palette
			self.progressBar.setColor(palette.accent)
			let toolbarTint = palette.primaryText.withAlphaComponent(0.78)
			for btn in [self.sidebarToggleButton, self.backButton, self.forwardButton, self.reloadButton] {
				btn.contentTintColor = toolbarTint
				btn.hoverFill = palette.hoverFill
			}
			self.addSpaceButton.contentTintColor = palette.secondaryText
			self.addSpaceButton.hoverFill = palette.hoverFill
			self.downloadsTray.applyPalette(palette)
			self.footerBackdrop.applyPalette(palette)
			self.updateHintView.applyPalette(palette)
			self.addressBarLabel.applyPalette(palette)
			for btn in [self.copyURLButton, self.siteControlsButton] {
				btn.contentTintColor = toolbarTint
				btn.hoverFill = palette.pillHoverFill
			}
			if self.activeTransition == nil {
				self.ensureActivePage(for: space).applySpaceHeader(for: space)
			} else {
				self.markInactivePagesDirty(includeActive: true)
			}
			self.updateAddressOverlay()
		}
		observe { [weak self] in
			guard let self else { return }
			let url = self.store.activeTab?.url
			guard self.lastAddressURL != url || self.addressBarLabel.hostStringValue.isEmpty != (url == nil) else { return }
			self.lastAddressURL = url
			self.updateAddressField()
		}
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			_ = (self.store.activeTabID, self.store.activeTab != nil, self.extensionManager?.pinnedActionRevision)
			let palette = space.palette
			self.pinnedExtensionsBar.update(
				extensionManager: self.extensionManager, profileID: space.profileID, activeTabID: self.store.activeTabID,
				isVisible: self.store.activeTab != nil, buttonSize: CGSize(width: 28, height: 28),
				hoverFill: palette.pillHoverFill,
				fallbackTint: palette.primaryText.withAlphaComponent(0.78),
				onOpenSidebar: { [weak self] in self?.host?.openExtensionSidebar(for: $0) },
				onTrigger: { [weak self] id, _ in self?.triggerExtension(id, profileID: space.profileID) }
			)
			self.updateAddressOverlay()
		}
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			let validSpaceIDs = Set(self.store.spaces.map(\.id))
			self.cachedPages = self.cachedPages.filter { validSpaceIDs.contains($0.key) || $0.value === self.activePage }
			self.rebuildSpaceBar(activeSpaceID: space.id, palette: space.palette)
		}
		observe { [weak self] in
			guard let self, let space = self.store.activeSpace else { return }
			_ = (self.store.tabs, self.store.folders, self.store.activeTabID)
			self.markInactivePagesDirty(includeActive: self.activeTransition != nil)
			if self.activeTransition == nil {
				self.ensureActivePage(for: space).reloadContent(for: space)
			}
		}
		observe { [weak self] in
			guard let self else { return }
			let current = self.store.tabRowIndicators
			let changed = Set(current.keys).union(self.lastRowIndicators.keys).filter { current[$0] != self.lastRowIndicators[$0] }
			self.lastRowIndicators = current
			if !changed.isEmpty {
				self.markInactivePagesDirty(includeActive: self.activeTransition != nil)
				if self.activeTransition == nil {
					self.activePage?.refreshVisibleTabCells(matching: changed)
				}
			}
		}
		observe { [weak self] in
			guard let self else { return }
			let agentLabel = self.store.sidebarAgentIndicatorLabel
			_ = self.store.primaryNowPlaying
			if agentLabel == nil, self.agentPopover.isVisible {
				self.agentPopover.dismiss()
			}
			self.syncFooterBackdropAndInsets()
		}
		if let updater {
			observe { [weak self] in
				guard let self else { return }
				self.updateHintView.setHint(updater.hint, animated: self.view.window?.isVisible == true)
			}
		}
		if !store.isPrivate {
			observe { [weak self] in
				_ = FaviconCache.shared.revision
				guard let self else { return }
				self.markInactivePagesDirty(includeActive: self.activeTransition != nil)
				guard self.activeTransition == nil else { return }
				guard let host = FaviconCache.shared.lastUpdatedHost else { self.activePage?.refreshVisibleTabCells(); return }
				let matching = Set(self.store.tabs.elements.compactMap { tab in
					[tab.url, tab.pinnedURL].contains { $0.flatMap(URL.init(string:))?.normalizedHost == host } ? tab.id : nil
				})
				if !matching.isEmpty {
					self.activePage?.refreshVisibleTabCells(matching: matching)
				}
			}
		}
	}

	private func updateAddressOverlay() {
		let hasActivePage = toolbarWebView != nil || store.activeTab != nil
		let hasURL = (host?.activePageURL ?? store.activeTab.flatMap { URL(string: $0.url) }) != nil
		let hasExtensions = store.activeProfile.map { !(extensionManager?.activeExtensions(for: $0.id).isEmpty ?? true) } ?? false
		let hasSite = host.map { $0.activeTargetSite != nil } ?? (store.activeSite != nil)
		let showSiteControls = hasActivePage && (hasSite || hasExtensions)
		if !showSiteControls, activePopover?.kind == .siteControls {
			closeActivePopover()
		}
		let popoverActive = (activePopover?.kind == .siteControls || activePopover?.kind == .translation) && activePopover?.popover.isShown == true
		let active = addressContainer.isHovered || popoverActive
		addressContainer.layer?.backgroundColor = (active ? currentPalette.overlay(dark: 0.095, light: 0.08) : currentPalette.pillFill).cgColor
		copyURLButton.isHidden = !hasURL
		siteControlsButton.isHidden = !showSiteControls
		let showOverlay = hasActivePage && active && (hasURL || showSiteControls || !pinnedExtensionsBar.isHidden)
		addressOverlayStack.isHidden = !showOverlay
		if showOverlay {
			addressContainer.layoutSubtreeIfNeeded()
		}
		updateAddressFadeMask()
	}

	private func updateAddressFadeMask() {
		let showOverlay = !addressOverlayStack.isHidden
		let clearTrailing = showOverlay ? max(0, addressBarLabel.frame.maxX - addressOverlayStack.frame.minX + 4) : 0
		addressBarLabel.updateTrailingFade(clearTrailing: clearTrailing)
	}

	private func rebuildSpaceBar(activeSpaceID: UUID, palette: SpacePalette) {
		addSpaceButton.isHidden = store.isPrivate
		guard !store.isPrivate else {
			if !spaceBarItems.isEmpty {
				spaceBarStack.clearArrangedSubviews(); spaceBarItems.removeAll()
			}
			return
		}
		if spaceBarItems.map(\.id) != store.spaces.map(\.id) {
			spaceBarStack.clearArrangedSubviews()
			spaceBarItems.removeAll()
			for space in store.spaces {
				let button = ClickableView()
				button.styleRounded(radius: 8, fill: .clear)
				let label = NSTextField(labelWithString: space.iconName)
				label.font = .systemFont(ofSize: 14)
				label.alignment = .center
				label.wantsLayer = true
				button.addSubview(label)
				button.snp.makeConstraints { $0.size.equalTo(28) }
				label.snp.makeConstraints { $0.center.equalToSuperview() }
				let spaceID = space.id
				button.onClick = { [weak self] in self?.transitionToSpace(spaceID) }
				button.contextMenuProvider = { [weak self, weak button] in
					let menu = NSMenu()
					menu.addAction("Edit Space…") {
						if let self, let current = self.store.spaces[id: spaceID] {
							self.presentSpaceEditor(editing: current, relativeTo: button)
						}
					}
					return menu
				}
				spaceBarStack.addArrangedSubview(button)
				spaceBarItems.append((spaceID, button, label))
			}
		}
		for (item, space) in zip(spaceBarItems, store.spaces) {
			let selected = space.id == activeSpaceID
			item.button.hoverFill = palette.hoverFill
			item.button.toolTip = space.name
			item.label.stringValue = space.iconName
			item.label.alphaValue = selected ? 1.0 : 0.45
			item.label.contentFilters = selected ? [] : [Self.grayscaleFilter]
		}
	}

	// MARK: - View Setup & Layout

	private func setupChromeAndLayout() {
		sidebarToggleButton.configureIcon(symbol: "sidebar.left", pointSize: 16, weight: .medium, tooltip: "Toggle Sidebar (⌘S)", size: 32) { MainAction.toggleSidebar.send() }
		backButton.configureIcon(symbol: "arrow.left", pointSize: 16, weight: .medium, tooltip: "Back (⌘[)", size: 32) { PageAction.goBack.send() }
		forwardButton.configureIcon(symbol: "arrow.right", pointSize: 16, weight: .medium, tooltip: "Forward (⌘])", size: 32) { PageAction.goForward.send() }
		reloadButton.configureIcon(symbol: "arrow.clockwise", pointSize: 16, weight: .medium, tooltip: "Reload (⌘R)", size: 32) { [weak self] in self?.host?.activeTargetWebView?.reloadOrStop() }
		backButton.isEnabled = false
		forwardButton.isEnabled = false
		backButton.pressEffect = .nudgeLeft
		forwardButton.pressEffect = .nudgeRight
		reloadButton.pressEffect = .rotateClockwise
		backButton.onLongPress = { [weak self] in self?.showHistoryMenu(isBack: true) }
		backButton.contextMenuProvider = { [weak self] in self?.makeHistoryMenu(isBack: true) }
		forwardButton.onLongPress = { [weak self] in self?.showHistoryMenu(isBack: false) }
		forwardButton.contextMenuProvider = { [weak self] in self?.makeHistoryMenu(isBack: false) }
		let spacer = NSView()
		spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
		for item in [sidebarToggleButton, spacer, backButton, forwardButton, reloadButton] {
			toolbarStack.addArrangedSubview(item)
		}

		addressContainer.styleRounded(radius: 10, clips: true)
		addressBarLabel.placeholderString = "Search or enter URL"
		addressBarLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
		addressBarLabel.onStatusClick = { [weak self] in self?.toggleTranslationPopover() }
		copyURLButton.configureIcon(symbol: "link", pointSize: 14.5, weight: .medium, tooltip: "Copy URL (⇧⌘C)", size: 28) { [weak self] in
			self?.copyURLButton.playCheckmarkDraw()
			PageAction.copyURL.send()
		}
		copyURLButton.pressEffect = .scaleDown
		copyURLButton.enablesCheckmarkFeedback = true
		siteControlsButton.configureIcon(symbol: "slider.horizontal.2.square", pointSize: 16, weight: .medium, tooltip: "Site Controls", size: 28) { [weak self] in self?.toggleSiteControlsPopover() }
		addressOverlayStack.setHuggingPriority(.required, for: .horizontal)
		for v: NSView in [pinnedExtensionsBar, copyURLButton, siteControlsButton] {
			addressOverlayStack.addArrangedSubview(v)
		}
		addressOverlayStack.isHidden = true
		addressContainer.addSubviews(addressBarLabel, addressOverlayStack)
		addressBarLabel.snp.makeConstraints { $0.leading.equalToSuperview().offset(13); $0.trailing.equalToSuperview().inset(10); $0.top.bottom.equalToSuperview() }
		addressOverlayStack.snp.makeConstraints { $0.trailing.equalToSuperview().inset(4); $0.centerY.equalToSuperview() }
		addressContainer.onClick = { [weak self] in self?.host?.presentCommandPalette(mode: .openLocation) }
		addressContainer.onHoverChanged = { [weak self] _ in self?.updateAddressOverlay() }
		progressBar.install(of: addressContainer)
		addressContainer.snp.makeConstraints { $0.height.equalTo(36) }

		downloadsTray.onPreviewFile = { [weak self] in self?.host?.previewDownloadedFile($0, sourceScreenRect: $1) }
		downloadsTray.onVisibilityChanged = { [weak self] visible in
			if !visible {
				self?.host?.transientSidebarUIDidDismiss()
			}
		}
		agentPopover.onVisibilityChanged = { [weak self] visible in
			guard let self else { return }
			self.footerHost.rootView = self.makeFooterView()
			if !visible {
				self.host?.transientSidebarUIDidDismiss()
			}
		}
		updateHintView.onRestartAndUpdate = { [weak self] in self?.updater?.restartAndUpdate() }
		updateHintView.onOpenReleaseNotes = { [weak self] url in
			guard let self else { return }
			_ = self.store.openTab(url: url, kind: .today, select: true)
			self.updater?.dismissUpdatedHint()
		}
		updateHintView.onDismissUpdated = { [weak self] in self?.updater?.dismissUpdatedHint() }
		updateHintView.onLayoutImpactChanged = { [weak self] animated, duration, timing in
			self?.syncFooterBackdropAndInsets(animated: animated, duration: duration, timing: timing)
		}
		updateHintView.onInteractionEnded = { [weak self] in self?.host?.transientSidebarUIDidDismiss() }
		addSpaceButton.configureIcon(symbol: "plus", pointSize: 16, weight: .medium, tooltip: "New Space", size: 28) { [weak self] in
			if let self {
				self.presentSpaceEditor(editing: nil, relativeTo: self.addSpaceButton)
			}
		}

		spaceCarouselClipView.wantsLayer = true
		spaceCarouselClipView.layer?.masksToBounds = true
		view.addSubviews(toolbarStack, downloadsTray.anchorView, spaceBarStack, addSpaceButton, addressContainer, spaceCarouselClipView, footerBackdrop, footerHost, updateHintView, agentPopover, downloadsTray)

		toolbarStack.snp.makeConstraints {
			toolbarAligner.leadingConstraint = $0.leading.equalToSuperview().offset(toolbarAligner.lastLeading).constraint
			$0.trailing.equalToSuperview().inset(6).priority(999)
			toolbarAligner.topConstraint = $0.top.equalToSuperview().offset(toolbarAligner.lastTop).constraint
			$0.height.equalTo(32)
		}
		addressContainer.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999)
			$0.top.equalTo(toolbarStack.snp.bottom).offset(8)
		}
		spaceCarouselClipView.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview()
			$0.top.equalTo(addressContainer.snp.bottom).offset(4)
			$0.bottom.equalTo(spaceBarStack.snp.top)
		}
		footerBackdrop.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview()
			$0.top.equalTo(footerHost.snp.top).offset(-SidebarFooterBackdropView.fadeHeight)
			$0.bottom.equalTo(spaceBarStack.snp.top)
		}
		updateHintView.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(8)
			$0.bottom.equalTo(spaceBarStack.snp.top).offset(-6)
		}
		footerHost.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(8)
			$0.bottom.equalTo(spaceBarStack.snp.top).offset(-6).priority(750)
			footerAboveUpdateHintConstraint = $0.bottom.lessThanOrEqualTo(updateHintView.snp.top).offset(-6).constraint
		}
		footerAboveUpdateHintConstraint?.deactivate()
		agentPopover.snp.makeConstraints {
			$0.leading.trailing.equalToSuperview().inset(8)
			$0.bottom.equalTo(footerHost.snp.top).offset(-6)
		}
		downloadsTray.snp.makeConstraints { $0.leading.trailing.equalToSuperview(); $0.bottom.equalTo(spaceBarStack.snp.top) }
		downloadsTray.anchorView.snp.makeConstraints { $0.leading.equalToSuperview().inset(10); $0.centerY.equalTo(spaceBarStack) }
		spaceBarStack.snp.makeConstraints {
			$0.centerX.equalToSuperview(); $0.bottom.equalToSuperview().inset(9); $0.height.equalTo(28)
			$0.leading.greaterThanOrEqualTo(downloadsTray.anchorView.snp.trailing).offset(6).priority(999)
			$0.trailing.lessThanOrEqualTo(addSpaceButton.snp.leading).offset(-6).priority(999)
		}
		addSpaceButton.snp.makeConstraints { $0.trailing.equalToSuperview().inset(10).priority(999); $0.centerY.equalTo(spaceBarStack) }
	}

	// MARK: - Context Menus & Popovers

	func makeTabContextMenu(for tab: TabRecord) -> NSMenu {
		let menu = NSMenu()
		menu.autoenablesItems = false
		let tabID = tab.id
		menu.addAction("Copy Link") { [weak self] in
			NSPasteboard.copyString(tab.url)
			if let url = URL(string: tab.url) {
				self?.host?.showCopiedURLToast(for: url, title: tabID == self?.store.activeTabID ? "Copied Current URL" : "Copied Link")
			}
		}
		menu.addShareMenuItem(for: URL(string: tab.url).map { [$0] } ?? [tab.url])
		menu.addItem(.separator())
		menu.addAction("Rename…") { [weak self] in
			guard let self, let current = self.store.tabs[id: tabID] else { return }
			NSAlert.promptText(title: "Rename Tab", initial: current.displayTitle, placeholder: current.title, confirmTitle: "Save", in: self.view.window, allowModalFallback: false) {
				self.store.renameTab(tabID, customTitle: $0)
			}
		}
		let playing = store.runtimeState(for: tabID).isAudioPlaying
		menu.addAction(tab.isMuted ? "Unmute" : "Mute") { [weak self] in self?.host?.toggleMute(tabID) }.isEnabled = tab.isMuted || playing
		menu.addItem(.separator())
		menu.addAction("Duplicate") { [weak self] in _ = self?.store.duplicateTab(tabID) }
		let moveItem = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
		if store.isPrivate || store.spaces.count <= 1 {
			moveItem.isEnabled = false
		} else {
			let sub = NSMenu()
			sub.autoenablesItems = false
			for space in store.spaces {
				let item = sub.addAction(space.displayLabel) { [weak self] in self?.moveTabToSpace(tabID, spaceID: space.id) }
				if space.id == tab.spaceID {
					item.state = .on; item.isEnabled = false
				}
			}
			moveItem.submenu = sub
		}
		menu.addItem(moveItem)
		menu.addItem(.separator())
		menu.addAction("Archive Tab") { [weak self] in
			if let self, let current = self.store.tabs[id: tabID] {
				self.store.removeTabsAfterConfirmingUnload([current], in: current.spaceID ?? self.store.activeSpaceID)
			}
		}
		menu.addAction("Archive Tabs Below") { [weak self] in
			if let self {
				self.store.removeTabsAfterConfirmingUnload(self.store.tabsBelow(tabID), partial: true, in: self.store.tabs[id: tabID]?.spaceID ?? self.store.activeSpaceID)
			}
		}.isEnabled = !store.tabsBelow(tabID).isEmpty
		return menu
	}

	private func moveTabToSpace(_ tabID: UUID, spaceID targetSpaceID: UUID) {
		guard let tab = store.tabs[id: tabID], let target = store.spaces[id: targetSpaceID], tab.spaceID != targetSpaceID else { return }
		let wasFavorite = tab.kind == .favorite
		let shouldSlide = store.activeSpace?.id != targetSpaceID
		let affected = tab.profileID != target.profileID ? [tabID] : []
		store.guardUnload(of: affected) { [weak self] _ in
			guard let self else { return }
			_ = self.store.moveTabToSpace(tabID, spaceID: targetSpaceID, select: !shouldSlide)
			if shouldSlide {
				self.transitionToSpace(targetSpaceID, pinSharedFavorites: !wasFavorite, revealTabID: tabID)
			} else {
				self.activePage?.scrollTabIntoView(tabID)
			}
		}
	}

	private var hasFooterHostContent: Bool {
		store.primaryNowPlaying != nil || store.sidebarAgentIndicatorLabel != nil
	}

	private var currentFooterScrollInset: CGFloat {
		let hostHeight = hasFooterHostContent ? max(footerHost.fittingSize.height, footerHost.bounds.height) : 0
		let hintHeight = updateHintView.restingHeight
		let gap: CGFloat = (hostHeight > 1 && hintHeight > 1) ? 6 : 0
		let total = hostHeight + hintHeight + gap
		return total > 1 ? total + 12 : 0
	}

	private func makeFooterView() -> SidebarFooterView {
		SidebarFooterView(
			store: store,
			isAgentPopoverOpen: agentPopover.isVisible,
			onToggleAgentPopover: { [weak self] in self?.toggleAgentPopover() },
			onTogglePlayPause: { [weak self] id, playing in self?.host?.togglePlayPause(id, isCurrentlyPlaying: playing) },
			onToggleMute: { [weak self] in self?.host?.toggleMute($0) },
			onTogglePiP: { [weak self] in self?.host?.togglePiP($0) }
		)
	}

	private func syncFooterBackdropAndInsets(animated: Bool = false, duration: CFTimeInterval = 0, timing: CAMediaTimingFunction = .mosaicEaseOut) {
		let hostActive = hasFooterHostContent
		let hintActive = updateHintView.isDisplayed
		let applyConstraints = {
			if hintActive {
				self.footerAboveUpdateHintConstraint?.update(offset: hostActive ? -6 : 0)
				self.footerAboveUpdateHintConstraint?.activate()
			} else {
				self.footerAboveUpdateHintConstraint?.deactivate()
			}
		}
		if animated, duration > 0 {
			NSAnimationContext.runAnimationGroup { ctx in
				ctx.duration = duration
				ctx.timingFunction = timing
				ctx.allowsImplicitAnimation = true
				applyConstraints()
				self.view.layoutSubtreeIfNeeded()
			}
		} else {
			applyConstraints()
		}
		let hasFooter = hostActive || hintActive
		footerBackdrop.isHidden = !hasFooter
		let inset = hasFooter ? currentFooterScrollInset : 0
		activePage?.setBottomScrollInset(inset)
		for page in cachedPages.values {
			page.setBottomScrollInset(inset)
		}
	}

	private func toggleAgentPopover() {
		if agentPopover.isVisible {
			agentPopover.dismiss(); return
		}
		guard !store.isPrivate else { return }
		closeActivePopover()
		downloadsTray.dismiss(animated: false)
		let content = SidebarAgentPopoverView(
			store: store,
			onSelectTab: { [weak self] id in
				self?.store.selectTab(id)
				self?.agentPopover.dismiss()
			},
			onCloseTab: { [weak self] id in
				self?.host?.closeTab(id, forceDelete: true)
			}
		)
		agentPopover.present(content: content, anchorView: footerHost)
	}

	private func toggleSiteControlsPopover() {
		if activePopover?.kind == .siteControls, activePopover?.popover.isShown == true {
			closeActivePopover(); return
		}
		guard toolbarWebView != nil || store.activeTab != nil else { return }
		closeActivePopover()
		let content = SiteControlsPopoverView(store: store, adblockManager: adblockManager, extensionManager: extensionManager, host: host) { [weak self] work in
			self?.closeActivePopover()
			Task { @MainActor in work() }
		}
		let buttonRect = addressContainer.convert(siteControlsButton.bounds, from: siteControlsButton)
		activePopover = (NSPopover.showSwiftUI(
			content, width: SiteControlsPopoverView.popoverWidth,
			relativeTo: NSRect(x: buttonRect.minX, y: 0, width: buttonRect.width, height: addressContainer.bounds.height),
			of: addressContainer, preferredEdge: .minY, delegate: self
		), .siteControls)
		updateAddressOverlay()
	}

	private func toggleTranslationPopover() {
		if activePopover?.kind == .translation, activePopover?.popover.isShown == true {
			closeActivePopover(); return
		}
		guard let controller = toolbarWebView?.translation, controller.state.isVisibleInAddressBar else { return }
		closeActivePopover()
		let popover = NSPopover.showTranslationPopover(controller: controller, relativeTo: addressBarLabel.statusAnchorView, in: addressContainer, delegate: self)
		activePopover = (popover, .translation)
		updateAddressOverlay()
	}

	private func makeHistoryMenu(isBack: Bool) -> NSMenu? {
		guard let webView = host?.activeTargetWebView else { return nil }
		let entries = isBack ? Array(webView.backForwardList.backList.reversed().prefix(15)) : Array(webView.backForwardList.forwardList.prefix(15))
		guard !entries.isEmpty else { return nil }
		let menu = NSMenu()
		for entry in entries {
			let hostName = entry.url.host(percentEncoded: false) ?? ""
			let raw = entry.title?.nonEmptyTrimmed ?? (hostName.isEmpty ? entry.url.absoluteString : hostName)
			let item = menu.addAction(raw.count > 48 ? String(raw.prefix(47)) + "…" : raw) { [weak webView] in webView?.go(to: entry) }
			item.setVisibleImage((store.isPrivate ? nil : FaviconCache.shared.cachedImage(for: hostName)) ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil), size: NSSize(width: 16, height: 16))
		}
		return menu
	}

	private func showHistoryMenu(isBack: Bool) {
		guard let menu = makeHistoryMenu(isBack: isBack) else { return }
		let button = isBack ? backButton : forwardButton
		menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 6), in: button)
	}

	func showSpaceMenu(relativeTo button: NSView, headerRow: ClickableView) {
		guard let space = store.activeSpace else { return }
		let menu = NSMenu()
		menu.addAction("Edit Space…") { [weak self] in self?.presentSpaceEditor(editing: space) }
		menu.addAction("New Folder…") { [weak self] in self?.promptNewFolder() }
		menu.addAction("New Space…") { [weak self, weak headerRow] in self?.presentSpaceEditor(editing: nil, relativeTo: headerRow) }
		if store.spaces.count > 1 {
			menu.addItem(.separator())
			menu.addAction("Delete Space") { [weak self] in
				guard let self else { return }
				let tabIDs = self.store.tabs.elements.filter { $0.spaceID == space.id }.map(\.id)
				self.store.guardUnload(of: tabIDs) { _ in self.store.deleteSpace(space.id) }
			}
		}
		menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
		headerRow.syncHover()
	}
}

extension SidebarViewController: NSPopoverDelegate {
	func popoverDidClose(_ notification: Notification) {
		guard let popover = notification.object as? NSPopover, let active = activePopover, popover === active.popover else { return }
		activePopover = nil
		if active.kind == .siteControls || active.kind == .translation {
			addressContainer.syncHover(); updateAddressOverlay()
		}
		host?.transientSidebarUIDidDismiss()
	}
}
