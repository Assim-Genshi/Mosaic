import Foundation

enum RankerMode: Equatable, Hashable, Sendable {
	case openLocation, newTab, command
}

enum PaletteItemKind: Equatable, Sendable {
	case reloadCurrentTab(URL)
	case switchToTab(UUID)
	case openURL(URL)
	case openExternalApp(URL)
	case search(text: String, url: URL)
	case command(BrowserCommand)

	var isSwitchToTab: Bool {
		if case .switchToTab = self {
			true
		} else {
			false
		}
	}

	var isOpenURL: Bool {
		if case .openURL = self {
			true
		} else {
			false
		}
	}

	var isSearchOrNavigation: Bool {
		switch self {
			case .search, .openURL: true
			case .reloadCurrentTab, .switchToTab, .openExternalApp, .command: false
		}
	}

	func targetKey(searchEngineID: String) -> String? {
		switch self {
			case let .switchToTab(tabID): "tab:\(tabID.uuidString)"
			case let .openURL(url): "url:\(PaletteRanker.fullURLIdentity(url: url))"
			case let .search(text, _): "search:\(searchEngineID):\(text.trimmed.lowercased())"
			case .reloadCurrentTab, .openExternalApp, .command: nil
		}
	}
}

struct PaletteItem: Equatable, Identifiable, Sendable {
	let id: String
	let title: String
	var subtitle: String = ""
	var faviconHost: String? = nil
	let kind: PaletteItemKind

	var symbolName: String {
		switch kind {
			case .search: "magnifyingglass"
			case .openExternalApp: "arrow.up.forward.app"
			case let .command(cmd): cmd.symbolName
			case .reloadCurrentTab, .switchToTab, .openURL: "globe"
		}
	}

	var preconnectURL: URL? {
		switch kind {
			case let .openURL(url), let .search(_, url): url.httpOriginURL
			case .reloadCurrentTab, .switchToTab, .openExternalApp, .command: nil
		}
	}

	static func command(_ command: BrowserCommand) -> Self {
		Self(id: "cmd-\(command.id)", title: command.title, kind: .command(command))
	}
}

struct PaletteContext: Sendable {
	var mode: RankerMode
	var query: String
	var searchEngine: SearchEngine
	var now: Date = .now
	var isPrivate = false
	var allowHistory = true
	var includeReload = false
	var originTabID: UUID? = nil
	var originURL: String? = nil
	var originTitle: String? = nil
	var tabs: [TabRecord] = []
	var liveTabIDs: Set<UUID> = []
	var history: [HistoryVisit] = []
	var mostVisited: [HistoryVisit] = []
	var liveSuggestions: [String] = []
	var previousSelection: PaletteSelection? = nil
	var commands: [BrowserCommand] = []
	var externalAppTarget: (url: URL, appName: String)? = nil
}

enum PaletteRanker: Sendable {
	static let initialRowCap = 5

	private static let missingPosition = 30.0
	private static let missingMostVisitedPosition = 20.0
	private static let missingNavigationAgeSeconds = 60.0 * 86400.0
	private static let staleTabAgeSeconds = 7.0 * 86400.0
	private static let selectionPromotionWindowSeconds = 86400.0

	static func fullURLIdentity(_ raw: String) -> String {
		let trimmed = raw.trimmed
		guard var components = URLComponents(string: trimmed) else { return trimmed }
		return normalizeComponents(&components) ?? trimmed
	}

	static func fullURLIdentity(url: URL) -> String {
		guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
		return normalizeComponents(&components) ?? url.absoluteString
	}

	private static func normalizeComponents(_ components: inout URLComponents) -> String? {
		components.scheme = components.scheme?.lowercased()
		components.host = components.host?.lowercased()
		if components.scheme == "http" || components.scheme == "https", components.path == "/" {
			components.path = ""
		}
		return components.string
	}

