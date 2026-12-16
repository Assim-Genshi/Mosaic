import AppKit
import WebKit
import Testing
import CryptoKit
import CustomDump
import Foundation
import SQLiteData
import CommonCrypto
import Synchronization
@testable import Mosaic
import Dependencies

@Suite("Arc Import")
struct ArcImportCoreTests {
	@Test func `ArcSidebar parses multi-profile alternating arrays, folders, split views, icons, themes, and cycle guards`() throws {
		let profiles = try ArcSidebar.parse(ArcFixture.sidebarData())

		expectNoDifference(profiles.map(\.id), ["Default", "Profile 1"])
		let names = ["Default": "Person 1", "Profile 1": "Work"]
		expectNoDifference(profiles.map { ArcImporter.normalizedProfileName(for: $0.id, localStateNames: names) }, ["Personal", "Work"])

		let personal = profiles[0]
		expectNoDifference(personal.favorites, [
			ArcTab(url: "https://mail.google.com/", title: "Gmail", customTitle: nil),
			ArcTab(url: "https://calendar.google.com/", title: "Google Calendar", customTitle: "Cal"),
		])
		expectNoDifference(personal.spaces.map(\.name), ["Home", "Reading"])
		expectNoDifference(personal.spaces.map(\.iconName), ["🏠", "📚"])
		let brandCoral = SpaceTheme.presetPages[0].presets[3]
		let analogousCoral = SpaceTheme.presetPages[1].presets[3]
		#expect(personal.spaces[0].theme.tintHex == "#323131" && personal.spaces[0].theme.accentHex == "#999696")
		#expect(personal.spaces[1].theme.tintHex == "#514056" && personal.spaces[1].theme.accentHex == "#A791AE" && personal.spaces[1].theme.gradientHexes == ["#514056", "#583F4E"])
		#expect(SpaceTheme.resolve(tintHex: "#514056", accentHex: "#A791AE", gradientHexes: ["#514056", "#583F4E"]) == personal.spaces[1].theme)
		#expect(SpaceTheme.resolve(tintHex: brandCoral.tintHex, accentHex: brandCoral.accentHex) == brandCoral)
		#expect(SpaceTheme.resolve(tintHex: brandCoral.tintHex) == brandCoral)
		#expect(SpaceTheme.resolve(tintHex: "f25e6b") == brandCoral)
		#expect(SpaceTheme.resolve(tintHex: analogousCoral.tintHex, gradientHexes: analogousCoral.gradientHexes) == analogousCoral)
		#expect(SpaceTheme.resolve(tintHex: "not-a-hex") == .default)
		expectNoDifference(personal.spaces[0].pinnedItems, [
			.tab(ArcTab(url: "https://github.com/apple/swift", title: "Swift", customTitle: "Swift Repo")),
			.folder(name: "Docs", items: [
				.tab(ArcTab(url: "https://developer.apple.com/", title: "Apple Developer", customTitle: nil)),
				.folder(name: "Sub", items: [.tab(ArcTab(url: "https://swift.org/", title: "Swift.org", customTitle: nil))]),
			]),
			.tab(ArcTab(url: "https://linear.app/", title: "Linear", customTitle: nil)),
			.tab(ArcTab(url: "https://figma.com/", title: "Figma", customTitle: nil)),
		])
		expectNoDifference(personal.spaces[0].todayTabs, [
			ArcTab(url: "https://news.ycombinator.com/", title: "Hacker News", customTitle: nil),
		])

		let work = profiles[1]
		expectNoDifference(work.favorites, [ArcTab(url: "https://slack.com/", title: "Slack", customTitle: nil)])
		expectNoDifference(work.spaces.map(\.name), ["Engineering"])
		expectNoDifference(work.spaces.map(\.iconName), ["💼"])
		expectNoDifference(work.spaces[0].pinnedItems, [.tab(ArcTab(url: "https://github.com/org/repo", title: "Repo", customTitle: nil))])

		// Cycle guard & malformed JSON rejection.
		let cyclic = """
		{"sidebar":{"containers":[{"spaces":["s1",{"id":"s1","title":"Loop","containerIDs":["pinned","c1"]}],
		"items":["c1",{"id":"c1","childrenIds":["f1"],"data":{"itemContainer":{}}},
		"f1",{"id":"f1","title":"F","childrenIds":["f1","t1"],"data":{"list":{}}},
		"t1",{"id":"t1","data":{"tab":{"savedURL":"https://example.com/","savedTitle":"Ex"}}}]}]}}
		"""
		let parsedCyclic = try ArcSidebar.parse(Data(cyclic.utf8))
		expectNoDifference(parsedCyclic[0].spaces[0].pinnedItems, [.folder(name: "F", items: [.tab(ArcTab(url: "https://example.com/", title: "Ex", customTitle: nil))])])
		#expect(throws: ArcImportError.invalidSidebarData) { _ = try ArcSidebar.parse(Data("{}".utf8)) }
	}

