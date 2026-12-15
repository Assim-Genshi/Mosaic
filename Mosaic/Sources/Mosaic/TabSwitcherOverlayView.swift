import AppKit
import SnapKit

struct TabSwitcherState: Equatable, Sendable {
	private(set) var isActive = false
	private(set) var tabs: [TabRecord] = []
	private(set) var selectedIndex = 0

	var selectedTab: TabRecord? {
		isActive && tabs.indices.contains(selectedIndex) ? tabs[selectedIndex] : nil
	}

	@discardableResult
	mutating func begin(tabs: [TabRecord], activeTabID: UUID?, backward: Bool) -> Bool {
		guard tabs.count > 1 else { return false }
		self.tabs = tabs
		selectedIndex = backward ? tabs.count - 1 : (tabs.first?.id == activeTabID ? 1 : 0)
		isActive = true
		return true
	}

	mutating func step(delta: Int) {
		guard isActive, !tabs.isEmpty else { return }
		selectedIndex = (selectedIndex + delta + tabs.count) % tabs.count
	}

	mutating func select(index: Int) {
		guard isActive, tabs.indices.contains(index) else { return }
		selectedIndex = index
	}

	@discardableResult
	mutating func commit() -> TabRecord? {
		let chosen = selectedTab
		cancel()
		return chosen
	}

	mutating func cancel() {
		isActive = false
		tabs.removeAll()
		selectedIndex = 0
	}
}

@MainActor
final class TabSwitcherOverlayView: NSView {
	private static let maxVisibleTabs = 5
	private static let defaultThumbWidth: CGFloat = 164
	private static let minThumbWidth: CGFloat = 84
	private static let thumbAspectRatio: CGFloat = 10.0 / 16.0
	private static let cardInset: CGFloat = 7
	private static let containerInset: CGFloat = 12
	private static let cardSpacing: CGFloat = 6

	var holdRevealDelay: Duration = .milliseconds(140)
	var isSessionActive: Bool {
		state.isActive
	}

	var isHUDVisible: Bool {
		!isHidden
	}

	var displayedTabs: [TabRecord] {
		state.tabs
	}

	var selectedIndex: Int {
		state.selectedIndex
	}

	private var state = TabSwitcherState()

	private let store: BrowserStore
	private let pool: WebTabPool
	private let glassView = NSGlassEffectView()
	private let cardsStack = NSStackView.make(.horizontal, spacing: TabSwitcherOverlayView.cardSpacing)
	private var cards: [TabSwitcherCardView] = []
	private var revealTask: Task<Void, Never>?
	private var previewTask: Task<Void, Never>?
	private var sessionToken = 0

