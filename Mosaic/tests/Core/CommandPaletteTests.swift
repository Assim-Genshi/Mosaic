import Testing
import CustomDump
import Foundation
import SQLiteData
@testable import Mosaic
import Dependencies

extension CoreSuite {
	@Suite("Command Palette Ranking & Suggestions")
	struct CommandPaletteRankingTests {
		private static let pid = UUID()
		private static let sid = UUID()

		@Test(arguments: [
			("swift", true, true, false),
			("swift", false, false, false),
			("a", false, true, false),
			("https://apple.com", false, true, false),
			("foo.dev", false, true, false),
			("localhost:3000", false, true, false),
			("127.0.0.1", false, true, false),
			("swift concurrency", false, true, true),
			("weather", false, true, true),
		])
		func `SearchSuggester gates private mode, disabled flag, short input, and URL-like tokens`(
			query: String, isPrivate: Bool, isEnabled: Bool, expected: Bool
		) {
			#expect(SearchSuggester.shouldFetchSuggestions(for: query, isPrivate: isPrivate, isEnabled: isEnabled) == expected)
		}

		@Test func `SearchSuggester deduplicates matches and returns empty in private mode`() async {
			let payload = Data(#"["swift",["swift","swift 6","Swift 6","swiftui macos","swift testing"]]"#.utf8)
			let suggester = SearchSuggester { _ in payload }

			let results = await suggester.suggestions(for: "swift", engine: .duckDuckGo, isPrivate: false, isEnabled: true, limit: 5)
			expectNoDifference(results, ["swift 6", "swiftui macos", "swift testing"])
			#expect(await suggester.suggestions(for: "swift", engine: .duckDuckGo, isPrivate: true, isEnabled: true).isEmpty)
		}

		@Test func `Empty-query initial rows follow 4-pass fill, 5-row cap, and full-URL deduplication`() throws {
			let originTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, title: "Guide", url: "https://docs.example.com/guide", lastActivatedOffset: 0)
			let activeTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, title: "API", url: "https://docs.example.com/api", lastActivatedOffset: -60)
			let storedTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, kind: .pinned, title: "Mail", url: "https://mail.example.com/inbox/123", pinnedURL: "https://mail.example.com/")
			let coldTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, title: "Notes", url: "https://notes.example.com/", createdOffset: -100)
			let visits = [
				HistoryVisit.stub(profileID: Self.pid, url: "https://docs.example.com/guide", visitCount: 50),
				HistoryVisit.stub(profileID: Self.pid, url: "https://mail.example.com", visitCount: 40),
				HistoryVisit.stub(profileID: Self.pid, url: "https://news.example.com/", visitCount: 30),
				HistoryVisit.stub(profileID: Self.pid, url: "https://extra.example.com/", visitCount: 20),
			]

			var ctx = PaletteContext(
				mode: .openLocation, query: "", searchEngine: .google, now: testBaseDate, includeReload: true,
				originTabID: originTab.id, originURL: originTab.url, originTitle: originTab.title,
				tabs: [originTab, activeTab, storedTab, coldTab], liveTabIDs: [originTab.id, activeTab.id], mostVisited: visits
			)
			try expectNoDifference(PaletteRanker.rank(ctx, limit: 8).map(\.kind), [
				.reloadCurrentTab(#require(URL(string: "https://docs.example.com/guide"))),
				.switchToTab(activeTab.id),
				.switchToTab(storedTab.id),
				.switchToTab(coldTab.id),
				.openURL(#require(URL(string: "https://news.example.com/"))),
			])

			ctx.mode = .newTab
			ctx.includeReload = false
			try expectNoDifference(PaletteRanker.rank(ctx, limit: 8).map(\.kind), [
				.switchToTab(activeTab.id),
				.switchToTab(storedTab.id),
				.switchToTab(coldTab.id),
				.openURL(#require(URL(string: "https://news.example.com/"))),
				.openURL(#require(URL(string: "https://extra.example.com/"))),
			])
		}

		@Test func `Typed ranking prioritizes live over stored over history and boosts roots above deep paths`() throws {
			let stored = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, kind: .pinned, title: "GitHub Stored", url: "https://github.com/other", pinnedURL: "https://github.com/")
			let live = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, title: "GitHub Live", url: "https://github.com/", lastNavigatedOffset: -120)
			let rootVisit = HistoryVisit.stub(profileID: Self.pid, url: "https://github.com/", visitedOffset: -120, visitCount: 50, typedCount: 15)
			let deepVisit = HistoryVisit.stub(profileID: Self.pid, url: "https://github.com/apple/swift", title: "Swift", visitedOffset: -60, visitCount: 80, typedCount: 20)

			let ranked = PaletteRanker.rank(PaletteContext(
				mode: .openLocation, query: "github.com", searchEngine: .google, now: testBaseDate,
				originTabID: UUID(), tabs: [stored, live], liveTabIDs: [live.id],
				history: [rootVisit, deepVisit], mostVisited: [deepVisit, rootVisit]
			))
			#expect(ranked.first?.kind == .switchToTab(live.id))
			#expect(!ranked.contains { $0.kind == .switchToTab(stored.id) })
			#expect(!ranked.contains { $0.id.hasPrefix("hist-") && $0.kind == .openURL(URL(string: "https://github.com/")!) })

			let goToIdx = ranked.firstIndex { $0.kind == .openURL(URL(string: "https://github.com")!) }
			let deepIdx = ranked.firstIndex { $0.kind == .openURL(URL(string: "https://github.com/apple/swift")!) }
			#expect(try goToIdx != nil && deepIdx != nil && #require(goToIdx) < #require(deepIdx))
		}

		@Test func `Typed ranking boosts custom titles, matches fuzzy subsequences, merges searches, and isolates private mode`() throws {
			let customTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, kind: .pinned, title: "Q4 Doc", url: "https://docs.example.com/q4", pinnedURL: "https://docs.example.com/q4", customTitle: "Release checklist")
			let ordinaryTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, title: "Related Articles", url: "https://blog.example.com/related")

			var ctx = PaletteContext(mode: .newTab, query: "rel", searchEngine: .google, now: testBaseDate, tabs: [ordinaryTab, customTab], liveSuggestions: ["Rel", "release notes"])
			let relRanked = PaletteRanker.rank(ctx)
			#expect(relRanked.first?.kind == .switchToTab(customTab.id))
			let searches = relRanked.map(\.kind).filter {
				if case .search = $0 {
					true
				} else {
					false
				}
			}
			try expectNoDifference(searches, [
				.search(text: "rel", url: #require(SearchEngine.google.searchURL(for: "rel"))),
				.search(text: "release notes", url: #require(SearchEngine.google.searchURL(for: "release notes"))),
			])

			ctx.query = "relchk"
			ctx.liveSuggestions = []
			#expect(PaletteRanker.rank(ctx).contains { $0.kind == .switchToTab(customTab.id) })

			let cmdRanked = PaletteRanker.rank(PaletteContext(mode: .command, query: "inspector", searchEngine: .duckDuckGo, now: testBaseDate, commands: CommandRegistry.paletteCommands(isPrivate: false)))
			#expect(cmdRanked.first?.kind == .command(CommandRegistry.toggleWebInspector))

			let leak = HistoryVisit.stub(profileID: Self.pid, url: "https://github.com/apple/swift", title: "Swift", visitCount: 80)
			let privateRanked = PaletteRanker.rank(PaletteContext(
				mode: .openLocation, query: "github", searchEngine: .duckDuckGo, now: testBaseDate,
				isPrivate: true, tabs: [ordinaryTab], liveTabIDs: [ordinaryTab.id],
				history: [leak], mostVisited: [leak], liveSuggestions: ["github leak"]
			))
			#expect(privateRanked.allSatisfy { $0.faviconHost == nil })
			#expect(!privateRanked.contains { $0.kind == .openURL(URL(string: leak.url)!) })
			#expect(!privateRanked.contains {
				if case .search("github leak", _) = $0.kind {
					true
				} else {
					false
				}
			})
		}

		@Test func `Previous selection promotes within 24h, expires after 24h, and ignores origin tab`() throws {
			let topTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, kind: .pinned, title: "Swift Docs", url: "https://swift.org/", pinnedURL: "https://swift.org/", lastNavigatedOffset: -60)
			let history = HistoryVisit.stub(profileID: Self.pid, url: "https://swiftpackageindex.com/", title: "Swift Package Index", visitedOffset: -86400 * 10, visitCount: 2)
			let historyKey = try #require(PaletteItemKind.openURL(URL(string: history.url)!).targetKey(searchEngineID: SearchEngine.google.id))
			let tabKey = try #require(PaletteItemKind.switchToTab(topTab.id).targetKey(searchEngineID: SearchEngine.google.id))

			var ctx = PaletteContext(mode: .newTab, query: "swift", searchEngine: .google, now: testBaseDate, tabs: [topTab], liveTabIDs: [topTab.id], history: [history])
			#expect(PaletteRanker.rank(ctx).first?.kind == .switchToTab(topTab.id))

			ctx.previousSelection = PaletteSelection(id: .init(profileID: Self.pid, query: "swift"), targetKey: historyKey, selectedAt: testBaseDate.addingTimeInterval(-3600))
			#expect(try PaletteRanker.rank(ctx).first?.kind == .openURL(#require(URL(string: history.url))))

			ctx.previousSelection = PaletteSelection(id: .init(profileID: Self.pid, query: "swift"), targetKey: historyKey, selectedAt: testBaseDate.addingTimeInterval(-86401))
			#expect(PaletteRanker.rank(ctx).first?.kind == .switchToTab(topTab.id))

			let otherTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, kind: .pinned, title: "Swift Evolution", url: "https://swift.org/swift-evolution", pinnedURL: "https://swift.org/swift-evolution", lastNavigatedOffset: -10, customTitle: "Swift Evolution")
			ctx.originTabID = topTab.id
			ctx.tabs = [topTab, otherTab]
			ctx.liveTabIDs = [topTab.id, otherTab.id]
			ctx.previousSelection = PaletteSelection(id: .init(profileID: Self.pid, query: "swift"), targetKey: tabKey, selectedAt: testBaseDate.addingTimeInterval(-60))
			#expect(PaletteRanker.rank(ctx).first?.kind == .switchToTab(otherTab.id))
		}

		@Test func `Editing a URL via Cmd+L always ranks the edited URL first`() throws {
			let originTab = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, kind: .pinned, title: "Intro", url: "https://docs.example.com/guide/intro", pinnedURL: "https://docs.example.com/guide/intro", lastActivatedOffset: 0, lastNavigatedOffset: -10)
			let originHistory = HistoryVisit.stub(profileID: Self.pid, url: originTab.url, title: "Intro", visitedOffset: -10, visitCount: 90, typedCount: 25)
			let otherRoot = TabRecord.stub(profileID: Self.pid, spaceID: Self.sid, title: "Docs Home", url: "https://docs.example.com/", lastActivatedOffset: -60, lastNavigatedOffset: -60)

			func ctx(_ query: String, tabs: [TabRecord] = [originTab], prev: PaletteSelection? = nil) -> PaletteContext {
				PaletteContext(
					mode: .openLocation, query: query, searchEngine: .google, now: testBaseDate,
					originTabID: originTab.id, originURL: originTab.url, originTitle: originTab.title,
					tabs: tabs, liveTabIDs: Set(tabs.map(\.id)), history: [originHistory], mostVisited: [originHistory], previousSelection: prev
				)
			}

			for (query, expected) in [
				("https://docs.example.com/guide", "https://docs.example.com/guide"),
				("https://docs.example.com/", "https://docs.example.com/"),
				("docs.example.com/guide", "https://docs.example.com/guide"),
				("docs.example.com", "https://docs.example.com"),
			] {
				#expect(try PaletteRanker.rank(ctx(query)).first?.kind == .openURL(#require(URL(string: expected))))
			}
			#expect(try PaletteRanker.rank(ctx("https://docs.example.com/", tabs: [originTab, otherRoot])).first?.kind == .openURL(#require(URL(string: "https://docs.example.com/"))))

			let prev = PaletteSelection(id: .init(profileID: Self.pid, query: "https://docs.example.com/guide"), targetKey: "url:\(PaletteRanker.fullURLIdentity(originTab.url))", selectedAt: testBaseDate.addingTimeInterval(-60))
			#expect(try PaletteRanker.rank(ctx("https://docs.example.com/guide", prev: prev)).first?.kind == .openURL(#require(URL(string: "https://docs.example.com/guide"))))
		}

		@Test func `View History command appears only in main non-private windows`() {
			#expect(PaletteRanker.rank(PaletteContext(mode: .newTab, query: "history", searchEngine: .google, allowHistory: true)).first?.kind == .command(CommandRegistry.showHistory))
			#expect(!PaletteRanker.rank(PaletteContext(mode: .openLocation, query: "history", searchEngine: .google, allowHistory: false)).contains { $0.kind == .command(CommandRegistry.showHistory) })
			#expect(!PaletteRanker.rank(PaletteContext(mode: .newTab, query: "history", searchEngine: .google, isPrivate: true, allowHistory: true)).contains { $0.kind == .command(CommandRegistry.showHistory) })
			#expect(PaletteRanker.rank(PaletteContext(mode: .command, query: "history", searchEngine: .google, commands: CommandRegistry.paletteCommands(isPrivate: false))).filter { $0.kind == .command(CommandRegistry.showHistory) }.count == 1)
		}

		@Test func `External app scheme ranks at row 0 without preconnect or selection key`() throws {
			let pgURL = try #require(URLResolver.externalSchemeURL(for: "postgres://user:secret@db.example.com:5432/app"))
			var ctx = PaletteContext(mode: .openLocation, query: pgURL.absoluteString, searchEngine: .google)
			ctx.externalAppTarget = (pgURL, "TablePlus")
			let items = PaletteRanker.rank(ctx, limit: 5)
			#expect(items.count == 1)
			let first = try #require(items.first)
			#expect(first.kind == .openExternalApp(pgURL) && first.preconnectURL == nil && first.kind.targetKey(searchEngineID: "google") == nil)
		}

		@Test(arguments: [
			("host:www.GitHub.com swift", HistorySearchFilter(host: "github.com", text: "swift"), true),
			("swift host:docs.github.com", HistorySearchFilter(host: "docs.github.com", text: "swift"), true),
			("host:", HistorySearchFilter(host: nil, text: ""), true),
			("github.com", HistorySearchFilter(host: nil, text: "github.com"), false),
		])
		func `HistorySearchFilter parses host tokens, normalizes www, and formats prefixes`(raw: String, expected: HistorySearchFilter, hasToken: Bool) {
			expectNoDifference(HistorySearchFilter.parse(raw), expected)
			#expect(HistorySearchFilter.hasHostToken(in: raw) == hasToken)
			#expect(HistorySearchFilter.addingHost("www.github.com", to: "") == "host:github.com ")
			#expect(HistorySearchFilter.addingHost("github.com", to: "swift") == "host:github.com swift")
		}
	}
}