	@Test func `ArcSidebar selects global pair past littleBrowser, filters to current Mac, and uses firebaseSyncState space order`() throws {
		let json = """
		{
			"version": 1,
			"sidebar": {
				"containers": [
					{"littleBrowser": {"_0": "LITTLE-WINDOW"}},
					{
						"items": [
							"lb-container", {"id": "lb-container", "originatingDevice": "MAC-CURRENT", "createdAt": 900.0, "childrenIds": ["lb-tab"], "data": {"itemContainer": {}}},
							"lb-tab", {"id": "lb-tab", "originatingDevice": "MAC-CURRENT", "createdAt": 901.0, "data": {"tab": {"savedURL": "https://github.com/little/arc", "savedTitle": "Little Arc GitHub"}}}
						],
						"spaces": [
							"lb-space", {"id": "lb-space", "profile": {"default": true}, "newContainerIDs": [{"unpinned": {"_0": {"shared": {}}}}, "lb-container"], "customInfo": {}}
						],
						"topAppsContainerIDs": []
					},
					{"global": {}},
					{
						"items": [
							"top-default", {"id": "top-default", "childrenIds": ["fav-default"], "data": {"itemContainer": {}}},
							"fav-default", {"id": "fav-default", "data": {"tab": {"savedURL": "https://mail.example.com/", "savedTitle": "Mail"}}},
							"top-work-old", {"id": "top-work-old", "childrenIds": ["fav-work-old"], "data": {"itemContainer": {}}},
							"fav-work-old", {"id": "fav-work-old", "data": {"tab": {"savedURL": "https://old-mac.example.com/", "savedTitle": "Old Work"}}},
							"top-work-cur", {"id": "top-work-cur", "childrenIds": ["fav-work-cur"], "data": {"itemContainer": {}}},
							"fav-work-cur", {"id": "fav-work-cur", "data": {"tab": {"savedURL": "https://current-mac.example.com/", "savedTitle": "Current Work"}}},
							"top-ghost-old", {"id": "top-ghost-old", "childrenIds": ["fav-ghost-old"], "data": {"itemContainer": {}}},
							"fav-ghost-old", {"id": "fav-ghost-old", "data": {"tab": {"savedURL": "https://ghost-old.example.com/", "savedTitle": "Old Ghost"}}},
							"top-orphan-cur", {"id": "top-orphan-cur", "childrenIds": ["fav-orphan-cur"], "data": {"itemContainer": {}}},
							"fav-orphan-cur", {"id": "fav-orphan-cur", "data": {"tab": {"savedURL": "https://orphan-cur.example.com/", "savedTitle": "Orphan"}}},
							"pin-home", {"id": "pin-home", "childrenIds": ["t-home"], "data": {"itemContainer": {}}},
							"t-home", {"id": "t-home", "data": {"tab": {"savedURL": "https://home.example.com/", "savedTitle": "Home Tab"}}},
							"pin-work", {"id": "pin-work", "childrenIds": ["t-work"], "data": {"itemContainer": {}}},
							"t-work", {"id": "t-work", "data": {"tab": {"savedURL": "https://work.example.com/", "savedTitle": "Work Tab"}}},
							"pin-synced", {"id": "pin-synced", "childrenIds": ["t-synced"], "data": {"itemContainer": {}}},
							"t-synced", {"id": "t-synced", "data": {"tab": {"savedURL": "https://synced.example.com/", "savedTitle": "Synced Tab"}}}
						],
						"spaces": [
							"space-synced", {
								"id": "space-synced", "title": "Synced",
								"profile": {"custom": {"_0": {"directoryBasename": "Profile 2", "machineID": "MAC-OLD"}}},
								"newContainerIDs": [{"pinned": {}}, "pin-synced"]
							},
							"space-work", {
								"id": "space-work", "title": "Work",
								"profile": {"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-CURRENT"}}},
								"newContainerIDs": [{"pinned": {}}, "pin-work"]
							},
							"space-home", {
								"id": "space-home", "title": "Home",
								"profile": {"default": true},
								"customInfo": {"iconType": {"emoji": 127890}},
								"newContainerIDs": [{"pinned": {}}, "pin-home"]
							}
						],
						"topAppsContainerIDs": [
							{"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-OLD"}}}, "top-work-old",
							{"custom": {"_0": {"directoryBasename": "Profile 2", "machineID": "MAC-OLD"}}}, "top-ghost-old",
							{"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-CURRENT"}}}, "top-work-cur",
							{"custom": {"_0": {"directoryBasename": "Profile 3", "machineID": "MAC-CURRENT"}}}, "top-orphan-cur",
							{"default": true}, "top-default"
						]
					}
				]
			},
			"firebaseSyncState": {
				"syncData": {
					"orderedSpaceIDs": {
						"value": ["space-home", "space-work", "space-synced"],
						"lastChangeDate": 500.0,
						"lastChangedDevice": "MAC-CURRENT"
					}
				}
			}
		}
		"""

		let profiles = try ArcSidebar.parse(Data(json.utf8))
		expectNoDifference(profiles.map(\.id), ["Default", "Profile 1"])

		let personal = profiles[0]
		expectNoDifference(personal.spaces.map(\.name), ["Home", "Synced"])
		expectNoDifference(personal.spaces[0].iconName, "🎒")
		expectNoDifference(personal.spaces[0].pinnedItems, [.tab(ArcTab(url: "https://home.example.com/", title: "Home Tab", customTitle: nil))])
		expectNoDifference(personal.spaces[1].pinnedItems, [.tab(ArcTab(url: "https://synced.example.com/", title: "Synced Tab", customTitle: nil))])
		expectNoDifference(personal.favorites, [ArcTab(url: "https://mail.example.com/", title: "Mail", customTitle: nil)])

		let work = profiles[1]
		expectNoDifference(work.spaces.map(\.name), ["Work"])
		expectNoDifference(work.spaces[0].pinnedItems, [.tab(ArcTab(url: "https://work.example.com/", title: "Work Tab", customTitle: nil))])
		expectNoDifference(work.favorites, [ArcTab(url: "https://current-mac.example.com/", title: "Current Work", customTitle: nil)])

		// Keyed littleBrowser-only sidebar (without a global pair) must not be mistaken for the main sidebar.
		let littleArcOnly = """
		{"sidebar":{"containers":[{"littleBrowser":{"_0":"W1"}},{"spaces":["s1",{"id":"s1","profile":{"default":true},"newContainerIDs":[{"unpinned":{"_0":{"shared":{}}}},"c1"]}],"items":["c1",{"id":"c1","childrenIds":["t1"],"data":{"itemContainer":{}}},"t1",{"id":"t1","data":{"tab":{"savedURL":"https://github.com/","savedTitle":"GH"}}}]}]}}
		"""
		expectNoDifference(try ArcSidebar.parse(Data(littleArcOnly.utf8)), [])
	}

