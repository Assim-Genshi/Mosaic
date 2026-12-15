import AppKit

@MainActor
final class ConcentricViewportView: NSView {
	let contentView = NSView()
	private var cornerRadius: CGFloat = 6

	var isFramed = true {
		didSet {
			guard isFramed != oldValue else { return }
			if isFramed {
				applyDropShadow(alpha: 0.22, radius: 4, offset: .zero)
				contentView.styleRounded(radius: cornerRadius, border: NSColor.white.withAlphaComponent(0.09), borderWidth: 0.5, clips: true)
				updateRoundedShadowPath(radius: cornerRadius)
			} else {
				shadow = nil
				layer?.shadowOpacity = 0
				layer?.shadowPath = nil
				contentView.layer?.cornerRadius = 0
				contentView.layer?.borderWidth = 0
			}
		}
	}

	override var cornerConfiguration: NSViewCornerConfiguration? {
		isFramed ? .uniformCorners(radius: .containerConcentric(6)) : nil
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		applyDropShadow(alpha: 0.22, radius: 4, offset: .zero)
		contentView.styleRounded(radius: cornerRadius, border: NSColor.white.withAlphaComponent(0.09), borderWidth: 0.5, clips: true)
		addSubview(contentView)
		contentView.pinEdges(to: self)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func viewDidChangeEffectiveCornerRadii() {
		super.viewDidChangeEffectiveCornerRadii()
		guard isFramed else { return }
		cornerRadius = effectiveCornerRadii?.topRight ?? 6
		contentView.layer?.cornerRadius = cornerRadius
		updateRoundedShadowPath(radius: cornerRadius)
	}

	override func layout() {
		super.layout()
		if isFramed {
			updateRoundedShadowPath(radius: cornerRadius)
		}
	}

	func applyChrome(borderColor: CGColor, isDark: Bool) {
		guard isFramed else { return }
		contentView.layer?.borderColor = borderColor
		applyDropShadow(alpha: isDark ? 0.22 : 0.10, radius: 4, offset: .zero)
		updateRoundedShadowPath(radius: cornerRadius)
	}

	func setBackgroundColor(_ color: CGColor, animatedDuration: CFTimeInterval = 0) {
		guard let layer = contentView.layer, layer.backgroundColor != color else { return }
		let apply = { layer.backgroundColor = color }
		if animatedDuration > 0 {
			CATransaction.begin()
			CATransaction.setAnimationDuration(animatedDuration)
			CATransaction.setAnimationTimingFunction(.mosaicEaseOut)
			apply()
			CATransaction.commit()
		} else {
			CATransaction.withoutAnimation(apply)
		}
	}
}

@MainActor
final class SpaceTintBackgroundView: NSView {
	private static let grainPatternColor: CGColor? = {
		let size = 64
		var bytes = [UInt8](repeating: 0, count: size * size)
		var state: UInt32 = 0x9E37_79B9
		for i in bytes.indices {
			state ^= state << 13; state ^= state >> 17; state ^= state << 5
			bytes[i] = UInt8(truncatingIfNeeded: state)
		}
		guard let provider = CGDataProvider(data: Data(bytes) as CFData),
		      let image = CGImage(
		      	width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
		      	space: CGColorSpaceCreateDeviceGray(),
		      	bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
		      	provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
		      ) else { return nil }
		return NSColor(patternImage: NSImage(cgImage: image, size: NSSize(width: size / 2, height: size / 2))).cgColor
	}()

	var onLayout: (() -> Void)?

	private let gradientLayer = CAGradientLayer()
	private let grainLayer = CALayer()

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		wantsLayer = true
		gradientLayer.startPoint = CGPoint(x: 0, y: 1)
		gradientLayer.endPoint = CGPoint(x: 1, y: 0)
		layer?.insertSublayer(gradientLayer, at: 0)
		if let pattern = Self.grainPatternColor {
			grainLayer.backgroundColor = pattern
			grainLayer.opacity = 0.028
			layer?.insertSublayer(grainLayer, at: 1)
		}
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func layout() {
		super.layout()
		CATransaction.withoutAnimation {
			gradientLayer.frame = bounds
			grainLayer.frame = bounds
		}
		onLayout?()
	}