	static func rank(_ context: PaletteContext, limit: Int = 8) -> [PaletteItem] {
		guard limit > 0 else { return [] }
		let trimmed = context.query.trimmed
		if context.mode == .command {
			return commandModeRows(context, query: trimmed, limit: limit)
		}
		return trimmed.isEmpty ? initialRows(context, limit: limit) : typedRows(context, query: trimmed, limit: limit)
	}

	static func literalAction(for query: String, searchEngine: SearchEngine) -> PaletteItemKind? {
		let trimmed = query.trimmed
		guard !trimmed.isEmpty else { return nil }
		if let url = URLResolver.directURL(for: trimmed) {
			return .openURL(url)
		}
		return searchEngine.searchURL(for: trimmed).map { .search(text: trimmed, url: $0) }
	}

	// MARK: - Empty List

	private static func initialRows(_ context: PaletteContext, limit: Int) -> [PaletteItem] {
		let cap = min(initialRowCap, limit)
		var rows: [PaletteItem] = []
		var seenTabIDs: Set<UUID> = []
		var seenURLs: Set<String> = []

		let originURLString = context.originURL?.nonEmptyTrimmed
		if context.includeReload, let originURLString, let originURL = URL(string: originURLString) {
			rows.append(PaletteItem(
				id: "reload-\(originURL.absoluteString)",
				title: context.originTitle?.nonEmptyTrimmed ?? URLResolver.cleanDisplayURL(originURL),
				faviconHost: context.faviconHost(for: originURL),
				kind: .reloadCurrentTab(originURL)
			))
		}
		if let originTabID = context.originTabID {
			seenTabIDs.insert(originTabID)
		}
		if let originURLString {
			seenURLs.insert(fullURLIdentity(originURLString))
		}
		if rows.count >= cap {
			return rows
		}

		func offer(_ item: PaletteItem, urlKey: String, tabID: UUID? = nil) -> Bool {
			guard !seenURLs.contains(urlKey), tabID.map({ !seenTabIDs.contains($0) }) ?? true else { return false }
			seenURLs.insert(urlKey)
			if let tabID {
				seenTabIDs.insert(tabID)
			}
			rows.append(item)
			return rows.count >= cap
		}
		func offerTab(_ tab: TabRecord) -> Bool {
			let urlString = context.effectiveURL(for: tab)
			return offer(context.tabItem(tab, urlString: urlString), urlKey: fullURLIdentity(urlString), tabID: tab.id)
		}

		let orderedTabs = context.tabs.sorted(by: compareTabRecency)
		for tab in orderedTabs where tab.lastActivatedAt != nil && offerTab(tab) {
			return rows
		}

		let mostVisited = context.isPrivate ? [] : orderedMostVisited(context.mostVisited)
		let bestTabByURL = Dictionary(
			orderedTabs.map { (fullURLIdentity(context.effectiveURL(for: $0)), $0) },
			uniquingKeysWith: { first, _ in first }
		)
		for page in mostVisited {
			if let tab = bestTabByURL[fullURLIdentity(page.url)], offerTab(tab) {
				return rows
			}
		}
		for tab in orderedTabs where offerTab(tab) {
			return rows
		}
		for page in mostVisited {
			if let url = URL(string: page.url), offer(context.historyItem(page, url: url), urlKey: fullURLIdentity(page.url)) {
				return rows
			}
		}
		return rows
	}

	// MARK: - Typed Ranking

	private struct FieldMatch: Comparable {
		let strength: Double
		let startPosition: Double
		let fraction: Double
		let fuzzyConfidence: Double

		static func < (lhs: Self, rhs: Self) -> Bool {
			(lhs.strength, lhs.fuzzyConfidence, -lhs.startPosition, lhs.fraction)
				< (rhs.strength, rhs.fuzzyConfidence, -rhs.startPosition, rhs.fraction)
		}
	}