	@Test func `ArcSidebar infers current Mac without littleBrowser via space machineID, local disk profiles, and sync activity`() throws {
		// Case 1: Single space machineID beats stale topApps from an older Mac even if the old Mac has newer sync timestamps.
		let singleSpaceMachine = """
		{
			"sidebar": {
				"containers": [
					{"global": {}},
					{
						"items": [
							"top-old", {"id": "top-old", "childrenIds": ["f-old"], "data": {"itemContainer": {}}},
							"f-old", {"id": "f-old", "originatingDevice": "MAC-OLD", "createdAt": 999.0, "data": {"tab": {"savedURL": "https://old.example.com/", "savedTitle": "Old"}}},
							"top-cur", {"id": "top-cur", "childrenIds": ["f-cur"], "data": {"itemContainer": {}}},
							"f-cur", {"id": "f-cur", "originatingDevice": "MAC-CUR", "createdAt": 100.0, "data": {"tab": {"savedURL": "https://cur.example.com/", "savedTitle": "Cur"}}}
						],
						"spaces": [
							"s-work", {"id": "s-work", "title": "Work", "profile": {"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-CUR"}}}}
						],
						"topAppsContainerIDs": [
							{"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-OLD"}}}, "top-old",
							{"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-CUR"}}}, "top-cur"
						]
					}
				]
			}
		}
		"""
		let parsedSingle = try ArcSidebar.parse(Data(singleSpaceMachine.utf8))
		expectNoDifference(parsedSingle.map(\.id), ["Profile 1"])
		expectNoDifference(parsedSingle[0].favorites, [ArcTab(url: "https://cur.example.com/", title: "Cur", customTitle: nil)])

		// Case 2: Multiple space machineIDs — localProfileDirectories narrows to this Mac; without it, firebaseSyncState recency breaks ties.
		let twoSpaceMachines = """
		{
			"sidebar": {
				"containers": [
					{"global": {}},
					{
						"items": [
							"top-a", {"id": "top-a", "childrenIds": ["f-a"], "data": {"itemContainer": {}}},
							"f-a", {"id": "f-a", "data": {"tab": {"savedURL": "https://a.example.com/", "savedTitle": "Fav A"}}},
							"top-b", {"id": "top-b", "childrenIds": ["f-b"], "data": {"itemContainer": {}}},
							"f-b", {"id": "f-b", "data": {"tab": {"savedURL": "https://b.example.com/", "savedTitle": "Fav B"}}}
						],
						"spaces": [
							"s-b", {"id": "s-b", "title": "Space B", "profile": {"custom": {"_0": {"directoryBasename": "Profile 2", "machineID": "MAC-B"}}}},
							"s-a", {"id": "s-a", "title": "Space A", "profile": {"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-A"}}}}
						],
						"topAppsContainerIDs": [
							{"custom": {"_0": {"directoryBasename": "Profile 1", "machineID": "MAC-A"}}}, "top-a",
							{"custom": {"_0": {"directoryBasename": "Profile 2", "machineID": "MAC-B"}}}, "top-b"
						]
					}
				]
			},
			"firebaseSyncState": {
				"syncData": {
					"orderedSpaceIDs": {"value": ["s-a", "s-b"], "lastChangeDate": 500.0, "lastChangedDevice": "MAC-B"},
					"items": [
						"f-a", {"lastChangeDate": 200.0, "lastChangedDevice": "MAC-A"},
						"f-b", {"lastChangeDate": 600.0, "lastChangedDevice": "MAC-B"}
					]
				}
			}
		}
		"""
		let byDisk = try ArcSidebar.parse(Data(twoSpaceMachines.utf8), localProfileDirectories: ["Default", "Profile 1"])
		expectNoDifference(byDisk.map(\.id), ["Profile 1", "Default"])
		expectNoDifference(byDisk[0].spaces.map(\.name), ["Space A"])
		expectNoDifference(byDisk[0].favorites, [ArcTab(url: "https://a.example.com/", title: "Fav A", customTitle: nil)])
		expectNoDifference(byDisk[1].spaces.map(\.name), ["Space B"])
		expectNoDifference(byDisk[1].favorites, [])

		let byActivity = try ArcSidebar.parse(Data(twoSpaceMachines.utf8))
		expectNoDifference(byActivity.map(\.id), ["Default", "Profile 2"])
		expectNoDifference(byActivity[0].spaces.map(\.name), ["Space A"])
		expectNoDifference(byActivity[1].spaces.map(\.name), ["Space B"])
		expectNoDifference(byActivity[1].favorites, [ArcTab(url: "https://b.example.com/", title: "Fav B", customTitle: nil)])

		// Case 3: sidebarSyncState fallback when neither global nor firebaseSyncState has orderedSpaceIDs.
		let legacySyncOrder = """
		{
			"sidebar": {
				"containers": [
					{"global": {}},
					{
						"items": [],
						"spaces": [
							"s-2", {"id": "s-2", "title": "Second", "profile": {"default": true}},
							"s-1", {"id": "s-1", "title": "First", "profile": {"default": true}}
						]
					}
				]
			},
			"sidebarSyncState": {
				"container": {"value": {"orderedSpaceIDs": ["s-1", "s-deleted", "s-2"]}}
			}
		}
		"""
		let legacyParsed = try ArcSidebar.parse(Data(legacySyncOrder.utf8))
		expectNoDifference(legacyParsed[0].spaces.map(\.name), ["First", "Second"])
	}

