import AppKit
import QuartzCore

@MainActor
enum UpdateRelaunchTransition {
	private static let exitDuration: CFTimeInterval = 0.35
	private static let enterDuration: CFTimeInterval = 0.60
	private static let wipeBandDuration: CFTimeInterval = 0.45
	private static let wipeBorderDuration: CFTimeInterval = 0.60
	private static let exitCurve = CAMediaTimingFunction(controlPoints: 0.55, 0.085, 0.68, 0.53)
	private static let enterCurve = CAMediaTimingFunction(controlPoints: 0.215, 0.61, 0.355, 1.0)
	private static let shadowMargin: CGFloat = 64

	private enum SlideDirection { case enter, exit }

	static func playExit(
		of window: NSWindow,
		webView: MosaicWebView?,
		alongside work: @escaping @MainActor () async -> Void
	) async {
		guard canAnimate(window), window.isVisible,
		      let snapshot = await captureSnapshot(of: window, webView: webView),
		      let slide = mountSlideOverlay(of: window, snapshot: snapshot, direction: .exit) else
		{
			await work()
			return
		}
		slide.overlay.orderFrontRegardless()
		window.orderOut(nil)
		async let anim: Void = { @MainActor in
			await slide.animate()
			slide.overlay.orderOut(nil)
		}()
		async let teardown: Void = work()
		_ = await (anim, teardown)
	}

	static func playLaunch(
		window: NSWindow?,
		hostView: NSView,
		slideIn: Bool,
		present: () -> Void,
		onFinished: (@MainActor () async -> Void)? = nil
	) {
		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		var finishSlide: (@MainActor () async -> Void)?

		if slideIn, !reduceMotion, let window {
			let previousBehavior = window.animationBehavior
			window.animationBehavior = .none
			window.alphaValue = 0
			present()
			window.contentView?.layoutSubtreeIfNeeded()

			let revealWindow: @MainActor () -> Void = {
				window.alphaValue = 1
				window.makeKeyAndOrderFront(nil)
				window.animationBehavior = previousBehavior
			}

			if canAnimate(window, reduceMotion: reduceMotion),
			   let (frameView, rep) = captureFrameRep(of: window),
			   let slide = mountSlideOverlay(of: window, snapshot: image(from: rep, size: frameView.bounds.size), direction: .enter)
			{
				slide.overlay.orderFrontRegardless()
				window.orderOut(nil)
				finishSlide = {
					await slide.animate()
					revealWindow()
					slide.overlay.orderOut(nil)
				}
			} else {
				revealWindow()
			}
		} else {
			present()
		}

		Task { @MainActor in
			await finishSlide?()
			if !reduceMotion {
				await playWipe(in: hostView)
			}
			await onFinished?()
		}
	}

	private static func playWipe(in hostView: NSView) async {
		guard hostView.window?.isMiniaturized != true else { return }

		let overlay = PassthroughView(frame: hostView.bounds)
		overlay.wantsLayer = true
		overlay.clipsToBounds = true
		overlay.autoresizingMask = [.width, .height]
		hostView.addSubview(overlay, positioned: .above, relativeTo: nil)
		hostView.layoutSubtreeIfNeeded()
		defer { overlay.removeFromSuperview() }

		let bounds = overlay.bounds
		let height = max(1, bounds.height)
		let timing = CAMediaTimingFunction(name: .easeOut)

		let border = CALayer()
		border.frame = bounds
		border.borderColor = CGColor.white
		border.borderWidth = 2
		border.cornerRadius = hostView.mosaicTopRightCornerRadius(fallback: 16)
		border.cornerCurve = .continuous

		let mask = CAGradientLayer()
		mask.frame = border.bounds
		mask.colors = [CGColor.clear, CGColor.black, CGColor.clear]
		border.mask = mask

		let band = CAGradientLayer()
		band.frame = bounds
		band.colors = [0.0, 0.4, 0.0].map { NSColor.white.withAlphaComponent($0).cgColor }

		CATransaction.withoutAnimation {
			overlay.layer?.addSublayer(border)
			overlay.layer?.addSublayer(band)
		}
		await CATransaction.animateAsync(timeout: .seconds(wipeBorderDuration + 0.15)) {
			band.animate("position.y", from: -height, to: height * 1.5, duration: wipeBandDuration, timing: timing, key: "updateWipe")
			mask.animate("position.y", from: -height, to: height * 1.5, duration: wipeBorderDuration, timing: timing, key: "updateWipe")
		}
	}

