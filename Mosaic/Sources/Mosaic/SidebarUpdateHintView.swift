import AppKit
import SwiftUI
import QuartzCore
import Observation

@MainActor
@Observable
private final class UpdateHintViewState {
	var hint: UpdateHint?
	var palette: SpacePalette = .defaultGraphite
	var isHovered = false
	var isExpanded = false
}

@MainActor
final class SidebarUpdateHintView: NSView {
	static let collapsedAvailableHeight: CGFloat = 25
	static let expandedAvailableHeight: CGFloat = 66
	static let updatedCardHeight: CGFloat = 58
	private static let cornerRadius: CGFloat = 12.5
	private static let hoverExpandDelay: Duration = .milliseconds(300)
	private static let slideTravelDistance: CGFloat = 86

	var onRestartAndUpdate: (() -> Void)?
	var onOpenReleaseNotes: ((URL) -> Void)?
	var onDismissUpdated: (() -> Void)?
	var onLayoutImpactChanged: ((_ animated: Bool, _ duration: CFTimeInterval, _ timing: CAMediaTimingFunction) -> Void)?
	var onInteractionEnded: (() -> Void)?

	private(set) var isDisplayed = false
	var isInteracting: Bool {
		state.isHovered || state.isExpanded
	}

	var restingHeight: CGFloat {
		guard isDisplayed, let hint = state.hint else { return 0 }
		switch hint {
			case .available: return Self.collapsedAvailableHeight
			case .updated: return Self.updatedCardHeight
		}
	}

	private let state = UpdateHintViewState()
	private let glassView = NSGlassEffectView()
	private var heightConstraint: NSLayoutConstraint!
	private var hoverDwellTask: Task<Void, Never>?
	private var animationToken = 0
	private var isExiting = false
	private var pendingNextHint: UpdateHint?

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		wantsLayer = true
		isHidden = true
		installHoverTracking()
		applyDropShadow(alpha: 0.24, radius: 10, offset: NSSize(width: 0, height: -3))

		glassView.cornerRadius = Self.cornerRadius
		glassView.effectIsInteractive = true
		let hosting = NSHostingView(
			rootView: SidebarUpdateHintContent(
				state: state,
				onExpandCollapsedTap: { [weak self] in self?.expandImmediatelyIfAvailable() },
				onRestartAndUpdate: { [weak self] in self?.onRestartAndUpdate?() },
				onOpenReleaseNotes: { [weak self] url in self?.onOpenReleaseNotes?(url) },
				onDismissUpdated: { [weak self] in self?.onDismissUpdated?() }
			)
		)
		hosting.sizingOptions = []
		glassView.contentView = hosting
		addSubview(glassView)
		glassView.pinEdges(to: self)

		heightConstraint = heightAnchor.constraint(equalToConstant: Self.collapsedAvailableHeight)
		heightConstraint.isActive = true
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

	func applyPalette(_ palette: SpacePalette) {
		state.palette = palette
		appearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
	}

	func setHint(_ hint: UpdateHint?, animated: Bool = true) {
		if hint == state.hint, !isExiting {
			return
		}

		if let hint {
			if isDisplayed, state.hint != nil, !isExiting {
				pendingNextHint = hint
				dismissCurrent(animated: animated)
				return
			}
			pendingNextHint = nil
			presentHint(hint, animated: animated)
		} else {
			pendingNextHint = nil
			guard isDisplayed else { return }
			dismissCurrent(animated: animated)
		}
	}

	// MARK: - Hover Tracking

	override func mouseEntered(with _: NSEvent) {
		guard isDisplayed, !isExiting else { return }
		state.isHovered = true
		guard case .available = state.hint, !state.isExpanded else { return }
		scheduleHoverExpand()
	}

	override func mouseExited(with _: NSEvent) {
		state.isHovered = false
		hoverDwellTask?.cancel()
		hoverDwellTask = nil
		if case .available = state.hint, state.isExpanded {
			setExpanded(false, animated: true)
		}
		onInteractionEnded?()
	}