	@Test func `ChromiumCrypto and makeHTTPCookie preserve v10/v24 decryption and HttpOnly, SameSite, and host-only flags`() throws {
		let key = try #require(ChromiumCrypto.deriveKey(password: "arc-test-secret"))
		let otherKey = try #require(ChromiumCrypto.deriveKey(password: "wrong-secret"))
		#expect(key.count == 16)

		let legacy = try ArcFixture.encrypt("session=abc,123;ok", key: key, hostKey: ".github.com", hostHash: false)
		let v24 = try ArcFixture.encrypt("token_xyz", key: key, hostKey: ".github.com", hostHash: true)
		#expect(ChromiumCrypto.decrypt(legacy, key: key, hostKey: ".github.com", stripHostHash: false) == "session=abc,123;ok")
		#expect(ChromiumCrypto.decrypt(v24, key: key, hostKey: ".github.com", stripHostHash: true) == "token_xyz")
		#expect(ChromiumCrypto.decrypt(v24, key: key, hostKey: ".evil.com", stripHostHash: true) == nil)
		#expect(ChromiumCrypto.decrypt(v24, key: otherKey, hostKey: ".github.com", stripHostHash: true) == nil)
		#expect(ChromiumCrypto.decrypt(Data("v99ciphertext123456".utf8), key: key, hostKey: ".github.com", stripHostHash: false) == nil)

		let future = Date.now.addingTimeInterval(3600)
		let hostCookie = try #require(ChromiumSQLite.makeHTTPCookie(
			hostKey: "github.com", name: "__Host-user_session", value: "abc,def;123",
			expiresAt: future, isSecure: true, isHTTPOnly: true, sameSite: 2
		))
		#expect(hostCookie.domain == "github.com" && hostCookie.value == "abc,def;123")
		#expect(hostCookie.isSecure && hostCookie.isHTTPOnly && !hostCookie.isSessionOnly && hostCookie.expiresDate != nil)
		#expect(hostCookie.sameSitePolicy == .sameSiteStrict)

		let domainCookie = try #require(ChromiumSQLite.makeHTTPCookie(
			hostKey: ".example.com", name: "sid", value: "xyz", path: "/app", sameSite: 1
		))
		#expect(domainCookie.domain == ".example.com" && domainCookie.path == "/app" && domainCookie.isSessionOnly)
		#expect(!domainCookie.isSecure && !domainCookie.isHTTPOnly && domainCookie.sameSitePolicy == .sameSiteLax)

		#expect(ChromiumSQLite.makeHTTPCookie(hostKey: ".example.com", name: "bad", value: "1", expiresAt: future, isSecure: false, sameSite: 0) == nil)
	}

	@Test func `Streaming SQLite readers chunk History, Cookies, and Favicons from WAL snapshots`() async throws {
		try await withTempDirectory("arc-stream") { root in
			let key = try #require(ChromiumCrypto.deriveKey(password: "arc-secret"))
			try ArcFixture.writeInstallation(at: root, cookieKey: key, now: testBaseDate)

			let discovered = ArcImporter.discover(at: root)
			expectNoDifference(discovered.map(\.id), ["Default", "Profile 1"])
			expectNoDifference(discovered.map(\.name), ["Personal", "Work"])
			expectNoDifference(discovered[0].spaces.map(\.name), ["Home", "Reading"])
			#expect(discovered[0].hasSidebarData && discovered[0].hasHistory && discovered[0].hasCookies)

			// History streams in bounded chunks, skipping non-HTTP & visit_count=0 rows.
			let historyURL = try #require(discovered[0].historyURL)
			let historyState = Mutex<(batches: [Int], urls: [String])>(([], []))
			try await ChromiumSQLite.streamHistory(from: historyURL, batchSize: 2) { batch in
				historyState.withLock {
					$0.batches.append(batch.count)
					$0.urls.append(contentsOf: batch.map(\.url))
				}
			}
			let (historyBatches, historyURLs) = historyState.withLock { ($0.batches, $0.urls) }
			#expect(historyURLs.count == 5)
			expectNoDifference(historyBatches, [2, 2, 1])
			#expect(Set(historyURLs) == [
				"https://swift.org/blog", "https://github.com/apple/swift",
				"https://developer.apple.com/documentation", "https://news.ycombinator.com/", "https://linear.app/issues",
			])

			// Cookies stream in bounded chunks, filtering expired & CHIPS rows and verifying v24 SHA-256 prefix.
			let cookiesURL = try #require(discovered[0].cookiesURL)
			let cookieState = Mutex<(batches: [Int], names: [String])>(([], []))
			try await ChromiumSQLite.streamCookies(from: cookiesURL, key: key, now: testBaseDate, batchSize: 2) { batch in
				cookieState.withLock {
					$0.batches.append(batch.count)
					$0.names.append(contentsOf: batch.map(\.name))
				}
			}
			let (cookieBatches, cookieNames) = cookieState.withLock { ($0.batches, $0.names) }
			#expect(cookieNames.count == 3)
			expectNoDifference(cookieBatches, [2, 1])
			expectNoDifference(cookieNames, ["__Host-auth", "gh_sess", "plain_pref"])

			// Favicons read only requested hosts, choosing closest to 32px and skipping oversized blobs.
			let faviconsURL = try #require(discovered[0].faviconsURL)
			let rawIcons = try await ChromiumSQLite.readFavicons(
				from: faviconsURL, matchingHosts: ["github.com", "swift.org", "oversized.example.com"]
			)
			let icons = Dictionary(uniqueKeysWithValues: rawIcons)
			#expect(icons.count == 2)
			#expect(icons["github.com"] == Data("png-32px".utf8) && icons["swift.org"] == Data("png-swift".utf8))
			#expect(icons["oversized.example.com"] == nil && icons["unrequested.example.com"] == nil)
		}
	}
}

