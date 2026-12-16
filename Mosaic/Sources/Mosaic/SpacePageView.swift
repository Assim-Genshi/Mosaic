import AppKit
import SnapKit

let mosaicTabDragPasteboardType = NSPasteboard.PasteboardType("build.miguel.Mosaic.tabID")

@MainActor
final class SidebarNode: NSObject {
	enum Kind: Hashable { case folder(UUID), tab(UUID), divider, newTabButton }
	let kind: Kind
	init(_ kind: Kind) {
		self.kind = kind
	}
}

@MainActor
private final class SidebarScrollView: NSScrollView {
	var onScrollWheel: ((NSEvent) -> Bool)?
	var onScrollChanged: (() -> Void)?

	override func scrollWheel(with event: NSEvent) {
		if onScrollWheel?(event) != true {
			super.scrollWheel(with: event)
		}
	}

	override func reflectScrolledClipView(_ cView: NSClipView) {
		super.reflectScrolledClipView(cView)
		onScrollChanged?()
	}
}

@MainActor
private final class FlippedView: NSView {
	override var isFlipped: Bool { true }
}

@MainActor
final class FullWidthOutlineView: NSOutlineView {
	var contextMenuProvider: ((Int) -> NSMenu?)?

	override func frameOfOutlineCell(atRow _: Int) -> NSRect {
		.zero
	}

	override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
		var rect = super.frameOfCell(atColumn: column, row: row)
		let indent = CGFloat(max(0, level(forRow: row))) * indentationPerLevel
		rect.origin.x = indent
		rect.size.width = max(0, (enclosingScrollView?.contentView.bounds.width ?? bounds.width) - indent)
		return rect
	}

	/// Bypass super.menu(for:) so NSTableView doesn't draw its rectangular context-menu outline over pill rows.
	override func menu(for event: NSEvent) -> NSMenu? {
		contextMenuProvider?(row(at: convert(event.locationInWindow, from: nil)))
	}
}