	init(store: BrowserStore, pool: WebTabPool) {
		self.store = store
		self.pool = pool
		super.init(frame: .zero)
		isHidden = true
		applyDropShadow(alpha: 0.28, radius: 22, offset: NSSize(width: 0, height: -8))

		glassView.cornerRadius = 24
		glassView.effectIsInteractive = true
		let content = NSView()
		content.addSubview(cardsStack)
		cardsStack.pinEdges(to: content, horizontal: Self.containerInset, vertical: Self.containerInset)
		glassView.contentView = content
		addSubview(glassView)
		glassView.pinEdges(to: self)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func layout() {
		super.layout()
		updateRoundedShadowPath(radius: 24)
	}

	func previewImage(for tabID: UUID) -> NSImage? {
		cards.first { $0.tabID == tabID }?.previewImage
	}

	func handleKeyEvent(_ event: NSEvent, in hostWindow: NSWindow?) -> Bool {
		let mods = event.modifierFlags.intersection([.control, .shift, .option, .command])
		let isCtrlTab = event.keyCode == 48 && (mods == .control || mods == [.control, .shift])

		if !isSessionActive {
			guard isCtrlTab, let hostWindow, event.window === hostWindow,
			      hostWindow.isKeyWindow, hostWindow.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
			beginOrStep(backward: mods.contains(.shift))
			return true
		}

		switch event.keyCode {
			case 48 where isCtrlTab: step(delta: mods.contains(.shift) ? -1 : 1)
			case 124: step(delta: 1)
			case 123: step(delta: -1)
			case 53: cancel()
			case 36, 76: commit()
			default: return false
		}
		return true
	}

	func handleFlagsChanged(_ event: NSEvent) {
		if isSessionActive, !event.modifierFlags.contains(.control) {
			commit()
		}
	}

	func beginOrStep(backward: Bool) {
		if state.isActive {
			step(delta: backward ? -1 : 1); return
		}
		guard let spaceID = store.activeSpaceID else { return }
		let tabs = store.recentTabs(in: spaceID, limit: Self.maxVisibleTabs)
		guard state.begin(tabs: tabs, activeTabID: store.activeTabID, backward: backward) else { return }

		sessionToken &+= 1
		let token = sessionToken

		revealTask?.cancel()
		if holdRevealDelay <= .zero {
			revealHUD()
		} else {
			let delay = holdRevealDelay
			revealTask = Task { @MainActor [weak self] in
				try? await Task.sleep(for: delay)
				guard let self, !Task.isCancelled, self.state.isActive, self.sessionToken == token else { return }
				self.revealHUD()
			}
		}
	}

	func commit() {
		guard let chosen = state.commit() else { return }
		resetHUD()
		if store.activeTabID != chosen.id {
			store.selectTab(chosen.id)
		}
	}

	func cancel() {
		guard state.isActive || !isHidden else { return }
		state.cancel()
		resetHUD()
	}

	private func resetHUD() {
		sessionToken &+= 1
		revealTask?.cancel(); revealTask = nil
		previewTask?.cancel(); previewTask = nil
		isHidden = true
		cards.removeAll()
		cardsStack.clearArrangedSubviews()
	}

	private func step(delta: Int) {
		guard state.isActive else { return }
		state.step(delta: delta)
		if isHidden {
			revealHUD()
		} else {
			updateSelectionUI()
		}
	}

	private func revealHUD() {
		revealTask?.cancel(); revealTask = nil
		guard state.isActive, isHidden else { return }
		if cards.isEmpty {
			rebuildCards(for: state.tabs)
			loadPreviews(for: state.tabs, token: sessionToken)
		}
		isHidden = false
		superview?.layoutSubtreeIfNeeded()
	}

	private func rebuildCards(for tabs: [TabRecord]) {
		cardsStack.clearArrangedSubviews()
		cards.removeAll()

		let count = CGFloat(tabs.count)
		let maxWidth = max(260, (superview?.bounds.width ?? 1200) - 40)
		let chromeWidth = Self.containerInset * 2 + max(0, count - 1) * Self.cardSpacing
		let thumbWidth = min(Self.defaultThumbWidth, max(Self.minThumbWidth, floor((maxWidth - chromeWidth) / count) - Self.cardInset * 2))
		let thumbSize = NSSize(width: thumbWidth, height: round(thumbWidth * Self.thumbAspectRatio))

		for (idx, tab) in tabs.enumerated() {
			let card = TabSwitcherCardView(
				tabID: tab.id,
				title: tab.displayTitle,
				favicon: FaviconCache.shared.cachedImage(for: tab, isPrivate: store.isPrivate),
				initialPreview: pool.cachedSnapshot(for: tab.id),
				thumbSize: thumbSize
			)
			card.onClick = { [weak self] in
				guard let self, self.state.isActive else { return }
				self.state.select(index: idx)
				self.commit()
			}
			cards.append(card)
			cardsStack.addArrangedSubview(card)
		}
		updateSelectionUI()
	}

	private func loadPreviews(for tabs: [TabRecord], token: Int) {
		previewTask?.cancel()
		let activeID = store.activeTabID
		let isPrivate = store.isPrivate
		let requests: [(id: UUID, preferLive: Bool)] = tabs.compactMap { tab in
			let preferLive = tab.id == activeID && pool.webView(for: tab.id)?.window != nil
			return (!preferLive && pool.cachedSnapshot(for: tab.id) != nil) ? nil : (tab.id, preferLive)
		}
		guard !requests.isEmpty else { return }
		previewTask = Task { @MainActor [weak self] in
			guard let self else { return }
			await withTaskGroup(of: Void.self) { group in
				for req in requests {
					group.addTask { await self.loadPreview(for: req.id, preferLive: req.preferLive, isPrivate: isPrivate, token: token) }
				}
			}
		}
	}

	private func loadPreview(for id: UUID, preferLive: Bool, isPrivate: Bool, token: Int) async {
		guard let image = await pool.resolveSnapshot(for: id, preferLive: preferLive, isPrivate: isPrivate),
		      !Task.isCancelled, sessionToken == token else { return }
		cards.first { $0.tabID == id }?.setPreview(image)
	}

	private func updateSelectionUI() {
		for (idx, card) in cards.enumerated() {
			card.setSelected(idx == selectedIndex)
		}
	}
}

@MainActor
private final class TabSwitcherCardView: ClickableView {
	let tabID: UUID
	private(set) var previewImage: NSImage?