extension CoreSuite.Store {
	@Suite("Arc Importer")
	@MainActor
	struct ArcImporterTests {
		@Test func `End-to-end Arc import replaces pristine default space, preserves tree, indexes FTS history, injects cookies, and seeds favicons`() async throws {
			try await withTempDirectory("arc-e2e") { tempDir in
				let arcRoot = tempDir.appending(path: "Arc", directoryHint: .isDirectory)
				let mosaicRoot = tempDir.appending(path: "MosaicData", directoryHint: .isDirectory)
				let key = try #require(ChromiumCrypto.deriveKey(password: "arc-e2e-password"))
				try ArcFixture.writeInstallation(at: arcRoot, cookieKey: key, now: testBaseDate)

				let store = BrowserStore()
				let seededProfileID = try #require(store.profiles.first?.id)
				let faviconCache = FaviconCache(rootURL: mosaicRoot)
				var injectedCookies: [Profile.ID: [HTTPCookie]] = [:]

				let outcome = try await ArcImporter.importAll(
					from: arcRoot, into: store,
					faviconCache: faviconCache,
					keychainProvider: { #expect($0 == ChromiumCrypto.arcKeychainService); return "arc-e2e-password" },
					setCookies: { profileID, batch in
						// Cookies must land before BrowserStore reloads and activates the first imported tab.
						#expect(store.activeSpace?.name != "Home")
						injectedCookies[profileID, default: []].append(contentsOf: batch)
					}
				)

				#expect(outcome == .imported(cookiesSkipped: false))
				expectNoDifference(store.profiles.map(\.name), ["Personal", "Work"])
				#expect(store.profiles[0].id == seededProfileID)
				expectNoDifference(store.spaces.map(\.name), ["Home", "Reading", "Engineering"])
				expectNoDifference(store.activeSpace?.name, "Home")

				let homeSpace = store.spaces[0]
				let docsFolder = try #require(store.rootFolders(in: homeSpace.id).first)
				let subFolder = try #require(store.childFolders(of: docsFolder.id).first)
				expectNoDifference(store.pinnedItems(in: homeSpace.id, folderID: nil).map { item -> String in
					switch item {
						case let .folder(folder): "folder:\(folder.name)"
						case let .tab(tab): "tab:\(tab.displayTitle)"
					}
				}, ["tab:Swift Repo", "folder:Docs", "tab:Linear", "tab:Figma"])
				expectNoDifference(store.pinnedItems(in: homeSpace.id, folderID: docsFolder.id).map { item -> String in
					switch item {
						case let .folder(folder): "folder:\(folder.name)"
						case let .tab(tab): "tab:\(tab.displayTitle)"
					}
				}, ["tab:Apple Developer", "folder:Sub"])
				expectNoDifference(store.pinnedTabs(in: homeSpace.id, folderID: subFolder.id).map(\.url), ["https://swift.org/"])
				expectNoDifference(store.favorites(for: seededProfileID).map(\.customTitle), [nil, "Cal"])
				expectNoDifference(store.todayTabs(in: homeSpace.id).map(\.url), ["https://news.ycombinator.com/"])

				// FTS history & per-profile cookie isolation (and FTS triggers remain active throughout).
				let workProfileID = store.profiles[1].id
				#expect(store.searchHistory("swift", profileID: seededProfileID).count == 2)
				#expect(store.searchHistory("internal", profileID: workProfileID).map(\.url) == ["https://internal.work.example/docs"])
				try await store.database?.write { db in
					try HistoryVisit.record(
						in: db, id: UUID(), profileID: seededProfileID,
						url: "https://postimport.example.com/check", title: "PostImportCheck",
						fallbackTitle: "postimport.example.com", host: "postimport.example.com", at: testBaseDate, isTyped: false
					)
				}
				#expect(store.searchHistory("PostImportCheck", profileID: seededProfileID).map(\.url) == ["https://postimport.example.com/check"])
				#expect(injectedCookies[seededProfileID]?.count == 3 && injectedCookies[workProfileID]?.count == 1)
				let authCookie = try #require(injectedCookies[seededProfileID]?.first { $0.name == "__Host-auth" })
				#expect(authCookie.isHTTPOnly && authCookie.isSecure && authCookie.domain == "github.com")

				// Tab favicons seeded before commit (warming memory for valid images) and revision bumped once.
				#expect(faviconCache.revision == 1)
				let savedFiles = try FileManager.default.contentsOfDirectory(atPath: mosaicRoot.appending(path: "Favicons").path(percentEncoded: false))
				#expect(savedFiles.count == 2)

				// Valid PNG data passed to seedMissing(..., warmMemory: true) is immediately available in memoryCache.
				let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
				await faviconCache.seedMissing([(host: "warm.example.com", data: tinyPNG)], warmMemory: true)
				#expect(faviconCache.cachedImage(for: "warm.example.com") != nil)
			}
		}

		@Test func `Non-pristine store keeps existing spaces and returns noData for missing Arc folder`() async throws {
			try await withTempDirectory("arc-nonpristine") { tempDir in
				let arcRoot = tempDir.appending(path: "Arc", directoryHint: .isDirectory)
				let missingRoot = tempDir.appending(path: "MissingArc", directoryHint: .isDirectory)
				let key = try #require(ChromiumCrypto.deriveKey(password: "pw"))
				try ArcFixture.writeInstallation(at: arcRoot, cookieKey: key, now: testBaseDate)

				let store = BrowserStore()
				let faviconCache = FaviconCache(rootURL: tempDir.appending(path: "MosaicData", directoryHint: .isDirectory))
				let noData = try await ArcImporter.importAll(from: missingRoot, into: store, faviconCache: faviconCache) { _, _ in }
				#expect(noData == .noData)

				_ = try #require(store.openTab(url: URL(string: "https://example.com/")!, title: "Existing", kind: .today))
				let outcome = try await ArcImporter.importAll(
					from: arcRoot, into: store,
					faviconCache: faviconCache,
					keychainProvider: { _ in "pw" },
					setCookies: { _, _ in }
				)
				#expect(outcome == .imported(cookiesSkipped: false))
				expectNoDifference(store.spaces.map(\.name), ["Personal", "Home", "Reading", "Engineering"])
				expectNoDifference(store.activeSpace?.name, "Home")
			}
		}

		@Test func `Keychain denial flags cookiesSkipped while importing spaces and history`() async throws {
			try await withTempDirectory("arc-denied") { tempDir in
				let arcRoot = tempDir.appending(path: "Arc", directoryHint: .isDirectory)
				let key = try #require(ChromiumCrypto.deriveKey(password: "pw"))
				try ArcFixture.writeInstallation(at: arcRoot, cookieKey: key, now: testBaseDate)

				let store = BrowserStore()
				let seededProfileID = try #require(store.profiles.first?.id)
				var cookieCalls = 0
				let outcome = try await ArcImporter.importAll(
					from: arcRoot, into: store,
					faviconCache: FaviconCache(rootURL: tempDir.appending(path: "MosaicData", directoryHint: .isDirectory)),
					keychainProvider: { _ in nil },
					setCookies: { _, _ in cookieCalls += 1 }
				)
				#expect(outcome == .imported(cookiesSkipped: true))
				#expect(cookieCalls == 0)
				#expect(store.spaces.count == 3)
				#expect(store.searchHistory("swift", profileID: seededProfileID).count == 2)
			}
		}
	}
}

extension LiveSuite {
	@Suite("Arc Import Live WebKit")
	@MainActor
	struct ArcImportLiveWebKitTests {
		@Test func `Cookies round-trip through WKHTTPCookieStore.setCookies preserving HttpOnly, SameSite, expiry, and host-only flags`() async throws {
			let dataStore = WKWebsiteDataStore.nonPersistent()
			let future = Date.now.addingTimeInterval(3600)
			let cookies = [
				ChromiumSQLite.makeHTTPCookie(hostKey: "github.com", name: "__Host-session", value: "secret", expiresAt: future, isSecure: true, isHTTPOnly: true, sameSite: 2),
				ChromiumSQLite.makeHTTPCookie(hostKey: ".example.com", name: "prefs", value: "dark=1", expiresAt: future, isSecure: true, isHTTPOnly: false, sameSite: 1),
			].compactMap { $0 }
			#expect(cookies.count == 2)

			await dataStore.httpCookieStore.setCookies(cookies)
			let stored = await dataStore.httpCookieStore.allCookies()

			let host = try #require(stored.first { $0.name == "__Host-session" })
			#expect(host.domain == "github.com" && host.value == "secret" && host.isHTTPOnly && host.isSecure)
			#expect(!host.isSessionOnly && host.expiresDate != nil && host.sameSitePolicy == .sameSiteStrict)

			let domain = try #require(stored.first { $0.name == "prefs" })
			#expect(domain.domain == ".example.com" && !domain.isHTTPOnly && domain.sameSitePolicy == .sameSiteLax)
		}
	}