	private struct Candidate {
		let item: PaletteItem
		let resultType: Double
		var url: URL? = nil
		var urlKey: String? = nil
		var urlMatch: FieldMatch? = nil
		var titleMatch: FieldMatch? = nil
		var visitCount: Double = 0
		var typedCount: Double = 0
		var mostVisitedPosition: Double = missingMostVisitedPosition
		var secondsSinceLastNavigation: Double = missingNavigationAgeSeconds
		var saveLevel: Double = 8
		var customTitleStartsWithQuery = false
		var tabNavigatedWithinHour = false
		var isStaleNonVisibleTab = false

		var fuzzyConfidence: Double {
			max(urlMatch?.fuzzyConfidence ?? 0, titleMatch?.fuzzyConfidence ?? 0)
		}
	}

	private struct CompiledQuery {
		let lowered: String
		let charCount: Int
		let tokens: [Substring]
		let tokensCharCount: Int
		let compactChars: [Character]

		init(_ query: String) {
			lowered = query.lowercased()
			charCount = lowered.count
			let split = lowered.split(whereSeparator: \.isWhitespace)
			tokens = split.count > 1 ? split : []
			tokensCharCount = split.count > 1 ? split.reduce(0) { $0 + $1.count } : 0
			let compact = lowered.filter { !$0.isWhitespace }
			compactChars = (2...64).contains(compact.count) ? Array(compact) : []
		}
	}

