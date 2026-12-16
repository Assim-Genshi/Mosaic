import WebKit
import Foundation
import SQLiteData
import Dependencies
import Synchronization

struct ArcProfile: Identifiable, Equatable, Sendable {
	let id: String
	let name: String
	let sidebar: ArcSidebarProfile
	let historyURL: URL?
	let cookiesURL: URL?
	let faviconsURL: URL?

	var favorites: [ArcTab] { sidebar.favorites }
	var spaces: [ArcSpace] { sidebar.spaces }

	var hasSidebarData: Bool {
		!favorites.isEmpty || !spaces.isEmpty
	}

	var hasHistory: Bool {
		historyURL != nil
	}

	var hasCookies: Bool {
		cookiesURL != nil
	}

	var tabHosts: Set<String> {
		var urls = favorites.map(\.url)
		for space in spaces {
			urls.append(contentsOf: ArcSidebar.flattenTabs(space.pinnedItems).map(\.url))
			urls.append(contentsOf: space.todayTabs.map(\.url))
		}
		return Set(urls.compactMap { URL(string: $0)?.normalizedHost })
	}
}

enum ArcImportOutcome: Equatable, Sendable {
	case noData
	case imported(cookiesSkipped: Bool)
}

enum ArcImporter: Sendable {
	private static let maxRecentHistoryFaviconHosts = 500
	private static let ignoredProfileDirs: Set<String> = ["guest profile", "system profile"]

	static var defaultRootURL: URL {
		URL.applicationSupportDirectory.appending(path: "Arc", directoryHint: .isDirectory)
	}

	static func discover(at rootURL: URL = defaultRootURL) -> [ArcProfile] {
		let fm = FileManager.default
		let userData = rootURL.appending(path: "User Data", directoryHint: .isDirectory)
		guard fm.fileExists(atPath: rootURL.path(percentEncoded: false)) else { return [] }

		let localStateNames = readLocalStateNames(in: userData)
		let sidebarURL = rootURL.appending(path: "StorableSidebar.json", directoryHint: .notDirectory)
		let sidebarProfiles = (try? Data(contentsOf: sidebarURL)).flatMap { try? ArcSidebar.parse($0) } ?? []
		let sidebarByID = Dictionary(uniqueKeysWithValues: sidebarProfiles.map { ($0.id, $0) })

		var orderedIDs = sidebarProfiles.map(\.id)
		var seen = Set(orderedIDs)
		var diskDirs = Set(localStateNames.keys.filter { !ignoredProfileDirs.contains($0.lowercased()) })
		if let entries = try? fm.contentsOfDirectory(atPath: userData.path(percentEncoded: false)) {
			for name in entries where name == ArcSidebar.defaultProfileID || name.hasPrefix("Profile ") {
				diskDirs.insert(name)
			}
		}
		for dir in diskDirs.sorted(using: .localizedStandard) where seen.insert(dir).inserted {
			orderedIDs.append(dir)
		}
		if let idx = orderedIDs.firstIndex(of: ArcSidebar.defaultProfileID), idx > 0 {
			orderedIDs.remove(at: idx)
			orderedIDs.insert(ArcSidebar.defaultProfileID, at: 0)
		}

		func existingFile(_ url: URL) -> URL? {
			fm.fileExists(atPath: url.path(percentEncoded: false)) ? url : nil
		}

		return orderedIDs.compactMap { id in
			let sidebar = sidebarByID[id] ?? ArcSidebarProfile(id: id)
			let dir = userData.appending(path: id, directoryHint: .isDirectory)
			let profile = ArcProfile(
				id: id,
				name: normalizedProfileName(for: id, localStateNames: localStateNames),
				sidebar: sidebar,
				historyURL: existingFile(dir.appending(path: "History", directoryHint: .notDirectory)),
				cookiesURL: existingFile(dir.appending(path: "Network/Cookies", directoryHint: .notDirectory))
					?? existingFile(dir.appending(path: "Cookies", directoryHint: .notDirectory)),
				faviconsURL: existingFile(dir.appending(path: "Favicons", directoryHint: .notDirectory))
			)
			return (profile.hasSidebarData || profile.hasHistory || profile.hasCookies) ? profile : nil
		}
	}