	@MainActor
	@Test func `ImportableBrowser discovers installed browsers in order and reports Arc-only support`() {
		let installed: [String: URL] = [
			"company.thebrowser.Browser": URL(filePath: "/Applications/Arc.app"),
			"com.google.Chrome": URL(filePath: "/Applications/Google Chrome.app"),
			"com.apple.Safari": URL(filePath: "/System/Applications/Safari.app"),
		]
		let discovered = ImportableBrowser.discoverInstalled(
			urlProvider: { installed[$0] },
			iconProvider: { _ in NSImage(size: NSSize(width: 32, height: 32)) }
		)
		expectNoDifference(discovered.map(\.browser), [.arc, .chrome, .safari])

		for unsupported: ImportableBrowser in [.dia, .chrome, .safari] {
			#expect(!unsupported.isSupported)
			#expect(unsupported.selectionSubtitle == nil)
			#expect(unsupported.unavailableTooltip == "Importing from \(unsupported.name) is coming soon!")
		}
		#expect(ImportableBrowser.arc.isSupported)
		#expect(ImportableBrowser.arc.unavailableTooltip == nil)
		#expect(ImportableBrowser.arc.selectionSubtitle == "We can import your spaces, open tabs, history, and cookies from Arc.")
	}

	@MainActor
	@Test func `App menu exposes Import from Another Browser wired to AppAction`() throws {
		let menuController = MainMenuController { _ in MainMenuContext() }
		let appMenu = try #require(menuController.mainMenu.items.first?.submenu)
		let importItem = try #require(appMenu.items.first { $0.title == "Import from Another Browser…" })
		#expect(importItem.action == AppAction.selector)
		#expect(AppAction(sender: importItem) == .importBrowserData)
		#expect(CommandRegistry.paletteCommands(isPrivate: false).contains { $0.id == "importBrowserData" })
		#expect(!CommandRegistry.paletteCommands(isPrivate: true).contains { $0.id == "importBrowserData" })
	}

	@MainActor
	@Test func `ToastView supports persistent text-only status toasts and transitions cleanly back to share URL toasts`() throws {
		let toast = ToastView()
		toast.show("Now importing... Sit tight!", dwell: nil)
		#expect(toast.isVisible)
		#expect(toast.titleText == "Now importing... Sit tight!")
		#expect(toast.shareURL == nil)
		#expect(!toast.showsShareButton)

		toast.show("Success! We imported all your stuff")
		#expect(toast.isVisible)
		#expect(toast.titleText == "Success! We imported all your stuff")
		#expect(!toast.showsShareButton)

		let url = try #require(URL(string: "https://example.com"))
		toast.show("Copied Current URL", shareURL: url)
		#expect(toast.isVisible)
		#expect(toast.shareURL == url)
		#expect(toast.showsShareButton)

		toast.dismiss(animated: false)
		#expect(!toast.isVisible)
	}
}

// MARK: - Fixtures

private enum ArcFixture {
	static func encrypt(_ value: String, key: Data, hostKey: String, hostHash: Bool) throws -> Data {
		var plaintext = hostHash ? Data(SHA256.hash(data: Data(hostKey.utf8))) : Data()
		plaintext.append(contentsOf: value.utf8)

		let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
		var out = Data(count: plaintext.count + kCCBlockSizeAES128)
		var moved = 0
		let capacity = out.count
		let status = out.withUnsafeMutableBytes { outBuf in
			key.withUnsafeBytes { keyBuf in
				iv.withUnsafeBytes { ivBuf in
					plaintext.withUnsafeBytes { inBuf in
						CCCrypt(
							CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
							keyBuf.baseAddress, key.count, ivBuf.baseAddress,
							inBuf.baseAddress, plaintext.count, outBuf.baseAddress, capacity, &moved
						)
					}
				}
			}
		}
		try #require(status == kCCSuccess)
		return Data("v10".utf8) + out.prefix(moved)
	}

