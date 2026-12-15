import Foundation

struct SearchSuggester: Sendable {
	typealias DataLoader = @Sendable (URL) async throws -> Data

	private let loadData: DataLoader

	init(loadData: @escaping DataLoader = SearchSuggester.defaultLoader) {
		self.loadData = loadData
	}

	static let defaultLoader: DataLoader = { url in
		guard case let .data(data, _) = try await HTTPSFetcher.fetch(
			url: url,
			timeout: 3,
			maxBytes: 262_144,
			accept: "application/json"
		) else { return Data() }
		return data
	}

	static func shouldFetchSuggestions(for raw: String, isPrivate: Bool, isEnabled: Bool) -> Bool {
		guard !isPrivate, isEnabled else { return false }
		let trimmed = raw.trimmed
		guard trimmed.count >= 2, !URLResolver.looksLikeURL(trimmed) else { return false }
		if !trimmed.contains(where: \.isWhitespace), trimmed.contains(".") || trimmed.contains(":") {
			return false
		}
		return true
	}

	private static func parseOpenSearchJSON(_ data: Data, limit: Int = 5) -> [String] {
		guard !data.isEmpty,
		      let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
		      json.count >= 2,
		      let rawList = json[1] as? [String] else { return [] }
		var seen: Set<String> = []
		var results: [String] = []
		for entry in rawList {
			let clean = entry.trimmed
			guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
			results.append(clean)
			if results.count >= limit {
				break
			}
		}
		return results
	}

	func suggestions(
		for raw: String,
		engine: SearchEngine,
		isPrivate: Bool,
		isEnabled: Bool,
		limit: Int = 5
	) async -> [String] {
		guard Self.shouldFetchSuggestions(for: raw, isPrivate: isPrivate, isEnabled: isEnabled) else {
			return []
		}
		let trimmed = raw.trimmed
		guard let url = engine.suggestURL(for: trimmed), url.isHTTPS else { return [] }
		do {
			let data = try await loadData(url)
			try Task.checkCancellation()
			let lowerQuery = trimmed.lowercased()
			return Array(
				Self.parseOpenSearchJSON(data, limit: limit + 1)
					.filter { $0.lowercased() != lowerQuery }
					.prefix(limit)
			)
		} catch {
			return []
		}
	}
}
