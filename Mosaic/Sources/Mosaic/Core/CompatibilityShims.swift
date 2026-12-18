import os
import AppKit
import SwiftUI

final class MosaicLock<State>: @unchecked Sendable {
	private let storage: OSAllocatedUnfairLock<State>

	init(_ initialState: State) {
		storage = OSAllocatedUnfairLock(uncheckedState: initialState)
	}

	func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
		try storage.withLockUnchecked(body)
	}
}

extension View {
	@ViewBuilder
	func mosaicGlassEffect(
		interactive: Bool = true,
		cornerRadius: CGFloat,
		fallbackMaterial: Material = .ultraThinMaterial
	) -> some View {
#if compiler(>=6.2)
		if #available(macOS 26.0, *) {
			glassEffect(interactive ? .regular.interactive() : .regular, in: .rect(cornerRadius: cornerRadius))
		} else {
			background(fallbackMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
		}
#else
		background(fallbackMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
#endif
	}
}

@MainActor
class MosaicGlassView: NSView {
#if compiler(>=6.2)
	private var glassBacking: NSView?
#endif
	private var visualEffectBacking: NSVisualEffectView?
	private var hostedContentView: NSView?

	var cornerRadius: CGFloat = 0 {
		didSet { applyCornerRadius() }
	}

	var effectIsInteractive = false {
		didSet {
#if compiler(>=6.2)
			if #available(macOS 26.0, *), let glass = glassBacking as? NSGlassEffectView {
				glass.effectIsInteractive = effectIsInteractive
			}
#endif
		}
	}

	var contentView: NSView? {
		get {
#if compiler(>=6.2)
			if #available(macOS 26.0, *), let glass = glassBacking as? NSGlassEffectView {
				return glass.contentView
			}
#endif
			return hostedContentView
		}
		set {
#if compiler(>=6.2)
			if #available(macOS 26.0, *), let glass = glassBacking as? NSGlassEffectView {
				glass.contentView = newValue
				return
			}
#endif
			hostedContentView?.removeFromSuperview()
			hostedContentView = newValue
			if let newValue, let container = visualEffectBacking {
				container.addSubview(newValue)
				newValue.translatesAutoresizingMaskIntoConstraints = false
				NSLayoutConstraint.activate([
					newValue.leadingAnchor.constraint(equalTo: container.leadingAnchor),
					newValue.trailingAnchor.constraint(equalTo: container.trailingAnchor),
					newValue.topAnchor.constraint(equalTo: container.topAnchor),
					newValue.bottomAnchor.constraint(equalTo: container.bottomAnchor),
				])
			}
		}
	}

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		configureBackdrop()
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	private func configureBackdrop() {
#if compiler(>=6.2)
		if #available(macOS 26.0, *) {
			let glass = NSGlassEffectView()
			glass.cornerRadius = cornerRadius
			glass.effectIsInteractive = effectIsInteractive
			addSubview(glass)
			glass.translatesAutoresizingMaskIntoConstraints = false
			NSLayoutConstraint.activate([
				glass.leadingAnchor.constraint(equalTo: leadingAnchor),
				glass.trailingAnchor.constraint(equalTo: trailingAnchor),
				glass.topAnchor.constraint(equalTo: topAnchor),
				glass.bottomAnchor.constraint(equalTo: bottomAnchor),
			])
			glassBacking = glass
			return
		}
#endif
		let effect = NSVisualEffectView()
		effect.material = .hudWindow
		effect.blendingMode = .behindWindow
		effect.state = .active
		effect.wantsLayer = true
		effect.layer?.cornerCurve = .continuous
		effect.layer?.cornerRadius = cornerRadius
		effect.layer?.masksToBounds = cornerRadius > 0
		addSubview(effect)
		effect.translatesAutoresizingMaskIntoConstraints = false
		NSLayoutConstraint.activate([
			effect.leadingAnchor.constraint(equalTo: leadingAnchor),
			effect.trailingAnchor.constraint(equalTo: trailingAnchor),
			effect.topAnchor.constraint(equalTo: topAnchor),
			effect.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		visualEffectBacking = effect
	}

	private func applyCornerRadius() {
#if compiler(>=6.2)
		if #available(macOS 26.0, *), let glass = glassBacking as? NSGlassEffectView {
			glass.cornerRadius = cornerRadius
			return
		}
#endif
		if let effect = visualEffectBacking {
			effect.wantsLayer = true
			effect.layer?.cornerCurve = .continuous
			effect.layer?.cornerRadius = cornerRadius
			effect.layer?.masksToBounds = cornerRadius > 0
		}
	}
}

@MainActor
extension NSView {
	func mosaicTopRightCornerRadius(fallback: CGFloat) -> CGFloat {
#if compiler(>=6.2)
		if #available(macOS 26.0, *) {
			return effectiveCornerRadii?.topRight ?? fallback
		}
#endif
		return fallback
	}
}