	static func sidebarData() -> Data {
		let json = """
		{"version":1,"sidebar":{"containers":[{"global":{}},{
		"orderedSpaceIDs":["space-home","space-reading","space-work"],
		"topAppsContainerIDs":[{"default":true},"top-default",{"custom":{"_0":{"directoryBasename":"Profile 1"}}},"top-work",{"ephemeral":{}},"top-ephemeral"],
		"spaces":[
			"space-reading",{"id":"space-reading","title":"Reading","profile":{"default":true},"newContainerIDs":[{"pinned":{}},"c-read-pin"],
				"customInfo":{"iconType":{"icon":"book.fill"},"windowTheme":{"primaryColorPalette":{"shaded":{"red":0.3172847,"green":0.2494435,"blue":0.3369969},"midTone":{"red":0.6555169,"green":0.5670434,"blue":0.6808561}},"background":{"single":{"_0":{"style":{"color":{"_0":{"blendedGradient":{"_0":{"baseColors":[{"red":0.3172847,"green":0.2494435,"blue":0.3369969,"alpha":1},{"red":0.3461632,"green":0.2480510,"blue":0.3061805,"alpha":1}]}}}}}}}}}}},
			"space-home",{"id":"space-home","title":"Home","profile":{"default":true},"newContainerIDs":[{"pinned":{}},"c-home-pin",{"unpinned":{"_0":{"shared":{}}}},"c-home-today"],
				"customInfo":{"iconType":{"emoji_v2":"🏠"},"windowTheme":{"primaryColorPalette":{"shaded":{"red":0.1956179,"green":0.1907408,"blue":0.1912711},"midTone":{"red":0.5987175,"green":0.5884157,"blue":0.5895351}},"background":{"single":{"_0":{"style":{"color":{"_0":{"blendedSingleColor":{"_0":{"color":{"red":0.1956179,"green":0.1907408,"blue":0.1912711,"alpha":1}}}}}}}}}}}},
			"space-work",{"id":"space-work","title":"Engineering","profile":{"custom":{"_0":{"directoryBasename":"Profile 1"}}},"containerIDs":["pinned","c-work-pin"],
				"customInfo":{"iconType":{"icon":"briefcase.fill"}}},
			"space-ephemeral",{"id":"space-ephemeral","title":"Little Arc","profile":{"ephemeral":{}},"containerIDs":["pinned","c-work-pin"]}
		],
		"items":[
			"top-default",{"id":"top-default","childrenIds":["fav-1","fav-2","fav-bad"],"data":{"itemContainer":{}}},
			"fav-1",{"id":"fav-1","data":{"tab":{"savedURL":"https://mail.google.com/","savedTitle":"Gmail"}}},
			"fav-2",{"id":"fav-2","title":"Cal","data":{"tab":{"savedURL":"https://calendar.google.com/","savedTitle":"Google Calendar"}}},
			"fav-bad",{"id":"fav-bad","data":{"tab":{"savedURL":"arc://settings","savedTitle":"Settings"}}},
			"top-work",{"id":"top-work","childrenIds":["fav-work"],"data":{"itemContainer":{}}},
			"fav-work",{"id":"fav-work","data":{"tab":{"savedURL":"https://slack.com/","savedTitle":"Slack"}}},
			"top-ephemeral",{"id":"top-ephemeral","childrenIds":["fav-work"],"data":{"itemContainer":{}}},
			"c-home-pin",{"id":"c-home-pin","childrenIds":["pin-1","f-docs","f-live","split-1","easel-1"],"data":{"itemContainer":{}}},
			"pin-1",{"id":"pin-1","title":"Swift Repo","data":{"tab":{"savedURL":"https://github.com/apple/swift","savedTitle":"Swift"}}},
			"f-docs",{"id":"f-docs","title":"Docs","childrenIds":["pin-2","f-sub"],"data":{"list":{}}},
			"pin-2",{"id":"pin-2","data":{"tab":{"savedURL":"https://developer.apple.com/","savedTitle":"Apple Developer"}}},
			"f-sub",{"id":"f-sub","title":"Sub","childrenIds":["pin-3"],"data":{"list":{}}},
			"pin-3",{"id":"pin-3","data":{"tab":{"savedURL":"https://swift.org/","savedTitle":"Swift.org"}}},
			"f-live",{"id":"f-live","title":"Live","childrenIds":["pin-3"],"data":{"list":{"automaticLiveFolderData":{}}}},
			"split-1",{"id":"split-1","childrenIds":["sp-a","sp-b"],"data":{"splitView":{}}},
			"sp-a",{"id":"sp-a","data":{"tab":{"savedURL":"https://linear.app/","savedTitle":"Linear"}}},
			"sp-b",{"id":"sp-b","data":{"tab":{"savedURL":"https://figma.com/","savedTitle":"Figma"}}},
			"easel-1",{"id":"easel-1","data":{"easel":{"easelID":"e1"}}},
			"c-home-today",{"id":"c-home-today","childrenIds":["today-1"],"data":{"itemContainer":{}}},
			"today-1",{"id":"today-1","data":{"tab":{"savedURL":"https://news.ycombinator.com/","savedTitle":"Hacker News"}}},
			"c-read-pin",{"id":"c-read-pin","childrenIds":["pin-read"],"data":{"itemContainer":{}}},
			"pin-read",{"id":"pin-read","data":{"tab":{"savedURL":"https://lwn.net/","savedTitle":"LWN"}}},
			"c-work-pin",{"id":"c-work-pin","childrenIds":["pin-work"],"data":{"itemContainer":{}}},
			"pin-work",{"id":"pin-work","data":{"tab":{"savedURL":"https://github.com/org/repo","savedTitle":"Repo"}}}
		]}]}}
		"""
		return Data(json.utf8)
	}

