import AppKit
import WebKit
import SnapKit

@MainActor
final class FindBarView: NSView, NSTextFieldDelegate {
	private let textField = NSTextField()
	private let statusLabel = NSTextField(labelWithString: "")
	private let caseButton = NSButton()
	private weak var targetWebView: WKWebView?
	private var isCaseSensitive = false
	private var searchTask: Task<Void, Never>?
	private let visibilityAnimation = LayerAnimationSession()

	private(set) var isVisible = false

	var hasActiveSearch: Bool {
		isVisible && !textField.stringValue.isEmpty
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		isHidden = true
		applyDropShadow(alpha: 0.28, radius: 12, offset: NSSize(width: 0, height: -4))
		let glass = NSGlassEffectView()
		glass.cornerRadius = 11
		glass.effectIsInteractive = true
		addSubview(glass)
		glass.pinEdges(to: self)

		let searchIcon = NSImageView()
		searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Find")
		searchIcon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
		searchIcon.contentTintColor = .secondaryLabelColor
		searchIcon.snp.makeConstraints { $0.width.equalTo(14) }

		textField.isBordered = false
		textField.drawsBackground = false
		textField.focusRingType = .none
		textField.font = .systemFont(ofSize: 12.5)
		textField.placeholderString = "Find in page…"
		textField.delegate = self

		statusLabel.configureLabel(size: 10.5, weight: .medium, color: .systemRed)
		statusLabel.isHidden = true
		statusLabel.setContentHuggingPriority(.required, for: .horizontal)

		caseButton.title = "Aa"
		caseButton.font = .systemFont(ofSize: 11, weight: .semibold)
		caseButton.isBordered = false
		caseButton.styleRounded(radius: 5, continuous: false)
		caseButton.toolTip = "Match Case"
		caseButton.snp.makeConstraints { $0.width.equalTo(24); $0.height.equalTo(22) }
		caseButton.onAction { [weak self] in
			guard let self else { return }
			self.isCaseSensitive.toggle()
			self.updateCaseButtonStyle()
			if !self.textField.stringValue.isEmpty {
				self.runSearch(backwards: false)
			}
		}
		updateCaseButtonStyle()

		func navBtn(_ symbol: String, _ tip: String, _ action: @escaping @MainActor () -> Void) -> NSButton {
			let b = NSButton()
			b.configureIcon(symbol: symbol, pointSize: 10.5, weight: .semibold, tint: .secondaryLabelColor, tooltip: tip, size: 22, onAction: action)
			return b
		}
		let stack = NSStackView.make(.horizontal, spacing: 4, views: [
			searchIcon, textField, statusLabel, caseButton,
			navBtn("chevron.up", "Previous Match (⇧⌘G)") { [weak self] in self?.findPrevious() },
			navBtn("chevron.down", "Next Match (⌘G)") { [weak self] in self?.findNext() },
			navBtn("xmark", "Close Find Bar (Esc)") { [weak self] in self?.dismiss() },
		])
		stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
		glass.contentView = stack
		snp.makeConstraints { $0.height.equalTo(36); $0.width.equalTo(336) }
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_ point: NSPoint) -> NSView? {
		isVisible ? super.hitTest(point) : nil
	}

	override func viewWillMove(toWindow newWindow: NSWindow?) {
		super.viewWillMove(toWindow: newWindow)
		if newWindow == nil, !isVisible {
			visibilityAnimation.finishPending()
		}
	}

	override func layout() {
		super.layout()
		updateRoundedShadowPath(radius: 11)
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		updateCaseButtonStyle()
	}

	func present(for webView: WKWebView?) {
		targetWebView = webView
		if !isVisible {
			setVisible(true)
		}
		window?.focus(textField)
		textField.currentEditor()?.selectAll(nil)
		if !textField.stringValue.isEmpty {
			runSearch(backwards: false)
		}
	}

	func retarget(_ webView: WKWebView?) {
		let previous = targetWebView
		targetWebView = webView
		guard previous !== webView else { return }
		if isVisible, let previous {
			Task { _ = try? await previous.find("", configuration: WKFindConfiguration()) }
		}
		if webView == nil {
			dismiss()
		} else if isVisible, !textField.stringValue.isEmpty {
			runSearch(backwards: false)
		}
	}

	func findNext() {
		textField.stringValue.isEmpty ? present(for: targetWebView) : runSearch(backwards: false)
	}

	func findPrevious() {
		textField.stringValue.isEmpty ? present(for: targetWebView) : runSearch(backwards: true)
	}

	func dismiss() {
		guard isVisible else { return }
		searchTask?.cancel(); searchTask = nil
		clearHighlights()
		setVisible(false)
		if window?.focus(targetWebView) != true,
		   let firstResponder = window?.firstResponder as? NSView,
		   firstResponder.isDescendant(of: self)
		{
			window?.makeFirstResponder(nil)
		}
	}

	private func setVisible(_ visible: Bool) {
		isVisible = visible
		animateSlideFade(visible: visible, offsetY: (8, 6), session: visibilityAnimation, keyPrefix: "findBar")
	}

	private func clearHighlights() {
		statusLabel.stringValue = ""
		statusLabel.isHidden = true
		if let webView = targetWebView {
			searchTask = Task { _ = try? await webView.find("", configuration: WKFindConfiguration()) }
		}
	}

	private func updateCaseButtonStyle() {
		caseButton.contentTintColor = isCaseSensitive ? .controlAccentColor : .secondaryLabelColor
		caseButton.layer?.backgroundColor = (isCaseSensitive ? NSColor.controlAccentColor.withAlphaComponent(0.16) : .clear).cgColor
	}

	private func runSearch(backwards: Bool) {
		searchTask?.cancel()
		let query = textField.stringValue
		guard let webView = targetWebView else { return }
		guard !query.isEmpty else { clearHighlights(); return }
		let config = WKFindConfiguration()
		config.backwards = backwards
		config.caseSensitive = isCaseSensitive
		config.wraps = true
		searchTask = Task { [weak self, weak webView] in
			guard let webView else { return }
			let found = (try? await webView.find(query, configuration: config))?.matchFound ?? false
			guard !Task.isCancelled, let self else { return }
			self.statusLabel.stringValue = found ? "" : "No match"
			self.statusLabel.isHidden = found
		}
	}

	func controlTextDidChange(_: Notification) {
		guard isVisible else { return }
		runSearch(backwards: false)
	}

	func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
		if commandSelector == #selector(NSResponder.insertNewline(_:)) {
			runSearch(backwards: NSEvent.modifierFlags.contains(.shift)); return true
		}
		if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
			dismiss(); return true
		}
		return false
	}
}
