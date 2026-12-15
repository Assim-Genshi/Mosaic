import Darwin
import Foundation

struct ThermalAndPowerBudget: Equatable, Sendable {
	let softLiveTabCap: Int
	let suspendAfterSeconds: TimeInterval
	let hibernateAfterSeconds: TimeInterval

	static func current() -> ThermalAndPowerBudget {
		let info = ProcessInfo.processInfo
		return forState(thermalState: info.thermalState, isLowPowerMode: info.isLowPowerModeEnabled)
	}

	static func forState(
		thermalState: ProcessInfo.ThermalState,
		isLowPowerMode: Bool
	) -> ThermalAndPowerBudget {
		if isLowPowerMode || thermalState == .critical {
			return ThermalAndPowerBudget(
				softLiveTabCap: 6,
				suspendAfterSeconds: 120,
				hibernateAfterSeconds: 480
			)
		}
		if thermalState == .serious {
			return ThermalAndPowerBudget(
				softLiveTabCap: 10,
				suspendAfterSeconds: 180,
				hibernateAfterSeconds: 720
			)
		}
		return ThermalAndPowerBudget(
			softLiveTabCap: 16,
			suspendAfterSeconds: 300,
			hibernateAfterSeconds: 1200
		)
	}
}

enum MemoryPressureLevel: Equatable, Hashable, Sendable {
	case normal
	case warning
	case critical
}

struct TabLifecycleCandidate: Equatable, Sendable {
	let tabID: UUID
	let kind: TabKind
	let sleepState: TabSleepState
	let idleSince: Date
	var isActive = false
	var isAudioPlaying = false
	var isPictureInPicture = false
	var hasActiveMediaCapture = false
	var hasActiveDownload = false
	var isHibernationProtected = false
	var physicalFootprintBytes: UInt64 = 0
	var runningServiceWorkers = false
	var sharedProcessWebViewCount = 1

	var isStrictlyExempt: Bool {
		isActive || isAudioPlaying || isPictureInPicture || hasActiveMediaCapture || hasActiveDownload
	}

	var isProtectedFavorite: Bool {
		kind == .favorite
	}
}

struct TabLifecycleDecision: Equatable, Sendable {
	let toSuspend: [UUID]
	let toHibernate: [UUID]
}

enum TabLifecyclePlanner: Sendable {
	/// Proactively tighten live background tabs when total WebContent footprint crosses 25% of physical RAM (clamped 2.5 GB–8 GB).
	static func softTotalFootprintWarningBytes(
		physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
	) -> UInt64 {
		let quarter = physicalMemoryBytes / 4
		let minBytes: UInt64 = 2560 * 1024 * 1024
		let maxBytes: UInt64 = 8 * 1024 * 1024 * 1024
		return min(maxBytes, max(minBytes, quarter))
	}

	/// Allow idle protected Favorites at or above 1.5 GB to Tier-1 suspend (keeps DOM/scroll intact; never hibernates unless critical).
	static let heavyFavoriteSuspendThresholdBytes: UInt64 = 1536 * 1024 * 1024

	static func evictionScore(for candidate: TabLifecycleCandidate, now: Date) -> Double {
		let idleSeconds = max(0, now.timeIntervalSince(candidate.idleSince))
		let sharedDivisor = Double(max(1, candidate.sharedProcessWebViewCount))
		let footprintMB = Double(candidate.physicalFootprintBytes) / (1024 * 1024)
		let reclaimableWeight = (footprintMB / sharedDivisor) / 80.0
		let ageWeight = idleSeconds / 300.0
		let suspendedBonus = candidate.sleepState == .suspended ? 0.5 : 0.0
		let workerPenalty = candidate.runningServiceWorkers ? -0.75 : 0.0
		let kindBias: Double =
			switch candidate.kind {
				case .today, .agent: 1.0
				case .pinned: 0.0
				case .favorite: -1.5
			}
		return reclaimableWeight + ageWeight + suspendedBonus + workerPenalty + kindBias
	}

	private static func rankForEviction(_ list: [TabLifecycleCandidate], now: Date) -> [TabLifecycleCandidate] {
		list.sorted { lhs, rhs in
			let ls = evictionScore(for: lhs, now: now)
			let rs = evictionScore(for: rhs, now: now)
			return ls != rs ? ls > rs : lhs.idleSince < rhs.idleSince
		}
	}

	static func physicalFootprintBytes(for pid: pid_t) -> UInt64 {
		guard pid > 0 else { return 0 }
		var usage = rusage_info_v4()
		let status = withUnsafeMutablePointer(to: &usage) { pointer in
			pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
				proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
			}
		}
		return status == 0 ? usage.ri_phys_footprint : 0
	}

	static func plan(
		candidates: [TabLifecycleCandidate],
		now: Date,
		budget: ThermalAndPowerBudget,
		pressure: MemoryPressureLevel,
		totalWebContentFootprintBytes: UInt64 = 0,
		softFootprintWarningBytes: UInt64 = softTotalFootprintWarningBytes()
	) -> TabLifecycleDecision {
		let live = candidates.filter(\.sleepState.isLive)

		if pressure == .critical {
			let evict = rankForEviction(live.filter { !$0.isStrictlyExempt && !$0.isHibernationProtected }, now: now).map(\.tabID)
			return TabLifecycleDecision(toSuspend: [], toHibernate: evict)
		}

		let effectivePressure: MemoryPressureLevel =
			if pressure == .normal, totalWebContentFootprintBytes >= softFootprintWarningBytes {
				.warning
			} else {
				pressure
			}

		var toHibernate: [UUID] = []
		var hibernateSet: Set<UUID> = []

		let eligible = live.filter { !$0.isStrictlyExempt && !$0.isProtectedFavorite && !$0.isHibernationProtected }

		let expired = eligible
			.filter { now.timeIntervalSince($0.idleSince) >= budget.hibernateAfterSeconds }
			.sorted { $0.idleSince < $1.idleSince }
		for candidate in expired {
			toHibernate.append(candidate.tabID)
			hibernateSet.insert(candidate.tabID)
		}

		let targetCap =
			effectivePressure == .warning
				? min(6, budget.softLiveTabCap)
				: budget.softLiveTabCap

		let remainingCount = live.count - hibernateSet.count
		if remainingCount > targetCap {
			let ranked = rankForEviction(eligible.filter { !hibernateSet.contains($0.tabID) }, now: now)
			for candidate in ranked.prefix(remainingCount - targetCap) {
				toHibernate.append(candidate.tabID)
				hibernateSet.insert(candidate.tabID)
			}
		}

		let suspendPool = live.filter { candidate in
			guard !candidate.isStrictlyExempt, !hibernateSet.contains(candidate.tabID), candidate.sleepState == .warm, now.timeIntervalSince(candidate.idleSince) >= budget.suspendAfterSeconds else {
				return false
			}
			if candidate.isProtectedFavorite {
				return candidate.physicalFootprintBytes >= heavyFavoriteSuspendThresholdBytes
			}
			return true
		}
		let toSuspend = suspendPool
			.sorted { $0.idleSince < $1.idleSince }
			.map(\.tabID)

		return TabLifecycleDecision(toSuspend: toSuspend, toHibernate: toHibernate)
	}
}