	private static func canAnimate(_ window: NSWindow?, reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) -> Bool {
		guard !reduceMotion,
		      let window, !window.isMiniaturized, !window.styleMask.contains(.fullScreen),
		      window.screen != nil else { return false }
		return true
	}

	private static func mountSlideOverlay(
		of window: NSWindow,
		snapshot: NSImage,
		direction: SlideDirection
	) -> (overlay: NSWindow, animate: @MainActor () async -> Void)? {
		guard let screen = window.screen else { return nil }
		let screenFrame = screen.frame
		let restRect = window.frame.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
		let (startY, endY, duration, curve): (CGFloat, CGFloat, CFTimeInterval, CAMediaTimingFunction) = switch direction {
			case .enter: (screenFrame.height + restRect.height / 2 + shadowMargin, restRect.midY, enterDuration, enterCurve)
			case .exit: (restRect.midY, -(restRect.height / 2 + shadowMargin), exitDuration, exitCurve)
		}
		let cornerRadius = window.contentView?.mosaicTopRightCornerRadius(fallback: 16) ?? 16
		let scale = window.backingScaleFactor

		let overlay = NSWindow(contentRect: screenFrame, styleMask: [.borderless], backing: .buffered, defer: false)
		overlay.setFrame(screenFrame, display: false)
		overlay.isOpaque = false
		overlay.backgroundColor = .clear
		overlay.hasShadow = false
		overlay.ignoresMouseEvents = true
		overlay.level = window.level
		overlay.sharingType = window.sharingType
		overlay.animationBehavior = .none
		overlay.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

		guard let hostView = overlay.contentView else { return nil }
		hostView.wantsLayer = true
		hostView.clipsToBounds = true

		let shadowLayer = CALayer()
		shadowLayer.bounds = CGRect(origin: .zero, size: restRect.size)
		shadowLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
		shadowLayer.position = CGPoint(x: restRect.midX, y: startY)
		shadowLayer.shadowColor = NSColor.black.cgColor
		shadowLayer.shadowOpacity = 0.45
		shadowLayer.shadowRadius = 28
		shadowLayer.shadowOffset = CGSize(width: 0, height: -14)
		shadowLayer.shadowPath = CGPath(roundedRect: shadowLayer.bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

		let imageLayer = CALayer()
		imageLayer.frame = shadowLayer.bounds
		imageLayer.cornerRadius = cornerRadius
		imageLayer.cornerCurve = .continuous
		imageLayer.masksToBounds = true
		imageLayer.contentsScale = scale
		imageLayer.contents = snapshot.layerContents(forContentsScale: scale)

		shadowLayer.addSublayer(imageLayer)
		hostView.layer?.addSublayer(shadowLayer)

		return (overlay, {
			await CATransaction.animateAsync(timeout: .seconds(duration + 0.15)) {
				shadowLayer.animate("position.y", from: startY, to: endY, duration: duration, timing: curve, key: "updateRelaunchSlide")
			}
		})
	}

	private static func captureFrameRep(of window: NSWindow) -> (frameView: NSView, rep: NSBitmapImageRep)? {
		guard let content = window.contentView else { return nil }
		let frameView = content.superview ?? content
		guard frameView.bounds.width > 0, frameView.bounds.height > 0,
		      let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return nil }
		frameView.cacheDisplay(in: frameView.bounds, to: rep)
		return (frameView, rep)
	}

	private static func captureSnapshot(of window: NSWindow, webView: MosaicWebView?) async -> NSImage? {
		guard let (frameView, rep) = captureFrameRep(of: window) else { return nil }
		if let webView, webView.window === window, !webView.isHidden,
		   webView.bounds.width > 0, webView.bounds.height > 0,
		   let webImage = await withTimeout(.milliseconds(100), operation: { await webView.snapshot(width: webView.bounds.width) }),
		   let ctx = NSGraphicsContext(bitmapImageRep: rep)
		{
			let targetRect = frameView.convert(webView.bounds, from: webView)
			let radius = webView.superview?.layer?.cornerRadius ?? 0
			NSGraphicsContext.saveGraphicsState()
			NSGraphicsContext.current = ctx
			if radius > 0 {
				NSBezierPath(roundedRect: targetRect, xRadius: radius, yRadius: radius).addClip()
			}
			webImage.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1)
			NSGraphicsContext.restoreGraphicsState()
		}
		return image(from: rep, size: frameView.bounds.size)
	}

	private static func image(from rep: NSBitmapImageRep, size: NSSize) -> NSImage {
		let image = NSImage(size: size)
		image.addRepresentation(rep)
		return image
	}
}