	private func scheduleHoverExpand() {
		hoverDwellTask?.cancel()
		hoverDwellTask = Task { [weak self] in
			try? await Task.sleep(for: Self.hoverExpandDelay)
			guard let self, !Task.isCancelled, self.state.isHovered, !self.isExiting, case .available = self.state.hint else { return }
			self.setExpanded(true, animated: true)
		}
	}

	private func expandImmediatelyIfAvailable() {
		guard case .available = state.hint, !isExiting, !state.isExpanded else { return }
		hoverDwellTask?.cancel()
		hoverDwellTask = nil
		setExpanded(true, animated: true)
	}

	func setExpanded(_ expanded: Bool, animated: Bool) {
		guard state.isExpanded != expanded else { return }
		state.isExpanded = expanded
		let targetHeight = expanded ? Self.expandedAvailableHeight : Self.collapsedAvailableHeight

		guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
			heightConstraint.constant = targetHeight
			superview?.layoutSubtreeIfNeeded()
			return
		}

		let spring = expanded ? CASpringAnimation.make(keyPath: "constant", stiffness: 362, damping: 27.4) : nil
		heightConstraint.animations = spring.map { ["constant": $0] } ?? [:]
		NSAnimationContext.runAnimationGroup { ctx in
			ctx.duration = spring?.duration ?? 0.20
			ctx.timingFunction = expanded ? nil : CAMediaTimingFunction(name: .easeOut)
			ctx.allowsImplicitAnimation = true
			heightConstraint.animator().constant = targetHeight
			superview?.layoutSubtreeIfNeeded()
		}
	}

	// MARK: - Enter & Exit Animations

	private func presentHint(_ hint: UpdateHint, animated: Bool) {
		hoverDwellTask?.cancel()
		hoverDwellTask = nil
		animationToken &+= 1
		isExiting = false
		state.hint = hint
		state.isHovered = false
		state.isExpanded = false

		let targetHeight = hint.isAvailable ? Self.collapsedAvailableHeight : Self.updatedCardHeight
		heightConstraint.constant = targetHeight
		isDisplayed = true
		isHidden = false
		superview?.layoutSubtreeIfNeeded()

		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		let shouldAnimate = animated && !reduceMotion
		onLayoutImpactChanged?(shouldAnimate, 0.22, .mosaicEaseOut)

		guard shouldAnimate, let layer else {
			CATransaction.withoutAnimation {
				self.layer?.removeAllAnimations()
				self.layer?.transform = CATransform3DIdentity
				self.layer?.opacity = 1
			}
			return
		}

		layer.animateSpring("transform.translation.y", from: -Self.slideTravelDistance, to: CGFloat(0), stiffness: 110, damping: 8.3, key: "updateHint.y")
		layer.animate("opacity", from: Float(0), to: Float(1), duration: 0.18, timing: .mosaicEaseOut, key: "updateHint.opacity")
	}

	private func dismissCurrent(animated: Bool) {
		hoverDwellTask?.cancel()
		hoverDwellTask = nil
		animationToken &+= 1
		let token = animationToken
		state.isHovered = false
		state.isExpanded = false
		isExiting = true

		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		guard animated, !reduceMotion, let layer else {
			finishDismiss()
			return
		}

		let easeIn = CAMediaTimingFunction(name: .easeIn)
		isDisplayed = false
		onLayoutImpactChanged?(true, 0.25, easeIn)

		CATransaction.begin()
		CATransaction.setCompletionBlock { [weak self] in
			MainActor.assumeIsolated {
				guard let self, self.animationToken == token else { return }
				self.finishDismiss()
			}
		}
		layer.animate("transform.translation.y", to: -Self.slideTravelDistance, duration: 0.25, timing: easeIn, key: "updateHint.y")
		layer.animate("opacity", to: Float(0), duration: 0.25, timing: easeIn, key: "updateHint.opacity")
		CATransaction.commit()
	}

	private func finishDismiss() {
		isExiting = false
		isDisplayed = false
		isHidden = true
		state.hint = nil
		CATransaction.withoutAnimation {
			layer?.removeAllAnimations()
			layer?.transform = CATransform3DIdentity
			layer?.opacity = 1
		}
		onLayoutImpactChanged?(false, 0, .mosaicEaseOut)

		if let next = pendingNextHint {
			pendingNextHint = nil
			presentHint(next, animated: true)
		}
	}
}

