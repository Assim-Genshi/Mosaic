import AppKit
@testable import Mosaic
import SwiftUI
import Testing
import CustomDump
import Foundation
import SQLiteData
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
			let workSpace = try #require(store.createSpace(name: "Work", theme: SpaceTheme.presetPages[3].presets[7], profileID: work.id))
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
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [third.id, second.id, dup.id, first.id])

			#expect(store.tabsBelow(first.id).isEmpty)
			expectNoDifference(store.archiveTabsBelow(second.id), [dup.id, first.id])
			_ = store.undoLastClose()
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [third.id, second.id, dup.id, first.id])

			// Opening a standalone Today tab inserts at the top, opening from a Today tab inserts right below it, and CMD+Z restores to original position.
			_ = store.closeTab(second.id)
			let fourth = try #require(store.openTab(url: URL(string: "https://webkit.org")!, title: "WebKit"))
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [fourth.id, third.id, dup.id, first.id])
			let fromThird = try #require(store.openTab(url: URL(string: "https://swift.org/blog")!, title: "Swift Blog", insertAfter: third.id, select: false))
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [fourth.id, third.id, fromThird.id, dup.id, first.id])
			_ = store.closeTab(fromThird.id)
			_ = store.undoLastClose() // restores fromThird
			_ = store.undoLastClose() // restores second
			expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.id), [fourth.id, third.id, second.id, fromThird.id, dup.id, first.id])
			_ = store.closeTab(fromThird.id)

			// Same-profile vs cross-profile moveToSpace; moving a background tab preserves source activeTabID.
			store.selectTab(dup.id)
			#expect(!store.moveTabToSpace(dup.id, spaceID: sameProfileSpace.id))
			#expect(store.activeSpaceID == sameProfileSpace.id && store.activeTabID == dup.id && store.spaces[id: homeSpace.id]?.activeTabID == first.id)

			#expect(store.moveTabToSpace(dup.id, spaceID: otherProfileSpace.id))
			#expect(store.tabs[id: dup.id]?.profileID == workProfile.id && store.spaces[id: sameProfileSpace.id]?.activeTabID == nil)

			store.selectSpace(homeSpace.id)
			_ = store.moveTabToSpace(third.id, spaceID: sameProfileSpace.id)
			#expect(store.activeSpaceID == sameProfileSpace.id && store.activeTabID == third.id && store.spaces[id: homeSpace.id]?.activeTabID == first.id)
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

		@Test func `createSpace insertAfter places new space immediately after anchor and persists order`() throws {
			let store = BrowserStore()
			let first = try #require(store.activeSpace)
			let last = try #require(store.createSpace(name: "Last"))
			expectNoDifference(store.spaces.map(\.id), [first.id, last.id])

			let middle = try #require(store.createSpace(name: "Middle", theme: SpaceTheme.presetPages[0].presets[7], insertAfter: first.id))
			#expect(middle.iconName == "🌐")
			#expect(store.activeSpaceID == middle.id)
			expectNoDifference(store.spaces.map(\.id), [first.id, middle.id, last.id])
			expectNoDifference(store.spaces.map(\.sortOrder), [0, 1, 2])

			let reloaded = BrowserStore(database: store.database)
			expectNoDifference(reloaded.spaces.map(\.id), [first.id, middle.id, last.id])
			expectNoDifference(reloaded.spaces.map(\.sortOrder), [0, 1, 2])
		}

		@Test func `SidebarViewController New Space lifecycle manages draft palette, profile list, and cancel state`() throws {
			let store = BrowserStore()
			let first = try #require(store.activeSpace)
			let second = try #require(store.createSpace(name: "Second", theme: SpaceTheme.presetPages[3].presets[7]))
			store.selectSpace(first.id)

			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()

			#expect(!sidebar.isCreatingSpace)
			#expect(sidebar.effectivePalette == first.palette)

			sidebar.presentNewSpace()
			#expect(sidebar.isCreatingSpace)
			#expect(sidebar.preventsHoverSidebarCollapse)
			#expect(sidebar.effectivePalette != first.palette)
			#expect(sidebar.canStepFromNewSpace(delta: -1))
			#expect(sidebar.canStepFromNewSpace(delta: 1))

			// Adding a profile does not auto-select it in the open New Space form.
			let initialProfileID = try #require(store.activeProfile?.id)
			let addedProfile = store.createProfile(name: "Work")
			#expect(store.profiles[id: addedProfile.id] != nil)
			let newSpaceDraft = try #require(sidebar.activeNewSpaceDraft)
			#expect(newSpaceDraft.selectedProfileID == initialProfileID)
			let profileRow = try #require(newSpaceDraft.profileRowAnchor)
			let profilePill = try #require(newSpaceDraft.profilePillAnchor)
			#expect(abs(profileRow.bounds.height - 36) <= 1)
			#expect(profileRow.bounds.width >= 200)
			#expect(abs(profilePill.bounds.height - 24) <= 1)
			#expect(profilePill.bounds.width > 30 && profilePill.bounds.width < profileRow.bounds.width)

			// Canceling to the second space exits New Space and selects that space cleanly.
			sidebar.cancelNewSpace(to: second.id, animated: false)
			#expect(!sidebar.isCreatingSpace)
			#expect(!sidebar.preventsHoverSidebarCollapse)
			#expect(store.activeSpaceID == second.id)
			#expect(sidebar.effectivePalette == second.palette)

			// Re-entering from first space and committing creates a space at index 1 with 🌐 default icon.
			store.selectSpace(first.id)
			sidebar.presentNewSpace()
			let secondDraft = try #require(sidebar.activeNewSpaceDraft)
			#expect(secondDraft.trimmedName == nil)
			secondDraft.name = "Projects"
			secondDraft.submitCreate()
			#expect(!sidebar.isCreatingSpace)
			#expect(store.spaces.map(\.name) == ["Personal", "Projects", "Second"])
			#expect(store.activeSpace?.name == "Projects")
			#expect(store.activeSpace?.iconName == "🌐")
		}

		@Test(.dependency(\.continuousClock, ContinuousClock()))
		func `SidebarViewController switches to compact toolbar with overflow menu when narrow`() async throws {
			#expect(SidebarContainerController.minSidebarWidth == 164)
			#expect(SidebarContainerController.defaultSidebarWidth == 228)
			#expect(SidebarContainerController.maxSidebarWidth == 500)

			let store = BrowserStore()
			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 222, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()

			let buttons = sidebar.view.recursiveSubviews.compactMap { $0 as? HoverIconButton }
			let toggleButton = try #require(buttons.first { $0.toolTip == "Toggle Sidebar (⌘S)" })
			let backButton = try #require(buttons.first { $0.toolTip == "Back (⌘[)" })
			let forwardButton = try #require(buttons.first { $0.toolTip == "Forward (⌘])" })
			let reloadButton = try #require(buttons.first { $0.toolTip == "Reload (⌘R)" })
			let moreButton = try #require(buttons.first { $0.toolTip == "More" })

			#expect(!sidebar.isCompactToolbar)
			#expect(!toggleButton.isHidden && !reloadButton.isHidden && moreButton.isHidden)
			#expect(backButton.bounds.size == NSSize(width: 32, height: 32))
			#expect(forwardButton.bounds.size == NSSize(width: 32, height: 32))
			#expect(sidebar.view.convert(backButton.bounds, from: backButton).minX >= sidebar.view.convert(toggleButton.bounds, from: toggleButton).maxX)

			// One point narrower, backButton would touch sidebarToggleButton — switch to compact toolbar.
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 221, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			#expect(sidebar.isCompactToolbar)

			// At minimum 164pt width, back/forward/more shrink to 26pt and stay within bounds.
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 164, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			#expect(sidebar.isCompactToolbar)
			#expect(toggleButton.isHidden && reloadButton.isHidden && !moreButton.isHidden)
			#expect(backButton.bounds.size == NSSize(width: 26, height: 26))
			#expect(forwardButton.bounds.size == NSSize(width: 26, height: 26))
			#expect(moreButton.bounds.size == NSSize(width: 26, height: 26))
			#expect(sidebar.view.convert(moreButton.bounds, from: moreButton).maxX <= 164)

			// Widening back restores regular toolbar controls and sizing.
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			#expect(!sidebar.isCompactToolbar)
			#expect(!toggleButton.isHidden && !reloadButton.isHidden && moreButton.isHidden)
			#expect(backButton.bounds.size == NSSize(width: 32, height: 32))
			#expect(forwardButton.bounds.size == NSSize(width: 32, height: 32))

			// Verify real window traffic-light alignment and MainWindowController menu validation.
			try await withMainWindow(store: BrowserStore.makePrivate()) { controller, _, window in
				let openMenu = controller.sidebarController.makeToolbarOverflowMenu()
				openMenu.update()
				#expect(openMenu.items.map(\.title) == ["Hide Sidebar", "Reload"])
				#expect(openMenu.items[0].isEnabled && openMenu.items[0].keyEquivalent == "s")
				#expect(!openMenu.items[1].isEnabled && openMenu.items[1].keyEquivalent == "r")

				controller.sidebarLayout.toggle(canAnimate: false)
				let collapsedMenu = controller.sidebarController.makeToolbarOverflowMenu()
				collapsedMenu.update()
				#expect(collapsedMenu.items[0].title == "Show Sidebar")

				controller.sidebarLayout.toggle(canAnimate: false)
				let zoom = try #require(window.standardWindowButton(.zoomButton))
				let zoomMaxX = controller.sidebarController.view.convert(zoom.bounds, from: zoom).maxX
				#expect(!controller.sidebarController.isCompactToolbar)
				#expect(zoomMaxX + 82 + 6 <= SidebarContainerController.minSidebarWidth)

				// Dragging resizeHandle resizes & clamps width; double-clicking restores default width and ignores post-click drag jitter.
				let handle = controller.sidebarLayout.resizeHandle
				let handleCenter = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
				let dragStart = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: handleCenter, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
				let dragToNarrow = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 100, y: handleCenter.y), modifierFlags: [], timestamp: 0.01, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
				let dragEnd = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 100, y: handleCenter.y), modifierFlags: [], timestamp: 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0))
				handle.mouseDown(with: dragStart)
				handle.mouseDragged(with: dragToNarrow)
				handle.mouseUp(with: dragEnd)
				controller.backgroundView.layoutSubtreeIfNeeded()
				#expect(controller.sidebarController.view.bounds.width == SidebarContainerController.minSidebarWidth)
				#expect(controller.sidebarController.isCompactToolbar)

				let doubleClick = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 164, y: handleCenter.y), modifierFlags: [], timestamp: 0.1, windowNumber: window.windowNumber, context: nil, eventNumber: 4, clickCount: 2, pressure: 1))
				let jitter = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 170, y: handleCenter.y), modifierFlags: [], timestamp: 0.11, windowNumber: window.windowNumber, context: nil, eventNumber: 5, clickCount: 2, pressure: 1))
				let release = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 170, y: handleCenter.y), modifierFlags: [], timestamp: 0.12, windowNumber: window.windowNumber, context: nil, eventNumber: 6, clickCount: 2, pressure: 0))
				handle.mouseDown(with: doubleClick)
				handle.mouseDragged(with: jitter)
				handle.mouseUp(with: release)
				controller.backgroundView.layoutSubtreeIfNeeded()
				#expect(controller.sidebarController.view.bounds.width == SidebarContainerController.defaultSidebarWidth)
				#expect(!controller.sidebarController.isCompactToolbar)
			}
		}

		@Test(.dependency(\.continuousClock, ContinuousClock()))
		func `Space menu Rename Space edits header label inline with Done button, selection, cancel, and commit`() async throws {
			let store = BrowserStore()
			let workProfile = store.createProfile(name: "Work")
			_ = store.createSpace(name: "Second")
			let firstSpaceID = try #require(store.spaces.first?.id)
			store.selectSpace(firstSpaceID)
			try await withMainWindow(store: store) { controller, _, window in
				let space = try #require(store.activeSpace)
				let sidebar = controller.sidebarController
				let page = try #require(sidebar.view.recursiveSubviews.compactMap { $0 as? SpacePageView }.first)

				let menu = sidebar.makeSpaceMenu(for: space)
				#expect(menu.items.map { $0.isSeparatorItem ? "---" : $0.title } == [
					"Change Space Icon…",
					"Rename Space…",
					"Edit Theme Color…",
					"Set Profile",
					"---",
					"New Folder",
					"---",
					"Delete Space",
				])
				let profileSubmenu = try #require(menu.items[3].submenu)
				#expect(profileSubmenu.items.map { $0.isSeparatorItem ? "---" : $0.title } == [
					"Personal",
					"Work",
					"---",
					"New Profile…",
				])
				#expect(profileSubmenu.items[0].state == .on)
				#expect(profileSubmenu.items[1].state == .off)
				// Selecting another profile in Set Profile switches the space's profile.
				profileSubmenu.performActionForItem(at: 1)
				#expect(store.spaces[id: space.id]?.profileID == workProfile.id)
				let updatedSpace = try #require(store.spaces[id: space.id])
				let refreshedSubmenu = try #require(sidebar.makeSpaceMenu(for: updatedSpace).items[3].submenu)
				#expect(refreshedSubmenu.items[0].state == .off && refreshedSubmenu.items[1].state == .on)

				// Right-clicking the space header row or its menu button reuses the same space menu.
				let rowMenu = try #require(page.spaceHeaderRow.contextMenuProvider?())
				let buttonMenu = try #require(page.spaceMenuButton.contextMenuProvider?())
				#expect(rowMenu.items.map(\.title) == menu.items.map(\.title))
				#expect(buttonMenu.items.map(\.title) == menu.items.map(\.title))

				// Hovering the space header row pins the options menu button to the trailing corner, not next to the space name.
				page.spaceHeaderRow.setHovered(true)
				page.spaceHeaderRow.layoutSubtreeIfNeeded()
				#expect(!page.spaceMenuButton.isHidden)
				let menuRectInRow = page.spaceHeaderRow.convert(page.spaceMenuButton.bounds, from: page.spaceMenuButton)
				#expect(abs((page.spaceHeaderRow.bounds.maxX - menuRectInRow.maxX) - 5) <= 1)
				#expect(menuRectInRow.minX > page.spaceHeaderRow.bounds.midX)
				page.spaceHeaderRow.setHovered(false)

				// Right-clicking a bottom space bar icon shows the same menu anchored to that bottom icon.
				#expect(sidebar.spaceBar.items.count == 2)
				let secondBarItem = sidebar.spaceBar.items[1]
				let bottomMenu = try #require(secondBarItem.button.contextMenuProvider?())
				#expect(bottomMenu.items.map { $0.isSeparatorItem ? "---" : $0.title } == menu.items.map { $0.isSeparatorItem ? "---" : $0.title })

				bottomMenu.performActionForItem(at: 0) // Change Space Icon…
				#expect(sidebar.isPickingSpaceIcon && sidebar.preventsHoverSidebarCollapse)
				#expect(window.firstResponder === sidebar.spaceIconPicker)
				let bottomIconScreen = window.convertToScreen(secondBarItem.button.convert(secondBarItem.button.bounds, to: nil))
				#expect(sidebar.spaceIconPicker.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil) == bottomIconScreen)
				sidebar.spaceIconPicker.insertText("🌿", replacementRange: NSRange(location: NSNotFound, length: 0))
				#expect(!sidebar.isPickingSpaceIcon)
				#expect(store.spaces[id: secondBarItem.id]?.iconName == "🌿")
				#expect(store.spaces[id: space.id]?.iconName != "🌿")

				let drabForest = SpaceTheme.presetPages[3].presets[7]
				let brandSky = SpaceTheme.presetPages[0].presets[7]
				let analogousCoral = SpaceTheme.presetPages[1].presets[3]

				bottomMenu.performActionForItem(at: 2) // Edit Theme Color…
				let bottomThemePopover = try #require(sidebar.presentedPopover)
				#expect(bottomThemePopover.isShown)
				let bottomThemeHost = try #require(bottomThemePopover.contentViewController as? NSHostingController<SpaceThemePopoverView>)
				let bottomPopoverFrame = try #require(bottomThemeHost.view.window?.frame)
				#expect(abs(bottomPopoverFrame.minY - bottomIconScreen.maxY) <= 4)
				bottomThemeHost.rootView.onSelectTheme(drabForest)
				#expect(store.spaces[id: secondBarItem.id]?.tintHex == drabForest.tintHex)
				bottomThemePopover.close()

				// Edit Theme Color opens a popover anchored to the space row and smoothly blends both single and 3-stop gradient themes.
				sidebar.presentSpaceThemePicker(for: space)
				let themePopover = try #require(sidebar.presentedPopover)
				#expect(themePopover.isShown && sidebar.preventsHoverSidebarCollapse)
				let themeHost = try #require(themePopover.contentViewController as? NSHostingController<SpaceThemePopoverView>)
				let rowScreen = window.convertToScreen(page.spaceHeaderRow.convert(page.spaceHeaderRow.bounds, to: nil))
				let popoverWindowFrame = try #require(themeHost.view.window?.frame)
				#expect(abs(popoverWindowFrame.maxY - rowScreen.minY) <= 4)
				let selectThemeAndCheckAnimation: @MainActor (SpaceTheme) async -> Bool = { theme in
					themeHost.rootView.onSelectTheme(theme)
					return await withCheckedContinuation { cont in
						DispatchQueue.main.async {
							MainActor.assumeIsolated {
								cont.resume(returning: controller.backgroundView.gradientLayer.animation(forKey: "themeColors") != nil)
							}
						}
					}
				}
				let expectAnimation = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

				let animatedSky = await selectThemeAndCheckAnimation(brandSky)
				#expect(store.spaces[id: space.id]?.tintHex == brandSky.tintHex)
				#expect(store.spaces[id: space.id]?.gradientHexes == nil)
				let skyColors = try #require(controller.backgroundView.gradientLayer.colors as? [CGColor])
				#expect(skyColors.count == 3)
				#expect(skyColors.last == NSColor(mosaicHex: brandSky.tintHex).cgColor)
				#expect(animatedSky == expectAnimation)

				let animatedCoral = await selectThemeAndCheckAnimation(analogousCoral)
				#expect(store.spaces[id: space.id]?.theme == analogousCoral)
				#expect(store.spaces[id: space.id]?.gradientHexes == analogousCoral.encodedGradientHexes)
				let gradientColors = try #require(controller.backgroundView.gradientLayer.colors as? [CGColor])
				#expect(gradientColors == analogousCoral.gradientHexes.map { NSColor(mosaicHex: $0).cgColor })
				#expect(animatedCoral == expectAnimation)
				themePopover.close()

				// Change Space Icon anchors character palette to the row's icon badge and commits picked emoji.
				sidebar.presentSpaceIconPicker(for: space.id)
				#expect(sidebar.isPickingSpaceIcon && sidebar.preventsHoverSidebarCollapse)
				#expect(window.firstResponder === sidebar.spaceIconPicker)
				let expectedRect = window.convertToScreen(page.spaceHeaderBadge.convert(page.spaceHeaderBadge.bounds, to: nil))
				#expect(sidebar.spaceIconPicker.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil) == expectedRect)
				sidebar.spaceIconPicker.insertText("🚀", replacementRange: NSRange(location: NSNotFound, length: 0))
				#expect(!sidebar.isPickingSpaceIcon)
				#expect(window.firstResponder !== sidebar.spaceIconPicker)
				#expect(store.spaces[id: space.id]?.iconName == "🚀")

				page.beginRenamingSpace()
				#expect(page.spaceHeaderRow.contextMenuProvider?() == nil)
				#expect(page.isRenamingSpace)
				#expect(sidebar.isRenamingSpace)
				#expect(sidebar.preventsHoverSidebarCollapse)
				#expect(page.spaceHeaderLabel.isEditable && page.spaceHeaderLabel.isSelectable)
				#expect(page.spaceMenuButton.isHidden)
				#expect(!page.spaceDoneButton.isHidden)
				let doneRectInRow = page.spaceHeaderRow.convert(page.spaceDoneButton.bounds, from: page.spaceDoneButton)
				#expect(abs((page.spaceHeaderRow.bounds.maxX - doneRectInRow.maxX) - 5) <= 1)
				let editor = try #require(page.spaceHeaderLabel.currentEditor() as? NSTextView)
				#expect(window.firstResponder === editor)
				#expect(editor.selectedRange() == NSRange(location: 0, length: (space.name as NSString).length))

				// Escape cancels without modifying the space name.
				editor.string = "Draft"
				#expect(page.control(page.spaceHeaderLabel, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
				#expect(!page.isRenamingSpace)
				#expect(store.spaces[id: space.id]?.name == "Personal")
				#expect(page.spaceHeaderLabel.stringValue == "Personal")
				#expect(!page.spaceHeaderLabel.isEditable)
				#expect(page.spaceDoneButton.isHidden)

				// Whitespace-only commit preserves existing name.
				page.beginRenamingSpace()
				let secondEditor = try #require(page.spaceHeaderLabel.currentEditor() as? NSTextView)
				secondEditor.string = "   "
				page.spaceDoneButton.onClick?()
				#expect(!page.isRenamingSpace)
				#expect(store.spaces[id: space.id]?.name == "Personal")
				#expect(page.spaceHeaderLabel.stringValue == "Personal")

				// Clicking Done commits the trimmed new name and restores label mode.
				page.beginRenamingSpace()
				let thirdEditor = try #require(page.spaceHeaderLabel.currentEditor() as? NSTextView)
				thirdEditor.string = "  Studio  "
				page.spaceDoneButton.onClick?()
				#expect(!page.isRenamingSpace)
				#expect(!sidebar.isRenamingSpace)
				#expect(store.spaces[id: space.id]?.name == "Studio")
				#expect(page.spaceHeaderLabel.stringValue == "Studio")
				#expect(!page.spaceHeaderLabel.isEditable && !page.spaceHeaderLabel.isSelectable)
				#expect(page.spaceDoneButton.isHidden)

				// Sidebar outline refuses first responder so clicking New Tab doesn't steal focus back from the command bar.
				#expect(page.outlineView.refusesFirstResponder)
				#expect(!page.outlineView.acceptsFirstResponder)

				// Collapsed pinned tabs always show the collapsed chevron instead of the space icon, even without hover.
				#expect(!page.spaceHeaderEmoji.isHidden && page.spaceHeaderChevronLayer.isHidden)
				sidebar.togglePinnedTabsCollapsed()
				#expect(page.spaceHeaderEmoji.isHidden && !page.spaceHeaderChevronLayer.isHidden)
				#expect(page.spaceMenuButton.isHidden)
				sidebar.presentSpaceIconPicker(for: space.id)
				#expect(page.spaceHeaderEmoji.isHidden && !page.spaceHeaderChevronLayer.isHidden)
				sidebar.endPickingSpaceIcon()
				#expect(page.spaceHeaderEmoji.isHidden && !page.spaceHeaderChevronLayer.isHidden)
				sidebar.togglePinnedTabsCollapsed()
				#expect(!page.spaceHeaderEmoji.isHidden && page.spaceHeaderChevronLayer.isHidden)
			}
		}

		@Test func `moveSpace and sidebar space bar drag reorder spaces, persist sortOrder, and support cancel`() throws {
			let store = BrowserStore()
			let first = try #require(store.activeSpace)
			let second = try #require(store.createSpace(name: "Work", iconName: "💼"))
			let third = try #require(store.createSpace(name: "Play", iconName: "🎮"))
			store.selectSpace(first.id)

			// Direct store moveSpace persists sortOrder and keeps activeSpaceID unchanged.
			#expect(store.moveSpace(third.id, to: 0))
			expectNoDifference(store.spaces.map(\.id), [third.id, first.id, second.id])
			expectNoDifference(store.spaces.map(\.sortOrder), [0, 1, 2])
			#expect(store.activeSpaceID == first.id)
			#expect(!store.moveSpace(third.id, to: 0))

			let reloaded = BrowserStore(database: store.database)
			expectNoDifference(reloaded.spaces.map(\.id), [third.id, first.id, second.id])
			expectNoDifference(reloaded.spaces.map(\.sortOrder), [0, 1, 2])

			// Sidebar space bar matches reference sizing, hover color reveal, live neighbor shift, and drag reorder.
			let sidebar = SidebarViewController(store: store, adblockManager: AdblockManager())
			sidebar.view.frame = NSRect(x: 0, y: 0, width: 228, height: 700)
			sidebar.view.layoutSubtreeIfNeeded()
			expectNoDifference(sidebar.spaceBar.items.map(\.id), [third.id, first.id, second.id])
			#expect(sidebar.spaceBar.items.allSatisfy {
				$0.button.absorbsChildClicks
					&& $0.button.onBeginDrag != nil
					&& $0.button.frame.size == CGSize(width: SpaceBarButton.size, height: SpaceBarButton.size)
					&& $0.button.colorLabel.font?.pointSize == SpaceBarButton.emojiFontSize
			})

			let slot0 = sidebar.spaceBar.items[0].button.frame.midX
			let slot1 = sidebar.spaceBar.items[1].button.frame.midX
			let slot2 = sidebar.spaceBar.items[2].button.frame.midX
			#expect(abs((slot1 - slot0) - 34) < 0.5)

			// Inactive icons start dimmed grayscale and reveal full color + hover pill on hover.
			let inactiveButton = sidebar.spaceBar.items[0].button
			let activeButton = sidebar.spaceBar.items[1].button
			#expect(inactiveButton.hoverFillLayer.opacity == 0)
			#expect(inactiveButton.colorLabel.layer?.opacity == 0)
			#expect(abs((inactiveButton.grayLabel.layer?.opacity ?? 0) - SpaceBarButton.inactiveOpacity) < 0.01)
			#expect(activeButton.colorLabel.layer?.opacity == 1 && activeButton.grayLabel.layer?.opacity == 0)

			inactiveButton.setHovered(true)
			#expect(inactiveButton.hoverFillLayer.opacity == 1)
			#expect(abs((inactiveButton.colorLabel.layer?.opacity ?? 0) - SpaceBarButton.hoveredInactiveOpacity) < 0.01)
			#expect(inactiveButton.grayLabel.layer?.opacity == 0)
			inactiveButton.setHovered(false)
			#expect(inactiveButton.hoverFillLayer.opacity == 0)
			#expect(inactiveButton.colorLabel.layer?.opacity == 0)
			#expect(abs((inactiveButton.grayLabel.layer?.opacity ?? 0) - SpaceBarButton.inactiveOpacity) < 0.01)

			#expect(sidebar.spaceBar.beginDrag(spaceID: third.id, atX: slot0))
			#expect(sidebar.isDraggingSpaceBar && sidebar.preventsHoverSidebarCollapse)
			#expect(inactiveButton.hoverFillLayer.opacity == 1 && inactiveButton.colorLabel.layer?.opacity == 1)
			sidebar.spaceBar.updateDrag(toX: slot2)
			#expect((sidebar.spaceBar.items[1].button.layer?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0) < -10)
			#expect((sidebar.spaceBar.items[2].button.layer?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0) < -10)

			// Canceling leaves store and bar order untouched and resets transforms.
			sidebar.spaceBar.finishDrag(commit: false)
			#expect(!sidebar.isDraggingSpaceBar)
			expectNoDifference(store.spaces.map(\.id), [third.id, first.id, second.id])
			expectNoDifference(sidebar.spaceBar.items.map(\.id), [third.id, first.id, second.id])

			// Committing reorders both the bar items and the persisted store.
			#expect(sidebar.spaceBar.beginDrag(spaceID: third.id, atX: slot0))
			sidebar.spaceBar.updateDrag(toX: slot2)
			sidebar.spaceBar.finishDrag(commit: true)
			#expect(!sidebar.isDraggingSpaceBar)
			expectNoDifference(store.spaces.map(\.id), [first.id, second.id, third.id])
			expectNoDifference(sidebar.spaceBar.items.map(\.id), [first.id, second.id, third.id])
			#expect(store.activeSpaceID == first.id)
		}

		@Test func `Arc space theme presets organize 5 pages of 9 themes and persist 3-stop gradients`() throws {
			#expect(SpaceTheme.presetPages.count == 5)
			#expect(SpaceTheme.presetPages.allSatisfy { $0.presets.count == 9 })
			#expect(SpaceTheme.presets.count == 45)
			#expect(Set(SpaceTheme.presets.map(\.id)).count == 45)

			for (pageIndex, page) in SpaceTheme.presetPages.enumerated() {
				for preset in page.presets {
					#expect(SpaceTheme.pageIndex(for: preset) == pageIndex)
					if pageIndex == 1 {
						#expect(preset.gradientHexes.count == 3)
						#expect(preset.encodedGradientHexes != nil)
					} else {
						#expect(preset.gradientHexes.isEmpty)
						#expect(preset.encodedGradientHexes == nil)
					}
					let palette = SpacePalette(theme: preset)
					#expect(palette.gradientStops.count == 3)
				}
			}

			let store = BrowserStore()
			let analogousSky = SpaceTheme.presetPages[1].presets[7]
			let brandSky = SpaceTheme.presetPages[0].presets[7]
			let created = try #require(store.createSpace(name: "Gradient", iconName: "🌈", theme: analogousSky))
			#expect(created.theme == analogousSky)
			#expect(created.gradientHexes == analogousSky.encodedGradientHexes)
			#expect(created.palette.gradientStops.map(\.cgColor) == analogousSky.gradientHexes.map { NSColor(mosaicHex: $0).cgColor })

			let reloaded = BrowserStore(database: store.database)
			let persisted = try #require(reloaded.spaces[id: created.id])
			#expect(persisted.theme == analogousSky)
			#expect(persisted.gradientHexes == "#6CBAD9,#7F7EDC,#5CD8B8")

			// Switching from a gradient to a solid theme with the same primary tintHex clears gradientHexes.
			reloaded.updateSpace(created.id, theme: brandSky)
			let reloadedAgain = BrowserStore(database: store.database)
			let cleared = try #require(reloadedAgain.spaces[id: created.id])
			#expect(cleared.theme == brandSky)
			#expect(cleared.gradientHexes == nil)

			// Blending between solid and 3-stop gradient palettes preserves 3 stops smoothly.
			let blended = SpacePalette(theme: brandSky).blended(toward: SpacePalette(theme: analogousSky), fraction: 0.5)
			#expect(blended.gradientStops.count == 3)
		}
	}
}

private extension NSView {
	var recursiveSubviews: [NSView] {
		subviews + subviews.flatMap(\.recursiveSubviews)
	}
}
