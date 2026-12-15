import AppKit
import QuartzCore

@MainActor
final class UpdateSwipeOverlayView: NSView {
	private static let sweepDuration: CFTimeInterval = 0.34
	private static let sweepCurve = CAMediaTimingFunction(controlPoints: 0.22, 0.61, 0.36, 1.0)
	private static let bandHeightFraction: CGFloat = 0.95

	private let bandLayer = CAGradientLayer()
	private var didStart = false

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		wantsLayer = true
		clipsToBounds = true

		bandLayer.colors = [
			NSColor.white.withAlphaComponent(0.0).cgColor,
			NSColor.white.withAlphaComponent(0.16).cgColor,
			NSColor.white.withAlphaComponent(0.36).cgColor,
			NSColor.white.withAlphaComponent(0.18).cgColor,
			NSColor.white.withAlphaComponent(0.0).cgColor,
		]
		bandLayer.locations = [0.0, 0.24, 0.50, 0.76, 1.0]
		bandLayer.startPoint = CGPoint(x: 0.5, y: 0)
		bandLayer.endPoint = CGPoint(x: 0.5, y: 1)
		layer?.addSublayer(bandLayer)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override func hitTest(_: NSPoint) -> NSView? {
		nil
	}

	static func play(in hostView: NSView, onComplete: (@MainActor () -> Void)? = nil) {
		guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
			onComplete?()
			return
		}
		let overlay = UpdateSwipeOverlayView(frame: hostView.bounds)
		overlay.autoresizingMask = [.width, .height]
		hostView.addSubview(overlay, positioned: .above, relativeTo: nil)
		hostView.layoutSubtreeIfNeeded()
		overlay.startSweep(onComplete: onComplete)
	}

	private func startSweep(onComplete: (@MainActor () -> Void)?) {
		guard !didStart else { return }
		didStart = true

		let h = max(1, bounds.height)
		let bandHeight = h * Self.bandHeightFraction
		let startY = -bandHeight / 2
		let endY = h + bandHeight / 2

		CATransaction.withoutAnimation {
			bandLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: bandHeight)
			bandLayer.position = CGPoint(x: bounds.midX, y: startY)
		}

		CATransaction.begin()
		CATransaction.setCompletionBlock { [weak self] in
			MainActor.assumeIsolated {
				self?.removeFromSuperview()
				onComplete?()
			}
		}
		bandLayer.animate("position.y", from: startY, to: endY, duration: Self.sweepDuration, timing: Self.sweepCurve, key: "updateSwipe.y")
		CATransaction.commit()
	}
}
