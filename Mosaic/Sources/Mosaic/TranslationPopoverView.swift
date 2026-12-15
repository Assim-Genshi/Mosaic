import AppKit
import SwiftUI
import SwiftNavigation

// MARK: - Shared Address Bar Label (Sidebar & Mosaic Lite)

@MainActor
final class AddressBarLabelView: NSView {
	enum Style { case sidebar, mosaicLite }

	private static let revealDuration: CFTimeInterval = 0.15

	var onStatusClick: (() -> Void)?
	var statusAnchorView: NSView {
		statusButton
	}

	var hostStringValue: String {
		hostField.stringValue
	}

	var placeholderString: String? {
		get { hostField.placeholderString }
		set { hostField.placeholderString = newValue }
	}

	private let style: Style
	private let hostField = NSTextField(labelWithString: "")
	private let statusButton = ClickableView()
	private let statusField = NSTextField(labelWithString: "")
	private let hostFadeMask = CAGradientLayer.makeTrailingFadeMask()
	private let statusFadeMask = CAGradientLayer.makeTrailingFadeMask()

	private weak var boundWebView: MosaicWebView?
	private var translationObservation: ObserveToken?
	private var currentPalette: SpacePalette = .defaultGraphite
	private var isPlaceholder = false
	private var currentState: PageTranslationState = .none
	private var statusTitle = ""
	private var clearTrailing: CGFloat = 0

	private var isSidebar: Bool {
		style == .sidebar
	}

	private var hostShiftY: CGFloat {
		isSidebar ? -7.5 : -7.0
	}

	private var statusEnterOffsetY: CGFloat {
		isSidebar ? 15 : 13
	}

	private var statusFontSize: CGFloat {
		isSidebar ? 11.5 : 11
	}

	private var statusLineSpacing: CGFloat {
		isSidebar ? 0 : -1.0
	}

	override var isFlipped: Bool {
		true
	}