	func applyTheme(base: NSColor, accent: NSColor, grainOpacity: Float? = nil, animatedDuration: CFTimeInterval = 0) {
		let opacity = grainOpacity ?? (base.isDarkTint ? 0.028 : 0.016)
		let saturation = accent.usingColorSpace(.sRGB)?.saturationComponent ?? 0
		let blended = saturation < 0.08 ? base : (base.blended(withFraction: 0.04, of: accent) ?? base)
		let apply = {
			self.gradientLayer.colors = [blended.cgColor, base.cgColor]
			self.grainLayer.opacity = opacity
		}
		if animatedDuration > 0 {
			CATransaction.begin()
			CATransaction.setAnimationDuration(animatedDuration)
			CATransaction.setAnimationTimingFunction(.mosaicEaseOut)
			apply()
			CATransaction.commit()
		} else {
			CATransaction.withoutAnimation(apply)
		}
	}
}

@MainActor
extension NSApplication {
	func validatedTarget(for item: NSMenuItem, from sender: Any? = nil) -> AnyObject? {
		guard let action = item.action, let target = target(forAction: action, to: nil, from: sender ?? item) as AnyObject? else { return nil }
		if let validator = target as? any NSMenuItemValidation {
			return validator.validateMenuItem(item) ? target : nil
		}
		if let validator = target as? any NSUserInterfaceValidations {
			return validator.validateUserInterfaceItem(item) ? target : nil
		}
		return target
	}

	func validatedTarget(forAction action: Selector, from sender: Any? = nil) -> AnyObject? {
		validatedTarget(for: NSMenuItem(title: "", action: action, keyEquivalent: ""), from: sender)
	}
}

@MainActor
final class MosaicWindow: NSWindow {
	var onInterceptEvent: ((NSEvent) -> Bool)?

	override func sendEvent(_ event: NSEvent) {
		if event.type == .keyDown || event.type == .flagsChanged, onInterceptEvent?(event) == true {
			return
		}
		super.sendEvent(event)
	}

	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		if super.performKeyEquivalent(with: event) {
			return true
		}
		let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
		guard let key = event.charactersIgnoringModifiers?.lowercased(),
		      let match = CommandRegistry.windowShortcuts.first(where: { $0.keyEquivalent == key && $0.modifierFlags == modifiers }) else { return false }
		let probe = match.probeItem()
		guard let target = NSApp.validatedTarget(for: probe) else { return false }
		return NSApp.sendAction(match.selector, to: target, from: probe)
	}
}

@MainActor
extension NSWindow {
	static func makeMosaicWindow(
		contentRect: NSRect,
		minSize: NSSize? = nil,
		toolbarIdentifier: String,
		toolbarStyle: NSWindow.ToolbarStyle = .unifiedCompact,
		autosaveName: String? = nil,
		initialFrame: NSRect? = nil,
		cascadeOffset: CGFloat = 0
	) -> NSWindow {
		let window = MosaicWindow(
			contentRect: contentRect,
			styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
			backing: .buffered,
			defer: false
		)
		if let minSize {
			window.minSize = minSize
		}
		window.titleVisibility = .hidden
		window.titlebarAppearsTransparent = true
		window.isMovableByWindowBackground = true
		let toolbar = NSToolbar(identifier: toolbarIdentifier)
		toolbar.allowsUserCustomization = false
		toolbar.displayMode = .iconOnly
		window.toolbar = toolbar
		window.toolbarStyle = toolbarStyle
		window.titlebarSeparatorStyle = .none
		if let autosaveName, cascadeOffset == 0 {
			window.restoreAutosavedFrame(named: autosaveName)
		} else {
			if let initialFrame {
				window.setFrame(initialFrame, display: false)
			} else if autosaveName.map(window.setFrameUsingName) != true {
				window.center()
			}
			if initialFrame != nil || cascadeOffset > 0 {
				var frame = window.frame
				frame.origin.x += cascadeOffset
				frame.origin.y -= cascadeOffset
				if let visible = window.screen?.visibleFrame {
					frame.size.width = min(frame.size.width, visible.width)
					frame.size.height = min(frame.size.height, visible.height)
					frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
					frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
				}
				window.setFrame(frame, display: false)
			}
		}
		return window
	}
}