	private static func typedRows(_ context: PaletteContext, query: String, limit: Int) -> [PaletteItem] {
		if let external = context.externalAppTarget {
			return [PaletteItem(
				id: "ext-\(external.url.absoluteString)",
				title: "Open in \(external.appName)",
				subtitle: external.url.absoluteString,
				kind: .openExternalApp(external.url)
			)]
		}
		let compiled = CompiledQuery(query)
		let lowered = compiled.lowered

		// 1. Matching tabs (live > stored > more recent per full URL)
		var bestTabByURL: [String: (tab: TabRecord, isLive: Bool, url: URL?, urlMatch: FieldMatch?, titleMatch: FieldMatch?, customPrefix: Bool)] = [:]
		for tab in context.tabs {
			let isLive = context.liveTabIDs.contains(tab.id)
			let urlString = context.effectiveURL(for: tab)
			let parsedURL = URL(string: urlString)
			let urlMatch = matchURL(query: compiled, rawURL: urlString, parsedURL: parsedURL)
			let mainTitleMatch = matchText(query: compiled, target: tab.title)
			let customTitleMatch = tab.customTitle.flatMap { matchText(query: compiled, target: $0) }
			let titleMatch = bestMatch(mainTitleMatch, customTitleMatch)
			guard urlMatch != nil || titleMatch != nil else { continue }
			let key = parsedURL.map(fullURLIdentity(url:)) ?? fullURLIdentity(urlString)
			if let existing = bestTabByURL[key],
			   !(isLive != existing.isLive ? isLive : compareTabRecency(tab, existing.tab))
			{
				continue
			}
			let customPrefix = customTitleMatch.map { $0.startPosition == 0 && $0.strength >= 0.9 } ?? false
			bestTabByURL[key] = (tab, isLive, parsedURL, urlMatch, titleMatch, customPrefix)
		}

		// 2. Single-pass history: attach history signals to matching tabs, collect remaining history rows
		var mostVisitedPosByURL: [String: Double] = [:]
		var historyByURL: [String: HistoryVisit] = [:]
		var historyCandidates: [String: Candidate] = [:]
		if !context.isPrivate {
			for (index, visit) in orderedMostVisited(context.mostVisited).prefix(20).enumerated() {
				let key = fullURLIdentity(visit.url)
				mostVisitedPosByURL[key] = mostVisitedPosByURL[key] ?? Double(index)
				if bestTabByURL[key] != nil {
					historyByURL[key] = historyByURL[key] ?? visit
				}
			}
			for visit in context.history {
				let url = URL(string: visit.url)
				let key = url.map(fullURLIdentity(url:)) ?? fullURLIdentity(visit.url)
				if bestTabByURL[key] != nil {
					if let existing = historyByURL[key], (existing.visitCount, existing.visitedAt) >= (visit.visitCount, visit.visitedAt) {
						continue
					}
					historyByURL[key] = visit
					continue
				}
				guard let url, historyCandidates[key] == nil else { continue }
				let clean = URLResolver.cleanDisplayURL(url)
				let urlMatch = matchURL(query: compiled, rawURL: visit.url, cleanURL: clean)
				let titleMatch = matchText(query: compiled, target: visit.title)
				guard urlMatch != nil || titleMatch != nil else { continue }
				historyCandidates[key] = Candidate(
					item: context.historyItem(visit, url: url, cleanDisplay: clean),
					resultType: 100,
					url: url,
					urlKey: key,
					urlMatch: urlMatch,
					titleMatch: titleMatch,
					visitCount: Double(visit.visitCount),
					typedCount: Double(visit.typedCount),
					mostVisitedPosition: mostVisitedPosByURL[key] ?? missingMostVisitedPosition,
					secondsSinceLastNavigation: max(0, context.now.timeIntervalSince(visit.visitedAt))
				)
			}
		}

		var candidates: [Candidate] = bestTabByURL.map { key, entry in
			let history = historyByURL[key]
			let navDate = [entry.tab.lastNavigatedAt, history?.visitedAt].compactMap(\.self).max()
			let tabNavAge = entry.tab.lastNavigatedAt.map { max(0, context.now.timeIntervalSince($0)) }
			return Candidate(
				item: context.tabItem(entry.tab, url: entry.url),
				resultType: 101,
				url: entry.url,
				urlKey: key,
				urlMatch: entry.urlMatch,
				titleMatch: entry.titleMatch,
				visitCount: Double(history?.visitCount ?? 0),
				typedCount: Double(history?.typedCount ?? 0),
				mostVisitedPosition: mostVisitedPosByURL[key] ?? missingMostVisitedPosition,
				secondsSinceLastNavigation: navDate.map { max(0, context.now.timeIntervalSince($0)) } ?? missingNavigationAgeSeconds,
				saveLevel: (entry.tab.kind == .pinned || entry.tab.kind == .favorite) ? 1 : 8,
				customTitleStartsWithQuery: entry.customPrefix,
				tabNavigatedWithinHour: tabNavAge.map { $0 < 3600 } ?? false,
				isStaleNonVisibleTab: entry.tab.id != context.originTabID && (tabNavAge.map { $0 > staleTabAgeSeconds } ?? false)
			)
		}

		// 3. Literal GoTo or Search
		var seenSearches: Set<String> = []
		let literalURL = URLResolver.directURL(for: query)
		var literalKey: String?
		var literalSearchID: String?
		if let literalURL {
			let key = fullURLIdentity(url: literalURL)
			literalKey = key
			let clean = URLResolver.cleanDisplayURL(literalURL)
			let literalMatch = matchURL(query: compiled, rawURL: literalURL.absoluteString, cleanURL: clean)
			if let existing = historyCandidates[key] {
				historyCandidates[key]?.urlMatch = bestMatch(existing.urlMatch, literalMatch)
			} else {
				candidates.append(Candidate(
					item: PaletteItem(
						id: "goto-\(literalURL.absoluteString)",
						title: clean,
						faviconHost: context.faviconHost(for: literalURL),
						kind: .openURL(literalURL)
					),
					resultType: 100,
					url: literalURL,
					urlKey: key,
					urlMatch: literalMatch
				))
			}
		} else if let searchURL = context.searchEngine.searchURL(for: query) {
			seenSearches.insert(lowered)
			let id = "search-\(lowered)"
			literalSearchID = id
			candidates.append(Candidate(
				item: PaletteItem(id: id, title: query, kind: .search(text: query, url: searchURL)),
				resultType: 100
			))
		}
		candidates.append(contentsOf: historyCandidates.values)

		// 4. Search-engine suggestions (merged by lowercased text)
		for raw in context.isPrivate ? [] : context.liveSuggestions {
			let suggestion = raw.trimmed
			let key = suggestion.lowercased()
			guard !suggestion.isEmpty, seenSearches.insert(key).inserted,
			      let url = context.searchEngine.searchURL(for: suggestion) else { continue }
			candidates.append(Candidate(
				item: PaletteItem(id: "sugg-\(key)", title: suggestion, kind: .search(text: suggestion, url: url)),
				resultType: 95,
				titleMatch: matchText(query: compiled, target: suggestion)
			))
		}

		guard !candidates.isEmpty else { return [] }

		// 5. Z-score normalize signals across candidates and apply raw boosts
		var baseSums = Array(repeating: 0.0, count: candidates.count)
		func addZ(_ weight: Double, rev: Bool = false, _ extract: (Candidate) -> Double) {
			guard candidates.count > 1 else { return }
			let n = Double(candidates.count)
			let mean = candidates.reduce(0.0) { $0 + extract($1) } / n
			let stdDev = sqrt(candidates.reduce(0.0) { let d = extract($1) - mean; return $0 + d * d } / n)
			guard stdDev > 1e-12 else { return }
			let factor = (rev ? -weight : weight) / stdDev
			for i in candidates.indices {
				baseSums[i] += factor * (extract(candidates[i]) - mean)
			}
		}
		addZ(35, \.resultType)
		addZ(2 / 24.5) { $0.urlMatch?.strength ?? 0 }
		addZ(2 / 24.5, rev: true) { $0.urlMatch?.startPosition ?? missingPosition }
		addZ(2 / 24.5) { $0.urlMatch?.fraction ?? 0 }
		addZ(1 / 24.5) { $0.titleMatch?.strength ?? 0 }
		addZ(1 / 24.5, rev: true) { $0.titleMatch?.startPosition ?? missingPosition }
		addZ(1 / 24.5) { $0.titleMatch?.fraction ?? 0 }
		addZ(40 / 24.5, \.fuzzyConfidence)
		addZ(30 / 9, \.visitCount)
		addZ(40 / 9, \.typedCount)
		addZ(20 / 9, rev: true, \.mostVisitedPosition)
		addZ(15, rev: true, \.secondsSinceLastNavigation)
		addZ(15, rev: true, \.saveLevel)

		let querySiteRootDomain = literalURL.flatMap(siteRootBaseDomain)

		var scored = candidates.enumerated().map { idx, c -> (candidate: Candidate, score: Double) in
			var sum = baseSums[idx], weight = 77.0
			func boost(_ condition: Bool, _ value: Double, _ w: Double) {
				guard condition else { return }
				sum += value * w
				weight += w
			}
			boost(c.customTitleStartsWithQuery, 3, 15)
			boost(c.tabNavigatedWithinHour, 3, 15)
			let isExactBaseDomain = c.item.kind.isOpenURL
				&& querySiteRootDomain != nil
				&& c.url.flatMap(siteRootBaseDomain) == querySiteRootDomain
			let isExactURL = !isExactBaseDomain && c.urlKey != nil && c.urlKey == literalKey
			boost(isExactURL, 3, 40)
			boost(isExactBaseDomain, 15, 100)
			boost(c.url != nil && c.fuzzyConfidence > 0.8, 15, 100)
			return (c, sum / weight)
		}.sorted { lhs, rhs in
			if abs(lhs.score - rhs.score) > 1e-12 {
				return lhs.score > rhs.score
			}
			if lhs.candidate.resultType != rhs.candidate.resultType {
				return lhs.candidate.resultType > rhs.candidate.resultType
			}
			return lhs.candidate.item.id < rhs.candidate.item.id
		}

		// 6. Select Row 0 before truncation using ascending precedence:
		//    1) Non-command default: pinned literal URL, else strong tab/history match or literal web search;
		//       if that places a stale (> 7d) non-visible tab at Row 0 followed by search/navigation, swap them.
		//    2) Last accepted result for this query within 24 hours (unless origin tab)
		//    3) Pinned literal URL in ⌘L (explicit scheme or no open tab at that exact URL)
		let shouldPinLiteralURL = literalKey.map { URLResolver.hasExplicitScheme(lowered) || bestTabByURL[$0] == nil } ?? false
		func promote(_ index: Int?) {
			if let index, index > 0 {
				scored.insert(scored.remove(at: index), at: 0)
			}
		}
		func pinnedLiteralURLIndex() -> Int? {
			guard shouldPinLiteralURL, let literalKey else { return nil }
			return scored.firstIndex { $0.candidate.item.kind.isOpenURL && $0.candidate.urlKey == literalKey }
		}

		if context.mode != .command {
			if let idx = pinnedLiteralURLIndex() {
				promote(idx)
			} else if let literalSearchID {
				promote(
					scored.firstIndex { isStrongMatch($0.candidate) }
						?? scored.firstIndex { $0.candidate.item.id == literalSearchID }
				)
			}
			if scored.count >= 2, scored[0].candidate.isStaleNonVisibleTab, scored[1].candidate.item.kind.isSearchOrNavigation {
				scored.swapAt(0, 1)
			}
		}
		if !context.isPrivate,
		   let previous = context.previousSelection,
		   previous.id.query == lowered,
		   (0...selectionPromotionWindowSeconds).contains(context.now.timeIntervalSince(previous.selectedAt)),
		   let idx = scored.firstIndex(where: { candidateTargetKey($0.candidate, searchEngineID: context.searchEngine.id) == previous.targetKey }),
		   scored[idx].candidate.item.kind != context.originTabID.map(PaletteItemKind.switchToTab)
		{
			promote(idx)
		}
		if context.mode == .openLocation {
			promote(pinnedLiteralURLIndex())
		}

		var items = scored.map(\.candidate.item)

		if context.mode != .command, !context.isPrivate, context.allowHistory,
		   lowered.count >= 4, "history".hasPrefix(lowered) || lowered == "view history"
		{
			let index = (lowered == "history" || lowered == "view history") ? 0 : min(items.count, max(0, limit - 1))
			items.insert(.command(CommandRegistry.showHistory), at: index)
		}

		// 7. Never let truncation drop the literal search result.
		if context.mode != .command, let literalSearchID, limit > 1,
		   let searchIdx = items.firstIndex(where: { $0.id == literalSearchID }),
		   searchIdx >= limit
		{
			let searchItem = items.remove(at: searchIdx)
			let replaceIndex = if limit >= 3, items[limit - 1].kind == .command(CommandRegistry.showHistory) {
				limit - 2
			} else {
				limit - 1
			}
			items[replaceIndex] = searchItem
		}

		return Array(items.prefix(limit))
	}

