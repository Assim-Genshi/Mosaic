import Foundation
import Observation
import UserNotifications

struct MCPHandoffRequest: Equatable, Sendable {
	let tabID: UUID
	let agentName: String
	let reason: String
	let description: String
}

enum MCPHandoffOutcome: Equatable, Sendable {
	case handedBack
	case timedOut
	case cancelled
}

@MainActor
@Observable
final class MCPHandoffStore {
	static let notificationPrefix = "mosaic.mcp.handoff."
	static let defaultWaitTimeout: Duration = .seconds(30)

	private(set) var activeByTab: [UUID: MCPHandoffRequest] = [:]

	@ObservationIgnored private var waitersByTab: [UUID: [(id: UUID, resume: @MainActor (MCPHandoffOutcome) -> Void)]] = [:]
	@ObservationIgnored private var notificationClient: (any NotificationCenterClient)?
	@ObservationIgnored var onFocusTab: (@MainActor (UUID) -> Void)?

	init(notifications: (any NotificationCenterClient)? = nil) {
		if let notifications {
			bind(notifications)
		}
	}

	func isHandedOff(_ tabID: UUID) -> Bool {
		activeByTab[tabID] != nil
	}

	func request(for tabID: UUID) -> MCPHandoffRequest? {
		activeByTab[tabID]
	}

	func beginAndWait(
		tabID: UUID,
		agentName: String,
		reason: String,
		description: String,
		timeout: Duration = defaultWaitTimeout
	) async -> MCPHandoffOutcome {
		let alreadyActive = activeByTab[tabID] != nil
		let req = MCPHandoffRequest(tabID: tabID, agentName: agentName, reason: reason, description: description)
		activeByTab[tabID] = req

		var deliver: (@MainActor () async -> Void)?
		if !alreadyActive, let client = ensureNotificationClient() {
			let payload = MosaicNotificationRequest(identifier: notificationID(for: tabID), title: "\(agentName) needs you", body: reason)
			deliver = { [weak self] in
				try? await client.deliver(payload)
				if let self, !self.isHandedOff(tabID) {
					self.removeNotification(for: tabID)
				}
			}
		}

		let waiterID = UUID()
		return await CallbackRace<MCPHandoffOutcome>().run(
			timeout: timeout,
			fallback: .timedOut,
			cancelFallback: .cancelled,
			beforeTimeout: deliver,
			start: { [weak self] finish in
				self?.waitersByTab[tabID, default: []].append((waiterID, finish))
				return { [weak self] in
					guard let self, var list = self.waitersByTab[tabID] else { return }
					list.removeAll { $0.id == waiterID }
					self.waitersByTab[tabID] = list.isEmpty ? nil : list
				}
			}
		)
	}

	func complete(tabID: UUID) {
		finish(tabID: tabID, outcome: .handedBack)
	}

	func cancel(tabID: UUID) {
		finish(tabID: tabID, outcome: .cancelled)
	}

	func cancelAll() {
		for tabID in Array(activeByTab.keys) {
			finish(tabID: tabID, outcome: .cancelled)
		}
	}

	private func finish(tabID: UUID, outcome: MCPHandoffOutcome) {
		guard activeByTab.removeValue(forKey: tabID) != nil else { return }
		removeNotification(for: tabID)
		for waiter in waitersByTab.removeValue(forKey: tabID) ?? [] {
			waiter.resume(outcome)
		}
	}

	private func notificationID(for tabID: UUID) -> String {
		Self.notificationPrefix + tabID.uuidString
	}

	private func bind(_ client: any NotificationCenterClient) {
		client.registerHandler(prefix: Self.notificationPrefix) { [weak self] identifier, actionID in
			guard actionID == UNNotificationDefaultActionIdentifier,
			      let tabID = UUID(uuidString: String(identifier.dropFirst(Self.notificationPrefix.count))) else { return }
			self?.onFocusTab?(tabID)
		}
		notificationClient = client
	}

	private func ensureNotificationClient() -> (any NotificationCenterClient)? {
		if let notificationClient {
			return notificationClient
		}
		guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
		bind(UserNotificationRouter.shared)
		return UserNotificationRouter.shared
	}

	private func removeNotification(for tabID: UUID) {
		notificationClient?.remove(identifiers: [notificationID(for: tabID)])
	}
}
