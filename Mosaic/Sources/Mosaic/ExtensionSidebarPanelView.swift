import AppKit
import SnapKit
import WebKitSPI

@MainActor
final class ExtensionSidebarPanelView: NSView {
	var onClose: (() -> Void)?

	private let iconView = NSImageView()
	private let titleLabel = NSTextField(labelWithString: "")
	private let contentContainer = NSView()
	private var activeHandle: _WKWebExtensionSidebar?
	private var hostedView: NSView?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		styleRounded(radius: 6, fill: .windowBackgroundColor, clips: true)
		isHidden = true

		iconView.imageScaling = .scaleProportionallyDown
		titleLabel.configureLabel(size: 12, weight: .semibold, lineBreak: .byTruncatingTail, compressible: true)
		let closeButton = NSButton()
		closeButton.configureIcon(symbol: "xmark", pointSize: 10.5, weight: .semibold, tint: .secondaryLabelColor, tooltip: "Close Side Panel", size: 22) { [weak self] in
			self?.onClose?()
		}
		let headerBar = NSView()
		headerBar.addSubviews(iconView, titleLabel, closeButton)
		let separator = NSView.makeSeparator()
		addSubviews(headerBar, separator, contentContainer)

		headerBar.snp.makeConstraints { $0.leading.trailing.top.equalToSuperview(); $0.height.equalTo(34) }
		iconView.snp.makeConstraints { $0.leading.equalToSuperview().offset(10); $0.centerY.equalToSuperview(); $0.size.equalTo(15) }
		titleLabel.snp.makeConstraints {
			$0.leading.equalTo(iconView.snp.trailing).offset(7).priority(999)
			$0.trailing.lessThanOrEqualTo(closeButton.snp.leading).offset(-6).priority(999)
			$0.centerY.equalToSuperview()
		}
		closeButton.snp.makeConstraints { $0.trailing.equalToSuperview().inset(8).priority(999); $0.centerY.equalToSuperview() }
		separator.snp.makeConstraints { $0.leading.trailing.equalToSuperview(); $0.top.equalTo(headerBar.snp.bottom); $0.height.equalTo(0.5) }
		contentContainer.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview(); $0.top.equalTo(separator.snp.bottom) }
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
	}

	func present(handle: _WKWebExtensionSidebar, fallbackTitle: String) {
		clearCurrentHandle()
		activeHandle = handle
		titleLabel.stringValue = handle.title?.nonEmptyTrimmed ?? fallbackTitle
		iconView.image = handle.icon(for: CGSize(width: 16, height: 16)) ?? NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil)
		if let embedded = handle.viewController?.view ?? handle.webView {
			embedded.removeFromSuperview()
			contentContainer.addSubview(embedded)
			embedded.pinEdges(to: contentContainer)
			hostedView = embedded
		}
		handle.willOpen()
		isHidden = false
	}

	func closePanel() {
		clearCurrentHandle(); isHidden = true
	}

	private func clearCurrentHandle() {
		activeHandle?.willClose()
		activeHandle = nil
		hostedView?.removeFromSuperview()
		hostedView = nil
	}
}
