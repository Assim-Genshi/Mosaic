import AppKit
import SwiftUI

enum ImportableBrowser: String, CaseIterable, Identifiable, Sendable {
	case arc, dia, chrome, safari

	var id: String { rawValue }

	var name: String {
		switch self {
			case .arc: "Arc"
			case .dia: "Dia"
			case .chrome: "Chrome"
			case .safari: "Safari"
		}
	}

	var bundleIdentifier: String {
		switch self {
			case .arc: "company.thebrowser.Browser"
			case .dia: "company.thebrowser.dia"
			case .chrome: "com.google.Chrome"
			case .safari: "com.apple.Safari"
		}
	}

	var isSupported: Bool { self == .arc }

	var selectionSubtitle: String? {
		self == .arc ? "We can import your spaces, open tabs, history, and cookies from Arc." : nil
	}

	var unavailableTooltip: String? {
		isSupported ? nil : "Importing from \(name) is coming soon!"
	}
}

struct InstalledBrowser: Identifiable {
	let browser: ImportableBrowser
	let icon: NSImage

	var id: ImportableBrowser { browser }
}

@MainActor
extension ImportableBrowser {
	static func discoverInstalled(
		urlProvider: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
		iconProvider: (URL) -> NSImage = { NSWorkspace.shared.icon(forFile: $0.resolvingSymlinksInPath().path(percentEncoded: false)) }
	) -> [InstalledBrowser] {
		allCases.compactMap { browser in
			guard let appURL = urlProvider(browser.bundleIdentifier) else { return nil }
			return InstalledBrowser(browser: browser, icon: iconProvider(appURL))
		}
	}
}

@MainActor
final class BrowserImportWindowController: NSWindowController, NSWindowDelegate {
	private static let windowSize = NSSize(width: 660, height: 432)

	private let onClose: (() -> Void)?

	init(
		browsers: [InstalledBrowser] = ImportableBrowser.discoverInstalled(),
		onClose: (() -> Void)? = nil,
		onImport: @escaping @MainActor (ImportableBrowser) -> Void = { _ in }
	) {
		self.onClose = onClose
		let contentRect = NSRect(origin: .zero, size: Self.windowSize)
		let window = NSWindow(
			contentRect: contentRect,
			styleMask: [.titled, .closable, .fullSizeContentView],
			backing: .buffered,
			defer: false
		)
		window.title = "Import from Another Browser"
		window.titleVisibility = .hidden
		window.titlebarAppearsTransparent = true
		window.titlebarSeparatorStyle = .none
		window.isOpaque = false
		window.backgroundColor = .clear
		window.isMovableByWindowBackground = true
		window.isReleasedWhenClosed = false
		for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
			window.standardWindowButton(button)?.isHidden = true
		}
		super.init(window: window)
		window.delegate = self

		let hosting = NSHostingView(
			rootView: BrowserImportView(
				browsers: browsers,
				appIcon: NSApp?.applicationIconImage,
				onClose: { [weak self] in self?.close() },
				onImport: { [weak self] browser in
					self?.close()
					onImport(browser)
				}
			)
		)
		hosting.sizingOptions = []

		let glassView = WindowGlassView(frame: contentRect)
		glassView.contentView = hosting
		window.contentView = glassView
		window.center()
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	func windowWillClose(_: Notification) {
		onClose?()
	}
}

@MainActor
private final class WindowGlassView: MosaicGlassView {
	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		syncCornerRadius()
	}

#if compiler(>=6.2)
	@available(macOS 26.0, *)
	override func viewDidChangeEffectiveCornerRadii() {
		super.viewDidChangeEffectiveCornerRadii()
		syncCornerRadius()
	}
#endif

	override func layout() {
		super.layout()
		syncCornerRadius()
	}

	private func syncCornerRadius() {
		let radius = superview?.mosaicTopRightCornerRadius(fallback: 16) ?? 16
		if cornerRadius != radius {
			cornerRadius = radius
		}
	}
}

// MARK: - SwiftUI Views

private struct BrowserImportView: View {
	let browsers: [InstalledBrowser]
	let appIcon: NSImage?
	let onClose: @MainActor () -> Void
	let onImport: @MainActor (ImportableBrowser) -> Void

	@State private var selectedBrowser: ImportableBrowser?