extension NSColor {
	convenience init(mosaicHex: String) {
		let rgb = SpaceTheme.parseHexRGB(mosaicHex) ?? (r: 0, g: 0, b: 0)
		self.init(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: 1.0)
	}

	var isDarkTint: Bool {
		let srgb = colorSpace == .sRGB ? self : usingColorSpace(.sRGB)
		guard let srgb else { return true }
		return 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent < 0.52
	}

	static func color(alpha: CGFloat, dark: Bool) -> NSColor {
		(dark ? NSColor.white : NSColor.black).withAlphaComponent(alpha)
	}

	@MainActor
	func applyAppearance(to window: NSWindow?) {
		let target: NSAppearance.Name = isDarkTint ? .darkAqua : .aqua
		if window?.appearance?.name != target {
			window?.appearance = NSAppearance(named: target)
		}
	}
}

struct SpacePalette: Equatable {
	let tint: NSColor
	let accent: NSColor
	let isDark: Bool
	let primaryText: NSColor
	let secondaryText: NSColor
	let pillFill: NSColor
	let selectedFill: NSColor
	let hoverFill: NSColor
	let hairline: NSColor
	let pillHoverFill: NSColor
	let emptyViewportFill: NSColor

	init(tint: NSColor, accent: NSColor = NSColor(mosaicHex: SpaceTheme.graphite.accentHex)) {
		self.tint = tint
		self.accent = accent
		let dark = tint.isDarkTint
		isDark = dark
		primaryText = NSColor.color(alpha: dark ? 0.92 : 0.88, dark: dark)
		secondaryText = NSColor.color(alpha: dark ? 0.56 : 0.52, dark: dark)
		pillFill = NSColor.color(alpha: 0.06, dark: dark)
		selectedFill = NSColor.white.withAlphaComponent(dark ? 0.29 : 0.82)
		hoverFill = NSColor.color(alpha: dark ? 0.09 : 0.06, dark: dark)
		hairline = NSColor.color(alpha: 0.08, dark: dark)
		pillHoverFill = NSColor.color(alpha: dark ? 0.14 : 0.10, dark: dark)
		emptyViewportFill = Self.emptyViewportFill(for: tint)
	}

	static func emptyViewportFill(for tint: NSColor) -> NSColor {
		let white = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
		return tint.blended(withFraction: tint.isDarkTint ? 0.10 : 0.45, of: white) ?? tint
	}

	init(tintHex: String, accentHex: String = SpaceTheme.graphite.accentHex) {
		self.init(tint: NSColor(mosaicHex: tintHex), accent: NSColor(mosaicHex: accentHex))
	}

	func overlay(dark: CGFloat, light: CGFloat) -> NSColor {
		NSColor.color(alpha: isDark ? dark : light, dark: isDark)
	}

	static let defaultGraphite = SpacePalette(tintHex: SpaceTheme.graphite.tintHex, accentHex: SpaceTheme.graphite.accentHex)
}

extension Space {
	var palette: SpacePalette {
		SpacePalette(tintHex: tintHex, accentHex: accentHex)
	}
}

extension Space? {
	var palette: SpacePalette {
		self?.palette ?? .defaultGraphite
	}
}