private extension UpdateHint {
	var isAvailable: Bool {
		if case .available = self {
			true
		} else {
			false
		}
	}
}

// MARK: - Interior SwiftUI Views

private struct SidebarUpdateHintContent: View {
	let state: UpdateHintViewState
	let onExpandCollapsedTap: () -> Void
	let onRestartAndUpdate: () -> Void
	let onOpenReleaseNotes: (URL) -> Void
	let onDismissUpdated: () -> Void

	var body: some View {
		Group {
			switch state.hint {
				case .available:
					AvailableUpdateCardContent(
						palette: state.palette,
						isHovered: state.isHovered,
						isExpanded: state.isExpanded,
						onExpandCollapsedTap: onExpandCollapsedTap,
						onRestartAndUpdate: onRestartAndUpdate
					)
				case let .updated(_, releaseURL):
					UpdatedCardContent(
						palette: state.palette,
						releaseURL: releaseURL,
						onOpenReleaseNotes: onOpenReleaseNotes,
						onDismiss: onDismissUpdated
					)
				case nil:
					Color.clear
			}
		}
		.frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
		.clipped()
	}
}

private struct AvailableUpdateCardContent: View {
	let palette: SpacePalette
	let isHovered: Bool
	let isExpanded: Bool
	let onExpandCollapsedTap: () -> Void
	let onRestartAndUpdate: () -> Void

	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	var body: some View {
		let primary = Color(nsColor: palette.primaryText)

		ZStack(alignment: .top) {
			primary.opacity(isHovered && !isExpanded ? 0.085 : 0)
				.animation(isExpanded ? .easeOut(duration: 0.12) : nil, value: isExpanded)

			VStack(spacing: 0) {
				Text("New Update Available")
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(primary.opacity(0.95))
					.lineLimit(1)
					.frame(maxWidth: .infinity)
					.frame(height: 25)
					.contentShape(Rectangle())
					.onTapGesture {
						if !isExpanded {
							onExpandCollapsedTap()
						}
					}

				Rectangle()
					.fill(primary.opacity(0.14))
					.frame(height: 0.5)
					.opacity(isExpanded ? 1 : 0)

				RestartUpdateButton(
					primary: primary,
					showSheen: !reduceMotion && isExpanded,
					action: onRestartAndUpdate
				)
				.padding(.horizontal, 8)
				.padding(.vertical, 8)
				.opacity(isExpanded ? 1 : 0)
			}
			.animation(reduceMotion ? nil : .easeOut(duration: isExpanded ? 0.17 : 0.14), value: isExpanded)
		}
	}
}

private struct RestartUpdateButton: View {
	let primary: Color
	let showSheen: Bool
	let action: () -> Void

	@State private var isHovered = false
	@State private var sheenPhase = false

	var body: some View {
		Button(action: action) {
			Text("Restart and Update")
				.font(.system(size: 12, weight: .semibold))
				.foregroundStyle(primary.opacity(0.96))
				.frame(maxWidth: .infinity)
				.frame(height: 24)
				.background {
					ZStack {
						primary.opacity(isHovered ? 0.16 : 0.11)
						if showSheen {
							LinearGradient(
								colors: [.clear, primary.opacity(0.14), .clear],
								startPoint: .leading,
								endPoint: .trailing
							)
							.frame(width: 110)
							.offset(x: sheenPhase ? 52 : -52)
							.onAppear {
								sheenPhase = false
								withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
									sheenPhase = true
								}
							}
							.allowsHitTesting(false)
						}
					}
					.clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
				}
				.overlay(
					RoundedRectangle(cornerRadius: 6.5, style: .continuous)
						.stroke(primary.opacity(isHovered ? 0.28 : 0.20), lineWidth: 0.5)
				)
				.contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
		}
		.buttonStyle(PressScaleButtonStyle())
		.onHover { isHovered = $0 }
	}
}

