import AppKit
import SnapKit
import CoreImage
import CoreImage.CIFilterBuiltins

@MainActor
final class SpaceBarView: NSStackView {
	private static let itemSpacing: CGFloat = 2
	private static let stride: CGFloat = SpaceBarButton.size + itemSpacing

	@MainActor
	private struct DragState {
		let spaceID: UUID
		let initialIndex: Int
		var targetIndex: Int
		let startX: CGFloat
		let originMidX: CGFloat
		let count: Int

		func slotMidX(_ index: Int) -> CGFloat { originMidX + CGFloat(index) * SpaceBarView.stride }

		func siblingOffset(for index: Int) -> CGFloat {
			if initialIndex < targetIndex, (initialIndex + 1)...targetIndex ~= index { return -SpaceBarView.stride }
			if initialIndex > targetIndex, targetIndex..<initialIndex ~= index { return SpaceBarView.stride }
			return 0
		}
	}

	var onSelect: ((UUID) -> Void)?
	var onWillBeginDrag: (() -> Bool)?
	var onReorder: ((UUID, Int) -> Void)?
	var onDragEnded: (() -> Void)?
	var makeContextMenu: ((UUID, NSView) -> NSMenu?)?

	private(set) var items: [(id: UUID, button: SpaceBarButton)] = []
	private var draftDot: (container: NSView, dot: CALayer)?
	private var drag: DragState?
	private let settleAnimation = LayerAnimationSession()