extension CoreSuite.Store {
	@Suite("Command Palette Store & HistoryBrowserModel")
	@MainActor
	struct CommandPaletteStoreTests {
		@Test func `Typed visits, selection memory, and activation vs navigation timestamps persist independently`() throws {
			let clock = LockIsolated(testBaseDate)
			try withDependencies {
				$0.date = .init { clock.value }
			} operation: {
				let store = BrowserStore()
				let profileID = try #require(store.activeProfile?.id)
				let space = try #require(store.activeSpace)

				let guideURL = URL(string: "https://docs.example.com/guide")!
				let guideTab = try #require(store.openTab(url: guideURL, title: "Guide", in: space.id, select: true))
				clock.setValue(testBaseDate.addingTimeInterval(30))
				let savedTab = try #require(store.openTab(url: URL(string: "https://check.example.com/release")!, title: "Checklist", kind: .pinned, in: space.id, select: false))
				#expect(store.tabs[id: savedTab.id]?.lastActivatedAt == nil && store.tabs[id: savedTab.id]?.lastNavigatedAt == nil)

				let navTime = testBaseDate.addingTimeInterval(60)
				clock.setValue(navTime)
				store.recordNavigation(tabID: guideTab.id, url: guideURL, title: "Guide", recordHistory: true)
				#expect(store.tabs[id: guideTab.id]?.lastNavigatedAt == navTime && store.tabs[id: guideTab.id]?.lastActivatedAt == testBaseDate)

				// Typed visit bumps typedCount without polluting mostVisited, and skips external schemes.
				let typedURL = URL(string: "https://docs.example.com/api")!
				store.recordTypedVisit(url: typedURL, profileID: profileID)
				store.recordTypedVisit(url: URL(string: "postgres://user:secret@db.example.com:5432/app")!, profileID: profileID)
				let visit = try store.database?.read { try HistoryVisit.where { $0.profileID.eq(profileID) && $0.url.eq(typedURL.absoluteString) }.fetchOne($0) }
				#expect(visit?.typedCount == 1 && visit?.visitCount == 0)
				#expect(!store.mostVisitedHistory(profileID: profileID).contains { $0.url == typedURL.absoluteString })
				#expect(store.searchHistory("postgres", profileID: profileID).isEmpty)

				store.recordPaletteSelection(query: "rel", targetKey: "tab:\(savedTab.id.uuidString)", profileID: profileID)
				#expect(store.paletteQueryData(for: "rel", profileID: profileID).selection?.targetKey == "tab:\(savedTab.id.uuidString)")
				store.clearHistory(for: profileID)
				#expect(store.paletteQueryData(for: "rel", profileID: profileID).selection == nil)
			}
		}

