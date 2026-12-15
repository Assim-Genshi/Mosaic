import Testing
import CustomDump
import Foundation
import SQLiteData
@testable import Mosaic
import Dependencies

extension CoreSuite.Store {
	@Suite("BrowserStore")
	@MainActor
	struct BrowserStoreTests {
		@Test func `Seeds default Personal profile and Personal space with no initial tabs`() {
			let store = BrowserStore()
			#expect(store.profiles.map(\.name) == ["Personal"] && store.spaces.map(\.name) == ["Personal"])
			#expect(store.tabs.isEmpty && store.activeTabID == nil)
		}

		@Test(arguments: [TabKind.pinned, TabKind.favorite])
		func `Closing pinned or favorite tab resets drifted URL and sleeps without deleting`(kind: TabKind) throws {
			let store = BrowserStore()
			let initialTabID = try #require(store.openTab(url: URL(string: "https://example.com")!, title: "Example", kind: .today)).id
			let rootURL = try #require(URL(string: "https://github.com"))
			let tab = try #require(store.openTab(url: rootURL, title: "GitHub", kind: kind))
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == false)

			// Same host/path with different casing or trailing slash is not drifted.
			try store.recordNavigation(tabID: tab.id, url: #require(URL(string: "https://GITHUB.com/")), title: "GitHub")
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == false)

			let driftedURL = try #require(URL(string: "https://github.com/trending"))
			store.recordNavigation(tabID: tab.id, url: driftedURL, title: "Trending")
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == (kind == .pinned))

