import Testing
import CustomDump
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Tab Lifecycle Policy, Switcher State & Runtime State")
	struct TabLifecyclePolicyTests {
		private static let budget = ThermalAndPowerBudget(softLiveTabCap: 16, suspendAfterSeconds: 300, hibernateAfterSeconds: 1200)

		@Test func `Planner enforces Tier-1 suspend, Tier-2 hibernate, and all exemptions`() {
			let (favID, protectedID, freshWarmID, suspendMeID, hibernateMeID) = (UUID(), UUID(), UUID(), UUID(), UUID())
			let candidates: [TabLifecycleCandidate] = [
				.stub(sleepState: .active, idleSeconds: 2000, isActive: true),
				.stub(idleSeconds: 2000, isAudioPlaying: true),
				.stub(idleSeconds: 2000, isPictureInPicture: true),
				.stub(idleSeconds: 2000, hasActiveMediaCapture: true),
				.stub(idleSeconds: 2000, hasActiveDownload: true),
				.stub(id: favID, kind: .favorite, idleSeconds: 2000),
				.stub(id: protectedID, idleSeconds: 2000, isHibernationProtected: true),
				.stub(id: freshWarmID, idleSeconds: 60),
				.stub(id: suspendMeID, idleSeconds: 400),
				.stub(id: hibernateMeID, kind: .pinned, sleepState: .suspended, idleSeconds: 2000),
			]

			let normal = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .normal)
			expectNoDifference(Set(normal.toSuspend), [protectedID, suspendMeID])
			expectNoDifference(normal.toHibernate, [hibernateMeID])

			let critical = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .critical)
			#expect(critical.toSuspend.isEmpty && !critical.toHibernate.contains(protectedID))
			expectNoDifference(Set(critical.toHibernate), [favID, freshWarmID, suspendMeID, hibernateMeID])
		}

		@Test func `Warning pressure evicts heaviest solo Today tabs first and expires old tabs under cap`() {
			let (activeID, heavySoloID, lightSharedID) = (UUID(), UUID(), UUID())
			let candidates: [TabLifecycleCandidate] = [
				.stub(id: activeID, sleepState: .active, isActive: true),
				.stub(id: heavySoloID, footprintMB: 800, sharedProcessCount: 1),
				.stub(id: lightSharedID, kind: .pinned, footprintMB: 40, runningServiceWorkers: true, sharedProcessCount: 4),
			] + (0..<7).map { TabLifecycleCandidate.stub(idleSeconds: Double(40 + $0 * 5)) }

			let decision = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .warning)
			#expect(decision.toHibernate.count == 4 && decision.toHibernate.first == heavySoloID)
			#expect(!decision.toHibernate.contains(activeID) && !decision.toHibernate.contains(lightSharedID))

			let expiredID = UUID()
			let underCap = [TabLifecycleCandidate.stub(id: activeID, sleepState: .active, isActive: true), .stub(id: expiredID, idleSeconds: 2000)]
			expectNoDifference(TabLifecyclePlanner.plan(candidates: underCap, now: testBaseDate, budget: Self.budget, pressure: .warning).toHibernate, [expiredID])
		}

		@Test func `Footprint threshold elevates normal pressure to trim Today tabs and suspends heavy idle Favorites`() {
			let (activeID, heavyFavID, lightFavID) = (UUID(), UUID(), UUID())
			let giB: UInt64 = 1024 * 1024 * 1024
			let candidates: [TabLifecycleCandidate] = [
				.stub(id: activeID, sleepState: .active, isActive: true, footprintMB: 500),
				.stub(id: heavyFavID, kind: .favorite, idleSeconds: 400, footprintMB: 1600),
				.stub(id: lightFavID, kind: .favorite, idleSeconds: 400, footprintMB: 300),
			] + (0..<7).map { TabLifecycleCandidate.stub(idleSeconds: Double(40 + $0 * 5), footprintMB: 250) }

			let elevated = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .normal, totalWebContentFootprintBytes: 6 * giB, softFootprintWarningBytes: 6 * giB)
			#expect(elevated.toHibernate.count == 4 && !elevated.toHibernate.contains(activeID) && !elevated.toHibernate.contains(heavyFavID) && !elevated.toHibernate.contains(lightFavID))
			expectNoDifference(elevated.toSuspend, [heavyFavID])

			let calm = TabLifecyclePlanner.plan(candidates: candidates, now: testBaseDate, budget: Self.budget, pressure: .normal, totalWebContentFootprintBytes: 3 * giB, softFootprintWarningBytes: 6 * giB)
			#expect(calm.toHibernate.isEmpty)
			expectNoDifference(calm.toSuspend, [heavyFavID])
		}

		@Test func `WebTabCrashReloadLimiter caps reloads within sliding window and recovers afterward`() {
			var limiter = WebTabCrashReloadLimiter(maxReloads: 2, windowSeconds: 15)
			let outcomes = [0.0, 0.7, 1.4, 10.0, 15.1, 16.0, 16.5].map { limiter.shouldAutoReload(at: testBaseDate.addingTimeInterval($0)) }
			expectNoDifference(outcomes, [true, true, false, false, true, true, false])
		}

		@Test func `TabSwitcherState ignores single tab, toggles MRU on commit, wraps, and resets on cancel`() {
			let (t1, t2, t3) = (TabRecord.stub(title: "One"), TabRecord.stub(title: "Two"), TabRecord.stub(title: "Three"))
			var state = TabSwitcherState()

			let singleBegan = state.begin(tabs: [t1], activeTabID: t1.id, backward: false)
			#expect(!singleBegan && !state.isActive)

			let forwardBegan = state.begin(tabs: [t1, t2, t3], activeTabID: t1.id, backward: false)
			#expect(forwardBegan && state.selectedIndex == 1)
			let committed = state.commit()
			#expect(committed?.id == t2.id && !state.isActive)

			let stepBegan = state.begin(tabs: [t1, t2, t3], activeTabID: t1.id, backward: false)
			#expect(stepBegan)
			state.step(delta: 1); #expect(state.selectedIndex == 2)
			state.step(delta: 1); #expect(state.selectedIndex == 0)
			state.step(delta: -1); #expect(state.selectedIndex == 2)
			state.cancel()
			#expect(!state.isActive && state.selectedTab == nil)

			let backwardBegan = state.begin(tabs: [t1, t2, t3], activeTabID: t1.id, backward: true)
			#expect(backwardBegan && state.selectedTab?.id == t3.id)
		}

		@Test @MainActor func `MosaicEngineRuntime isolates private data stores and deduplicates preconnect per profile origin with TTL`() throws {
			let runtime = MosaicEngineRuntime()
			let (profileA, profileB) = (UUID(), UUID())

			let a1 = runtime.dataStore(for: profileA, isPrivate: true)
			let a2 = runtime.dataStore(for: profileA, isPrivate: true)
			let b1 = runtime.dataStore(for: profileB, isPrivate: true)
			#expect(!a1.isPersistent && a1 === a2 && a1 !== b1)

			runtime.releasePrivateDataStore(for: profileA)
			#expect(runtime.dataStore(for: profileA, isPrivate: true) !== a1)
			runtime.releasePrivateDataStore(for: profileA)
			runtime.releasePrivateDataStore(for: profileB)

			let url1 = try #require(URL(string: "https://example.com/articles/1"))
			let url2 = try #require(URL(string: "https://example.com/articles/2"))
			let mailto = try #require(URL(string: "mailto:hi@example.com"))
			#expect(runtime.claimPreconnectOrigin(for: url1, profileID: profileA, now: testBaseDate) != nil)
			#expect(runtime.claimPreconnectOrigin(for: url2, profileID: profileA, now: testBaseDate.addingTimeInterval(2)) == nil)
			#expect(runtime.claimPreconnectOrigin(for: url2, profileID: profileB, now: testBaseDate.addingTimeInterval(2)) != nil)
			#expect(runtime.claimPreconnectOrigin(for: url2, profileID: profileA, now: testBaseDate.addingTimeInterval(16)) != nil)
			#expect(runtime.claimPreconnectOrigin(for: mailto, profileID: profileA, now: testBaseDate) == nil)
		}
	}
}
