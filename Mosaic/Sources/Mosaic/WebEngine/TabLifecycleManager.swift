import os
import AppKit
import WebKitSPI
import Foundation
import Dependencies

@MainActor
final class TabLifecycleManager {
	private let pool: WebTabPool
	private let downloadManager: DownloadManager
	private let logger = Logger(subsystem: "build.miguel.Mosaic", category: "Lifecycle")

	@Dependency(\.date.now) private var now
	private var tasks: [Task<Void, Never>] = []
	private var pressureSource: (any DispatchSourceMemoryPressure)?
	private var isEvaluating = false

	var onAutoArchiveTick: (() -> Void)?

	private var runtime: MosaicEngineRuntime {
		pool.runtime
	}

	init(pool: WebTabPool, downloadManager: DownloadManager = .shared) {
		self.pool = pool
		self.downloadManager = downloadManager
	}

	func start() {
		guard tasks.isEmpty else { return }

		let source = DispatchSource.makeMemoryPressureSource(
			eventMask: [.warning, .critical],
			queue: .main
		)
		source.setEventHandler { [weak self, weak source] in
			guard let source else { return }
			let level: MemoryPressureLevel = source.data.contains(.critical) ? .critical : .warning
			Task { @MainActor [weak self] in
				await self?.handleMemoryPressure(level)
			}
		}
		source.resume()
		pressureSource = source

		tasks = [
			Task { [weak self] in
#if compiler(>=6.2)
				if #available(macOS 26.0, *) {
					for await _ in NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .thermalStateDidChange) {
						await self?.evaluateNow(pressure: .normal)
					}
					return
				}
#endif
				for await _ in Self.notificationTicks(name: ProcessInfo.thermalStateDidChangeNotification, object: ProcessInfo.processInfo) {
					await self?.evaluateNow(pressure: .normal)
				}
			},
			Task { [weak self] in
#if compiler(>=6.2)
				if #available(macOS 26.0, *) {
					for await _ in NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .powerStateDidChange) {
						await self?.evaluateNow(pressure: .normal)
					}
					return
				}