			let outcome = store.closeTab(tab.id)
			expectNoDifference(outcome, .sleepPinned(tabID: tab.id, nextActiveTabID: initialTabID))
			#expect(store.tabs[id: tab.id]?.url == rootURL.absoluteString)
			#expect(store.tabs[id: tab.id]?.isPinnedURLDrifted == false)
			#expect(store.runtimeState(for: tab.id).sleepState == .hibernated)
		}

		@Test func `Closing favorites with no Today tabs skips unloaded siblings and lands on empty window`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)

			let favA = try #require(store.openTab(url: URL(string: "https://x.com")!, title: "X", kind: .favorite))
			let favB = try #require(store.openTab(url: URL(string: "https://chatgpt.com")!, title: "ChatGPT", kind: .favorite, select: false))
			store.updateRuntimeState(for: favA.id) { $0.sleepState = .active }

			_ = store.closeTab(favA.id)
			#expect(store.activeTabID == nil)

			// Loaded sibling is visited once, then closing it lands on empty window without cycling back.
			store.selectTab(favA.id)
			store.updateRuntimeState(for: favA.id) { $0.sleepState = .active }
			store.updateRuntimeState(for: favB.id) { $0.sleepState = .warm }
			_ = store.closeTab(favA.id)
			#expect(store.activeTabID == favB.id)
			store.updateRuntimeState(for: favB.id) { $0.sleepState = .active }
			_ = store.closeTab(favB.id)
			#expect(store.activeTabID == nil)

			// Returning to the emptied space keeps it empty instead of waking a hibernated favorite.
			let otherSpace = try #require(store.createSpace(name: "Work"))
			store.selectSpace(otherSpace.id)
			store.selectSpace(spaceID)
			#expect(store.activeTabID == nil)
		}

		@Test func `Clear Today archives unpinned tabs, honors partial unload guard, and supports batch undo`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			let pinned = try #require(store.openTab(url: URL(string: "https://apple.com")!, kind: .pinned))
			_ = try #require(store.openTab(url: URL(string: "https://example.com")!, kind: .today))
			let dirty = try #require(store.openTab(url: URL(string: "https://draft.example.com")!, kind: .today))
			let clean = try #require(store.openTab(url: URL(string: "https://swift.org")!, kind: .today))
			#expect(store.todayTabs(in: spaceID).count == 3)

			// Partial unload guard blocks only `dirty`: clean tabs close & enter undo, dirty stays open.
			store.confirmUnloadTabs = { ids, partial, commit in
				#expect(partial)
				commit(Set(ids).subtracting([dirty.id]))
			}
			store.removeTabsAfterConfirmingUnload(store.todayTabs(in: spaceID), partial: true, in: spaceID)
			#expect(store.todayTabs(in: spaceID).map(\.id) == [dirty.id])
			#expect(store.tabs[id: pinned.id] != nil && store.tabs[id: clean.id] == nil)
			#expect(store.undoStack.last?.map(\.id).contains(dirty.id) == false)
			#expect(store.undoStack.last?.map(\.id).contains(clean.id) == true)

			// Undo restores closed Today tabs; ungated Clear Today archives all Today tabs while keeping pinned.
			#expect(store.undoLastClose().count == 2)
			#expect(store.todayTabs(in: spaceID).count == 3)
			store.confirmUnloadTabs = nil
			#expect(store.clearToday(in: spaceID).count == 3)
			#expect(store.todayTabs(in: spaceID).isEmpty && store.pinnedTabs(in: spaceID, folderID: nil).count == 1)
			#expect(store.undoLastClose().count == 3)
		}

		@Test func `Profiles share favorites across spaces, isolate across profiles, and guard deletion while in use`() throws {
			let store = BrowserStore()
			let personalID = try #require(store.activeProfile?.id)
			_ = try store.openTab(url: #require(URL(string: "https://mail.example.com")), kind: .favorite)
			let sideSpace = try #require(store.createSpace(name: "Side", profileID: personalID))
			#expect(store.favorites(for: sideSpace.profileID).count == 1)

			let work = store.createProfile(name: "Work")
			let workSpace = try #require(store.createSpace(name: "Work", theme: .forest, profileID: work.id))
			#expect(store.favorites(for: workSpace.profileID).isEmpty)
			#expect(!store.canDeleteProfile(work.id) && !store.deleteProfile(work.id))

			let unused = store.createProfile(name: "Temp")
			#expect(store.canDeleteProfile(unused.id) && store.deleteProfile(unused.id))
			#expect(store.profiles[id: unused.id] == nil)
		}

		@Test func `Nested folders, profile migration, and space deletion maintain tab hierarchy and undo integrity`() throws {
			let store = BrowserStore()
			let personal = try #require(store.activeProfile)
			let work = store.createProfile(name: "Work")
			let homeSpace = try #require(store.activeSpace)
			let workSpace = try #require(store.createSpace(name: "Work", profileID: work.id))

			var invalidated: [(UUID, UUID)] = []
			var deletedProfiles: [UUID] = []
			store.onTabsInvalidated = { invalidated.append(contentsOf: $0) }
			store.onProfileDeleted = { deletedProfiles.append($0) }

			// Dragging a Today tab into a nested folder promotes it to pinned with pinnedURL; undo survives folder deletion.
			let parent = try #require(store.createFolder(name: "Docs", in: workSpace.id))
			let child = try #require(store.createFolder(name: "Swift", in: workSpace.id, parentFolderID: parent.id))
			let tab = try #require(store.openTab(url: URL(string: "https://swift.org")!, kind: .today, in: workSpace.id))
			store.moveTab(tab.id, toKind: .pinned, spaceID: workSpace.id, folderID: child.id, at: 0)
			#expect(store.tabs[id: tab.id]?.kind == .pinned && store.tabs[id: tab.id]?.folderID == child.id && store.tabs[id: tab.id]?.pinnedURL == "https://swift.org")

			_ = store.closeTab(tab.id, forceDelete: true)
			store.deleteFolder(child.id)
			#expect(store.undoLastClose().count == 1 && store.tabs[id: tab.id]?.folderID == nil)

			// Migrating space profile updates its tabs and emits old profile IDs for WebView invalidation.
			let spaceTab = try #require(store.openTab(url: URL(string: "https://work.example.com")!, in: workSpace.id))
			invalidated.removeAll()
			store.updateSpace(workSpace.id, profileID: personal.id)
			#expect(store.tabs[id: spaceTab.id]?.profileID == personal.id && store.tabs[id: tab.id]?.profileID == personal.id)
			#expect(invalidated.contains { $0.0 == spaceTab.id && $0.1 == work.id })

			// Deleting a space prunes its undo entries and invalidates remaining tabs.
			_ = store.closeTab(spaceTab.id, forceDelete: true)
			invalidated.removeAll()
			store.deleteSpace(workSpace.id)
			#expect(store.undoStack.isEmpty && invalidated.contains { $0.0 == tab.id } && store.activeSpaceID == homeSpace.id)
			#expect(store.deleteProfile(work.id))
			expectNoDifference(deletedProfiles, [work.id])
		}

		@Test func `History indexes FTS5 and substrings, syncs titles without clobbering, and scopes deletion per profile`() throws {
			let clock = LockIsolated(testBaseDate)
			try withDependencies {
				$0.date = .init { clock.value }
			} operation: {
				let store = BrowserStore()
				let personal = try #require(store.activeProfile)
				let personalTab = try #require(store.openTab(url: URL(string: "https://example.com")!))
				let work = store.createProfile(name: "Work")
				let workSpace = try #require(store.createSpace(name: "Work", profileID: work.id))
				let workTab = try #require(store.openTab(url: URL(string: "https://linear.app")!, in: workSpace.id))

				let perfURL = URL(string: "https://webkit.org/blog/internal-endpoint")!
				store.recordNavigation(tabID: personalTab.id, url: perfURL, title: "WebKit Speedometer Tuning")
				store.recordNavigation(tabID: personalTab.id, url: perfURL, title: "WebKit Speedometer Tuning")
				let ftsHits = store.searchHistory("speedo", profileID: personal.id)
				#expect(ftsHits.count == 1 && ftsHits.first?.visitCount == 2)
				#expect(store.searchHistory("dpoint", profileID: personal.id).contains { $0.url == perfURL.absoluteString })

				// Title update syncs without bumping visitCount/visitedAt; nil-title reload preserves title.
				let commitTime = testBaseDate.addingTimeInterval(120)
				let exampleURL = URL(string: "https://example.com/")!
				clock.setValue(commitTime)
				store.recordNavigation(tabID: personalTab.id, url: exampleURL, title: "", recordHistory: true)
				#expect(store.searchHistory("example.com", profileID: personal.id).first?.title == "example.com")

				clock.setValue(testBaseDate.addingTimeInterval(125))
				store.updateTabTitle(personalTab.id, title: "Example Domain")
				let afterTitle = try #require(store.searchHistory("Example Domain", profileID: personal.id).first)
				#expect(afterTitle.visitCount == 1 && afterTitle.visitedAt == commitTime && store.tabs[id: personalTab.id]?.lastNavigatedAt == commitTime)

				let reloadTime = testBaseDate.addingTimeInterval(200)
				clock.setValue(reloadTime)
				store.recordNavigation(tabID: personalTab.id, url: exampleURL, title: nil, recordHistory: true)
				let afterReload = try #require(store.searchHistory("Example Domain", profileID: personal.id).first)
				#expect(afterReload.title == "Example Domain" && afterReload.visitCount == 2 && afterReload.visitedAt == reloadTime)

				// Deletion stays strictly scoped to one profile.
				store.recordNavigation(tabID: workTab.id, url: URL(string: "https://linear.app/issues")!, title: "Linear")
				store.deleteHistoryVisit(afterReload.id)
				#expect(store.searchHistory("", profileID: personal.id).count == 1)
				store.clearHistory(for: personal.id)
				#expect(store.searchHistory("", profileID: personal.id).isEmpty && store.searchHistory("", profileID: work.id).count == 1)
			}
		}

		@Test func `Auto-archive respects per-profile hours, exemptions, and zero-hour disable`() throws {
			let clock = LockIsolated(testBaseDate)
			try withDependencies {
				$0.date = .init { clock.value }
			} operation: {
				let store = BrowserStore()
				let personalID = try #require(store.activeProfile?.id)
				let personalSpaceID = try #require(store.activeSpaceID)
				let activeOld = try #require(store.openTab(url: URL(string: "https://active.example.com")!, kind: .today, select: true))
				let work = store.createProfile(name: "Work")
				let workSpace = try #require(store.createSpace(name: "Work", profileID: work.id))

				store.updateProfile(personalID, autoArchiveHours: 12)
				store.updateProfile(work.id, autoArchiveHours: 48)
				store.selectSpace(personalSpaceID)

				let oldToday = try #require(store.openTab(url: URL(string: "https://old.example.com")!, kind: .today, select: false))
				let exemptToday = try #require(store.openTab(url: URL(string: "https://audio.example.com")!, kind: .today, select: false))
				let pinned = try #require(store.openTab(url: URL(string: "https://pin.example.com")!, kind: .pinned, select: false))
				let favorite = try #require(store.openTab(url: URL(string: "https://fav.example.com")!, kind: .favorite, select: false))
				let workOld = try #require(store.openTab(url: URL(string: "https://work.example.com")!, kind: .today, in: workSpace.id, select: false))

				clock.setValue(testBaseDate.addingTimeInterval(15 * 3600))
				let freshToday = try #require(store.openTab(url: URL(string: "https://fresh.example.com")!, kind: .today, select: false))

				expectNoDifference(store.archiveExpiredTodayTabs(exemptIDs: [exemptToday.id]), [oldToday.id])
				for kept in [activeOld.id, exemptToday.id, pinned.id, favorite.id, freshToday.id, workOld.id] {
					#expect(store.tabs[id: kept] != nil)
				}
				#expect(try store.database?.read { try TabRecord.find(oldToday.id).fetchOne($0) } == nil)

				// Zero autoArchiveHours disables archiving completely.
				store.updateProfile(personalID, autoArchiveHours: 0)
				store.updateProfile(work.id, autoArchiveHours: 0)
				clock.setValue(testBaseDate.addingTimeInterval(100 * 3600))
				#expect(store.archiveExpiredTodayTabs().isEmpty)
			}
		}

		@Test func `Per-site settings normalize host case, isolate per profile, and track requested permissions`() throws {
			let store = BrowserStore()
			let personalID = try #require(store.activeProfile?.id)
			let workID = store.createProfile(name: "Work").id

			#expect(store.isAdblockEnabled(for: "example.com", profileID: personalID))
			#expect(!store.toggleAdblock(for: "Example.COM", profileID: personalID))
			#expect(!store.isAdblockEnabled(for: "example.com", profileID: personalID))
			#expect(store.isAdblockEnabled(for: "example.com", profileID: workID))

			store.setSitePermission(.camera, to: .granted, for: "MEET.example.com", profileID: personalID)
			store.setSitePermission(.microphone, to: .denied, for: "meet.example.com", profileID: personalID)
			let requested = store.requestedSitePermissions(for: "meet.example.com", profileID: personalID)
			expectNoDifference(requested.map(\.kind), [.camera, .microphone])
			expectNoDifference(requested.map(\.permission), [.granted, .denied])
			#expect(store.requestedSitePermissions(for: "meet.example.com", profileID: workID).isEmpty)

			#expect(!store.toggleAutoPictureInPicture(for: "meet.example.com", profileID: personalID))
			#expect(store.isAutoPictureInPictureEnabled(for: "meet.example.com", profileID: workID))

			store.setTranslationSuppressed(true, for: "APPLE.COM", profileID: personalID)
			#expect(store.isTranslationSuppressed(for: "apple.com", profileID: personalID))
			#expect(!store.isTranslationSuppressed(for: "apple.com", profileID: workID))
		}

		@Test func `primaryNowPlaying excludes active tab, prefers playing background tabs, and clears on close`() throws {
			let store = BrowserStore()
			let first = try #require(store.openTab(url: URL(string: "https://music.example.com")!, title: "Music"))
			let second = try #require(store.openTab(url: URL(string: "https://video.example.com")!, title: "Video"))
			let third = try #require(store.openTab(url: URL(string: "https://docs.example.com")!, title: "Docs"))

			store.updateRuntimeState(for: first.id) { $0.nowPlaying = MediaMetadata(title: "A"); $0.isAudioPlaying = false }
			#expect(store.primaryNowPlaying?.tabID == first.id)

			store.updateRuntimeState(for: second.id) { $0.nowPlaying = MediaMetadata(title: "B"); $0.isAudioPlaying = true }
			#expect(store.primaryNowPlaying?.tabID == second.id)

			store.selectTab(second.id)
			#expect(store.primaryNowPlaying?.tabID == first.id)

			store.selectTab(third.id)
			_ = store.closeTab(second.id)
			#expect(store.runtimeStates[second.id] == nil && store.primaryNowPlaying?.tabID == first.id)

			store.selectTab(first.id)
			#expect(store.primaryNowPlaying == nil)
		}

		@Test func `Private BrowserStore stays in memory, skips history, supports undo, and preserves main lastActiveSpaceID`() throws {
			let mainStore = BrowserStore()
			try mainStore.selectSpace(#require(mainStore.activeSpaceID))
			let savedSpaceBefore = mainStore.lastActiveSpaceID

			let emptyPrivate = BrowserStore.makePrivate()
			#expect(emptyPrivate.isPrivate && emptyPrivate.tabs.isEmpty && emptyPrivate.activeTabID == nil)

			let privateStore = try BrowserStore.makePrivate(initialURL: #require(URL(string: "https://private.example.com")))
			let pid = try #require(privateStore.activeProfile?.id)
			let second = try #require(privateStore.openTab(url: URL(string: "https://secret.example.org")!, kind: .today, select: true))
			try privateStore.recordNavigation(tabID: second.id, url: #require(URL(string: "https://secret.example.org/docs")), title: "Secret")
			privateStore.setTranslationSuppressed(true, for: "lemonde.fr", profileID: pid)

			#expect(privateStore.isTranslationSuppressed(for: "lemonde.fr", profileID: pid))
			#expect(privateStore.searchHistory("secret").isEmpty && mainStore.searchHistory("secret").isEmpty)
			#expect(mainStore.tabs.isEmpty && mainStore.lastActiveSpaceID == savedSpaceBefore)

			_ = privateStore.closeTab(second.id)
			#expect(privateStore.tabs.count == 1 && privateStore.undoLastClose().count == 1 && privateStore.tabs.count == 2)
		}

		@Test func `Tab actions handle custom rename, duplicate, archive below, and cross-profile moveToSpace`() throws {
			let store = BrowserStore()
			let homeSpace = try #require(store.activeSpace)
			let workProfile = store.createProfile(name: "Work")
			let sameProfileSpace = try #require(store.createSpace(name: "Research", profileID: homeSpace.profileID))
			let otherProfileSpace = try #require(store.createSpace(name: "Work", profileID: workProfile.id))
			store.selectSpace(homeSpace.id)

			let first = try #require(store.openTab(url: URL(string: "https://example.com")!, title: "Example"))
			let second = try #require(store.openTab(url: URL(string: "https://apple.com")!, title: "Apple"))
			let third = try #require(store.openTab(url: URL(string: "https://swift.org")!, title: "Swift"))

			store.renameTab(second.id, customTitle: "  My Apple Tab  ")
			try store.recordNavigation(tabID: second.id, url: #require(URL(string: "https://apple.com/mac")), title: "Mac - Apple")
			#expect(store.tabs[id: second.id]?.displayTitle == "My Apple Tab")
			store.renameTab(second.id, customTitle: "   ")
			#expect(store.tabs[id: second.id]?.displayTitle == "Mac - Apple")

			let dup = try #require(store.duplicateTab(second.id))
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [first.id, second.id, dup.id, third.id])

			#expect(store.tabsBelow(third.id).isEmpty)
			expectNoDifference(store.archiveTabsBelow(second.id), [dup.id, third.id])
			_ = store.undoLastClose()
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [first.id, second.id, dup.id, third.id])

			// Same-profile vs cross-profile moveToSpace; moving a background tab preserves source activeTabID.
			store.selectTab(dup.id)
			#expect(!store.moveTabToSpace(dup.id, spaceID: sameProfileSpace.id))
			#expect(store.activeSpaceID == sameProfileSpace.id && store.activeTabID == dup.id && store.spaces[id: homeSpace.id]?.activeTabID == third.id)

			#expect(store.moveTabToSpace(dup.id, spaceID: otherProfileSpace.id))
			#expect(store.tabs[id: dup.id]?.profileID == workProfile.id && store.spaces[id: sameProfileSpace.id]?.activeTabID == nil)

			store.selectSpace(homeSpace.id)
			_ = store.moveTabToSpace(first.id, spaceID: sameProfileSpace.id)
			#expect(store.activeSpaceID == sameProfileSpace.id && store.activeTabID == first.id && store.spaces[id: homeSpace.id]?.activeTabID == third.id)
		}

		@Test func `recentTabs returns up to 5 MRU tabs in space with active first`() throws {
			let store = BrowserStore()
			let homeSpace = try #require(store.activeSpace)
			let otherSpace = try #require(store.createSpace(name: "Other"))
			_ = try #require(store.openTab(url: URL(string: "https://other.example")!, in: otherSpace.id))
			store.selectSpace(homeSpace.id)

			let first = try #require(store.openTab(url: URL(string: "https://first.example")!, kind: .today, in: homeSpace.id))
			let fav = try #require(store.openTab(url: URL(string: "https://fav.example")!, kind: .favorite, in: homeSpace.id))
			let folder = try #require(store.createFolder(name: "Docs", in: homeSpace.id))
			let pinnedInFolder = try #require(store.openTab(url: URL(string: "https://docs.example")!, kind: .pinned, in: homeSpace.id, folderID: folder.id))
			let pinnedRoot = try #require(store.openTab(url: URL(string: "https://pin.example")!, kind: .pinned, in: homeSpace.id))
			let todayA = try #require(store.openTab(url: URL(string: "https://a.example")!, kind: .today, in: homeSpace.id))
			let todayB = try #require(store.openTab(url: URL(string: "https://b.example")!, kind: .today, in: homeSpace.id))

			for id in [first.id, fav.id, pinnedInFolder.id, todayA.id, pinnedRoot.id, todayB.id] {
				store.selectTab(id)
			}
			expectNoDifference(store.recentTabs(in: homeSpace.id, limit: 5).map(\.id), [todayB.id, pinnedRoot.id, todayA.id, pinnedInFolder.id, fav.id])

			store.selectTab(pinnedRoot.id)
			let bgTab = try #require(store.openTab(url: URL(string: "https://bg.example")!, kind: .today, in: homeSpace.id, select: false))
			#expect(store.recentTabs(in: homeSpace.id, limit: 5).first?.id == pinnedRoot.id)
			#expect(!store.recentTabs(in: otherSpace.id, limit: 5).contains { $0.id == bgTab.id })
		}

		@Test func `Agent tabs stay ephemeral, excluded from user lists and history, and drive sidebar indicator`() throws {
			let store = BrowserStore()
			let spaceID = try #require(store.activeSpaceID)
			let profileID = try #require(store.activeProfile?.id)
			let userTab = try #require(store.openTab(url: URL(string: "https://user.example/")!, title: "User Tab"))
			let agentTab = try #require(store.openTab(url: URL(string: "https://example.com/")!, title: "Agent 1", kind: .agent, select: true))

			#expect(store.activeTabID == userTab.id && store.activeSpace?.activeTabID == userTab.id)
			#expect(!store.todayTabs(in: spaceID).contains { $0.id == agentTab.id })
			#expect(!store.orderedNavigableTabs(in: spaceID).contains { $0.id == agentTab.id })
			expectNoDifference(store.agentTabs.map(\.id), [agentTab.id])

			try store.recordNavigation(tabID: agentTab.id, url: #require(URL(string: "https://agent-only.example/secret")), title: "Secret", recordHistory: true)
			#expect(store.searchHistory("agent-only", limit: 10, profileID: profileID).isEmpty)

			store.selectTab(agentTab.id)
			#expect(store.activeTabID == agentTab.id && store.activeSpace?.activeTabID == userTab.id)

			// Reloading from SQLite drops ephemeral agent tabs while keeping user tabs.
			let reloaded = BrowserStore(database: store.database)
			#expect(reloaded.tabs[id: userTab.id] != nil && reloaded.tabs[id: agentTab.id] == nil && reloaded.agentTabs.isEmpty)

			_ = store.clearToday(in: spaceID)
			#expect(store.tabs[id: agentTab.id] != nil)

			store.beginAgentActivity(tabID: agentTab.id, status: "Opening…", agentName: "Codex")
			#expect(store.sidebarAgentIndicatorLabel == "Codex" && store.agentActivities[agentTab.id]?.isAtWork(at: testBaseDate) == true)

			let agentTab2 = try #require(store.openTab(url: URL(string: "https://docs.example.org/")!, kind: .agent, select: false))
			store.beginAgentActivity(tabID: agentTab2.id, status: "Reading…", agentName: "Claude")
			#expect(store.sidebarAgentIndicatorLabel == "2 agents")

			_ = store.closeTab(agentTab.id, forceDelete: true)
			#expect(store.agentActivities[agentTab.id] == nil && store.sidebarAgentIndicatorLabel == "Claude")
			_ = store.closeTab(agentTab2.id, forceDelete: true)
			#expect(store.sidebarAgentIndicatorLabel == nil)
		}
	}
}