	var body: some View {
		VStack(spacing: 0) {
			HStack(alignment: .top, spacing: 36) {
				copyColumn
					.frame(width: 284, alignment: .topLeading)

				pickerColumn
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
			}
			.frame(maxWidth: .infinity, maxHeight: .infinity)

			HStack(spacing: 10) {
				Spacer()
				Button("Maybe Later", role: .cancel, action: onClose)
					.buttonStyle(.bordered)
					.controlSize(.large)
					.keyboardShortcut(.cancelAction)

				Button("Import") {
					if let selectedBrowser, selectedBrowser.isSupported {
						onImport(selectedBrowser)
					}
				}
				.buttonStyle(.borderedProminent)
				.controlSize(.large)
				.keyboardShortcut(.defaultAction)
				.disabled(selectedBrowser?.isSupported != true)
			}
			.padding(.top, 16)
		}
		.padding(.horizontal, 36)
		.padding(.top, 36)
		.padding(.bottom, 28)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}

	private var copyColumn: some View {
		VStack(alignment: .leading, spacing: 0) {
			if let appIcon {
				Image(nsImage: appIcon)
					.resizable()
					.interpolation(.high)
					.aspectRatio(contentMode: .fit)
					.frame(width: 56, height: 56)
					.padding(.bottom, 22)
			}

			Text("Import from your old browser")
				.font(.system(size: 19, weight: .bold))
				.foregroundStyle(.primary)
				.fixedSize(horizontal: false, vertical: true)

			Text("Import everything you need from your old browser to hit the ground running with Mosaic.")
				.font(.system(size: 13.5))
				.foregroundStyle(.secondary)
				.lineSpacing(3)
				.fixedSize(horizontal: false, vertical: true)
				.padding(.top, 10)

			if let subtitle = selectedBrowser?.selectionSubtitle {
				Text(subtitle)
					.font(.system(size: 13.5))
					.foregroundStyle(.secondary)
					.lineSpacing(3)
					.fixedSize(horizontal: false, vertical: true)
					.padding(.top, 14)
					.transition(.opacity.combined(with: .offset(y: 4)))
			}
		}
		.animation(.snappy(duration: 0.2), value: selectedBrowser)
	}

	@ViewBuilder
	private var pickerColumn: some View {
		if browsers.isEmpty {
			Text("No supported browsers found in Applications.")
				.font(.system(size: 13))
				.foregroundStyle(.secondary)
				.multilineTextAlignment(.center)
		} else {
			VStack(spacing: 10) {
				ForEach(browsers) { item in
					BrowserOptionCard(item: item, isSelected: selectedBrowser == item.browser) {
						selectedBrowser = item.browser
					}
				}
			}
		}
	}
}

private struct BrowserOptionCard: View {
	let item: InstalledBrowser
	let isSelected: Bool
	let onSelect: @MainActor () -> Void

	@State private var isHovered = false

	private var isSupported: Bool { item.browser.isSupported }
	private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 13, style: .continuous) }

	private var fillColor: Color {
		if isSelected {
			Color.accentColor.opacity(0.14)
		} else if !isSupported {
			Color.primary.opacity(0.03)
		} else if isHovered {
			Color.primary.opacity(0.11)
		} else {
			Color.primary.opacity(0.06)
		}
	}

	private var borderColor: Color {
		if isSelected {
			Color.accentColor
		} else if !isSupported {
			Color.primary.opacity(0.07)
		} else if isHovered {
			Color.primary.opacity(0.22)
		} else {
			Color.primary.opacity(0.12)
		}
	}

	private var cardContent: some View {
		HStack(spacing: 12) {
			HStack(spacing: 12) {
				Image(nsImage: item.icon)
					.resizable()
					.interpolation(.high)
					.aspectRatio(contentMode: .fit)
					.frame(width: 28, height: 28)
					.saturation(isSupported ? 1 : 0)

				Text(item.browser.name)
					.font(.system(size: 14, weight: .medium))
					.foregroundStyle(.primary)
			}
			.opacity(isSupported ? 1 : 0.42)

			if let tooltip = item.browser.unavailableTooltip {
				Spacer(minLength: 8)
				SettingsInfoBadge(helpText: tooltip)
			}
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 10)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(shape.fill(fillColor))
		.overlay(shape.strokeBorder(borderColor, lineWidth: isSelected ? 2 : 1))
		.contentShape(shape)
	}

	var body: some View {
		if isSupported {
			Button(action: onSelect) { cardContent }
				.buttonStyle(.plain)
				.onHover { isHovered = $0 }
				.animation(.easeOut(duration: 0.14), value: isSelected)
				.accessibilityAddTraits(isSelected ? .isSelected : [])
		} else {
			cardContent.help(item.browser.unavailableTooltip ?? "")
		}
	}
}