	private let thumbnailBox = NSView()
	private let snapshotLayer = CALayer()
	private let placeholderIcon = NSImageView()
	private let faviconView = NSImageView()
	private let titleLabel = NSTextField(labelWithString: "")
	private var isSelectedCard = false

	init(tabID: UUID, title: String, favicon: NSImage?, initialPreview: NSImage?, thumbSize: NSSize) {
		self.tabID = tabID
		super.init(frame: .zero, installsHover: false)
		absorbsChildClicks = true
		styleRounded(radius: 12, borderWidth: 0.5)

		thumbnailBox.styleRounded(radius: 8, borderWidth: 0.5, clips: true)
		snapshotLayer.contentsGravity = .resizeAspectFill
		snapshotLayer.masksToBounds = true
		thumbnailBox.layer?.addSublayer(snapshotLayer)

		placeholderIcon.imageScaling = .scaleProportionallyDown
		if let favicon {
			placeholderIcon.image = favicon
			placeholderIcon.styleRounded(radius: 6, clips: true)
		} else {
			placeholderIcon.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
			placeholderIcon.symbolConfiguration = .init(pointSize: 22, weight: .regular)
			placeholderIcon.contentTintColor = .tertiaryLabelColor
		}
		thumbnailBox.addSubview(placeholderIcon)
		placeholderIcon.snp.makeConstraints { $0.center.equalToSuperview(); $0.size.equalTo(26) }

		faviconView.styleRounded(radius: 3.5, clips: true)
		faviconView.imageScaling = .scaleProportionallyDown
		faviconView.image = favicon
		faviconView.snp.makeConstraints { $0.size.equalTo(15) }

		titleLabel.stringValue = title
		titleLabel.configureLabel(size: 12, weight: .medium, color: .labelColor, lineBreak: .byTruncatingTail, compressible: true)

		let titleRow = NSStackView.make(.horizontal, spacing: 6, views: [faviconView, titleLabel])
		addSubviews(thumbnailBox, titleRow)
		thumbnailBox.snp.makeConstraints {
			$0.top.leading.trailing.equalToSuperview().inset(7)
			$0.width.equalTo(thumbSize.width)
			$0.height.equalTo(thumbSize.height)
		}
		titleRow.snp.makeConstraints {
			$0.top.equalTo(thumbnailBox.snp.bottom).offset(8)
			$0.leading.trailing.equalTo(thumbnailBox)
			$0.bottom.equalToSuperview().inset(8)
			$0.height.equalTo(18)
		}

		if let initialPreview {
			setPreview(initialPreview)
		}
		updateColors()
	}

	override func layout() {
		super.layout()
		CATransaction.withoutAnimation { snapshotLayer.frame = thumbnailBox.bounds }
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		updateColors()
	}

	func setSelected(_ selected: Bool) {
		isSelectedCard = selected
		titleLabel.font = .systemFont(ofSize: 12, weight: selected ? .semibold : .medium)
		updateColors()
	}

	func setPreview(_ image: NSImage) {
		previewImage = image
		CATransaction.withoutAnimation { snapshotLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) }
		placeholderIcon.isHidden = true
	}

	private func updateColors() {
		let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
		layer?.backgroundColor = (isSelectedCard ? NSColor.color(alpha: dark ? 0.18 : 0.09, dark: dark) : .clear).cgColor
		layer?.borderColor = (isSelectedCard ? NSColor.color(alpha: dark ? 0.14 : 0.09, dark: dark) : .clear).cgColor
		thumbnailBox.layer?.borderColor = NSColor.color(alpha: dark ? 0.12 : 0.10, dark: dark).cgColor
		thumbnailBox.layer?.backgroundColor = NSColor.color(alpha: dark ? 0.06 : 0.05, dark: dark).cgColor
		faviconView.layer?.backgroundColor = (faviconView.image == nil ? NSColor.color(alpha: 0.14, dark: dark) : .clear).cgColor
	}
}