	@concurrent
	@discardableResult
	static func importAll(
		from rootURL: URL = defaultRootURL,
		into store: BrowserStore,
		faviconCache: FaviconCache? = nil,
		keychainProvider: @escaping @Sendable (String) -> String? = ChromiumCrypto.fetchKeychainPassword,
		setCookies: @escaping @MainActor (Profile.ID, [HTTPCookie]) async -> Void
	) async throws -> ArcImportOutcome {
		guard let database = await MainActor.run(body: { store.database }) else { return .noData }
		let profiles = discover(at: rootURL)
		guard !profiles.isEmpty else { return .noData }
		try Task.checkCancellation()

		@Dependency(\.uuid) var uuid
		@Dependency(\.date.now) var importTime

		// 1. Unlock Keychain once up front before writing anything to Mosaic.
		var cookieKey: Data?
		var cookiesSkipped = false
		if profiles.contains(where: \.hasCookies) {
			cookieKey = keychainProvider(ChromiumCrypto.arcKeychainService).flatMap(ChromiumCrypto.deriveKey(password:))
			cookiesSkipped = cookieKey == nil
		}
		try Task.checkCancellation()

		// 2. Assign target profile IDs in memory and inject Cookies before committing spaces/tabs.
		let seededProfileID = await MainActor.run { store.isPristineSeeded ? store.profiles.first?.id : nil }
		let profileMap: [String: Profile.ID] = Dictionary(uniqueKeysWithValues: profiles.enumerated().map { index, profile in
			(profile.id, (index == 0 ? seededProfileID : nil) ?? uuid())
		})

		if let cookieKey {
			for profile in profiles {
				try Task.checkCancellation()
				guard let targetProfileID = profileMap[profile.id], let cookiesURL = profile.cookiesURL else { continue }
				do {
					try await ChromiumSQLite.streamCookies(from: cookiesURL, key: cookieKey, now: importTime) { batch in
						await setCookies(targetProfileID, batch)
					}
				} catch is CancellationError {
					throw CancellationError()
				} catch {
					cookiesSkipped = true
				}
			}
		}
		try Task.checkCancellation()

		// 3. Seed & warm tab Favicons before committing spaces/tabs so sidebar rows render with icons immediately.
		var seededHosts: Set<String> = []
		try await seedFavicons(for: profiles, excluding: &seededHosts, cache: faviconCache, warmMemory: true) { $0.tabHosts }

		// 4. Build structural records and commit atomically on BrowserStore (single DB transaction + in-memory sync).
		let structure = buildStructure(profiles, profileMap: profileMap, reusedProfileID: seededProfileID, uuid: uuid, now: importTime)
		try await MainActor.run {
			try store.commitImport(
				reusedProfile: structure.reusedProfile,
				replaceSeededSpace: structure.replaceSeededSpace,
				profiles: structure.profiles,
				spaces: structure.spaces,
				folders: structure.folders,
				tabs: structure.tabs,
				selectingSpaceID: structure.firstSpaceID
			)
		}

		// 5. Stream History in bounded chunks via a temp table, tracking recent hosts for remaining favicon seeding.
		var recentHostsByProfile: [String: Set<String>] = [:]
		for profile in profiles {
			try Task.checkCancellation()
			guard let targetProfileID = profileMap[profile.id], let historyURL = profile.historyURL else { continue }
			let latestByHost = Mutex<[String: Date]>([:])
			do {
				try await ChromiumSQLite.streamHistory(from: historyURL, profileID: targetProfileID) { batch in
					try await commitHistoryBatch(batch, in: database)
					latestByHost.withLock { seen in
						for visit in batch {
							if let existing = seen[visit.host], existing >= visit.visitedAt { continue }
							seen[visit.host] = visit.visitedAt
						}
					}
				}
			} catch is CancellationError {
				throw CancellationError()
			} catch {
				// Keep importing remaining profiles/data if one History DB is unreadable.
			}
			let topHosts = latestByHost.withLock { dict in
				dict.sorted { $0.value > $1.value }.prefix(maxRecentHistoryFaviconHosts).map(\.key)
			}
			if !topHosts.isEmpty {
				recentHostsByProfile[profile.id] = Set(topHosts)
			}
		}

		// 6. Seed remaining Favicons for recent history hosts (disk-only).
		try await seedFavicons(for: profiles, excluding: &seededHosts, cache: faviconCache, warmMemory: false) {
			recentHostsByProfile[$0.id] ?? []
		}

		return .imported(cookiesSkipped: cookiesSkipped)
	}

