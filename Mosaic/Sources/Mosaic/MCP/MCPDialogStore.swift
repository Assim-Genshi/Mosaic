import MCP
import Foundation

struct MCPToolError: LocalizedError {
	let message: String
	var errorDescription: String? {
		message
	}
}

enum MCPDialogRaceResult<T: Sendable>: Sendable {
	case value(T)
	case dialog(PageDialogRequest)
}

extension PageDialogRequest {
	var mcpValue: Value {
		var obj: [String: Value] = [
			"type": .string(kind.rawValue),
			"message": .string(message),
		]
		if let defaultText {
			obj["defaultText"] = .string(defaultText)
		}
		return .object(obj)
	}
}

@MainActor
final class MCPDialogStore {
	private struct Pending {
		let request: PageDialogRequest
		let continuation: CheckedContinuation<PageDialogResponse, Never>
	}

	private struct Waiter {
		let id: UUID
		let onDialog: @MainActor (PageDialogRequest) -> Void
		let onAbort: @MainActor (any Swift.Error) -> Void
	}

	private var pendingByTab: [UUID: Pending] = [:]
	private var waitersByTab: [UUID: [Waiter]] = [:]

	func pendingRequest(for tabID: UUID) -> PageDialogRequest? {
		pendingByTab[tabID]?.request
	}

	func isWatching(tabID: UUID) -> Bool {
		!(waitersByTab[tabID]?.isEmpty ?? true)
	}

	func park(tabID: UUID, request: PageDialogRequest) async -> PageDialogResponse {
		if let stale = pendingByTab.removeValue(forKey: tabID) {
			stale.continuation.resume(returning: PageDialogResponse(accepted: false, text: nil))
		}
		return await withCheckedContinuation { cont in
			pendingByTab[tabID] = Pending(request: request, continuation: cont)
			for waiter in waitersByTab.removeValue(forKey: tabID) ?? [] {
				waiter.onDialog(request)
			}
		}
	}

	@discardableResult
	func resolve(tabID: UUID, accepted: Bool, text: String? = nil) -> PageDialogRequest? {
		guard let pending = pendingByTab.removeValue(forKey: tabID) else { return nil }
		pending.continuation.resume(returning: PageDialogResponse(accepted: accepted, text: text))
		return pending.request
	}

	func dismiss(tabID: UUID) {
		_ = resolve(tabID: tabID, accepted: false, text: nil)
		for waiter in waitersByTab.removeValue(forKey: tabID) ?? [] {
			waiter.onAbort(MCPToolError(message: "tab unavailable"))
		}
	}

	func dismissAll() {
		for tabID in Set(pendingByTab.keys).union(waitersByTab.keys) {
			dismiss(tabID: tabID)
		}
	}

	private func abortWaiter(id waiterID: UUID, tabID: UUID) {
		guard var list = waitersByTab[tabID], let idx = list.firstIndex(where: { $0.id == waiterID }) else { return }
		let waiter = list.remove(at: idx)
		waitersByTab[tabID] = list.isEmpty ? nil : list
		waiter.onAbort(CancellationError())
	}

	func race<T: Sendable>(
		tabID: UUID,
		operation: @escaping @MainActor () async throws -> T
	) async throws -> MCPDialogRaceResult<T> {
		if let existing = pendingByTab[tabID]?.request {
			return .dialog(existing)
		}
		try Task.checkCancellation()
		let waiterID = UUID()
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { cont in
				var finished = false
				var opTask: Task<Void, Never>?

				@MainActor func finish(_ result: Result<MCPDialogRaceResult<T>, any Swift.Error>, cancelOp: Bool = false) {
					guard !finished else { return }
					finished = true
					if cancelOp {
						opTask?.cancel()
					}
					if var list = waitersByTab[tabID] {
						list.removeAll { $0.id == waiterID }
						waitersByTab[tabID] = list.isEmpty ? nil : list
					}
					cont.resume(with: result)
				}

				if Task.isCancelled {
					finish(.failure(CancellationError())); return
				}

				waitersByTab[tabID, default: []].append(Waiter(
					id: waiterID,
					onDialog: { finish(.success(.dialog($0)), cancelOp: true) },
					onAbort: { finish(.failure($0), cancelOp: true) }
				))

				opTask = Task { @MainActor in
					do { try finish(.success(.value(await operation()))) }
					catch { finish(.failure(error)) }
				}
			}
		} onCancel: {
			Task { @MainActor [weak self] in self?.abortWaiter(id: waiterID, tabID: tabID) }
		}
	}
}
