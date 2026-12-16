import AppKit
import SnapKit
import SwiftUI
import Observation

enum ToastSegment: Equatable {
	case text(String)
	case key(String)

	var plainText: String {
		switch self {
			case let .text(s), let .key(s): s
		}
	}
}

@MainActor
final class ToastView: NSView {
	static let dwellDuration: Duration = .seconds(5)
	fileprivate static let hoverExitGraceDuration: Duration = .seconds(1)
	fileprivate static let cornerRadius: CGFloat = 13

	private let state = ToastState()
	private lazy var hostingView: NSHostingView<ToastPillView> = {
		let hosting = NSHostingView(rootView: ToastPillView(state: state))
		hosting.sizingOptions = .intrinsicContentSize
		hosting.safeAreaRegions = []
		return hosting
	}()

	var shareURL: URL? { state.toast?.shareURL }
	var isVisible: Bool { state.toast != nil }
	var titleText: String { state.toast?.title ?? "" }
	var showsShareButton: Bool { state.toast?.shareURL != nil }

	override init(frame frameRect: NSRect) {
		super.init(frame: frameRect)
		addSubview(hostingView)
		hostingView.pinEdges(to: self)
	}

	@available(*, unavailable)
	required init?(coder _: NSCoder) {
		fatalError("init(coder:) is unavailable")
	}

	override var mouseDownCanMoveWindow: Bool { false }

	override func hitTest(_ point: NSPoint) -> NSView? {
		isVisible ? super.hitTest(point) : nil
	}

	@discardableResult
	func show(_ title: String, shareURL: URL? = nil, dwell: Duration? = dwellDuration) -> UUID {
		show([.text(title)], shareURL: shareURL, dwell: dwell)
	}

	@discardableResult
	func show(_ segments: [ToastSegment], shareURL: URL? = nil, dwell: Duration? = dwellDuration) -> UUID {
		if let superview {
			superview.addSubview(self, positioned: .above, relativeTo: nil)
		}
		return state.show(segments: segments, shareURL: shareURL, dwell: dwell)
	}

	func dismiss(animated: Bool = true, token: UUID? = nil) {
		if let token, state.toast?.id != token {
			return
		}
		state.dismiss(animated: animated)
	}
}

// MARK: - State & SwiftUI View

private struct ToastMessage: Equatable {
	let id = UUID()
	let segments: [ToastSegment]
	let shareURL: URL?
	let dwell: Duration?

	var title: String {
		segments.map(\.plainText).joined(separator: " ")
	}
}

@MainActor
@Observable
private final class ToastState {
	var toast: ToastMessage?
	var displayed: ToastMessage?
	var isPresented = false
	var isHovered = false
	var useHoverExitGrace = false
	var activeSharePickerToastID: UUID?
	var pulseCount = 0

	var isSharePickerOpenForCurrent: Bool {
		toast != nil && activeSharePickerToastID == toast?.id
	}

	@discardableResult
	func show(segments: [ToastSegment], shareURL: URL?, dwell: Duration?) -> UUID {
		let wasNil = displayed == nil
		let wasPresented = isPresented && toast != nil
		let next = ToastMessage(segments: segments, shareURL: shareURL, dwell: dwell)
		toast = next
		displayed = next
		useHoverExitGrace = false
		if wasPresented {
			pulseCount &+= 1
		} else if !wasNil {
			presentAnimated()
		}
		return next.id
	}

	func presentAnimated() {
		let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		withAnimation(reduceMotion ? nil : .interpolatingSpring(stiffness: 300, damping: 24)) {
			isPresented = true
		}
	}

	func dismiss(animated: Bool) {
		guard toast != nil || isPresented else { return }
		toast = nil
		activeSharePickerToastID = nil
		useHoverExitGrace = false
		let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
		withAnimation(shouldAnimate ? .timingCurve(0.4, 0.0, 0.85, 1.0, duration: 0.17) : nil) {
			isPresented = false
		}
	}
}

private struct ToastPillView: View {
	let state: ToastState

	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var isPulsing = false

	private struct DismissKey: Equatable {
		let toastID: UUID?
		let isHovered: Bool
		let isSharing: Bool
		let useGrace: Bool
	}

	private var dismissKey: DismissKey {
		DismissKey(
			toastID: state.toast?.id,
			isHovered: state.isHovered,
			isSharing: state.isSharePickerOpenForCurrent,
			useGrace: state.useHoverExitGrace
		)
	}