	init(style: Style) {
		self.style = style
		super.init(frame: .zero)
		wantsLayer = true

		let alignment: NSTextAlignment = isSidebar ? .left : .center
		hostField.focusRingType = .none
		hostField.maximumNumberOfLines = 1
		hostField.usesSingleLineMode = true
		hostField.wantsLayer = true
		hostField.alignment = alignment
		hostField.configureLabel(
			size: isSidebar ? 13 : 12,
			weight: isSidebar ? .regular : .medium,
			lineBreak: isSidebar ? .byClipping : .byTruncatingMiddle,
			compressible: true
		)

		statusField.maximumNumberOfLines = 1
		statusField.usesSingleLineMode = true
		statusField.wantsLayer = true
		statusField.alignment = alignment
		statusField.configureLabel(size: statusFontSize, weight: .medium, lineBreak: .byClipping)

		statusButton.wantsLayer = true
		statusButton.absorbsChildClicks = true
		statusButton.isEnabled = false
		statusButton.onClick = { [weak self] in self?.onStatusClick?() }
		statusButton.onHoverChanged = { [weak self] _ in self?.applyStatusTitle() }
		statusButton.addSubview(statusField)

		addSubviews(hostField, statusButton)
		setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		CATransaction.withoutAnimation {
			statusButton.layer?.opacity = 0
			statusButton.layer?.setValue(statusEnterOffsetY, forKeyPath: "transform.translation.y")
		}
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	private static func fittingSize(of field: NSTextField) -> NSSize {
		field.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
	}

	override var intrinsicContentSize: NSSize {
		let hostWidth = ceil(Self.fittingSize(of: hostField).width)
		let statusWidth = currentState.isVisibleInAddressBar ? ceil(Self.fittingSize(of: statusField).width) : 0
		return NSSize(width: max(hostWidth, statusWidth), height: NSView.noIntrinsicMetric)
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		guard currentState.isVisibleInAddressBar, !isHidden else { return nil }
		let local = convert(point, from: superview)
		if isSidebar, clearTrailing > 0, local.x >= bounds.width - clearTrailing {
			return nil
		}
		return statusButton.frame.contains(local) ? statusButton : nil
	}

	override func layout() {
		super.layout()
		layoutLabels()
		updateTrailingFades()
	}

	func bindTranslation(to webView: MosaicWebView?) {
		if boundWebView === webView, (webView == nil) == (translationObservation == nil) {
			return
		}
		boundWebView = webView
		translationObservation?.cancel()
		translationObservation = nil
		guard let webView else {
			setTranslationState(.none, animated: false)
			return
		}
		var isInitial = true
		translationObservation = observe { [weak self, weak webView] in
			guard let self, let webView, self.boundWebView === webView else { return }
			self.setTranslationState(webView.translation.state, animated: !isInitial)
			isInitial = false
		}
	}

	func setHost(_ text: String, isPlaceholder: Bool = false) {
		guard hostField.stringValue != text || self.isPlaceholder != isPlaceholder else { return }
		hostField.stringValue = text
		self.isPlaceholder = isPlaceholder
		applyColors()
		invalidateIntrinsicContentSize()
		needsLayout = true
	}

	func applyPalette(_ palette: SpacePalette) {
		currentPalette = palette
		applyColors()
	}

	func setTranslationState(_ state: PageTranslationState, animated: Bool) {
		let wasTwoLine = currentState.isVisibleInAddressBar
		let nextTwoLine = state.isVisibleInAddressBar
		let titleChanged = state.addressBarTitle.map { $0 != statusTitle } ?? false
		currentState = state
		if let title = state.addressBarTitle {
			statusTitle = title
		}
		guard titleChanged || nextTwoLine != wasTwoLine else { return }

		statusButton.isEnabled = nextTwoLine
		applyColors()
		invalidateIntrinsicContentSize()
		layoutLabels()

		if nextTwoLine != wasTwoLine {
			let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window?.isVisible == true
			func apply(_ layer: CALayer?, _ keyPath: String, to value: Any, key: String) {
				if shouldAnimate {
					layer?.animate(keyPath, to: value, duration: Self.revealDuration, timing: .mosaicEaseOut, key: key)
				} else {
					layer?.removeAnimation(forKey: key)
					layer?.setValue(value, forKeyPath: keyPath)
				}
			}

			let commit = {
				apply(self.hostField.layer, "transform.translation.y", to: nextTwoLine ? self.hostShiftY : 0, key: "translationHostShift")
				apply(self.statusButton.layer, "transform.translation.y", to: nextTwoLine ? 0 : self.statusEnterOffsetY, key: "translationStatusShift")
				apply(self.statusButton.layer, "opacity", to: Float(nextTwoLine ? 1 : 0), key: "translationStatusOpacity")
			}
			if shouldAnimate {
				commit()
			} else {
				CATransaction.withoutAnimation(commit)
			}
		}
		updateTrailingFades()
	}

	func updateTrailingFade(clearTrailing: CGFloat) {
		guard isSidebar else { return }
		self.clearTrailing = max(0, clearTrailing)
		updateTrailingFades()
	}

	private func applyColors() {
		hostField.textColor = (isPlaceholder || currentState.isVisibleInAddressBar) ? currentPalette.secondaryText : currentPalette.primaryText
		applyStatusTitle()
	}

	private func applyStatusTitle() {
		var attrs: [NSAttributedString.Key: Any] = [
			.font: NSFont.systemFont(ofSize: statusFontSize, weight: .medium),
			.foregroundColor: currentPalette.primaryText,
		]
		if statusButton.isHovered, currentState.isVisibleInAddressBar {
			attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
		}
		statusField.attributedStringValue = NSAttributedString(string: statusTitle, attributes: attrs)
	}

	private func layoutLabels() {
		let (width, height) = (bounds.width, bounds.height)
		guard width > 0, height > 0 else { return }

		let hostH = ceil(hostField.intrinsicContentSize.height)
		let hostRestY = round((height - hostH) / 2)
		let statusSize = Self.fittingSize(of: statusField)
		let statusH = ceil(max(statusSize.height, 13))
		let statusW = min(ceil(statusSize.width), width)
		let statusX: CGFloat = isSidebar ? 0 : round((width - statusW) / 2)
		let statusY = round(hostRestY + hostShiftY + hostH + statusLineSpacing)

		func setFrame(_ view: NSView, _ rect: NSRect) {
			let transform = view.layer?.transform ?? CATransform3DIdentity
			view.layer?.transform = CATransform3DIdentity
			view.frame = rect
			view.layer?.transform = transform
		}

		CATransaction.withoutAnimation {
			setFrame(hostField, NSRect(x: 0, y: hostRestY, width: width, height: hostH))
			setFrame(statusButton, NSRect(x: statusX, y: statusY, width: statusW, height: statusH))
			statusField.frame = statusButton.bounds
		}
	}

	private func updateTrailingFades() {
		guard isSidebar else { return }
		hostField.updateTrailingFade(mask: hostFadeMask, fadeWidth: clearTrailing > 0 ? 26 : 22, clearTrailing: clearTrailing)
		let statusClear = max(0, statusButton.frame.maxX - (bounds.width - clearTrailing))
		statusField.updateTrailingFade(mask: statusFadeMask, fadeWidth: statusClear > 0 ? 22 : 16, clearTrailing: statusClear)
	}
}

// MARK: - Translation Popover

struct TranslationPopoverView: View {
	static let popoverWidth: CGFloat = 248
	private static let buttonWidth: CGFloat = (popoverWidth - 28 - 8) / 2