	private static func isStrongMatch(_ candidate: Candidate) -> Bool {
		switch candidate.item.kind {
			case .switchToTab, .openURL:
				candidate.fuzzyConfidence > 0.8 || candidate.customTitleStartsWithQuery
			case .reloadCurrentTab, .openExternalApp, .search, .command:
				false
		}
	}

	private static func candidateTargetKey(_ candidate: Candidate, searchEngineID: String) -> String? {
		switch candidate.item.kind {
			case let .openURL(url): "url:\(candidate.urlKey ?? fullURLIdentity(url: url))"
			default: candidate.item.kind.targetKey(searchEngineID: searchEngineID)
		}
	}

	// MARK: - Command Mode (⌘K)

	private static func commandModeRows(_ context: PaletteContext, query: String, limit: Int) -> [PaletteItem] {
		guard !query.isEmpty else {
			let tabs = context.tabs
				.filter { $0.id != context.originTabID }
				.sorted(by: compareTabRecency)
				.prefix(4)
				.map { context.tabItem($0, urlString: context.effectiveURL(for: $0)) }
			let cmds = context.commands.prefix(max(0, limit - tabs.count)).map(PaletteItem.command)
			return Array((tabs + cmds).prefix(limit))
		}
		let compiled = CompiledQuery(query)
		let commandMatches = context.commands.compactMap { cmd -> (Double, PaletteItem)? in
			let titleScore = matchText(query: compiled, target: cmd.title)?.strength ?? 0
			let keywordScore = cmd.keywords.compactMap { matchText(query: compiled, target: $0)?.strength }.max().map { $0 * 0.85 } ?? 0
			let best = max(titleScore, keywordScore)
			return best > 0 ? (best, .command(cmd)) : nil
		}.sorted { abs($0.0 - $1.0) > 1e-12 ? $0.0 > $1.0 : $0.1.id < $1.1.id }.map(\.1)

		let remaining = max(0, limit - min(6, commandMatches.count))
		return Array((Array(commandMatches.prefix(6)) + (remaining > 0 ? typedRows(context, query: query, limit: remaining) : [])).prefix(limit))
	}