private struct PressScaleButtonStyle: ButtonStyle {
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	func makeBody(configuration: Configuration) -> some View {
		configuration.label
			.scaleEffect(configuration.isPressed ? 0.974 : 1.0)
			.animation(reduceMotion ? nil : .spring(duration: 0.16, bounce: 0.2), value: configuration.isPressed)
	}
}

private struct UpdatedCardContent: View {
	let palette: SpacePalette
	let releaseURL: URL
	let onOpenReleaseNotes: (URL) -> Void
	let onDismiss: () -> Void

	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var isLinkHovered = false
	@State private var isCloseHovered = false
	@State private var twinkle = false

	var body: some View {
		let primary = Color(nsColor: palette.primaryText)

		VStack(spacing: 0) {
			ZStack {
				if !reduceMotion {
					ZStack {
						sparkle(primary, size: 6.5, duration: 2.2, delay: 0.0, x: -56, y: -5)
						sparkle(primary, size: 5.5, duration: 2.6, delay: 0.9, x: -42, y: -6)
						sparkle(primary, size: 7.0, duration: 2.4, delay: 1.7, x: 54, y: 8)
					}
					.allowsHitTesting(false)
					.onAppear { twinkle = true }
				}

				Text("Mosaic updated!")
					.font(.system(size: 12, weight: .semibold))
					.foregroundStyle(primary.opacity(0.95))
					.lineLimit(1)

				HStack {
					Spacer()
					Button(action: onDismiss) {
						Image(systemName: "xmark")
							.font(.system(size: 9.5, weight: .semibold))
							.foregroundStyle(primary.opacity(isCloseHovered ? 0.95 : 0.48))
							.frame(width: 20, height: 20)
							.background(
								RoundedRectangle(cornerRadius: 6, style: .continuous)
									.fill(isCloseHovered ? primary.opacity(0.14) : .clear)
							)
							.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
					.onHover { isCloseHovered = $0 }
					.help("Dismiss")
				}
				.padding(.trailing, 3)
			}
			.frame(height: 24.5)

			Rectangle()
				.fill(primary.opacity(0.14))
				.frame(height: 0.5)

			Button {
				onOpenReleaseNotes(releaseURL)
			} label: {
				WhatsNewRowLabel(primary: primary, isHovered: isLinkHovered, reduceMotion: reduceMotion)
					.padding(.horizontal, 11)
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
					.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.onHover { isLinkHovered = $0 }
		}
	}

	private func sparkle(_ primary: Color, size: CGFloat, duration: Double, delay: Double, x: CGFloat, y: CGFloat) -> some View {
		Image(systemName: "sparkle")
			.font(.system(size: size, weight: .regular))
			.foregroundStyle(primary.opacity(twinkle ? 0.40 : 0.06))
			.offset(x: x, y: y)
			.animation(.easeInOut(duration: duration).repeatForever(autoreverses: true).delay(delay), value: twinkle)
	}
}

private struct WhatsNewRowLabel: View {
	let primary: Color
	let isHovered: Bool
	let reduceMotion: Bool

	private var row: some View {
		HStack(spacing: 8) {
			Image(systemName: "heart.circle.fill")
				.font(.system(size: 14.5))
			Text("See What’s New")
				.font(.system(size: 12.5, weight: .medium))
				.lineLimit(1)
		}
	}

	var body: some View {
		ZStack(alignment: .leading) {
			row.foregroundStyle(primary.opacity(isHovered ? 0.94 : 0.62))

			if !reduceMotion {
				row
					.foregroundStyle(primary.opacity(0.98))
					.mask {
						LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
							.frame(width: 90)
							.phaseAnimator([0, 1, 2]) { content, phase in
								content.offset(x: phase == 0 ? -120 : 140)
							} animation: { phase in
								switch phase {
									case 1: .easeInOut(duration: 1.8)
									case 2: .linear(duration: 1.0)
									default: nil
								}
							}
					}
					.allowsHitTesting(false)
			}
		}
	}
}
