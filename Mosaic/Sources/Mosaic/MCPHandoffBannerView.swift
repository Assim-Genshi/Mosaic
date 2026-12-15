import AppKit
import SwiftUI

struct MCPHandoffBannerView: View {
	let store: BrowserStore
	let handoffStore: MCPHandoffStore

	@State private var isDoneHovered = false

	var body: some View {
		if let tabID = store.activeTabID, let handoff = handoffStore.activeByTab[tabID] {
			VStack(alignment: .leading, spacing: 14) {
				Text(handoff.description)
					.font(.system(size: 13.5))
					.foregroundStyle(.primary.opacity(0.92))
					.multilineTextAlignment(.leading)
					.fixedSize(horizontal: false, vertical: true)

				HStack(spacing: 12) {
					HStack(spacing: 8) {
						Image(systemName: "hand.raised.fill")
							.font(.system(size: 14, weight: .medium))
							.foregroundStyle(.primary)
						Text(handoff.reason)
							.font(.system(size: 13.5, weight: .semibold))
							.foregroundStyle(.primary)
							.lineLimit(1)
					}

					Spacer(minLength: 16)

					Button {
						handoffStore.complete(tabID: handoff.tabID)
					} label: {
						Text("Done")
							.font(.system(size: 13, weight: .semibold))
							.foregroundStyle(Color(nsColor: .windowBackgroundColor))
							.padding(.horizontal, 14)
							.padding(.vertical, 6)
							.background(
								RoundedRectangle(cornerRadius: 10, style: .continuous)
									.fill(Color.primary.opacity(isDoneHovered ? 0.85 : 0.94))
							)
					}
					.buttonStyle(.plain)
					.onHover { isDoneHovered = $0 }
				}
			}
			.padding(.horizontal, 18)
			.padding(.top, 14)
			.padding(.bottom, 12)
			.frame(minWidth: 320, idealWidth: 480, maxWidth: 540, alignment: .leading)
			.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
			.shadow(color: .black.opacity(0.28), radius: 16, y: 6)
		}
	}
}