	// MARK: - Helpers

	private static func bestMatch(_ a: FieldMatch?, _ b: FieldMatch?) -> FieldMatch? {
		if let a, let b {
			max(a, b)
		} else {
			a ?? b
		}
	}

	private static func matchURL(query: CompiledQuery, rawURL: String, parsedURL: URL? = nil, cleanURL: String? = nil) -> FieldMatch? {
		let raw = matchText(query: query, target: rawURL)
		let clean = (cleanURL ?? parsedURL.map(URLResolver.cleanDisplayURL)).flatMap { matchText(query: query, target: $0) }
		return bestMatch(clean, raw)
	}

	private static func matchText(query: CompiledQuery, target rawTarget: String) -> FieldMatch? {
		let target = rawTarget.trimmed.lowercased()
		guard !query.lowered.isEmpty, !target.isEmpty else { return nil }

		if let range = target.range(of: query.lowered) {
			let targetLen = max(target.count, 1)
			let start = target.distance(from: target.startIndex, to: range.lowerBound)
			let fraction = min(1.0, Double(query.charCount) / Double(targetLen))
			let isBoundary = start == 0 || isWordSeparator(target[target.index(before: range.lowerBound)])
			let (strength, fuzzyBase, fuzzyCap): (Double, Double, Double) =
				start == 0 && query.charCount == targetLen ? (1.0, 0.5, 1.0)
					: start == 0 ? (0.9, 0.5, 1.0)
					: isBoundary ? (0.75, 0.4, 0.95)
					: (0.55, 0.25, 0.85)
			return FieldMatch(strength: strength, startPosition: Double(start), fraction: fraction, fuzzyConfidence: min(fuzzyCap, fuzzyBase + 0.5 * fraction))
		}

		if !query.tokens.isEmpty {
			var minStart = Int.max
			var matchedAll = true
			for token in query.tokens {
				guard let range = target.range(of: token) else { matchedAll = false; break }
				let start = target.distance(from: target.startIndex, to: range.lowerBound)
				if start < minStart {
					minStart = start
				}
			}
			if matchedAll {
				let fraction = min(1.0, Double(query.tokensCharCount) / Double(max(target.count, 1)))
				return FieldMatch(strength: 0.65, startPosition: Double(minStart), fraction: fraction, fuzzyConfidence: min(0.9, 0.35 + 0.5 * fraction))
			}
		}

		let compact = query.compactChars
		guard !compact.isEmpty else { return nil }

		var qIdx = 0, pos = 0, endPos = 0
		var endIndex = target.startIndex
		var idx = target.startIndex
		while idx < target.endIndex {
			if target[idx] == compact[qIdx] {
				qIdx += 1
				if qIdx == compact.count {
					endIndex = idx; endPos = pos; break
				}
			}
			target.formIndex(after: &idx)
			pos += 1
		}
		guard qIdx == compact.count else { return nil }

		qIdx = compact.count - 1
		idx = endIndex
		pos = endPos
		var startPos = endPos
		var prevMatchedPos = -1
		var consecutiveCount = 0
		var boundaryCount = 0
		while true {
			if target[idx] == compact[qIdx] {
				if prevMatchedPos == pos + 1 {
					consecutiveCount += 1
				}
				prevMatchedPos = pos
				if pos == 0 || isWordSeparator(target[target.index(before: idx)]) {
					boundaryCount += 1
				}
				if qIdx == 0 {
					startPos = pos; break
				}
				qIdx -= 1
			}
			if idx == target.startIndex {
				break
			}
			target.formIndex(before: &idx)
			pos -= 1
		}

		let compactness = Double(compact.count) / Double(max(1, endPos - startPos + 1))
		let consecutiveRatio = Double(consecutiveCount) / Double(max(1, compact.count - 1))
		let boundaryRatio = Double(boundaryCount) / Double(compact.count)
		guard compactness >= 0.25 || boundaryRatio >= 0.5 else { return nil }

		let coverage = min(1.0, Double(compact.count) / Double(max(target.count, 1)))
		let fuzzy = min(0.95, 0.40 * compactness + 0.25 * consecutiveRatio + 0.20 * boundaryRatio + 0.15 * coverage)
		return FieldMatch(strength: 0.35 * fuzzy, startPosition: Double(startPos), fraction: coverage, fuzzyConfidence: fuzzy)
	}

