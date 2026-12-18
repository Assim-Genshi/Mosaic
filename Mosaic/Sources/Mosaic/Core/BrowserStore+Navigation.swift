import Foundation
import SQLiteData

extension BrowserStore {
	func selectTab(_ tabID: TabRecord.ID) {
		guard var tab = tabs[id: tabID] else { return }
		if let spaceID = tab.spaceID {
			if spaceID != activeSpaceID {
				setActiveSpaceID(spaceID)
			}
		} else if activeSpace?.profileID != tab.profileID, let target = spaces.first(where: { $0.profileID == tab.profileID }) {
			setActiveSpaceID(target.id)
		}
		activeTabID = tabID
		let timestamp = now
		let activatedChanged = tab.lastActivatedAt != timestamp
		if activatedChanged {
			tab.lastActivatedAt = timestamp
			tabs[id: tabID] = tab
		}
		let persistActivation = activatedChanged && tab.kind != .agent
		let spaceToUpdate = tab.kind != .agent ? activeSpaceID.flatMap { spaces[id: $0]?.activeTabID != tabID ? $0 : nil } : nil
		if let spaceToUpdate {
			spaces[id: spaceToUpdate]?.activeTabID = tabID
		}
		guard persistActivation || spaceToUpdate != nil else { return }
		writeDB { db in
			if persistActivation {
				try TabRecord.find(tabID).update { $0.lastActivatedAt = #bind(timestamp) }.execute(db)
			}
			if let spaceToUpdate {
				try Space.find(spaceToUpdate).update { $0.activeTabID = #bind(tabID) }.execute(db)
			}
		}
	}

	func selectAdjacentTab(delta: Int) {
		guard let spaceID = activeSpaceID else { return }
		let list = orderedNavigableTabs(in: spaceID)
		guard !list.isEmpty else { return }
		let next = activeTabID.flatMap { id in list.firstIndex { $0.id == id } }.map { ($0 + delta + list.count) % list.count } ?? 0
		selectTab(list[next].id)
	}

	@discardableResult
	func openTab(
		url: URL, title: String? = nil, kind: TabKind = .today,
		in spaceID: Space.ID? = nil, folderID: Folder.ID? = nil,
		insertAfter afterTabID: TabRecord.ID? = nil,
		select: Bool = true
	) -> TabRecord? {
		guard let space = resolvedSpace(for: spaceID) else { return nil }
		let shouldSelect = select && kind != .agent
		let timestamp = now
		var list = siblings(for: kind, profileID: space.profileID, spaceID: space.id, folderID: folderID)
		let afterIndex = afterTabID.flatMap { id in list.firstIndex { $0.id == id } }
		let sortOrder = afterIndex.map { $0 + 1 }
			?? (kind == .today ? (list.first.map { $0.sortOrder - 1 } ?? 0) : nextSortOrder(in: list.map(\.sortOrder)))
		let tab = TabRecord(
			id: uuid(), profileID: space.profileID,
			spaceID: kind == .favorite ? nil : space.id,
			folderID: kind == .pinned ? folderID : nil,
			kind: kind, title: URLResolver.resolvedTitle(title, for: url),
			url: url.absoluteString, pinnedURL: (kind == .pinned || kind == .favorite) ? url.absoluteString : nil,
			sortOrder: sortOrder,
			createdAt: timestamp, lastActivatedAt: shouldSelect ? timestamp : nil
		)
		if let afterIndex {
			list.insert(tab, at: afterIndex + 1)
			return insertTab(tab, in: space.id, select: shouldSelect, orderedSiblings: list)
		}
		return insertTab(tab, in: space.id, select: shouldSelect)
	}

	private func insertTab(_ tab: TabRecord, in spaceID: Space.ID, select: Bool, orderedSiblings: [TabRecord]? = nil) -> TabRecord {
		let batch = orderedSiblings.map { Self.assignSortOrder($0) } ?? [tab]
		saveTabs(batch, spaceActiveTabs: select ? [(spaceID, tab.id)] : [])
		if select {
			setActiveSpaceID(spaceID); activeTabID = tab.id
		}
		return tabs[id: tab.id] ?? tab
	}

	@discardableResult
	func closeTab(_ tabID: TabRecord.ID, forceDelete: Bool = false) -> TabCloseOutcome {
		guard let tab = tabs[id: tabID] else { return .none }
		if !forceDelete, tab.kind == .pinned || tab.kind == .favorite {
			if let pinnedStr = tab.pinnedURL, pinnedStr != tab.url {
				updateTab(tabID) {
					$0.url = pinnedStr
					$0.title = URL(string: pinnedStr).map { URLResolver.resolvedTitle(nil, for: $0) } ?? $0.title
				}
			}
			setSleepState(.hibernated, for: tabID, deactivateIfActive: true)
			return .sleepPinned(tabID: tabID, nextActiveTabID: activeTabID)
		}
		_ = removeTabs([tab], pushUndo: tab.kind != .agent, in: activeSpaceID, anchorID: tabID)
		return .closed(tabID: tabID, nextActiveTabID: activeTabID)
	}

	@discardableResult
	func clearToday(in spaceID: Space.ID? = nil) -> [UUID] {
		guard let targetSpaceID = spaceID ?? activeSpaceID else { return [] }
		return removeTabs(todayTabs(in: targetSpaceID), pushUndo: true, in: targetSpaceID)
	}

	@discardableResult
	func archiveTab(_ tabID: TabRecord.ID) -> [UUID] {
		guard let tab = tabs[id: tabID] else { return [] }
		return removeTabs([tab], pushUndo: true, in: tab.spaceID ?? activeSpaceID)
	}

	func tabsBelow(_ tabID: TabRecord.ID) -> [TabRecord] {
		guard let tab = tabs[id: tabID], tab.kind != .favorite, let spaceID = tab.spaceID else { return [] }
		let list = siblings(for: tab.kind, profileID: tab.profileID, spaceID: spaceID, folderID: tab.folderID)
		guard let index = list.firstIndex(where: { $0.id == tabID }), index + 1 < list.count else { return [] }
		return Array(list[(index + 1)...])
	}

	@discardableResult
	func archiveTabsBelow(_ tabID: TabRecord.ID) -> [UUID] {
		removeTabs(tabsBelow(tabID), pushUndo: true, in: tabs[id: tabID]?.spaceID ?? activeSpaceID)
	}

	func renameTab(_ tabID: TabRecord.ID, customTitle: String) {
		updateTab(tabID) { $0.customTitle = customTitle.nonEmptyTrimmed }
	}

	func setMuted(_ tabID: TabRecord.ID, isMuted: Bool) {
		updateTab(tabID) { $0.isMuted = isMuted }
	}

	@discardableResult
	func duplicateTab(_ tabID: TabRecord.ID, select: Bool = true) -> TabRecord? {
		guard let tab = tabs[id: tabID], let space = resolvedSpace(for: tab.spaceID) else { return nil }
		let targetKind: TabKind = (tab.kind == .favorite || tab.kind == .agent) ? .today : tab.kind
		let targetFolderID = targetKind == .pinned ? tab.folderID : nil
		var list = siblings(for: targetKind, profileID: space.profileID, spaceID: space.id, folderID: targetFolderID)
		let insertIndex = list.firstIndex { $0.id == tabID }.map { $0 + 1 } ?? list.count
		let timestamp = now
		let duplicate = TabRecord(
			id: uuid(), profileID: space.profileID, spaceID: space.id, folderID: targetFolderID,
			kind: targetKind, title: tab.title, url: tab.url,
			pinnedURL: (targetKind == .pinned || targetKind == .favorite) ? (tab.pinnedURL ?? tab.url) : nil,
			sortOrder: insertIndex, createdAt: timestamp, lastActivatedAt: select ? timestamp : nil, customTitle: tab.customTitle
		)
		list.insert(duplicate, at: insertIndex)
		return insertTab(duplicate, in: space.id, select: select, orderedSiblings: list)
	}

	@discardableResult
	func promoteAgentTab(_ tabID: TabRecord.ID) -> TabRecord? {
		guard var tab = tabs[id: tabID], tab.kind == .agent,
		      let space = resolvedSpace(for: tab.spaceID) else { return nil }
		tab.kind = .today
		tab.profileID = space.profileID
		tab.spaceID = space.id
		tab.folderID = nil
		tab.pinnedURL = nil
		tab.sortOrder = nextSortOrder(in: todayTabs(in: space.id).map(\.sortOrder))
		clearAgentActivity(tabID: tabID)
		let spaceUpdates: [(Space.ID, UUID?)] = activeTabID == tabID ? [(space.id, tabID)] : []
		saveTabs([tab], spaceActiveTabs: spaceUpdates)
		return tabs[id: tabID] ?? tab
	}

	@discardableResult
	func moveTabToSpace(_ tabID: TabRecord.ID, spaceID targetSpaceID: Space.ID, select: Bool = true) -> Bool {
		guard let tab = tabs[id: tabID], let targetSpace = spaces[id: targetSpaceID], tab.spaceID != targetSpaceID else { return false }
		let oldProfileID = tab.profileID
		let profileChanged = oldProfileID != targetSpace.profileID
		let oldSpaceID = tab.spaceID ?? activeSpaceID
		let fallback = oldSpaceID != targetSpaceID ? computeActiveTabReplacement(removing: [tabID], anchorID: tabID) : (shouldReplace: false, nextID: activeTabID)

		var spaceUpdates = spaceActiveTabUpdates(removing: [tabID], targetSpaceID: oldSpaceID, fallback: fallback, excludingSpaceID: targetSpaceID)
		spaceUpdates.append((targetSpaceID, tabID))

		let reordered = reorderedMoveTabs(
			tabID, toKind: tab.kind == .favorite ? .today : tab.kind,
			profileID: targetSpace.profileID, spaceID: targetSpaceID, folderID: nil, at: .max,
			lastActivatedAt: select ? now : nil
		)
		saveTabs(reordered, spaceActiveTabs: spaceUpdates)

		if select {
			if targetSpaceID != activeSpaceID {
				setActiveSpaceID(targetSpaceID)
			}
			activeTabID = tabID
		}
		if profileChanged {
			clearTransientState(for: [tabID])
			onTabsInvalidated?([(tabID, oldProfileID)])
		}
		return profileChanged
	}

	@discardableResult
	func undoLastClose() -> [TabRecord] {
		while let batch = undoStack.popLast() {
			let timestamp = now
			var normalized: [TabRecord] = batch.compactMap { original in
				guard tabs[id: original.id] == nil else { return nil }
				var tab = original
				if let spaceID = tab.spaceID {
					guard let space = spaces[id: spaceID] else { return nil }
					tab.profileID = space.profileID
				} else if profiles[id: tab.profileID] == nil {
					return nil
				}
				if let folderID = tab.folderID, folders[id: folderID] == nil {
					tab.folderID = nil
				}
				tab.createdAt = timestamp
				return tab
			}
			guard !normalized.isEmpty else { continue }
			normalized[normalized.count - 1].lastActivatedAt = timestamp
			let target = normalized[normalized.count - 1]
			let selectSpaceID = target.spaceID
				?? (activeSpace?.profileID == target.profileID ? activeSpaceID : spaces.first { $0.profileID == target.profileID }?.id)
			saveTabs(normalized, spaceActiveTabs: selectSpaceID.map { [($0, target.id)] } ?? [])
			let restored = normalized.compactMap { tabs[id: $0.id] }
			if let last = restored.last {
				if let selectSpaceID, selectSpaceID != activeSpaceID {
					setActiveSpaceID(selectSpaceID)
				}
				activeTabID = last.id
			}
			return restored
		}
		return []
	}

	func setTabKind(_ tabID: TabRecord.ID, kind: TabKind, folderID: Folder.ID? = nil) {
		guard let tab = tabs[id: tabID], let space = activeSpace else { return }
		let targetSpaceID = tab.spaceID ?? space.id
		let targetProfileID = kind == .favorite ? tab.profileID : (spaces[id: targetSpaceID]?.profileID ?? tab.profileID)
		saveTabs(reorderedMoveTabs(tabID, toKind: kind, profileID: targetProfileID, spaceID: targetSpaceID, folderID: folderID, at: .max))
	}

	func moveTab(_ tabID: TabRecord.ID, toKind kind: TabKind, spaceID: Space.ID, folderID: Folder.ID?, at index: Int) {
		guard let space = spaces[id: spaceID] else { return }
		saveTabs(reorderedMoveTabs(tabID, toKind: kind, profileID: space.profileID, spaceID: spaceID, folderID: folderID, at: index))
	}

	private func reorderedMoveTabs(
		_ tabID: TabRecord.ID, toKind kind: TabKind, profileID: Profile.ID,
		spaceID: Space.ID, folderID: Folder.ID?, at index: Int, lastActivatedAt: Date? = nil
	) -> [TabRecord] {
		guard var moving = tabs[id: tabID] else { return [] }
		moving.kind = kind
		moving.profileID = profileID
		moving.spaceID = kind == .favorite ? nil : spaceID
		moving.folderID = kind == .pinned ? folderID : nil
		moving.pinnedURL = (kind == .pinned || kind == .favorite) ? (moving.pinnedURL ?? moving.url) : nil
		if let lastActivatedAt {
			moving.lastActivatedAt = lastActivatedAt
		}

		var targetSiblings = siblings(for: kind, profileID: profileID, spaceID: spaceID, folderID: folderID)
		targetSiblings.removeAll { $0.id == tabID }
		targetSiblings.insert(moving, at: max(0, min(index, targetSiblings.count)))
		return Self.assignSortOrder(targetSiblings).filter { tabs[id: $0.id] != $0 }
	}

	// MARK: - Folders

	@discardableResult
	func createFolder(name: String, in spaceID: Space.ID? = nil, parentFolderID: Folder.ID? = nil) -> Folder? {
		guard let targetSpaceID = spaceID ?? activeSpaceID else { return nil }
		let folderSiblings = parentFolderID.map { childFolders(of: $0) } ?? rootFolders(in: targetSpaceID)
		let folder = Folder(
			id: uuid(), spaceID: targetSpaceID, parentFolderID: parentFolderID,
			name: name.nonEmptyTrimmed ?? "Folder", isExpanded: true,
			sortOrder: nextSortOrder(in: folderSiblings.map(\.sortOrder))
		)
		folders.append(folder)
		writeDB { try Folder.insert { folder }.execute($0) }
		return folder
	}

	func renameFolder(_ folderID: Folder.ID, name: String) {
		if let trimmed = name.nonEmptyTrimmed {
			updateFolder(folderID) { $0.name = trimmed }
		}
	}

	func setFolderExpanded(_ folderID: Folder.ID, isExpanded: Bool) {
		guard folders[id: folderID]?.isExpanded != isExpanded else { return }
		updateFolder(folderID) { $0.isExpanded = isExpanded }
	}

	func deleteFolder(_ folderID: Folder.ID) {
		guard folders[id: folderID] != nil else { return }
		var removed: Set<Folder.ID> = []
		var stack = [folderID]
		while let id = stack.popLast(), removed.insert(id).inserted {
			stack.append(contentsOf: childFolders(of: id).map(\.id))
		}
		folders.removeAll { removed.contains($0.id) }
		for i in tabs.indices where tabs[i].folderID.map(removed.contains) == true {
			tabs[i].folderID = nil
		}
		writeDB { try Folder.find(folderID).delete().execute($0) }
	}

	// MARK: - Navigation & History

	func recordNavigation(tabID: TabRecord.ID, url: URL, title: String?, recordHistory: Bool = true) {
		guard var tab = tabs[id: tabID] else { return }
		let urlString = url.absoluteString
		let explicitTitle = title?.nonEmptyTrimmed
		let fallbackTitle = URLResolver.displayHost(for: urlString)
		let host = url.normalizedHost ?? ""
		let timestamp = now
		let isAgent = tab.kind == .agent
		let shouldLogHistory = !isPrivate && !isAgent && recordHistory && url.isHTTPOrHTTPS && !host.isEmpty
		let makeID = uuid

		let sameURL = tab.url == urlString
		tab.url = urlString
		tab.title = explicitTitle ?? (sameURL ? tab.title : fallbackTitle)
		tab.lastNavigatedAt = timestamp
		tabs[id: tabID] = tab
		guard !isAgent else { return }
		writeDB { db in
			try TabRecord.upsert { tab }.execute(db)
			if shouldLogHistory {
				try HistoryVisit.record(
					in: db, id: makeID(), profileID: tab.profileID,
					url: urlString, title: explicitTitle, fallbackTitle: sameURL ? tab.title : fallbackTitle, host: host, at: timestamp, isTyped: false
				)
			}
		}
	}

	func updateTabTitle(_ tabID: TabRecord.ID, title: String) {
		guard var tab = tabs[id: tabID], let trimmed = title.nonEmptyTrimmed, tab.title != trimmed else { return }
		let isAgent = tab.kind == .agent
		let shouldUpdateHistory = !isPrivate && !isAgent && URL(string: tab.url)?.isHTTPOrHTTPS == true
		let (profileID, urlString) = (tab.profileID, tab.url)
		tab.title = trimmed
		tabs[id: tabID] = tab
		guard !isAgent else { return }
		writeDB { db in
			try TabRecord.find(tabID).update { $0.title = trimmed }.execute(db)
			if shouldUpdateHistory {
				try HistoryVisit
					.where { $0.profileID.eq(profileID) && $0.url.eq(urlString) && $0.title.neq(trimmed) }
					.update { $0.title = trimmed }
					.execute(db)
			}
		}
	}

	private func historyProfileID(_ overrideProfileID: Profile.ID?) -> Profile.ID? {
		isPrivate ? nil : (overrideProfileID ?? activeProfile?.id)
	}

	func recordTypedVisit(url: URL, profileID overrideProfileID: Profile.ID? = nil) {
		guard url.isHTTPOrHTTPS, let host = url.normalizedHost, !host.isEmpty,
		      let profileID = historyProfileID(overrideProfileID) else { return }
		let (urlString, fallbackTitle, timestamp, makeID) = (url.absoluteString, URLResolver.displayHost(for: url.absoluteString), now, uuid)
		writeDB {
			try HistoryVisit.record(
				in: $0, id: makeID(), profileID: profileID,
				url: urlString, title: nil, fallbackTitle: fallbackTitle, host: host, at: timestamp, isTyped: true
			)
		}
	}

	func mostVisitedHistory(limit: Int = 20, profileID overrideProfileID: Profile.ID? = nil) -> [HistoryVisit] {
		guard let profileID = historyProfileID(overrideProfileID) else { return [] }
		return readDB(default: []) { try HistoryVisit.fetchMostVisited(profileID: profileID, limit: limit, in: $0) }
	}

	func searchHistory(
		_ query: String, limit: Int = 20, profileID overrideProfileID: Profile.ID? = nil,
		hostFilter: String? = nil, orderByRecency: Bool = false
	) -> [HistoryVisit] {
		guard let profileID = historyProfileID(overrideProfileID) else { return [] }
		return readDB(default: []) {
			try HistoryVisit.fetchSearch(query, profileID: profileID, limit: limit, hostFilter: hostFilter, orderByRecency: orderByRecency, in: $0)
		}
	}

	func paletteQueryData(
		for query: String, limit: Int = 40, profileID overrideProfileID: Profile.ID? = nil, includeSelection: Bool = true
	) -> (history: [HistoryVisit], selection: PaletteSelection?) {
		let trimmed = query.trimmed
		guard !trimmed.isEmpty, let profileID = historyProfileID(overrideProfileID) else { return ([], nil) }
		let normalized = trimmed.lowercased()
		return readDB(default: ([], nil)) { db in
			let history = try HistoryVisit.fetchSearch(trimmed, profileID: profileID, limit: limit, in: db)
			let selection = includeSelection ? try PaletteSelection.find(PaletteSelection.ID(profileID: profileID, query: normalized)).fetchOne(db) : nil
			return (history, selection)
		}
	}

	func recordPaletteSelection(query: String, targetKey: String, profileID overrideProfileID: Profile.ID? = nil) {
		let normalized = query.trimmed.lowercased()
		guard !normalized.isEmpty, let profileID = historyProfileID(overrideProfileID) else { return }
		let selection = PaletteSelection(id: .init(profileID: profileID, query: normalized), targetKey: targetKey, selectedAt: now)
		writeDB { try PaletteSelection.upsert { selection }.execute($0) }
	}

	func deleteHistoryVisit(_ visitID: HistoryVisit.ID) {
		deleteHistoryVisits([visitID])
	}

	func deleteHistoryVisits(_ visitIDs: Set<HistoryVisit.ID>) {
		guard !visitIDs.isEmpty else { return }
		let ids = Array(visitIDs)
		writeDB { try HistoryVisit.where { $0.id.in(ids) }.delete().execute($0) }
	}

	func clearHistory(for profileID: Profile.ID) {
		writeDB { db in
			try HistoryVisit.where { $0.profileID.eq(profileID) }.delete().execute(db)
			try PaletteSelection.where { $0.id.profileID.eq(profileID) }.delete().execute(db)
		}
	}

	private static func assignSortOrder(_ tabs: [TabRecord]) -> [TabRecord] {
		tabs.enumerated().map { var copy = $1; copy.sortOrder = $0; return copy }
	}

	func computeActiveTabReplacement(removing removedIDs: Set<TabRecord.ID>, anchorID: TabRecord.ID? = nil) -> (shouldReplace: Bool, nextID: TabRecord.ID?) {
		guard let current = activeTabID, removedIDs.contains(current) else { return (false, activeTabID) }
		return (true, nextActiveTabID(excluding: removedIDs, anchorID: anchorID))
	}

	func nextActiveTabID(excluding excludedIDs: Set<TabRecord.ID>, anchorID: TabRecord.ID? = nil) -> TabRecord.ID? {
		guard let spaceID = activeSpaceID else { return nil }
		let list = orderedNavigableTabs(in: spaceID)
		let canFocus: (TabRecord) -> Bool = { !excludedIDs.contains($0.id) && self.isFallbackTab($0) }
		guard let anchor = anchorID ?? activeTabID, let index = list.firstIndex(where: { $0.id == anchor }) else {
			return list.first(where: canFocus)?.id
		}
		return list[(index + 1)...].first(where: canFocus)?.id ?? list[..<index].last(where: canFocus)?.id
	}
}

struct HistorySearchFilter: Equatable, Sendable {
	var host: String?
	var text: String

	static func parse(_ raw: String) -> Self {
		var host: String?
		var tokens: [String] = []
		for token in raw.split(whereSeparator: \.isWhitespace) {
			let lower = token.lowercased()
			if host == nil, lower.hasPrefix("host:") {
				let value = URLResolver.stripWWW(String(lower.dropFirst(5)))
				if !value.isEmpty {
					host = value
				}
			} else {
				tokens.append(String(token))
			}
		}
		return Self(host: host, text: tokens.joined(separator: " "))
	}

	static func hasHostToken(in raw: String) -> Bool {
		raw.split(whereSeparator: \.isWhitespace).contains { $0.lowercased().hasPrefix("host:") }
	}

	static func addingHost(_ host: String, to raw: String) -> String {
		let normalized = URLResolver.stripWWW(host.trimmed.lowercased())
		let trimmed = raw.trimmed
		return trimmed.isEmpty ? "host:\(normalized) " : "host:\(normalized) \(trimmed)"
	}
}

@Selection
private struct MatchedVisitRow {
	let visit: HistoryVisit
	let rowid: Int
}

extension HistoryVisit {
	private nonisolated static func visited(for profileID: Profile.ID, hostFilter: String? = nil) -> Where<HistoryVisit> {
		var query = HistoryVisit.where { $0.profileID.eq(profileID) && $0.visitCount.gt(0) }
		if let host = hostFilter?.nonEmptyTrimmed?.lowercased() {
			let subdomainPattern = "%.\(escapeLike(host))"
			query = query.where { $0.host.eq(host) || $0.host.like(subdomainPattern, escape: "\\") }
		}
		return query
	}

	nonisolated static func record(
		in db: Database, id: UUID, profileID: Profile.ID,
		url: String, title: String?, fallbackTitle: String, host: String, at timestamp: Date, isTyped: Bool
	) throws {
		let explicitTitle = title?.nonEmptyTrimmed
		try HistoryVisit.insert {
			HistoryVisit(
				id: id, profileID: profileID, url: url, title: explicitTitle ?? fallbackTitle, host: host,
				visitedAt: timestamp, visitCount: isTyped ? 0 : 1, typedCount: isTyped ? 1 : 0
			)
		} onConflict: {
			($0.profileID, $0.url)
		} doUpdate: {
			if isTyped {
				$0.typedCount += 1
			} else {
				if let explicitTitle {
					$0.title = explicitTitle
				}
				$0.visitedAt = timestamp
				$0.visitCount += 1
			}
		}.execute(db)
	}

	nonisolated static func fetchMostVisited(profileID: Profile.ID, limit: Int, in db: Database) throws -> [HistoryVisit] {
		guard limit > 0 else { return [] }
		return try visited(for: profileID).order { ($0.visitCount.desc(), $0.visitedAt.desc()) }.limit(limit).fetchAll(db)
	}

	nonisolated static func fetchSearch(
		_ query: String, profileID: Profile.ID, limit: Int,
		hostFilter: String? = nil, orderByRecency: Bool = false, in db: Database
	) throws -> [HistoryVisit] {
		guard limit > 0 else { return [] }
		let trimmed = query.trimmed
		let base = visited(for: profileID, hostFilter: hostFilter)
		guard !trimmed.isEmpty else {
			return try base.order { ($0.visitedAt.desc(), $0.visitCount.desc()) }.limit(limit).fetchAll(db)
		}

		var results: [HistoryVisit] = []
		var excludedRowIDs: [Int] = []
		let tokens = trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { "\"\($0)\"*" }
		if !tokens.isEmpty {
			let expr = tokens.joined(separator: " ")
			let hostClause: QueryFragment = if let host = hostFilter?.nonEmptyTrimmed?.lowercased() {
				" AND (\(HistoryVisit.host) = \(bind: host) OR \(HistoryVisit.host) LIKE \(bind: "%.\(escapeLike(host))") ESCAPE '\\')"
			} else {
				""
			}
			let orderFragment: QueryFragment = orderByRecency
				? "\(HistoryVisit.visitedAt) DESC, \(HistoryVisit.visitCount) DESC"
				: "\(HistoryVisit.visitCount) DESC, \(HistoryVisit.visitedAt) DESC"
			let rows = try #sql(
				"""
				SELECT \(HistoryVisit.columns), \(HistoryVisitFTS.rowid)
				FROM \(HistoryVisitFTS.self)
				CROSS JOIN \(HistoryVisit.self) ON \(HistoryVisit.self).rowid = \(HistoryVisitFTS.rowid)
				WHERE \(HistoryVisitFTS.self) MATCH \(bind: expr)
				  AND \(HistoryVisit.profileID) = \(bind: profileID)
				  AND \(HistoryVisit.visitCount) > 0\(hostClause)
				ORDER BY \(orderFragment)
				LIMIT \(bind: limit)
				""",
				as: MatchedVisitRow.self
			).fetchAll(db)
			results = rows.map(\.visit)
			excludedRowIDs = rows.map(\.rowid)
		}

		if results.count < limit {
			let subPattern = "%\(escapeLike(trimmed))%"
			let compact = trimmed.filter { !$0.isWhitespace }
			let useFuzzy = (2...24).contains(compact.count)
			let filterPattern = useFuzzy ? ("%" + compact.map { escapeLike(String($0)) }.joined(separator: "%") + "%") : subPattern
			var fallback = base.where { $0.url.like(filterPattern, escape: "\\") || $0.title.like(filterPattern, escape: "\\") }
			if !excludedRowIDs.isEmpty {
				fallback = fallback.where { $0.rowid.notIn(excludedRowIDs) }
			}
			var ordered = fallback.select { $0 }
			if useFuzzy {
				ordered = ordered.order {
					#sql("CASE WHEN \($0.url) LIKE \(bind: subPattern) ESCAPE '\\' OR \($0.title) LIKE \(bind: subPattern) ESCAPE '\\' THEN 0 ELSE 1 END", as: Int.self)
				}
			}
			ordered = orderByRecency
				? ordered.order { ($0.visitedAt.desc(), $0.visitCount.desc()) }
				: ordered.order { ($0.visitCount.desc(), $0.visitedAt.desc()) }
			try results.append(contentsOf: ordered.limit(limit - results.count).fetchAll(db))
		}
		if orderByRecency {
			results.sort { ($0.visitedAt, $0.visitCount) > ($1.visitedAt, $1.visitCount) }
		}
		return results
	}

	private nonisolated static func escapeLike(_ text: String) -> String {
		text.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_")
	}
}