	let controller: PageTranslationController
	let dismissThen: (@escaping @MainActor () -> Void) -> Void

	@State private var supportedLanguages = TranslationLanguages.cachedSupported

	var body: some View {
		let state = controller.state
		let activeTargetGroup = state.isActive ? state.languages?.target.translationGroupKey : nil
		let menu = TranslationLanguages.menuLanguages(from: supportedLanguages, excluding: state.languages?.source)

		VStack(alignment: .leading, spacing: 14) {
			HStack(alignment: .center, spacing: 12) {
				Circle()
					.fill(Color.primary.opacity(0.10))
					.frame(width: 36, height: 36)
					.overlay {
						Image(systemName: "translate")
							.font(.system(size: 16, weight: .medium))
							.foregroundStyle(.primary.opacity(0.9))
							.symbolEffect(.pulse, isActive: state.isTranslating)
					}

				Text(headerText(for: state))
					.font(.system(size: 13.5, weight: .medium))
					.foregroundStyle(.primary)
					.lineSpacing(1.5)
					.fixedSize(horizontal: false, vertical: true)
			}

			HStack(spacing: 8) {
				Menu {
					Menu("Choose Another Language") {
						ForEach(menu.preferred, id: \.self) { languageRow($0, selectedGroup: activeTargetGroup) }
						if !menu.preferred.isEmpty, !menu.others.isEmpty {
							Divider()
						}
						ForEach(menu.others, id: \.self) { languageRow($0, selectedGroup: activeTargetGroup) }
					}
					.disabled(menu.preferred.isEmpty && menu.others.isEmpty)

					Button("Never Translate This Site") {
						dismissThen { controller.setNeverTranslateCurrentSite(true) }
					}
					.disabled(controller.currentHost == nil)
				} label: {
					Text("Options")
						.font(.system(size: 13, weight: .semibold))
						.foregroundStyle(.primary)
						.frame(width: Self.buttonWidth, height: 30)
						.hoverFill(in: RoundedRectangle(cornerRadius: 8, style: .continuous), base: 0.09, hover: 0.14)
						.contentShape(Rectangle())
				}
				.menuStyle(.borderlessButton)
				.menuIndicator(.hidden)
				.fixedSize()

				Button {
					dismissThen { controller.toggleFromMenu() }
				} label: {
					Text(state.isActive ? "Use Original" : "Translate")
						.font(.system(size: 13, weight: .semibold))
						.foregroundStyle(.primary)
						.frame(maxWidth: .infinity)
						.frame(height: 30)
						.hoverFill(in: RoundedRectangle(cornerRadius: 8, style: .continuous), base: 0.16, hover: 0.22)
						.overlay {
							RoundedRectangle(cornerRadius: 8, style: .continuous)
								.strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.75)
						}
						.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
			}
		}
		.padding(14)
		.frame(width: Self.popoverWidth)
		.fixedSize(horizontal: false, vertical: true)
		.task { supportedLanguages = await TranslationLanguages.supported() }
		.onChange(of: state.isVisibleInAddressBar) { _, visible in
			if !visible {
				dismissThen {}
			}
		}
	}

	private func languageRow(_ language: Locale.Language, selectedGroup: String?) -> some View {
		Toggle(language.translationDisplayName(), isOn: Binding(
			get: { language.translationGroupKey == selectedGroup },
			set: { _ in dismissThen { controller.translate(to: language) } }
		))
	}

	private func headerText(for state: PageTranslationState) -> String {
		switch state {
			case let .available(_, target): "Translate this page\nto \(target.translationDisplayName())?"
			case let .translating(source, _): "Translating\nfrom \(source.translationDisplayName())…"
			case let .translated(source, _): "Translated\nfrom \(source.translationDisplayName())."
			case .none: "Translate this page?"
		}
	}
}

@MainActor
extension NSPopover {
	static func showTranslationPopover(
		controller: PageTranslationController,
		relativeTo anchor: NSView,
		in container: NSView,
		delegate: (any NSPopoverDelegate)? = nil
	) -> NSPopover {
		weak var shown: NSPopover?
		let content = TranslationPopoverView(controller: controller) { work in
			shown?.close()
			Task { @MainActor in work() }
		}
		let anchorRect = container.convert(anchor.bounds, from: anchor)
		let targetRect = NSRect(x: anchorRect.minX, y: 0, width: max(anchorRect.width, 20), height: container.bounds.height)
		let popover = showSwiftUI(
			content,
			width: TranslationPopoverView.popoverWidth,
			relativeTo: targetRect,
			of: container,
			preferredEdge: .minY,
			delegate: delegate
		)
		shown = popover
		return popover
	}
}