	var isDragging: Bool { drag != nil }

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		orientation = .horizontal
		spacing = Self.itemSpacing
		alignment = .centerY
		distribution = .gravityAreas
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) { fatalError("init(coder:) is unavailable") }

	func clear() {
		guard !items.isEmpty || draftDot != nil else { return }
		drag = nil; settleAnimation.invalidate()
		clearArrangedSubviews(); items.removeAll(); draftDot = nil
	}

	func applyPalette(_ palette: SpacePalette) {
		items.forEach { $0.button.hoverFillColor = palette.hoverFill }
		draftDot?.dot.backgroundColor = palette.primaryText.cgColor
	}

	func update(spaces: [Space], activeSpaceID: UUID?, palette: SpacePalette, animateSelection: Bool, draftDotAt insertIndex: Int? = nil) {
		let rebuilt = items.map(\.id) != spaces.map(\.id)
		if rebuilt {
			clear()
			let canReorder = spaces.count > 1
			for space in spaces {
				let spaceID = space.id
				let button = SpaceBarButton()
				button.onClick = { [weak self] in self?.onSelect?(spaceID) }
				button.onBeginDrag = canReorder ? { [weak self] in self?.trackDrag(spaceID: spaceID, initialEvent: $0); return false } : nil
				button.contextMenuProvider = { [weak self, weak button] in
					guard let self, let button else { return nil }
					return self.makeContextMenu?(spaceID, button)
				}
				addArrangedSubview(button)
				items.append((spaceID, button))
			}
		}

		syncDraftDot(at: insertIndex, palette: palette, animated: animateSelection && canAnimateMotion)

		let shouldAnimate = !rebuilt && animateSelection && canAnimateMotion
		for (item, space) in zip(items, spaces) {
			item.button.hoverFillColor = palette.hoverFill
			item.button.toolTip = space.name
			item.button.icon = space.iconName
			item.button.setSelected(insertIndex == nil && space.id == activeSpaceID, animated: shouldAnimate)
		}
	}

	func animateCreated(at index: Int, palette: SpacePalette) {
		guard items.indices.contains(index), canAnimateMotion else { return }
		let button = items[index].button
		let ghostDot = makeDotLayer(color: palette.primaryText)
		button.layer?.addSublayer(ghostDot)
		CATransaction.animate({
			ghostDot.animate("opacity", from: Float(0.92), to: Float(0), duration: 0.16, timing: .mosaicEaseOut, key: "ghostDotFade")
			ghostDot.animate("transform.scale", from: CGFloat(1), to: CGFloat(0.4), duration: 0.16, timing: .mosaicEaseOut, key: "ghostDotScale")
			button.colorLabel.layer?.animate("opacity", from: Float(0), to: Float(1), duration: 0.22, timing: .mosaicEaseOut, key: "createdEmojiFade")
		}) { ghostDot.removeFromSuperlayer() }
	}

	func setSwipeProgress(source: UUID? = nil, target: UUID? = nil, fraction: CGFloat = 0) {
		for item in items {
			if let source, let target {
				item.button.setSwipeProgress(item.id == source ? (1 - fraction) : (item.id == target ? fraction : 0))
			} else {
				item.button.syncVisualState(animated: canAnimateMotion)
			}
		}
	}

	// MARK: - Drag to Reorder

	private func trackDrag(spaceID: UUID, initialEvent: NSEvent) {
		guard let window, beginDrag(spaceID: spaceID, atX: convert(initialEvent.locationInWindow, from: nil).x) else { return }
		var committed = false
		window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown], timeout: .greatestFiniteMagnitude, mode: .eventTracking) { [weak self] event, stop in
			guard let self, let event else { stop.pointee = true; return }
			switch event.type {
				case .leftMouseDragged: self.updateDrag(toX: self.convert(event.locationInWindow, from: nil).x)
				case .leftMouseUp: committed = true; stop.pointee = true
				case .keyDown where event.keyCode == 53: stop.pointee = true
				default: break
			}
		}
		finishDrag(commit: committed)
	}

	@discardableResult
	func beginDrag(spaceID: UUID, atX pointerX: CGFloat) -> Bool {
		guard drag == nil, items.count > 1,
		      let index = items.firstIndex(where: { $0.id == spaceID }),
		      onWillBeginDrag?() ?? true else { return false }
		settleAnimation.finishPending()
		layoutSubtreeIfNeeded()

		let originMidX = items[0].button.frame.midX
		let animate = canAnimateMotion
		CATransaction.withoutAnimation {
			for (i, item) in items.enumerated() {
				item.button.layer?.setImmediate("transform.translation.x", to: CGFloat(0), key: "spaceReorderShift")
				item.button.layer?.zPosition = i == index ? 10 : 0
			}
		}
		for (i, item) in items.enumerated() {
			if i == index { item.button.setDragged(true, animated: animate) } else { item.button.isEnabled = false }
		}

		let slotCenter = originMidX + CGFloat(index) * Self.stride
		let half = SpaceBarButton.size / 2
		drag = DragState(
			spaceID: spaceID, initialIndex: index, targetIndex: index,
			startX: min(max(pointerX, slotCenter - half), slotCenter + half),
			originMidX: originMidX, count: items.count
		)
		updateDrag(toX: pointerX)
		return true
	}

	func updateDrag(toX pointerX: CGFloat) {
		guard var current = drag, items.indices.contains(current.initialIndex) else { return }
		let (firstX, lastX, initialX) = (current.slotMidX(0), current.slotMidX(current.count - 1), current.slotMidX(current.initialIndex))
		let (minTx, maxTx, rawTx) = (firstX - initialX, lastX - initialX, pointerX - current.startX)
		let clampedTx: CGFloat = rawTx < minTx ? max(minTx - 10, minTx + (rawTx - minTx) * 0.25)
			: rawTx > maxTx ? min(maxTx + 10, maxTx + (rawTx - maxTx) * 0.25) : rawTx
		items[current.initialIndex].button.layer?.setImmediate("transform.translation.x", to: clampedTx, key: "spaceReorderShift")

		let clampedX = min(max(pointerX, firstX), lastX)
		let nextIndex = min(max(0, Int(round((clampedX - firstX) / Self.stride))), current.count - 1)
		guard nextIndex != current.targetIndex else { return }
		current.targetIndex = nextIndex
		drag = current

		NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
		let animate = canAnimateMotion
		for (i, item) in items.enumerated() where i != current.initialIndex {
			item.button.layer?.setAnimated("transform.translation.x", to: current.siblingOffset(for: i), duration: 0.21, animated: animate, key: "spaceReorderShift")
		}
	}

	func finishDrag(commit: Bool) {
		guard let current = drag else { return }
		drag = nil
		guard items.count == current.count, items.indices.contains(current.initialIndex) else { onDragEnded?(); return }

		let visualCenters = Dictionary(uniqueKeysWithValues: items.enumerated().map { i, item in
			(item.id, current.slotMidX(i) + (item.button.layer?.liveScalar("transform.translation.x") ?? 0))
		})
		let draggedItem = items[current.initialIndex]
		if commit, current.targetIndex != current.initialIndex {
			items.remove(at: current.initialIndex)
			items.insert(draggedItem, at: current.targetIndex)
			removeArrangedSubview(draggedItem.button)
			insertArrangedSubview(draggedItem.button, at: current.targetIndex)
			layoutSubtreeIfNeeded()
			onReorder?(current.spaceID, current.targetIndex)
		}

		let animate = canAnimateMotion
		let draggedButton = draggedItem.button
		let settle = {
			for (i, item) in self.items.enumerated() {
				item.button.isEnabled = true
				let delta = (visualCenters[item.id] ?? current.slotMidX(i)) - current.slotMidX(i)
				item.button.layer?.setAnimated("transform.translation.x", from: delta, to: 0, duration: 0.20, animated: animate && abs(delta) > 0.5, key: "spaceReorderShift")
			}
		}
		let clearZ: @MainActor () -> Void = { [weak draggedButton] in CATransaction.withoutAnimation { draggedButton?.layer?.zPosition = 0 } }
		if animate { settleAnimation.run(settle, onComplete: clearZ) } else { settle(); clearZ() }

		items.forEach { $0.button.syncHover() }
		draggedButton.setDragged(false, animated: animate)
		onDragEnded?()
	}

	// MARK: - Draft Indicator Dot

	private func makeDotLayer(color: NSColor) -> CALayer {
		let dot = CALayer()
		dot.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
		dot.position = CGPoint(x: SpaceBarButton.size / 2, y: SpaceBarButton.size / 2)
		dot.cornerRadius = 4
		dot.backgroundColor = color.cgColor
		return dot
	}

	private func syncDraftDot(at insertIndex: Int?, palette: SpacePalette, animated: Bool) {
		guard let insertIndex else {
			if let existing = draftDot {
				removeArrangedSubview(existing.container); existing.container.removeFromSuperview(); draftDot = nil
			}
			return
		}
		let clamped = min(insertIndex, items.count)
		let entry = draftDot ?? {
			let container = NSView()
			container.wantsLayer = true
			container.snp.makeConstraints { $0.size.equalTo(SpaceBarButton.size) }
			let dot = makeDotLayer(color: palette.primaryText)
			container.layer?.addSublayer(dot)
			draftDot = (container, dot)
			return (container, dot)
		}()
		let existingIndex = arrangedSubviews.firstIndex(of: entry.container)
		if existingIndex != clamped {
			if existingIndex != nil { removeArrangedSubview(entry.container); entry.container.removeFromSuperview() }
			insertArrangedSubview(entry.container, at: clamped)
		}
		entry.dot.backgroundColor = palette.primaryText.cgColor
		guard existingIndex == nil else { return }
		if animated {
			entry.dot.animate("opacity", from: Float(0), to: Float(0.92), duration: 0.18, timing: .mosaicEaseOut, key: "dotInOpacity")
			entry.dot.animateSpring("transform.scale", from: CGFloat(0.25), to: CGFloat(1), stiffness: 520, damping: 32, maxDuration: 0.22, key: "dotInScale")
		} else {
			CATransaction.withoutAnimation { entry.dot.opacity = 0.92 }
		}
	}
}