#endif
				for await _ in Self.notificationTicks(name: .NSProcessInfoPowerStateDidChange, object: ProcessInfo.processInfo) {
					await self?.evaluateNow(pressure: .normal)
				}
			},
			Task { [weak self] in
				while !Task.isCancelled {
					try? await Task.sleep(for: .seconds(60))
					guard !Task.isCancelled else { break }
					await self?.evaluateNow(pressure: .normal)
				}
			},
			Task { [weak self] in
				await self?.runAutoArchiveNow()
				while !Task.isCancelled {
					try? await Task.sleep(for: .seconds(900))
					guard !Task.isCancelled else { break }
					await self?.runAutoArchiveNow()
				}
			},
		]
	}

	func stop() {
		tasks.forEach { $0.cancel() }
		tasks.removeAll()
		pressureSource?.cancel()
		pressureSource = nil
	}

	func handleMemoryPressure(_ level: MemoryPressureLevel) async {
		let state = runtime.signposter.beginInterval("MemoryPressure")
		defer { runtime.signposter.endInterval("MemoryPressure", state) }
		pool.host?.mcpController?.clearSnapshotCache()
		await evaluateNow(pressure: level)
		// Avoid stalling an active fullscreen video's JS/compositor with global pool GC or SW termination.
		let isFullscreen = pool.liveSessions.contains { $0.webView.isInFullscreenSession }
			|| NSApp.windows.contains { $0.isVisible && ($0.styleMask.contains(.fullScreen) || NSStringFromClass(type(of: $0)).contains("FullScreen")) }
		if !isFullscreen {
			runtime.handleMemoryPressure(critical: level == .critical)
		}
	}

	@discardableResult
	func evaluateNow(pressure: MemoryPressureLevel = .normal) async -> TabLifecycleDecision {
		guard !isEvaluating else { return TabLifecycleDecision(toSuspend: [], toHibernate: []) }
		let liveSessions = pool.liveSessions.filter { !$0.isPrivate }
		if pressure == .normal, liveSessions.isEmpty {
			return TabLifecycleDecision(toSuspend: [], toHibernate: [])
		}
		isEvaluating = true
		defer { isEvaluating = false }

		let interval = runtime.signposter.beginInterval("LifecycleSweep")
		defer { runtime.signposter.endInterval("LifecycleSweep", interval) }

		let budget = ThermalAndPowerBudget.current()
		let snapshots = MosaicProcessPool.webContentProcessInfo()
		var processInfoByPID: [pid_t: (snap: _WKWebContentProcessInfo, footprint: UInt64)] = [:]
		var totalFootprintBytes: UInt64 = 0
		for snap in snapshots where processInfoByPID[snap.pid] == nil {
			let footprint = TabLifecyclePlanner.physicalFootprintBytes(for: snap.pid)
			processInfoByPID[snap.pid] = (snap, footprint)
			totalFootprintBytes &+= footprint
		}

		let downloadTabs = downloadManager.activeDownloadTabIDs
		let evaluationTime = now

		let candidates: [TabLifecycleCandidate] = liveSessions.compactMap { session in
			guard let store = pool.store, let tab = store.tabs[id: session.tabID] else { return nil }
			let pid = session.webView.webProcessPID
			let proc = processInfoByPID[pid]
			let footprint = proc?.footprint ?? TabLifecyclePlanner.physicalFootprintBytes(for: pid)
			return TabLifecycleCandidate(
				tabID: session.tabID,
				kind: tab.kind,
				sleepState: session.runtimeState.sleepState,
				idleSince: session.warmSince ?? tab.lastActiveAt,
				isActive: store.activeTabID == session.tabID || session.webView.isInFullscreenSession
					|| store.agentActivities[session.tabID]?.isAtWork(at: evaluationTime) == true
					|| pool.host?.mcpController?.handoffStore.isHandedOff(session.tabID) == true,
				isAudioPlaying: session.isAudioPlaying,
				isPictureInPicture: session.isPictureInPicture,
				hasActiveMediaCapture: session.runtimeState.hasActiveMediaCapture,
				hasActiveDownload: downloadTabs.contains(session.tabID),
				isHibernationProtected: session.isHibernationProtected,
				physicalFootprintBytes: footprint,
				runningServiceWorkers: proc?.snap.runningServiceWorkers ?? false,
				sharedProcessWebViewCount: max(1, proc?.snap.webViews?.count ?? 1)
			)
		}

		let softFootprintLimit = TabLifecyclePlanner.softTotalFootprintWarningBytes()
		let decision = TabLifecyclePlanner.plan(
			candidates: candidates,
			now: evaluationTime,
			budget: budget,
			pressure: pressure,
			totalWebContentFootprintBytes: totalFootprintBytes,
			softFootprintWarningBytes: softFootprintLimit
		)

		if !decision.toHibernate.isEmpty {
			let shouldCaptureSnapshot = pressure != .critical
			let signposter = runtime.signposter
			await withTaskGroup(of: Void.self) { group in
				for tabID in decision.toHibernate {
					group.addTask {
						let span = signposter.beginInterval("HibernateTab")
						_ = await self.pool.hibernateTab(tabID, captureSnapshot: shouldCaptureSnapshot, checkBeforeUnload: true)
						signposter.endInterval("HibernateTab", span)
					}
				}
			}
		}
		// Keep WebKit's warm process cache on routine idle hibernations (4.8x faster next cross-site nav);
		// flush it only when actively reclaiming under memory pressure or footprint ceiling.
		if !decision.toHibernate.isEmpty, pressure != .normal || totalFootprintBytes >= softFootprintLimit {
			runtime.clearWebProcessCache()
		}

		if !decision.toSuspend.isEmpty {
			let signposter = runtime.signposter
			await withTaskGroup(of: Void.self) { group in
				for tabID in decision.toSuspend {
					group.addTask {
						let span = signposter.beginInterval("SuspendTab")
						_ = await self.pool.suspendTab(tabID)
						signposter.endInterval("SuspendTab", span)
					}
				}
			}
		}

		if !decision.toHibernate.isEmpty || !decision.toSuspend.isEmpty {
			let liveCount = pool.liveTabCount
			logger.info(
				"Lifecycle sweep suspended=\(decision.toSuspend.count) hibernated=\(decision.toHibernate.count) live=\(liveCount)"
			)
		}
		return decision
	}

	func runAutoArchiveNow() async {
		let span = runtime.signposter.beginInterval("AutoArchive")
		defer { runtime.signposter.endInterval("AutoArchive", span) }

		var exempt = downloadManager.activeDownloadTabIDs
		for session in pool.liveSessions where hasActiveMedia(in: session) || session.isHibernationProtected {
			exempt.insert(session.tabID)
		}
		if let store = pool.store {
			for tab in store.expiredTodayTabs(exemptIDs: exempt) {
				if pool.host?.hasOpenPeek(for: tab.id) == true {
					exempt.insert(tab.id)
				} else if let session = pool.session(for: tab.id), !(await session.probeBeforeUnloadForLifecycle()) {
					exempt.insert(tab.id)
				}
			}
			_ = store.archiveExpiredTodayTabs(exemptIDs: exempt)
		}
		onAutoArchiveTick?()
	}

	private func hasActiveMedia(in session: WebTabSession) -> Bool {
		session.isAudioPlaying || session.isPictureInPicture || session.runtimeState.hasActiveMediaCapture || session.webView.isInFullscreenSession
	}

	private nonisolated static func notificationTicks(name: Notification.Name, object: AnyObject?) -> AsyncStream<Void> {
		AsyncStream { continuation in
			let box = MosaicLock<NSObjectProtocol?>(nil)
			let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
				continuation.yield(())
			}
			box.withLock { $0 = token }
			continuation.onTermination = { _ in
				if let observer = box.withLock({ let t = $0; $0 = nil; return t }) {
					NotificationCenter.default.removeObserver(observer)
				}
			}
		}
	}
}