		@Test func `HistoryBrowserModel filters by host, supports checkmark multi-select, and deletes visits`() throws {
			let clock = LockIsolated(testBaseDate)
			try withDependencies {
				$0.date = .init { clock.value }
			} operation: {
				let store = BrowserStore()
				let profileID = try #require(store.activeProfile?.id)
				let tab = try #require(store.openTab(url: URL(string: "https://example.com")!))

				let (lookalike, ghSwift, ghDocs, pfVideo) = (
					URL(string: "https://notgithub.com/swift")!,
					URL(string: "https://github.com/apple/swift")!,
					URL(string: "https://docs.github.com/en/actions")!,
					URL(string: "https://pointfree.co/episodes/1")!
				)
				for (offset, url, title) in [
					(-3600.0, lookalike, "Not GitHub Swift"),
					(-1800.0, ghSwift, "Apple Swift"),
					(-600.0, ghDocs, "GitHub Actions"),
					(0.0, pfVideo, "Point-Free Episode"),
				] {
					clock.setValue(testBaseDate.addingTimeInterval(offset))
					store.recordNavigation(tabID: tab.id, url: url, title: title, recordHistory: true)
				}

				let model = HistoryBrowserModel()
				var opened: [[URL]] = []
				var rewrittenQuery: String?
				model.onOpenURLs = { opened.append($0) }
				model.onQueryRewrite = { rewrittenQuery = $0; model.reload(rawQuery: $0, preserveSelection: false) }
				model.reset(store: store, profileID: profileID)

				model.moveSelection(delta: 1)
				model.activateSelected()
				expectNoDifference(opened, [[ghDocs]])

				// filterBySite matches subdomains while excluding lookalikes, and combines with text query.
				model.filterBySite("www.github.com")
				expectNoDifference(rewrittenQuery, "host:github.com ")
				expectNoDifference(model.visits.map(\.url), [ghDocs.absoluteString, ghSwift.absoluteString])
				model.reload(rawQuery: "host:github.com swift", preserveSelection: false)
				expectNoDifference(model.visits.map(\.url), [ghSwift.absoluteString])
				model.reload(rawQuery: "", preserveSelection: false)

				// Once >= 1 visit is checked, click & activate toggle checkmarks instead of opening.
				opened.removeAll()
				let visits = model.visits
				model.toggleCheck(visits[0].id)
				model.clickRow(visits[2])
				#expect(opened.isEmpty)
				expectNoDifference(model.checkedIDs, [visits[0].id, visits[2].id])
				model.moveSelection(delta: 1); model.activateSelected()
				expectNoDifference(model.checkedIDs, [visits[0].id, visits[1].id, visits[2].id])
				model.activateSelected()
				expectNoDifference(model.checkedIDs, [visits[0].id, visits[2].id])

				model.openChecked()
				expectNoDifference(opened, [[pfVideo, ghSwift]])
				model.toggleCheck(visits[3].id)
				model.deleteChecked()
				expectNoDifference(model.visits.map(\.url), [ghDocs.absoluteString])
				model.deleteVisit(model.visits[0].id)
				#expect(model.visits.isEmpty)
			}
		}
	}
}