@MainActor
final class SpaceBarButton: ClickableView {
	static let size: CGFloat = 32
	static let emojiFontSize: CGFloat = 12
	static let inactiveOpacity: Float = 0.35
	static let hoveredInactiveOpacity: Float = 0.67
	private static let grayscaleFilter: CIFilter = {
		let f = CIFilter.colorControls(); f.saturation = 0; return f
	}()

	let colorLabel = NSTextField(labelWithString: "")
	let grayLabel = NSTextField(labelWithString: "")
	let hoverFillLayer = CALayer()
	private let contentView = NSView()
	private var isSelectedSpace = false
	private var isDragged = false

	var icon: String {
		get { colorLabel.stringValue }
		set {
			guard colorLabel.stringValue != newValue else { return }
			colorLabel.stringValue = newValue; grayLabel.stringValue = newValue
		}
	}

	var hoverFillColor: NSColor = .clear {
		didSet { CATransaction.withoutAnimation { hoverFillLayer.backgroundColor = hoverFillColor.cgColor } }
	}

	init() {
		super.init(frame: .zero)
		wantsLayer = true; absorbsChildClicks = true
		contentView.wantsLayer = true
		hoverFillLayer.cornerRadius = 8; hoverFillLayer.cornerCurve = .continuous
		hoverFillLayer.opacity = 0; hoverFillLayer.zPosition = -1
		contentView.layer?.addSublayer(hoverFillLayer)

		for label in [grayLabel, colorLabel] {
			label.font = .systemFont(ofSize: Self.emojiFontSize)
			label.alignment = .center; label.wantsLayer = true
			contentView.addSubview(label)
			label.snp.makeConstraints { $0.center.equalToSuperview() }
		}
		grayLabel.contentFilters = [Self.grayscaleFilter]
		grayLabel.layer?.opacity = Self.inactiveOpacity
		colorLabel.layer?.opacity = 0

		addSubview(contentView)
		snp.makeConstraints { $0.size.equalTo(Self.size) }
		onPressChanged = { [weak self] _ in if let self { self.syncPressScale(animated: self.canAnimateMotion) } }
	}