	// MARK: - Helpers

	private static func seedFavicons(
		for profiles: [ArcProfile],
		excluding seededHosts: inout Set<String>,
		cache faviconCache: FaviconCache?,
		warmMemory: Bool,
		wantedHosts: (ArcProfile) -> Set<String>
	) async throws {
		var pendingIcons: [(host: String, data: Data)] = []
		for profile in profiles {
			try Task.checkCancellation()
			guard let faviconsURL = profile.faviconsURL else { continue }
			let wanted = wantedHosts(profile).subtracting(seededHosts)
			guard !wanted.isEmpty else { continue }
			let icons = (try? await ChromiumSQLite.readFavicons(from: faviconsURL, matchingHosts: wanted)) ?? []
			for icon in icons where seededHosts.insert(icon.host).inserted {
				pendingIcons.append(icon)
			}
		}
		try Task.checkCancellation()
		if !pendingIcons.isEmpty {
			let cache = await MainActor.run { faviconCache ?? .shared }
			await cache.seedMissing(pendingIcons, warmMemory: warmMemory)
		}
	}

	static func normalizedProfileName(for directory: String, localStateNames: [String: String]) -> String {
		let raw = localStateNames[directory]?.nonEmptyTrimmed
		if directory == ArcSidebar.defaultProfileID {
			guard let raw, !["default", "person 1", "profile 1"].contains(raw.lowercased()) else { return "Personal" }
			return raw
		}
		return raw ?? directory
	}

	private static func readLocalStateNames(in userDataURL: URL) -> [String: String] {
		let url = userDataURL.appending(path: "Local State", directoryHint: .notDirectory)
		guard let data = try? Data(contentsOf: url),
		      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let infoCache = (root["profile"] as? [String: Any])?["info_cache"] as? [String: Any]
		else { return [:] }
		return infoCache.reduce(into: [:]) { out, entry in
			if let name = ((entry.value as? [String: Any])?["name"] as? String)?.nonEmptyTrimmed {
				out[entry.key] = name
			}
		}
	}

	private struct BuiltStructure: Sendable {
		var reusedProfile: (id: Profile.ID, name: String)?
		var replaceSeededSpace = false
		var profiles: [Profile] = []
		var spaces: [Space] = []
		var folders: [Folder] = []
		var tabs: [TabRecord] = []
		var firstSpaceID: Space.ID?
	}