	private static func isWordSeparator(_ ch: Character) -> Bool {
		ch.isWhitespace || "/.-_?&=:".contains(ch)
	}

	private static func siteRootBaseDomain(_ url: URL) -> String? {
		let path = url.path(percentEncoded: false)
		guard path.isEmpty || path == "/", url.query == nil, url.fragment == nil,
		      let rawHost = url.normalizedHost else { return nil }
		let base = DomainClassifier.registrableDomain(for: rawHost)
		return !base.isEmpty && URLResolver.stripWWW(rawHost) == base ? base : nil
	}

	private static func compareTabRecency(_ lhs: TabRecord, _ rhs: TabRecord) -> Bool {
		(lhs.lastActivatedAt ?? lhs.createdAt, rhs.id.uuidString) > (rhs.lastActivatedAt ?? rhs.createdAt, lhs.id.uuidString)
	}

	private static func orderedMostVisited(_ visits: [HistoryVisit]) -> [HistoryVisit] {
		visits.sorted { ($0.visitCount, $0.visitedAt, $1.id.uuidString) > ($1.visitCount, $1.visitedAt, $0.id.uuidString) }
	}
}

private extension PaletteContext {
	func effectiveURL(for tab: TabRecord) -> String {
		liveTabIDs.contains(tab.id) ? tab.url : (tab.pinnedURL ?? tab.url)
	}

	func faviconHost(for url: URL?) -> String? {
		isPrivate ? nil : url?.host(percentEncoded: false)
	}

	func tabItem(_ tab: TabRecord, url: URL?) -> PaletteItem {
		PaletteItem(
			id: "tab-\(tab.id.uuidString)",
			title: tab.displayTitle,
			faviconHost: faviconHost(for: url),
			kind: .switchToTab(tab.id)
		)
	}

	func tabItem(_ tab: TabRecord, urlString: String) -> PaletteItem {
		tabItem(tab, url: URL(string: urlString))
	}

	func historyItem(_ visit: HistoryVisit, url: URL, cleanDisplay: String? = nil) -> PaletteItem {
		let clean = cleanDisplay ?? URLResolver.cleanDisplayURL(url)
		let title = visit.title.nonEmptyTrimmed ?? clean
		return PaletteItem(
			id: "hist-\(visit.id.uuidString)",
			title: title,
			subtitle: title == clean ? "" : clean,
			faviconHost: faviconHost(for: url),
			kind: .openURL(url)
		)
	}
}