	var body: some View {
		if let message = state.displayed {
			let showsShare = message.shareURL != nil
			HStack(spacing: 12) {
				HStack(spacing: 7) {
					ForEach(Array(message.segments.enumerated()), id: \.offset) { _, segment in
						switch segment {
							case let .text(text):
								Text(text)
							case let .key(shortcut):
								Text(shortcut)
									.padding(.horizontal, 8)
									.frame(height: 28)
									.background(.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
						}
					}
				}
				.font(.system(size: 13.5, weight: .semibold))
				.foregroundStyle(.primary)
				.lineLimit(1)
				.fixedSize()

				if let url = message.shareURL {
					ToastShareButton(url: url, toastID: message.id, state: state)
				}
			}
			.padding(.leading, 15)
			.padding(.trailing, showsShare ? 8 : 15)
			.frame(height: 46)
			.glassEffect(.regular.interactive(), in: .rect(cornerRadius: ToastView.cornerRadius))
			.shadow(color: .black.opacity(0.36), radius: 14, y: 6)
			.scaleEffect(state.isPresented ? (isPulsing ? 0.96 : 1.0) : 0.12, anchor: .top)
			.opacity(state.isPresented ? 1 : 0)
			.allowsHitTesting(state.isPresented)
			.onAppear {
				if state.toast != nil, !state.isPresented {
					state.presentAnimated()
				}
			}
			.onHover { hovered in
				state.isHovered = hovered
				if !hovered {
					state.useHoverExitGrace = true
				}
			}
			.onChange(of: state.pulseCount) {
				guard !reduceMotion, state.isPresented else { return }
				isPulsing = true
				withAnimation(.interpolatingSpring(stiffness: 480, damping: 24)) {
					isPulsing = false
				}
			}
			.task(id: dismissKey) {
				guard let toast = state.toast,
				      let dwell = toast.dwell,
				      !state.isHovered,
				      state.activeSharePickerToastID != toast.id
				else { return }
				let delay = state.useHoverExitGrace ? ToastView.hoverExitGraceDuration : dwell
				try? await Task.sleep(for: delay)
				guard !Task.isCancelled, state.toast?.id == toast.id else { return }
				state.dismiss(animated: true)
			}
		}
	}
}

private struct ToastShareButton: View {
	let url: URL
	let toastID: UUID
	let state: ToastState

	@State private var isHovered = false
	@State private var coordinator = SharePickerCoordinator()

	var body: some View {
		Button {
			guard coordinator.anchorView != nil else { return }
			state.activeSharePickerToastID = toastID
			coordinator.show(url: url) { choseService in
				guard state.toast?.id == toastID else { return }
				if state.activeSharePickerToastID == toastID {
					state.activeSharePickerToastID = nil
				}
				if choseService {
					state.dismiss(animated: true)
				} else {
					state.useHoverExitGrace = true
				}
			}
		} label: {
			Image(systemName: "square.and.arrow.up")
				.font(.system(size: 13.5, weight: .medium))
				.foregroundStyle(.primary)
				.frame(width: 30, height: 30)
				.background(
					RoundedRectangle(cornerRadius: 8, style: .continuous)
						.fill(.primary.opacity(isHovered ? 0.18 : 0.10))
				)
				.overlay(
					RoundedRectangle(cornerRadius: 8, style: .continuous)
						.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
				)
				.contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
		}
		.buttonStyle(.plain)
		.help("Share…")
		.onHover { isHovered = $0 }
		.background(NSViewAnchor { coordinator.anchorView = $0 })
	}
}

@MainActor
private final class SharePickerCoordinator: NSObject, NSSharingServicePickerDelegate {
	weak var anchorView: NSView?
	private var onFinish: ((Bool) -> Void)?

	func show(url: URL, onFinish: @escaping @MainActor (Bool) -> Void) {
		guard let anchorView else { return }
		self.onFinish = onFinish
		let picker = NSSharingServicePicker(items: [url])
		picker.delegate = self
		picker.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
	}

	nonisolated func sharingServicePicker(_: NSSharingServicePicker, didChoose service: NSSharingService?) {
		let choseService = service != nil
		MainActor.assumeIsolated {
			let callback = onFinish
			onFinish = nil
			callback?(choseService)
		}
	}
}