@MainActor
final class SpacePageView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
	let store: BrowserStore
	weak var sidebar: SidebarViewController?
	private(set) var spaceID: UUID

	let favoritesGrid = FavoritesGridView()
	private let contentContainer = NSView()
	let spaceHeaderRow = ClickableView()

	private var contentTopOffset: CGFloat {
		favoritesGrid.isHidden ? 7 : 10
	}

	private var contentTopConstraint: Constraint?
	private let spaceHeaderEmoji = NSTextField(labelWithString: "")
	private let spaceHeaderBadge = NSView()
	private let spaceHeaderPrivateIcon = NSImageView()
	private let spaceHeaderChevronLayer = CALayer()
	private let spaceHeaderLabel = NSTextField(labelWithString: "")
	private let spaceMenuButton = HoverIconButton(cornerRadius: 6)
	private let scrollView = SidebarScrollView()
	let outlineView = FullWidthOutlineView()

	enum SelectionOverride: Equatable { case live, frozen(UUID?) }

	private enum ToggleTransition {
		case pinnedSection(collapsing: Bool)
		case folder(collapsing: Bool)

		var isCollapsing: Bool {
			switch self {
				case let .pinnedSection(c), let .folder(c): c
			}
		}
	}

	private struct OutlineStructure: Equatable {
		let spaceID: UUID
		let isPinnedExpanded: Bool
		let rootKinds: [SidebarNode.Kind]
		let childKinds: [UUID: [SidebarNode.Kind]]
		let folderStates: [UUID: Bool]
	}

	private var rootNodes: [SidebarNode] = []
	private var folderChildNodes: [UUID: [SidebarNode]] = [:]
	private var nodeCache: [SidebarNode.Kind: SidebarNode] = [:]
	private var lastOutlineStructure: OutlineStructure?
	private var hasTodayTabs = false
	private(set) var palette: SpacePalette = .defaultGraphite
	private var isReloadingOutline = false
	private(set) var isDraggingTab = false
	private var selectionOverride: SelectionOverride = .live
	private var renderedActiveTabID: UUID?
	private var renderedTintHex = ""
	private var animationGeneration = 0
	private var activeAnimationCleanup: (() -> Void)?
	var isDirty = false

	private(set) var hasBottomOverflow = false

	private func syncBottomOverflow() {
		let overflow: Bool = if scrollView.bounds.height > 0, outlineView.numberOfRows > 0 {
			outlineView.rect(ofRow: outlineView.numberOfRows - 1).maxY - outlineView.intercellSpacing.height / 2 > scrollView.documentVisibleRect.maxY + 1
		} else {
			false
		}
		guard overflow != hasBottomOverflow else { return }
		hasBottomOverflow = overflow
		sidebar?.updateBottomBarDivider(for: self)
	}

	private var isTransitioning: Bool {
		selectionOverride != .live
	}

	private var effectiveActiveTabID: UUID? {
		resolvedActiveTabID(for: selectionOverride)
	}

	private func resolvedActiveTabID(for override: SelectionOverride) -> UUID? {
		switch override {
			case .live: store.activeTabID
			case let .frozen(id): id
		}
	}

	private var peekIndicators: [UUID: ActivePeekIndicator] {
		isTransitioning ? [:] : (sidebar?.peekIndicators ?? [:])
	}

	init(space: Space, store: BrowserStore, sidebar: SidebarViewController, selectionOverride: SelectionOverride = .live) {
		spaceID = space.id
		self.store = store
		self.sidebar = sidebar
		self.selectionOverride = selectionOverride
		super.init(frame: .zero)
		wantsLayer = true
		translatesAutoresizingMaskIntoConstraints = true
		autoresizingMask = [.width, .height]
		contentContainer.wantsLayer = true
		buildViews()
		applySpace(space)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		isTransitioning ? nil : super.hitTest(point)
	}

	override func layout() {
		super.layout()
		let clipWidth = scrollView.contentView.bounds.width
		if clipWidth > 0, abs(outlineView.frame.width - clipWidth) > 0.5 || abs((outlineView.tableColumns.first?.width ?? 0) - clipWidth) > 0.5 {
			outlineView.tableColumns.first?.width = clipWidth
			outlineView.frame.size.width = clipWidth
			outlineView.tile()
		}
		syncBottomOverflow()
	}

	// MARK: - Space & Transition Lifecycle

	func applySpace(_ space: Space) {
		spaceID = space.id
		isDirty = false
		applySpaceHeader(for: space)
		reloadContent(for: space)
	}

	func refreshIfNeeded(for space: Space) {
		let needsRefresh = isDirty || spaceID != space.id || renderedTintHex != space.tintHex
			|| renderedActiveTabID != effectiveActiveTabID || spaceHeaderLabel.stringValue != space.name
		if needsRefresh {
			applySpace(space)
		}
	}

	func beginTransition(activeTabID: UUID?) {
		clearActiveAnimation()
		selectionOverride = .frozen(activeTabID)
	}

	func prepareAsNeighbor(for space: Space, activeTabID: UUID?) {
		selectionOverride = .frozen(activeTabID)
		refreshIfNeeded(for: space)
	}

	func setSlideOffset(_ offsetX: CGFloat, splitFavoritesOffset: CGFloat? = nil) {
		let tx = CATransform3DMakeTranslation(offsetX, 0, 0)
		if let favOffset = splitFavoritesOffset {
			contentContainer.layer?.sublayerTransform = tx
			favoritesGrid.layer?.transform = CATransform3DMakeTranslation(favOffset, 0, 0)
		} else {
			layer?.sublayerTransform = tx
		}
	}

	func animateSlide(from: CGFloat, to: CGFloat, splitFavorites: (from: CGFloat, to: CGFloat)? = nil, initialVelocity: CGFloat) {
		func spring(_ target: CALayer?, keyPath: String = "sublayerTransform.translation.x", from: CGFloat, to: CGFloat) {
			target?.animateSpring(keyPath, from: from, to: to, stiffness: 620, damping: 49, initialVelocity: initialVelocity, maxDuration: 0.22, key: "spaceSlide")
		}
		if let fav = splitFavorites {
			spring(contentContainer.layer, from: from, to: to)
			if abs(fav.to - fav.from) > 0.5 {
				spring(favoritesGrid.layer, keyPath: "transform.translation.x", from: fav.from, to: fav.to)
			} else {
				CATransaction.withoutAnimation { favoritesGrid.layer?.transform = CATransform3DMakeTranslation(fav.to, 0, 0) }
			}
		} else {
			spring(layer, from: from, to: to)
		}
	}

	func endTransition(refresh: Bool) {
		for layer in [layer, contentContainer.layer, favoritesGrid.layer].compactMap(\.self) {
			layer.removeAnimation(forKey: "spaceSlide")
			layer.transform = CATransform3DIdentity
			layer.sublayerTransform = CATransform3DIdentity
		}
		guard isTransitioning else { return }
		selectionOverride = .live
		appearance = nil
		favoritesGrid.alphaValue = 1
		if refresh, let space = store.spaces[id: spaceID] {
			refreshIfNeeded(for: space)
		}
	}

	// MARK: - Updates & Scrolling

	func updateSpaceHeaderAppearance(animated: Bool = false) {
		guard !store.isPrivate, let space = store.spaces[id: spaceID] else { return }
		let hovered = !isTransitioning && spaceHeaderRow.isHovered
		spaceHeaderEmoji.stringValue = space.iconName
		spaceHeaderEmoji.isHidden = hovered
		let collapsed = !space.isPinnedExpanded
		let targetAngle: CGFloat = collapsed ? 0 : (spaceHeaderChevronLayer.isGeometryFlipped ? 1 : -1) * (.pi / 2)
		if animated, hovered, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
			spaceHeaderChevronLayer.animate("transform.rotation.z", to: targetAngle, duration: 0.16, timing: .mosaicEaseOut, key: "chevronRotation")
		} else {
			CATransaction.withoutAnimation {
				spaceHeaderChevronLayer.removeAnimation(forKey: "chevronRotation")
				spaceHeaderChevronLayer.setValue(targetAngle, forKeyPath: "transform.rotation.z")
			}
		}
		CATransaction.withoutAnimation { spaceHeaderChevronLayer.isHidden = !hovered }
		spaceHeaderRow.layer?.backgroundColor = (hovered ? palette.hoverFill : .clear).cgColor
		spaceMenuButton.isHidden = !hovered
	}

	private func resolveSpace(_ space: Space?) -> Space? {
		guard let space = space ?? store.spaces[id: spaceID] else { return nil }
		if renderedTintHex != space.tintHex {
			renderedTintHex = space.tintHex
			palette = space.palette
		}
		return space
	}

	func applySpaceHeader(for space: Space? = nil) {
		guard let space = resolveSpace(space) else { return }
		let primary = palette.primaryText
		if store.isPrivate {
			spaceHeaderPrivateIcon.contentTintColor = primary.withAlphaComponent(0.85)
		} else {
			spaceHeaderChevronLayer.setSymbol("chevron.right", pointSize: 12, weight: .semibold, color: primary.withAlphaComponent(0.85), scale: window?.backingScaleFactor ?? 2)
		}
		spaceHeaderLabel.stringValue = space.name
		spaceHeaderLabel.textColor = primary.withAlphaComponent(0.76)
		spaceMenuButton.contentTintColor = primary.withAlphaComponent(0.75)
		spaceMenuButton.hoverFill = palette.hoverFill
		updateSpaceHeaderAppearance()
	}

	func reloadContent(for space: Space? = nil) {
		guard let space = resolveSpace(space) else { return }
		isDirty = false
		renderedActiveTabID = effectiveActiveTabID
		reloadFavorites(for: space)
		reloadOutline(for: space)
	}

	func reloadFavorites(for space: Space? = nil, selectionOverride override: SelectionOverride? = nil) {
		guard let space = resolveSpace(space) else { return }
		favoritesGrid.update(
			tabs: store.favorites(for: space.profileID),
			activeTabID: resolvedActiveTabID(for: override ?? selectionOverride),
			isAudioPlaying: { [weak self] in self?.store.runtimeState(for: $0).isAudioPlaying ?? false },
			palette: palette,
			peekIndicators: peekIndicators
		)
		contentTopConstraint?.update(offset: contentTopOffset)
	}

	func reloadOutline(for space: Space? = nil, animated: Bool = true) {
		guard let space = resolveSpace(space) else { return }
		renderedActiveTabID = effectiveActiveTabID
		let activeAncestors: Set<UUID> = effectiveActiveTabID.flatMap { store.tabs[id: $0] }
			.flatMap { $0.spaceID == space.id && $0.kind == .pinned ? Set(folderAncestors(of: $0.folderID)) : nil } ?? []
		let oldStructure = lastOutlineStructure
		let structure = buildOutlineNodes(for: space.id, activeAncestors: activeAncestors)
		isReloadingOutline = true
		defer { isReloadingOutline = false }

		if oldStructure != structure {
			lastOutlineStructure = structure
			clearActiveAnimation()
			let canAnimate = animated && !isTransitioning && window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
			let transition = canAnimate ? detectTransition(from: oldStructure, to: structure) : nil

			var oldRects: [SidebarNode.Kind: NSRect] = [:]
			var oldIcons: [SidebarNode.Kind: (view: NSImageView, frame: NSRect)] = [:]
			if let transition {
				for row in 0..<outlineView.numberOfRows {
					guard let node = outlineView.item(atRow: row) as? SidebarNode else { continue }
					oldRects[node.kind] = outlineView.rect(ofRow: row)
					if transition.isCollapsing,
					   let icon = (outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? HoverTableCellView)?.collapseIconView {
						oldIcons[node.kind] = (icon, icon.convert(icon.bounds, to: outlineView))
					}
				}
			}

			outlineView.reloadData()
			syncExpansion(in: rootNodes)
			if let transition {
				outlineView.layoutSubtreeIfNeeded()
				animateToggle(transition, oldRects: oldRects, oldIcons: oldIcons)
			}
		} else {
			refreshVisibleCells()
		}

		if let activeID = effectiveActiveTabID, let row = outlineRow(forTabID: activeID) {
			if outlineView.selectedRow != row {
				outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
			}
		} else if outlineView.selectedRow >= 0 {
			outlineView.deselectAll(nil)
		}
		syncBottomOverflow()
	}

	private func clearActiveAnimation() {
		animationGeneration &+= 1
		let cleanup = activeAnimationCleanup
		activeAnimationCleanup = nil
		cleanup?()
	}

	private func syncExpansion(in nodes: [SidebarNode]) {
		for node in nodes {
			guard case let .folder(id) = node.kind else { continue }
			if let children = folderChildNodes[id], !children.isEmpty {
				outlineView.expandItem(node)
				syncExpansion(in: children)
			} else {
				outlineView.collapseItem(node)
			}
		}
	}

	private func detectTransition(from old: OutlineStructure?, to new: OutlineStructure) -> ToggleTransition? {
		guard let old, old.spaceID == new.spaceID else { return nil }
		if old.isPinnedExpanded != new.isPinnedExpanded {
			let isToday: (SidebarNode.Kind) -> Bool = { $0 == .divider || $0 == .newTabButton }
			let tail: ([SidebarNode.Kind]) -> [SidebarNode.Kind] = { kinds in
				kinds.firstIndex(where: isToday).map { Array(kinds[$0...]) } ?? []
			}
			return tail(old.rootKinds) == tail(new.rootKinds) ? .pinnedSection(collapsing: !new.isPinnedExpanded) : nil
		}
		let toggled = new.folderStates.compactMap { id, expanded in
			old.folderStates[id].flatMap { $0 != expanded ? !expanded : nil }
		}
		guard toggled.count == 1, old.rootKinds == new.rootKinds else { return nil }
		return .folder(collapsing: toggled[0])
	}

	private func animateToggle(
		_ transition: ToggleTransition,
		oldRects: [SidebarNode.Kind: NSRect],
		oldIcons: [SidebarNode.Kind: (view: NSImageView, frame: NSRect)]
	) {
		let timing = CAMediaTimingFunction(name: .default)
		let (duration, isCollapsing, isPinned): (CFTimeInterval, Bool, Bool) = switch transition {
			case let .pinnedSection(c): (0.125, c, true)
			case let .folder(c): (0.24, c, false)
		}

		let newRows: [(row: Int, kind: SidebarNode.Kind, rect: NSRect)] = (0..<outlineView.numberOfRows).compactMap { row in
			(outlineView.item(atRow: row) as? SidebarNode).map { (row, $0.kind, outlineView.rect(ofRow: row)) }
		}
		let newKinds = Set(newRows.map(\.kind))
		let removedRects = oldRects.filter { !newKinds.contains($0.key) }
		let insertedRows = newRows.filter { oldRects[$0.kind] == nil }
		guard !removedRects.isEmpty || !insertedRows.isEmpty else { return }

		let visibleRect = outlineView.visibleRect
		var animatedLayers: [CALayer] = []
		var collapseOverlay: NSView?
		func rowLayer(at row: Int) -> CALayer? {
			guard let rv = outlineView.rowView(atRow: row, makeIfNecessary: true) else { return nil }
			rv.wantsLayer = true
			return rv.layer
		}

		animationGeneration &+= 1
		let gen = animationGeneration
		CATransaction.animate({
			// 1. Surviving rows glide from oldY → newY.
			for entry in newRows {
				guard let oldRect = oldRects[entry.kind], abs(oldRect.minY - entry.rect.minY) > 0.5,
				      entry.rect.intersects(visibleRect) || oldRect.intersects(visibleRect),
				      let layer = rowLayer(at: entry.row) else { continue }
				layer.animate("transform.translation.y", from: oldRect.minY - entry.rect.minY, to: CGFloat(0), duration: duration, timing: timing, key: "outlineSlide")
				animatedLayers.append(layer)
			}

			// 2. Inserted rows: pinned section fades in place; folders pull down from a top-clipped drawer.
			if !insertedRows.isEmpty {
				let originY = insertedRows[0].rect.minY
				let width = outlineView.bounds.width
				var runHeight: [Int: CGFloat] = [:]
				if !isPinned {
					var cumulative: CGFloat = 0, runStart = 0
					for i in insertedRows.indices {
						cumulative += insertedRows[i].rect.height
						if i + 1 == insertedRows.count || insertedRows[i + 1].row != insertedRows[i].row + 1 {
							for j in runStart...i { runHeight[insertedRows[j].row] = cumulative }
							runStart = i + 1
						}
					}
				}
				for entry in insertedRows where entry.rect.intersects(visibleRect) {
					guard let layer = rowLayer(at: entry.row) else { continue }
					if isPinned {
						layer.animate("opacity", from: Float(0), to: Float(1), duration: duration, timing: timing, key: "outlineFade")
					} else {
						let travelH = runHeight[entry.row] ?? entry.rect.height
						let localY = entry.rect.minY - originY
						layer.animate("transform.translation.y", from: -travelH, to: CGFloat(0), duration: duration, timing: timing, key: "outlineSlide")
						let mask = CALayer()
						mask.backgroundColor = NSColor.white.cgColor
						mask.anchorPoint = .zero
						mask.bounds = CGRect(x: 0, y: 0, width: width + 32, height: entry.rect.height + travelH)
						mask.position = CGPoint(x: -16, y: -localY)
						layer.mask = mask
						mask.animate("position.y", from: travelH - localY, to: -localY, duration: duration, timing: timing, key: "outlineMask")
					}
					animatedLayers.append(layer)
				}
			}

			// 3. Collapsing rows: titles vanish immediately; cloned icons slide straight upward into originY.
			if isCollapsing, let originY = removedRects.values.map(\.minY).min(), let maxY = removedRects.values.map(\.maxY).max() {
				let clipH = maxY - originY
				let width = outlineView.bounds.width
				let clipView = FlippedView(frame: CGRect(x: 0, y: originY, width: width, height: clipH))
				clipView.wantsLayer = true
				clipView.layer?.masksToBounds = true
				clipView.layer?.zPosition = -1

				let iconStack = FlippedView(frame: CGRect(x: 0, y: -clipH, width: width, height: clipH))
				iconStack.wantsLayer = true
				for kind in removedRects.keys {
					guard let (src, frame) = oldIcons[kind] else { continue }
					let copy = NSImageView(frame: frame.offsetBy(dx: 0, dy: -originY))
					copy.wantsLayer = true
					copy.image = src.image
					copy.symbolConfiguration = src.symbolConfiguration
					copy.contentTintColor = src.contentTintColor
					copy.imageScaling = src.imageScaling
					if let r = src.layer?.cornerRadius, r > 0 {
						copy.styleRounded(radius: r, clips: src.layer?.masksToBounds ?? true)
					}
					iconStack.addSubview(copy)
				}
				clipView.addSubview(iconStack)
				outlineView.addSubview(clipView)
				collapseOverlay = clipView

				iconStack.layer?.animate("transform.translation.y", from: clipH, to: CGFloat(0), duration: duration, timing: timing, key: "drawerSlide")
				if isPinned {
					iconStack.alphaValue = 0
					iconStack.layer?.animate("opacity", from: Float(1), to: Float(0), duration: duration, timing: timing, key: "drawerFade")
				}
			}

			activeAnimationCleanup = {
				CATransaction.withoutAnimation {
					for layer in animatedLayers {
						layer.removeAnimation(forKey: "outlineSlide")
						layer.removeAnimation(forKey: "outlineFade")
						layer.mask?.removeAllAnimations()
						layer.mask = nil
					}
					collapseOverlay?.removeFromSuperview()
				}
			}
		}) { [weak self] in
			guard let self, self.animationGeneration == gen else { return }
			self.clearActiveAnimation()
		}
	}

	private func configureCell(_ cell: NSView, for kind: SidebarNode.Kind, activeID: UUID?, peeks: [UUID: ActivePeekIndicator]) {
		switch kind {
			case let .tab(tabID):
				guard let tab = store.tabs[id: tabID], let cell = cell as? SidebarTabCellView else { return }
				cell.configure(tab: tab, runtime: store.runtimeState(for: tabID), isSelected: tabID == activeID, palette: palette, isPrivate: store.isPrivate, peekIndicator: peeks[tabID])
			case let .folder(folderID):
				guard let folder = store.folders[id: folderID], let cell = cell as? SidebarFolderCellView else { return }
				cell.configure(symbol: folder.isExpanded ? "folder.fill" : "folder", title: folder.name, textColor: palette.primaryText, iconColor: palette.secondaryText, hoverFill: palette.hoverFill, weight: .semibold, iconPointSize: 16.5)
			case .divider:
				(cell as? SidebarDividerCellView)?.configure(palette: palette)
			case .newTabButton:
				(cell as? SidebarFolderCellView)?.configure(symbol: "plus", title: "New tab", textColor: palette.secondaryText, iconColor: palette.secondaryText, hoverFill: palette.hoverFill, weight: .medium, iconPointSize: 14)
		}
	}

	private func refreshVisibleCells(where predicate: (SidebarNode.Kind) -> Bool = { _ in true }) {
		let (peeks, activeID) = (peekIndicators, effectiveActiveTabID)
		for row in 0..<outlineView.numberOfRows {
			guard let node = outlineView.item(atRow: row) as? SidebarNode,
			      predicate(node.kind),
			      let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
			configureCell(cell, for: node.kind, activeID: activeID, peeks: peeks)
		}
	}

	func refreshVisibleTabCells(matching tabIDs: Set<UUID>? = nil) {
		refreshVisibleCells { kind in
			guard case let .tab(tabID) = kind else { return false }
			return tabIDs?.contains(tabID) ?? true
		}
		if tabIDs == nil || tabIDs!.contains(where: { store.tabs[id: $0]?.kind == .favorite }) {
			reloadFavorites()
		}
	}

	func scrollToTop() {
		scrollView.contentView.scroll(to: .zero)
		scrollView.reflectScrolledClipView(scrollView.contentView)
	}

	private func outlineRow(forTabID tabID: UUID) -> Int? {
		guard let node = nodeCache[.tab(tabID)] else { return nil }
		let row = outlineView.row(forItem: node)
		return row >= 0 ? row : nil
	}

	func scrollTabIntoView(_ tabID: UUID) {
		if let row = outlineRow(forTabID: tabID) {
			outlineView.scrollRowToVisible(row)
		}
	}

	func setBottomScrollInset(_ inset: CGFloat) {
		let target = max(0, inset)
		guard abs(scrollView.contentInsets.bottom - target) > 0.5 else { return }
		scrollView.automaticallyAdjustsContentInsets = false
		scrollView.contentInsets.bottom = target
		scrollView.scrollerInsets.bottom = target
		syncBottomOverflow()
	}

	func folderAncestors(of startID: UUID?) -> [UUID] {
		var result: [UUID] = [], seen: Set<UUID> = [], cursor = startID
		while let id = cursor, seen.insert(id).inserted {
			result.append(id); cursor = store.folders[id: id]?.parentFolderID
		}
		return result
	}

	private func buildOutlineNodes(for spaceID: UUID, activeAncestors: Set<UUID>) -> OutlineStructure {
		var roots: [SidebarNode] = [], children: [UUID: [SidebarNode]] = [:], activeKinds: Set<SidebarNode.Kind> = []
		var childKinds: [UUID: [SidebarNode.Kind]] = [:], folderStates: [UUID: Bool] = [:]
		func node(_ kind: SidebarNode.Kind) -> SidebarNode {
			activeKinds.insert(kind)
			return nodeCache[kind] ?? { let n = SidebarNode(kind); nodeCache[kind] = n; return n }()
		}
		func populateFolder(_ folder: Folder) {
			folderStates[folder.id] = folder.isExpanded
			guard folder.isExpanded else {
				let list = (activeAncestors.contains(folder.id) ? effectiveActiveTabID : nil).map { [node(.tab($0))] } ?? []
				children[folder.id] = list
				childKinds[folder.id] = list.map(\.kind)
				return
			}
			var list: [SidebarNode] = []
			for sub in store.childFolders(of: folder.id) {
				list.append(node(.folder(sub.id))); populateFolder(sub)
			}
			for tab in store.pinnedTabs(in: spaceID, folderID: folder.id) {
				list.append(node(.tab(tab.id)))
			}
			children[folder.id] = list
			childKinds[folder.id] = list.map(\.kind)
		}
		let isPinnedExpanded = store.spaces[id: spaceID]?.isPinnedExpanded != false
		if !isPinnedExpanded {
			if let id = effectiveActiveTabID, let tab = store.tabs[id: id], tab.spaceID == spaceID, tab.kind == .pinned {
				roots.append(node(.tab(id)))
			}
		} else {
			for folder in store.rootFolders(in: spaceID) {
				roots.append(node(.folder(folder.id))); populateFolder(folder)
			}
			for tab in store.pinnedTabs(in: spaceID, folderID: nil) {
				roots.append(node(.tab(tab.id)))
			}
		}
		let today = store.todayTabs(in: spaceID)
		hasTodayTabs = !today.isEmpty
		if hasTodayTabs {
			roots.append(node(.divider))
		}
		roots.append(node(.newTabButton))
		roots += today.map { node(.tab($0.id)) }
		nodeCache = nodeCache.filter { activeKinds.contains($0.key) }
		rootNodes = roots
		folderChildNodes = children
		return OutlineStructure(spaceID: spaceID, isPinnedExpanded: isPinnedExpanded, rootKinds: roots.map(\.kind), childKinds: childKinds, folderStates: folderStates)
	}

	// MARK: - View Setup

	private func buildViews() {
		spaceHeaderRow.styleRounded(radius: 9)
		spaceHeaderBadge.wantsLayer = true
		spaceHeaderEmoji.font = .systemFont(ofSize: 13.5)
		spaceHeaderEmoji.alignment = .center
		spaceHeaderLabel.configureLabel(size: 13, weight: .semibold, lineBreak: .byTruncatingTail, compressible: true)
		spaceMenuButton.configureIcon(symbol: "ellipsis", pointSize: 13, weight: .semibold, tooltip: "Space Options", size: 24) { [weak self] in
			guard let self else { return }
			self.sidebar?.showSpaceMenu(relativeTo: self.spaceMenuButton, headerRow: self.spaceHeaderRow)
		}
		spaceMenuButton.isHidden = true
		if store.isPrivate {
			spaceHeaderEmoji.isHidden = true
			spaceHeaderPrivateIcon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
			spaceHeaderPrivateIcon.imageScaling = .scaleProportionallyDown
			spaceHeaderPrivateIcon.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: "Incognito Window")
			spaceHeaderBadge.addSubview(spaceHeaderPrivateIcon)
			spaceHeaderPrivateIcon.pinEdges(to: spaceHeaderBadge)
		} else {
			spaceHeaderRow.onHoverChanged = { [weak self] _ in self?.updateSpaceHeaderAppearance() }
			spaceHeaderRow.onClick = { [weak self] in self?.sidebar?.togglePinnedTabsCollapsed() }
			spaceHeaderChevronLayer.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
			spaceHeaderChevronLayer.position = CGPoint(x: 8, y: 8)
			spaceHeaderChevronLayer.contentsGravity = .center
			spaceHeaderChevronLayer.isHidden = true
			spaceHeaderBadge.layer?.addSublayer(spaceHeaderChevronLayer)
		}
		spaceHeaderRow.addSubviews(spaceHeaderEmoji, spaceHeaderBadge, spaceHeaderLabel, spaceMenuButton)
		spaceHeaderRow.snp.makeConstraints { $0.height.equalTo(36) }
		spaceHeaderBadge.snp.makeConstraints { $0.leading.equalToSuperview().offset(10); $0.centerY.equalToSuperview(); $0.size.equalTo(16) }
		spaceHeaderEmoji.snp.makeConstraints { $0.center.equalTo(spaceHeaderBadge) }
		spaceHeaderLabel.snp.makeConstraints { $0.leading.equalTo(spaceHeaderBadge.snp.trailing).offset(11); $0.centerY.equalToSuperview(); $0.trailing.lessThanOrEqualTo(spaceMenuButton.snp.leading).offset(-6) }
		spaceMenuButton.snp.makeConstraints { $0.trailing.equalToSuperview().inset(5); $0.centerY.equalToSuperview() }

		favoritesGrid.allowsDragging = !store.isPrivate
		favoritesGrid.onSelect = { [weak self] in self?.store.selectTab($0) }
		favoritesGrid.onDropTab = { [weak self] tabID, idx in
			if let self {
				self.store.moveTab(tabID, toKind: .favorite, spaceID: self.spaceID, folderID: nil, at: idx)
			}
		}
		favoritesGrid.makeContextMenu = { [weak self] in self?.sidebar?.makeTabContextMenu(for: $0) ?? NSMenu() }

		let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Sidebar"))
		column.minWidth = 0; column.resizingMask = .autoresizingMask
		outlineView.addTableColumn(column); outlineView.outlineTableColumn = column
		outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
		outlineView.style = .plain; outlineView.headerView = nil; outlineView.backgroundColor = .clear
		outlineView.selectionHighlightStyle = .none; outlineView.focusRingType = .none
		outlineView.indentationPerLevel = 15; outlineView.rowHeight = 37; outlineView.intercellSpacing = NSSize(width: 0, height: 4)
		outlineView.dataSource = self; outlineView.delegate = self
		outlineView.target = self; outlineView.action = #selector(outlineClicked(_:))
		outlineView.contextMenuProvider = { [weak self] in self?.makeOutlineContextMenu(forRow: $0) }
		outlineView.registerForDraggedTypes([mosaicTabDragPasteboardType])
		outlineView.setDraggingSourceOperationMask(.move, forLocal: true)

		scrollView.drawsBackground = false; scrollView.hasVerticalScroller = true; scrollView.hasHorizontalScroller = false
		scrollView.horizontalScrollElasticity = .none; scrollView.autohidesScrollers = true; scrollView.borderType = .noBorder
		scrollView.onScrollWheel = { [weak self] in self?.sidebar?.handleSidebarScrollWheel($0) ?? false }
		scrollView.onScrollChanged = { [weak self] in self?.syncBottomOverflow() }
		scrollView.documentView = outlineView

		contentContainer.addSubviews(spaceHeaderRow, scrollView)
		addSubviews(favoritesGrid, contentContainer)

		favoritesGrid.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999); $0.top.equalToSuperview().offset(4)
		}
		contentContainer.snp.makeConstraints {
			$0.leading.trailing.bottom.equalToSuperview()
			contentTopConstraint = $0.top.equalTo(favoritesGrid.snp.bottom).offset(contentTopOffset).constraint
		}
		spaceHeaderRow.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999); $0.top.equalToSuperview()
		}
		scrollView.snp.makeConstraints {
			$0.leading.equalToSuperview().inset(8); $0.trailing.equalToSuperview().inset(8).priority(999)
			$0.top.equalTo(spaceHeaderRow.snp.bottom).offset(4); $0.bottom.equalToSuperview()
		}
	}

	// MARK: - NSOutlineViewDataSource & Delegate

	func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
		guard let node = item as? SidebarNode else { return rootNodes.count }
		if case let .folder(id) = node.kind {
			return folderChildNodes[id]?.count ?? 0
		}
		return 0
	}

	func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
		guard let node = item as? SidebarNode else { return rootNodes[index] }
		if case let .folder(id) = node.kind, let list = folderChildNodes[id] {
			return list[index]
		}
		return SidebarNode(.divider)
	}

	func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool {
		if let node = item as? SidebarNode, case .folder = node.kind {
			return true
		}
		return false
	}

	func outlineView(_: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
		(item as? SidebarNode)?.kind == .divider ? 20 : 37
	}

	func outlineView(_: NSOutlineView, shouldSelectItem item: Any) -> Bool {
		guard let node = item as? SidebarNode, case .tab = node.kind else { return false }
		return true
	}

	@objc private func outlineClicked(_ sender: NSOutlineView) {
		let row = sender.clickedRow
		guard row >= 0, let node = sender.item(atRow: row) as? SidebarNode else { return }
		switch node.kind {
			case let .folder(id):
				guard let folder = store.folders[id: id] else { return }
				store.setFolderExpanded(id, isExpanded: !folder.isExpanded)
				reloadOutline()
			case .newTabButton:
				sidebar?.host?.presentCommandPalette(mode: .newTab)
			case .divider, .tab:
				break
		}
	}

	func outlineViewSelectionDidChange(_: Notification) {
		guard !isReloadingOutline, outlineView.selectedRow >= 0,
		      let node = outlineView.item(atRow: outlineView.selectedRow) as? SidebarNode,
		      case let .tab(tabID) = node.kind else { return }
		store.selectTab(tabID)
	}

	func outlineView(_: NSOutlineView, viewFor _: NSTableColumn?, item: Any) -> NSView? {
		guard let node = item as? SidebarNode else { return nil }
		let cell: NSView
		switch node.kind {
			case let .tab(tabID):
				guard store.tabs[id: tabID] != nil else { return nil }
				let tabCell = outlineView.dequeueCell(SidebarTabCellView.identifier) { SidebarTabCellView() }
				tabCell.onClose = { [weak self] forceDelete in self?.sidebar?.host?.closeTab(tabID, forceDelete: forceDelete) }
				tabCell.onResetPinned = { [weak self] in self?.sidebar?.host?.resetPinnedURL(tabID, activate: true) }
				tabCell.onToggleMute = { [weak self] in self?.sidebar?.host?.toggleMute(tabID) }
				cell = tabCell
			case let .folder(folderID):
				guard store.folders[id: folderID] != nil else { return nil }
				cell = outlineView.dequeueCell(SidebarFolderCellView.identifier) { SidebarFolderCellView() }
			case .divider:
				let dividerCell = outlineView.dequeueCell(SidebarDividerCellView.identifier) { SidebarDividerCellView() }
				dividerCell.onClear = { [weak self] in
					guard let self, let sid = self.store.activeSpaceID else { return }
					self.store.removeTabsAfterConfirmingUnload(self.store.todayTabs(in: sid), partial: true, in: sid)
				}
				cell = dividerCell
			case .newTabButton:
				cell = outlineView.dequeueCell(SidebarFolderCellView.identifier) { SidebarFolderCellView() }
		}
		configureCell(cell, for: node.kind, activeID: effectiveActiveTabID, peeks: peekIndicators)
		return cell
	}

	func outlineView(_: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
		guard let node = item as? SidebarNode, case let .tab(tabID) = node.kind else { return nil }
		let pb = NSPasteboardItem()
		pb.setString(tabID.uuidString, forType: mosaicTabDragPasteboardType)
		return pb
	}

	func outlineView(_: NSOutlineView, draggingSession _: NSDraggingSession, willBeginAt _: NSPoint, forItems _: [Any]) {
		isDraggingTab = true
		if !store.isPrivate {
			favoritesGrid.setDragActive(true, palette: palette); contentTopConstraint?.update(offset: contentTopOffset)
		}
	}

	func outlineView(_: NSOutlineView, draggingSession _: NSDraggingSession, endedAt _: NSPoint, operation _: NSDragOperation) {
		isDraggingTab = false
		if !store.isPrivate {
			favoritesGrid.setDragActive(false, palette: palette); contentTopConstraint?.update(offset: contentTopOffset)
		}
		sidebar?.host?.transientSidebarUIDidDismiss()
	}

	func outlineView(_: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
		guard info.draggingPasteboard.string(forType: mosaicTabDragPasteboardType) != nil else { return [] }
		if let node = item as? SidebarNode {
			if case .folder = node.kind {
				return .move
			}; return []
		}
		return index == NSOutlineViewDropOnItemIndex ? [] : .move
	}

	func outlineView(_: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
		guard let raw = info.draggingPasteboard.string(forType: mosaicTabDragPasteboardType),
		      let tabID = UUID(uuidString: raw) else { return false }
		if let node = item as? SidebarNode, case let .folder(folderID) = node.kind {
			let idx = index == NSOutlineViewDropOnItemIndex ? 0 : max(0, index - store.childFolders(of: folderID).count)
			store.moveTab(tabID, toKind: .pinned, spaceID: spaceID, folderID: folderID, at: idx)
			return true
		}
		let newTabIdx = rootNodes.firstIndex { $0.kind == .newTabButton } ?? rootNodes.count
		if !store.isPrivate, index <= (hasTodayTabs ? newTabIdx - 1 : newTabIdx) {
			if store.spaces[id: spaceID]?.isPinnedExpanded == false {
				store.setPinnedExpanded(true, for: spaceID)
				updateSpaceHeaderAppearance()
			}
			store.moveTab(tabID, toKind: .pinned, spaceID: spaceID, folderID: nil, at: max(0, index - store.rootFolders(in: spaceID).count))
		} else {
			store.moveTab(tabID, toKind: .today, spaceID: spaceID, folderID: nil, at: max(0, index - (newTabIdx + 1)))
		}
		return true
	}

	private func makeOutlineContextMenu(forRow row: Int) -> NSMenu? {
		guard let sidebar else { return nil }
		guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else {
			guard !store.isPrivate else { return nil }
			let menu = NSMenu()
			menu.addAction("New Folder…") { [weak sidebar] in sidebar?.promptNewFolder() }
			menu.addAction("New Space…") { [weak sidebar] in sidebar?.presentSpaceEditor() }
			return menu
		}
		switch node.kind {
			case let .tab(id): return store.tabs[id: id].map(sidebar.makeTabContextMenu(for:))
			case let .folder(id):
				guard let folder = store.folders[id: id] else { return nil }
				let menu = NSMenu()
				menu.addAction("Rename Folder…") { [weak self] in
					NSAlert.promptText(title: "Rename Folder", initial: folder.name, confirmTitle: "Save", in: self?.window, allowModalFallback: false) {
						self?.store.renameFolder(id, name: $0)
					}
				}
				menu.addAction("New Subfolder…") { [weak sidebar] in sidebar?.promptNewFolder(parentFolderID: id) }
				menu.addItem(.separator())
				menu.addAction("Delete Folder") { [weak self] in self?.store.deleteFolder(id) }
				return menu
			case .divider, .newTabButton:
				guard !store.isPrivate else { return nil }
				let menu = NSMenu()
				menu.addAction("New Folder…") { [weak sidebar] in sidebar?.promptNewFolder() }
				return menu
		}
	}
}