	static func writeInstallation(at root: URL, cookieKey: Data, now: Date) throws {
		let defaultDir = root.appending(path: "User Data/Default", directoryHint: .isDirectory)
		let workDir = root.appending(path: "User Data/Profile 1", directoryHint: .isDirectory)
		for dir in [defaultDir.appending(path: "Network"), workDir.appending(path: "Network")] {
			try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		}
		try sidebarData().write(to: root.appending(path: "StorableSidebar.json"))
		try Data(#"{"profile":{"info_cache":{"Default":{"name":"Person 1"},"Profile 1":{"name":"Work"}}}}"#.utf8)
			.write(to: root.appending(path: "User Data/Local State"))

		try writeHistory(at: defaultDir.appending(path: "History"), wal: true, now: now, rows: [
			("https://swift.org/blog", "Swift Blog", 12, 3, -60),
			("https://github.com/apple/swift", "Swift on GitHub", 8, 2, -120),
			("https://developer.apple.com/documentation", "Apple Docs", 5, 1, -180),
			("https://news.ycombinator.com/", "Hacker News", 20, 5, -240),
			("https://linear.app/issues", "Linear Issues", 4, 0, -300),
			("chrome://settings", "Settings", 3, 1, -10),
			("https://unvisited.example.com/", "Never", 0, 0, -5),
		])
		try writeHistory(at: workDir.appending(path: "History"), wal: false, now: now, rows: [
			("https://internal.work.example/docs", "Internal Docs", 3, 1, -30),
		])

		let future = ChromiumSQLite.chromiumMicros(from: now.addingTimeInterval(86_400))
		let past = ChromiumSQLite.chromiumMicros(from: now.addingTimeInterval(-86_400))

		let defaultCookies = try DatabaseQueue(path: defaultDir.appending(path: "Network/Cookies").path(percentEncoded: false))
		try defaultCookies.write { db in
			try db.execute(sql: "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('version', '24')")
			try db.execute(sql: "CREATE TABLE cookies (host_key TEXT, top_frame_site_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, samesite INTEGER)")
			let enc: (String, String) throws -> Data = { try encrypt($0, key: cookieKey, hostKey: $1, hostHash: true) }
			try db.execute(sql: "INSERT INTO cookies VALUES (?,?,?,?,?,?,?,?,?,?)", arguments: ["github.com", "", "__Host-auth", "", try enc("s1", "github.com"), "/", future, 1, 1, 2])
			try db.execute(sql: "INSERT INTO cookies VALUES (?,?,?,?,?,?,?,?,?,?)", arguments: [".github.com", "", "gh_sess", "", try enc("s2", ".github.com"), "/", Int64(0), 1, 1, 1])
			try db.execute(sql: "INSERT INTO cookies VALUES (?,?,?,?,?,?,?,?,?,?)", arguments: [".example.com", "", "plain_pref", "light", Data(), "/", future, 0, 0, 1])
			try db.execute(sql: "INSERT INTO cookies VALUES (?,?,?,?,?,?,?,?,?,?)", arguments: [".example.com", "", "expired", "", try enc("old", ".example.com"), "/", past, 1, 1, 1])
			try db.execute(sql: "INSERT INTO cookies VALUES (?,?,?,?,?,?,?,?,?,?)", arguments: [".tracker.example", "https://site.example", "chips", "", try enc("c", ".tracker.example"), "/", future, 1, 0, 0])
		}

		let workCookies = try DatabaseQueue(path: workDir.appending(path: "Network/Cookies").path(percentEncoded: false))
		try workCookies.write { db in
			try db.execute(sql: "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('version', '23')")
			try db.execute(sql: "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, samesite INTEGER)")
			let enc = try encrypt("work-token", key: cookieKey, hostKey: ".slack.com", hostHash: false)
			try db.execute(sql: "INSERT INTO cookies VALUES (?,?,?,?,?,?,?,?,?)", arguments: [".slack.com", "d", "", enc, "/", future, 1, 1, 1])
		}

		let favicons = try DatabaseQueue(path: defaultDir.appending(path: "Favicons").path(percentEncoded: false))
		try favicons.write { db in
			try db.execute(sql: "CREATE TABLE icon_mapping (id INTEGER PRIMARY KEY, page_url TEXT, icon_id INTEGER); CREATE TABLE favicon_bitmaps (id INTEGER PRIMARY KEY, icon_id INTEGER, image_data BLOB, width INTEGER)")
			try db.execute(sql: "INSERT INTO icon_mapping VALUES (1,'https://github.com/apple/swift',10),(2,'https://swift.org/',20),(3,'https://oversized.example.com/',30),(4,'https://unrequested.example.com/',40)")
			try db.execute(sql: "INSERT INTO favicon_bitmaps VALUES (1,10,?,16),(2,10,?,32),(3,10,?,128),(4,20,?,32),(5,30,?,32),(6,40,?,32)", arguments: [
				Data("png-16px".utf8), Data("png-32px".utf8), Data("png-128px".utf8),
				Data("png-swift".utf8), Data(repeating: 0xAB, count: ChromiumSQLite.maxFaviconBytes + 1), Data("png-unused".utf8),
			])
		}
	}

	private static func writeHistory(at url: URL, wal: Bool, now: Date, rows: [(String, String, Int, Int, TimeInterval)]) throws {
		let db = try DatabaseQueue(path: url.path(percentEncoded: false))
		try db.writeWithoutTransaction { db in
			if wal { try db.execute(sql: "PRAGMA journal_mode = WAL") }
			try db.execute(sql: "CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, visit_count INTEGER, typed_count INTEGER, last_visit_time INTEGER)")
			for (u, title, visits, typed, offset) in rows {
				try db.execute(sql: "INSERT INTO urls (url, title, visit_count, typed_count, last_visit_time) VALUES (?,?,?,?,?)", arguments: [
					u, title, visits, typed, ChromiumSQLite.chromiumMicros(from: now.addingTimeInterval(offset)),
				])
			}
		}
	}
}
