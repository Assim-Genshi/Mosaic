import AppKit
import SnapKit

@MainActor
final class CopiedURLToastView: NSView, NSSharingServicePickerDelegate {
	static let dwellDuration: Duration = .seconds(5)
	private static let hoverExitGraceDuration: Duration = .seconds(1)
	private static let cornerRadius: CGFloat = 13
	private static let collapsedScale: CGFloat = 0.12
	private static let enterOpacityDuration: CFTimeInterval = 0.18
	private static let exitDuration: CFTimeInterval = 0.17
	private static let exitCurve = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.85, 1.0)

	private let glassView = NSGlassEffectView()
	private let titleLabel = NSTextField(labelWithString: "Copied Current URL")
	let shareButton = HoverIconButton(cornerRadius: 8)

	private(set) var copiedURL: URL?
	private(set) var isVisible = false
	var titleText: String {
		titleLabel.stringValue
	}

	private var isDismissing = false
	private var isHovered = false
	private var isSharePickerOpen = false
	private var animationToken = 0
	private var dismissTask: Task<Void, Never>?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		wantsLayer = true
		isHidden = true
		applyDropShadow(alpha: 0.36, radius: 14, offset: NSSize(width: 0, height: -6))
		installHoverTracking()

		glassView.cornerRadius = Self.cornerRadius
		glassView.effectIsInteractive = true
		let content = NSView()
		glassView.contentView = content

		titleLabel.configureLabel(size: 13.5, weight: .semibold, color: .labelColor)
		titleLabel.maximumNumberOfLines = 1
		titleLabel.setContentHuggingPriority(.required, for: .horizontal)

		shareButton.configureIcon(symbol: "square.and.arrow.up", pointSize: 13.5, weight: .medium, tint: .labelColor, tooltip: "Share…", size: 30) { [weak self] in
			self?.presentSharePicker()
		}
		shareButton.layer?.borderWidth = 0.5

		addSubview(glassView)
		content.addSubviews(titleLabel, shareButton)
		glassView.snp.makeConstraints { $0.edges.equalToSuperview(); $0.height.equalTo(46) }
		titleLabel.snp.makeConstraints { $0.leading.equalToSuperview().offset(15); $0.centerY.equalToSuperview() }
		shareButton.snp.makeConstraints {
			$0.leading.equalTo(titleLabel.snp.trailing).offset(12)
			$0.trailing.equalToSuperview().inset(8)
			$0.centerY.equalToSuperview()
		}
		syncAppearanceColors()
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override var mouseDownCanMoveWindow: Bool {
		false
	}

	override func mouseDown(with _: NSEvent) {}

	override func layout() {
		super.layout()
		updateRoundedShadowPath(radius: Self.cornerRadius)
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		syncAppearanceColors()
	}

	private func syncAppearanceColors() {
		effectiveAppearance.performAsCurrentDrawingAppearance {
			shareButton.baseFill = .labelColor.withAlphaComponent(0.10)
			shareButton.hoverFill = .labelColor.withAlphaComponent(0.18)
			shareButton.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
		}
	}

	override func mouseEntered(with _: NSEvent) {
		isHovered = true
		dismissTask?.cancel()
		dismissTask = nil
	}

	override func mouseExited(with _: NSEvent) {
		isHovered = false
		if isVisible, !isSharePickerOpen {
			scheduleDismiss(after: Self.hoverExitGraceDuration)
		}
	}

	func show(url: URL, title: String = "Copied Current URL", dwell: Duration = dwellDuration) {
		animationToken &+= 1
		dismissTask?.cancel()
		dismissTask = nil

		copiedURL = url
		titleLabel.stringValue = title
		syncAppearanceColors()
		if let superview {
			superview.addSubview(self, positioned: .above, relativeTo: nil)
		}

		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		if isVisible, !isDismissing {
			if !reduceMotion, let layer {
				let pulse = Self.topCenterScaleTransform(for: layer, scale: 0.96)
				layer.animateSpring("transform", from: NSValue(caTransform3D: pulse), to: NSValue(caTransform3D: CATransform3DIdentity), stiffness: 480, damping: 24, key: "toast.scale")
			}
			if !isHovered, !isSharePickerOpen {
				scheduleDismiss(after: dwell)
			}
			return
		}

		isVisible = true
		isDismissing = false
		isHidden = false
		superview?.layoutSubtreeIfNeeded()
		layoutSubtreeIfNeeded()

		if reduceMotion {
			CATransaction.withoutAnimation {
				layer?.removeAllAnimations()
				layer?.transform = CATransform3DIdentity
				layer?.opacity = 1
			}
		} else if let layer {
			let startTransform = layer.animation(forKey: "toast.scale") != nil
				? (layer.presentation()?.transform ?? Self.topCenterScaleTransform(for: layer, scale: Self.collapsedScale))
				: Self.topCenterScaleTransform(for: layer, scale: Self.collapsedScale)
			let startOpacity = layer.animation(forKey: "toast.opacity") != nil ? (layer.presentation()?.opacity ?? 0) : Float(0)
			layer.animateSpring("transform", from: NSValue(caTransform3D: startTransform), to: NSValue(caTransform3D: CATransform3DIdentity), stiffness: 300, damping: 24, key: "toast.scale")
			layer.animate("opacity", from: startOpacity, to: Float(1), duration: Self.enterOpacityDuration, timing: .mosaicEaseOut, key: "toast.opacity")
		}

		if !isHovered, !isSharePickerOpen {
			scheduleDismiss(after: dwell)
		}
	}

	func dismiss(animated: Bool = true) {
		dismissTask?.cancel()
		dismissTask = nil
		guard isVisible || isDismissing else { return }
		animationToken &+= 1
		let token = animationToken
		isVisible = false
		isDismissing = true
		isSharePickerOpen = false

		guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else {
			CATransaction.withoutAnimation {
				layer?.removeAllAnimations()
				layer?.transform = CATransform3DIdentity
				layer?.opacity = 0
			}
			isHidden = true
			isDismissing = false
			return
		}

		let endTransform = Self.topCenterScaleTransform(for: layer, scale: Self.collapsedScale)
		CATransaction.begin()
		CATransaction.setCompletionBlock { [weak self] in
			MainActor.assumeIsolated {
				guard let self, self.animationToken == token else { return }
				CATransaction.withoutAnimation {
					self.layer?.removeAllAnimations()
					self.layer?.transform = CATransform3DIdentity
					self.layer?.opacity = 0
				}
				self.isHidden = true
				self.isDismissing = false
			}
		}
		layer.animate("transform", to: NSValue(caTransform3D: endTransform), duration: Self.exitDuration, timing: Self.exitCurve, key: "toast.scale")
		layer.animate("opacity", to: Float(0), duration: Self.exitDuration, timing: Self.exitCurve, key: "toast.opacity")
		CATransaction.commit()
	}

	private func scheduleDismiss(after delay: Duration) {
		dismissTask?.cancel()
		dismissTask = Task { [weak self] in
			try? await Task.sleep(for: delay)
			guard let self, !Task.isCancelled, !self.isHovered, !self.isSharePickerOpen else { return }
			self.dismiss(animated: true)
		}
	}

	private func presentSharePicker() {
		guard let url = copiedURL else { return }
		dismissTask?.cancel()
		dismissTask = nil
		isSharePickerOpen = true
		let picker = NSSharingServicePicker(items: [url])
		picker.delegate = self
		picker.show(relativeTo: shareButton.bounds, of: shareButton, preferredEdge: .minY)
	}

	nonisolated func sharingServicePicker(_: NSSharingServicePicker, didChoose service: NSSharingService?) {
		let choseService = service != nil
		MainActor.assumeIsolated {
			isSharePickerOpen = false
			if choseService {
				dismiss(animated: true)
			} else if isVisible, !isHovered {
				scheduleDismiss(after: Self.hoverExitGraceDuration)
			}
		}
	}

	static func topCenterScaleTransform(for layer: CALayer, scale: CGFloat) -> CATransform3D {
		let tx = (0.5 - layer.anchorPoint.x) * layer.bounds.width * (1 - scale)
		let ty = ((layer.isGeometryFlipped ? 0.0 : 1.0) - layer.anchorPoint.y) * layer.bounds.height * (1 - scale)
		return CATransform3DScale(CATransform3DMakeTranslation(tx, ty, 0), scale, scale, 1)
	}
}