	private static func buildStructure(
		_ profiles: [ArcProfile],
		profileMap: [String: Profile.ID],
		reusedProfileID: Profile.ID?,
		uuid: UUIDGenerator,
		now: Date
	) -> BuiltStructure {
		var result = BuiltStructure()
		for (index, profile) in profiles.enumerated() {
			guard let profileID = profileMap[profile.id] else { continue }
			if index == 0, let reusedProfileID, profileID == reusedProfileID {
				result.reusedProfile = (reusedProfileID, profile.name)
				result.replaceSeededSpace = !profile.spaces.isEmpty
			} else {
				result.profiles.append(Profile(id: profileID, name: profile.name, createdAt: now))
			}

			func appendTab(_ tab: ArcTab, kind: TabKind, spaceID: Space.ID?, folderID: Folder.ID?, order: Int) {
				result.tabs.append(
					TabRecord(
						id: uuid(), profileID: profileID, spaceID: spaceID, folderID: folderID,
						kind: kind, title: tab.title, url: tab.url,
						pinnedURL: (kind == .favorite || kind == .pinned) ? tab.url : nil,
						sortOrder: order, createdAt: now, customTitle: tab.customTitle
					)
				)
			}

			var seenFavoriteURLs: Set<String> = []
			var favoriteOrder = 0
			for fav in profile.favorites where seenFavoriteURLs.insert(fav.url).inserted {
				appendTab(fav, kind: .favorite, spaceID: nil, folderID: nil, order: favoriteOrder)
				favoriteOrder += 1
			}

			for importedSpace in profile.spaces {
				let spaceID = uuid()
				result.spaces.append(
					Space(
						id: spaceID, profileID: profileID, name: importedSpace.name, iconName: importedSpace.iconName,
						tintHex: importedSpace.theme.tintHex, accentHex: importedSpace.theme.accentHex,
						gradientHexes: importedSpace.theme.encodedGradientHexes
					)
				)
				result.firstSpaceID = result.firstSpaceID ?? spaceID

				func appendItems(_ items: [ArcSidebarItem], parentFolderID: Folder.ID?) {
					var (folderOrder, tabOrder) = (0, 0)
					for item in items {
						switch item {
							case let .folder(name, children):
								let folderID = uuid()
								result.folders.append(
									Folder(id: folderID, spaceID: spaceID, parentFolderID: parentFolderID, name: name, isExpanded: true, sortOrder: folderOrder)
								)
								folderOrder += 1
								appendItems(children, parentFolderID: folderID)
							case let .tab(tab):
								appendTab(tab, kind: .pinned, spaceID: spaceID, folderID: parentFolderID, order: tabOrder)
								tabOrder += 1
						}
					}
				}
				appendItems(importedSpace.pinnedItems, parentFolderID: nil)

				for (idx, tab) in importedSpace.todayTabs.enumerated() {
					appendTab(tab, kind: .today, spaceID: spaceID, folderID: nil, order: idx)
				}
			}
		}
		return result
	}

	private static func commitHistoryBatch(_ batch: [HistoryVisit], in database: any DatabaseWriter) async throws {
		guard !batch.isEmpty else { return }
		try await database.write { db in
			try db.execute(sql: """
				-- bulk
				CREATE TEMP TABLE IF NOT EXISTS "_arcHistoryBatch" (
				  "id" TEXT NOT NULL,
				  "profileID" TEXT NOT NULL,
				  "url" TEXT NOT NULL,
				  "title" TEXT NOT NULL,
				  "host" TEXT NOT NULL,
				  "visitedAt" TEXT NOT NULL,
				  "visitCount" INTEGER NOT NULL,
				  "typedCount" INTEGER NOT NULL
				);
				DELETE FROM "_arcHistoryBatch";
				""")
			let stage = try db.makeStatement(sql: """
				-- bulk
				INSERT INTO "_arcHistoryBatch"
				VALUES (?, ?, ?, ?, ?, strftime('%Y-%m-%d %H:%M:%f', ?, 'unixepoch'), ?, ?)
				""")
			for visit in batch {
				try stage.execute(arguments: [
					visit.id.uuidString.lowercased(),
					visit.profileID.uuidString.lowercased(),
					visit.url,
					visit.title,
					visit.host,
					max(0, visit.visitedAt.timeIntervalSince1970),
					visit.visitCount,
					visit.typedCount,
				])
			}
			try db.execute(sql: """
				-- bulk
				INSERT INTO "historyVisits" ("id", "profileID", "url", "title", "host", "visitedAt", "visitCount", "typedCount")
				SELECT "id", "profileID", "url", "title", "host", "visitedAt", "visitCount", "typedCount"
				FROM "_arcHistoryBatch"
				WHERE true
				ON CONFLICT("profileID", "url") DO UPDATE SET
				  "title" = CASE WHEN excluded."visitedAt" >= "historyVisits"."visitedAt" AND excluded."title" != '' THEN excluded."title" ELSE "historyVisits"."title" END,
				  "visitedAt" = MAX("historyVisits"."visitedAt", excluded."visitedAt"),
				  "visitCount" = MAX("historyVisits"."visitCount", excluded."visitCount"),
				  "typedCount" = MAX("historyVisits"."typedCount", excluded."typedCount");
				DROP TABLE "_arcHistoryBatch";
				""")
		}
	}
}