	override func layout() {
		super.layout()
		guard bounds.width > 0, bounds.height > 0, contentView.syncCenteredLayer(in: bounds) else { return }
		CATransaction.withoutAnimation { hoverFillLayer.frame = bounds }
	}

	override func hoverDidChange() { syncVisualState(animated: canAnimateMotion) }

	func setSelected(_ selected: Bool, animated: Bool) {
		guard isSelectedSpace != selected else { return }
		isSelectedSpace = selected
		syncVisualState(animated: animated, duration: 0.18)
	}

	func setDragged(_ dragged: Bool, animated: Bool) {
		guard isDragged != dragged else { return }
		isDragged = dragged
		syncVisualState(animated: animated); syncPressScale(animated: animated)
	}

	func setSwipeProgress(_ progress: CGFloat) {
		let clamped = min(1, max(0, progress))
		colorLabel.layer?.setImmediate("opacity", to: clamped, key: "spaceIconOpacity")
		grayLabel.layer?.setImmediate("opacity", to: CGFloat(Self.inactiveOpacity) * (1 - clamped), key: "spaceIconOpacity")
	}

	func syncVisualState(animated: Bool, duration: CFTimeInterval = 0.16) {
		let (colorOpacity, grayOpacity): (CGFloat, CGFloat) = (isSelectedSpace || isDragged) ? (1, 0)
			: isHovered ? (CGFloat(Self.hoveredInactiveOpacity), 0) : (0, CGFloat(Self.inactiveOpacity))
		hoverFillLayer.setAnimated("opacity", to: (isHovered || isDragged) ? 1 : 0, duration: duration, animated: animated, key: "spacePillOpacity")
		colorLabel.layer?.setAnimated("opacity", to: colorOpacity, duration: duration, animated: animated, key: "spaceIconOpacity")
		grayLabel.layer?.setAnimated("opacity", to: grayOpacity, duration: duration, animated: animated, key: "spaceIconOpacity")
	}

	private func syncPressScale(animated: Bool) {
		let pressed = isPressed && !isDragged
		if bounds.width > 0, bounds.height > 0 { contentView.syncCenteredLayer(in: bounds) }
		contentView.layer?.setAnimated("transform.scale", to: pressed ? 0.94 : 1, duration: pressed ? 0.09 : 0.12, animated: animated, key: "spacePressScale")
	}
}
