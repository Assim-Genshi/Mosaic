import Foundation

enum AdblockError: Error, Equatable, LocalizedError, Sendable {
	case insecureOrInvalidURL
	case invalidRuleFormat
	case translatorUnavailable
	case serializationFailed
	case compilationFailed(String)

	var errorDescription: String? {
		switch self {
			case .insecureOrInvalidURL: "Filter list URL must be a valid public HTTPS URL."
			case .invalidRuleFormat: "Unsupported filter list format."
			case .translatorUnavailable: "WebKit content rule translator is unavailable."
			case .serializationFailed: "Failed to serialize compiled adblock rules."
			case let .compilationFailed(reason): "Adblock compilation failed: \(reason)"
		}
	}
}

enum AdblockCategory: Sendable {
	case ads
	case trackers
	case cookieBanners
}

struct BuiltInAdblockList: Sendable {
	let id: String
	let name: String
	let sourceURL: String
	let category: AdblockCategory
}

enum AdblockCatalog: Sendable {
	static let maxDownloadBytes = 25 * 1024 * 1024
	static let weeklyRefreshInterval: TimeInterval = 7 * 24 * 3600

	static let builtInLists: [BuiltInAdblockList] = [
		BuiltInAdblockList(
			id: "builtin-easylist",
			name: "EasyList",
			sourceURL: "https://raw.githubusercontent.com/uBlockOrigin/uBOL-home/main/chromium/rulesets/main/easylist.json",
			category: .ads
		),
		BuiltInAdblockList(
			id: "builtin-ublock-filters",
			name: "uBlock filters",
			sourceURL: "https://raw.githubusercontent.com/uBlockOrigin/uBOL-home/main/chromium/rulesets/main/ublock-filters.json",
			category: .ads
		),
		BuiltInAdblockList(
			id: "builtin-easyprivacy",
			name: "EasyPrivacy",
			sourceURL: "https://raw.githubusercontent.com/uBlockOrigin/uBOL-home/main/chromium/rulesets/main/easyprivacy.json",
			category: .trackers
		),
		BuiltInAdblockList(
			id: "builtin-cookie-notices",
			name: "Cookie notices",
			sourceURL: "https://raw.githubusercontent.com/uBlockOrigin/uBOL-home/main/chromium/rulesets/main/annoyances-cookies.json",
			category: .cookieBanners
		),
	]

	static let baselineBlockedDomains: [String] = [
		"doubleclick.net",
		"googlesyndication.com",
		"googleadservices.com",
		"adservice.google.com",
		"pagead2.googlesyndication.com",
		"google-analytics.com",
		"googletagmanager.com",
		"amazon-adsystem.com",
		"adnxs.com",
		"adsrvr.org",
		"criteo.com",
		"criteo.net",
		"taboola.com",
		"outbrain.com",
		"pubmatic.com",
		"rubiconproject.com",
		"openx.net",
		"casalemedia.com",
		"indexww.com",
		"scorecardresearch.com",
		"quantserve.com",
		"hotjar.com",
		"fullstory.com",
		"mixpanel.com",
		"segment.io",
		"clarity.ms",
		"mc.yandex.ru",
		"ads-twitter.com",
		"pixel.advertising.com",
		"moatads.com",
	]

	static let builtInBaselineDNRData: Data = {
		let rules: [[String: Any]] = baselineBlockedDomains.enumerated().map { index, domain in
			[
				"id": index + 1,
				"priority": 1,
				"action": ["type": "block"],
				"condition": ["requestDomains": [domain], "domainType": "thirdParty"],
			]
		}
		return (try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])) ?? Data("[]".utf8)
	}()

	static func validateSourceURL(_ raw: String) throws -> URL {
		let trimmed = raw.trimmed
		guard
			!trimmed.isEmpty,
			!trimmed.contains(where: \.isWhitespace),
			let components = URLComponents(string: trimmed),
			components.scheme?.lowercased() == "https",
			components.user == nil,
			components.password == nil,
			let host = components.host?.lowercased(),
			!host.isLoopbackOrLocalHost,
			host.contains("."),
			let url = components.url else
		{
			throw AdblockError.insecureOrInvalidURL
		}
		return url
	}
}
