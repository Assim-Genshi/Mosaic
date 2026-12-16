import AppKit
import SwiftUI

struct SidebarUpdateHintCard: View {
	let hint: UpdateHint
	let palette: SpacePalette
	@Binding var isExpanded: Bool
	let onRestartAndUpdate: () -> Void
	let onOpenReleaseNotes: (URL) -> Void
	let onDismissUpdated: () -> Void
	let onInteractingChanged: (Bool) -> Void

	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var isHovered = false

	private var cardHeight: CGFloat {
		switch hint {
			case .available: isExpanded ? 66 : 25
			case .updated: 58
		}
	}

	var body: some View {
		Group {
			switch hint {
				case .available:
					AvailableUpdateCardContent(
						palette: palette,
						isHovered: isHovered,
						isExpanded: isExpanded,
						onExpandCollapsedTap: expandImmediately,
						onRestartAndUpdate: onRestartAndUpdate
					)
				case let .updated(releaseURL):
					UpdatedCardContent(
						palette: palette,
						releaseURL: releaseURL,
						onOpenReleaseNotes: onOpenReleaseNotes,
						onDismiss: onDismissUpdated
					)
			}
		}
		.frame(maxWidth: .infinity, alignment: .top)
		.frame(height: cardHeight, alignment: .top)
		.clipped()
		.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12.5))
		.shadow(color: .black.opacity(0.24), radius: 10, y: 3)
		.onHover { hovered in
			isHovered = hovered
			if !hovered, isExpanded {
				withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
					isExpanded = false
				}
			}
		}
		.task(id: isHovered) {
			guard isHovered, hint == .available, !isExpanded else { return }
			try? await Task.sleep(for: .milliseconds(300))
			guard !Task.isCancelled, isHovered else { return }
			expandImmediately()
		}
		.onChange(of: hint) {
			isHovered = false
			isExpanded = false
		}
		.onChange(of: isHovered || isExpanded) { _, interacting in
			onInteractingChanged(interacting)
		}
		.onDisappear {
			isHovered = false
			isExpanded = false
			onInteractingChanged(false)
		}
	}

	private func expandImmediately() {
		guard hint == .available, !isExpanded else { return }
		withAnimation(reduceMotion ? nil : .spring(response: 0.33, dampingFraction: 0.72)) {
			isExpanded = true
		}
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
