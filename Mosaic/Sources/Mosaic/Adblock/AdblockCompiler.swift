import WebKit
import WebKitSPI
import Foundation

struct AdblockDNRInput: Sendable {
	let name: String
	let data: Data
}

struct PreparedAdblockChunks: Equatable, Sendable {
	let jsonChunks: [String]
	let ruleCount: Int
	var warningStrings: [String] = []
	var droppedRuleCount: Int = 0
}

enum AdblockCompiler: Sendable {
	static let maxRulesPerChunk = 150_000

	private static let domainFilterPrefix = "^[^:]+://+([^:/]+\\.)?"
	private static let supportedActions: Set<String> = ["block", "allow", "allowAllRequests", "upgradeScheme"]
	private static let unsupportedConditionKeys: Set<String> = [
		"responseHeaders", "excludedResponseHeaders",
		"requestHeaders", "excludedRequestHeaders",
		"topDomains", "excludedTopDomains",
		"tabIds", "excludedTabIds",
	]
	private static let supportedResourceTypes: Set<String> = [
		"main_frame", "sub_frame", "stylesheet", "script", "image",
		"font", "xmlhttprequest", "ping", "media", "websocket", "other",
	]

	private typealias SanitizedSet = (name: String, rules: [[String: Any]], bare: Set<String>, prefixes: Set<String>)

	private static func chunkPrefix(for prefix: String) -> String {
		"mosaic.adblock.\(prefix).chunk."
	}

	@MainActor
	private static func chunkEntries(prefix: String, in store: WKContentRuleListStore) async -> [(id: String, index: Int)] {
		let keyPrefix = chunkPrefix(for: prefix)
		return ((await store.availableIdentifiers()) ?? [])
			.compactMap { id in
				guard id.hasPrefix(keyPrefix), let index = Int(id.dropFirst(keyPrefix.count)) else { return nil }
				return (id, index)
			}
			.sorted { $0.index < $1.index }
	}

	static func validateDNR(rawJSONData: Data, rulesetName: String = "default") throws -> (ruleCount: Int, droppedRuleCount: Int) {
		let rules = try parseRules(rawJSONData)
		guard !rules.isEmpty else { return (0, 0) }
		let (set, dropped) = sanitizeDNR(rules, name: rulesetName)
		return (set.rules.count, dropped)
	}

	static func prepare(
		rawJSONData: Data,
		rulesetName: String = "default",
		chunkSize: Int = maxRulesPerChunk
	) throws -> PreparedAdblockChunks {
		try prepareMergedDNR(inputs: [AdblockDNRInput(name: rulesetName, data: rawJSONData)], chunkSize: chunkSize)
	}

	/// Translates multiple MV3 DNR rulesets together so `allow` / `allowAllRequests` rules apply across
	/// lists, then chunks via `sliceDNR` (which replicates `ignore-following-rules` across split boundaries).
	static func prepareMergedDNR(
		inputs: [AdblockDNRInput],
		chunkSize: Int = maxRulesPerChunk
	) throws -> PreparedAdblockChunks {
		var sets: [SanitizedSet] = []
		var dropped = 0
		for input in inputs {
			let rules = try parseRules(input.data)
			let (set, count) = sanitizeDNR(rules, name: input.name)
			dropped += count
			if !set.rules.isEmpty {
				sets.append(set)
			}
		}
		guard !sets.isEmpty else {
			return PreparedAdblockChunks(jsonChunks: [], ruleCount: 0, droppedRuleCount: dropped)
		}
		let combined = try translate(sets)
		return try PreparedAdblockChunks(
			jsonChunks: serializeChunks(combined.rules, chunkSize: max(1, chunkSize)),
			ruleCount: combined.rules.count,
			warningStrings: combined.warnings,
			droppedRuleCount: dropped
		)
	}

	private static func parseRules(_ data: Data) throws -> [[String: Any]] {
		guard let rules = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
			throw AdblockError.invalidRuleFormat
		}
		guard let sample = rules.first else { return [] }
		guard sample["condition"] is [String: Any] || sample["id"] != nil else {
			throw AdblockError.invalidRuleFormat
		}
		return rules
	}

	/// Drops silent no-op actions (`redirect`, `modifyHeaders`) and conditions that trigger WebKit DNR
	/// translator bugs (silently ignored keys, `requestDomains` + `regexFilter`, `domains` + `initiatorDomains`,
	/// and unmapped `resourceTypes` / `excludedResourceTypes`).
	private static func sanitizeDNR(_ rules: [[String: Any]], name: String) -> (SanitizedSet, Int) {
		var kept: [[String: Any]] = []
		kept.reserveCapacity(rules.count)
		var dropped = 0
		var bare = Set<String>()
		var prefixes = Set<String>()

		for var rule in rules {
			guard let action = actionType(rule), supportedActions.contains(action),
			      var cond = rule["condition"] as? [String: Any],
			      !cond.keys.contains(where: unsupportedConditionKeys.contains) else
			{
				dropped += 1
				continue
			}

			let hasArray: (String) -> Bool = { !(cond[$0] as? [String] ?? []).isEmpty }
			let reqDomains = cond["requestDomains"] as? [String] ?? []
			let hasRegex = !(cond["regexFilter"] as? String ?? "").isEmpty
			let hasLegacy = hasArray("domains") || hasArray("excludedDomains")
			let hasInit = hasArray("initiatorDomains") || hasArray("excludedInitiatorDomains")
			if (hasRegex && !reqDomains.isEmpty) || (hasLegacy && hasInit) {
				dropped += 1
				continue
			}

			var dropRule = false
			for (key, requireNonEmpty) in [("resourceTypes", true), ("excludedResourceTypes", false)] {
				guard let types = cond[key] as? [String], !types.isEmpty else { continue }
				let valid = types.filter(supportedResourceTypes.contains)
				if requireNonEmpty, valid.isEmpty {
					dropRule = true; break
				}
				if valid.count != types.count {
					cond[key] = valid.isEmpty ? nil : valid
					rule["condition"] = cond
				}
			}
			if dropRule {
				dropped += 1; continue
			}

			let urlFilter = cond["urlFilter"] as? String ?? ""
			if urlFilter.isEmpty, !hasRegex {
				for domain in reqDomains + (cond["excludedRequestDomains"] as? [String] ?? []) where !domain.isEmpty {
					bare.insert(domain.lowercased())
				}
			} else if urlFilter.hasPrefix("||") {
				prefixes.insert(String(urlFilter.dropFirst(2)).lowercased())
			}

			kept.append(rule)
		}
		return ((name, kept, bare, prefixes), dropped)
	}

	private static func translate(_ sets: [SanitizedSet]) throws -> (rules: [[String: Any]], warnings: [String]) {
		let rulesBySet = Dictionary(uniqueKeysWithValues: sets.map { ($0.name, $0.rules) })
		var bare = sets.reduce(into: Set<String>()) { $0.formUnion($1.bare) }
		for set in sets {
			bare.subtract(set.prefixes)
		}

		var nsErrors: NSArray?
		let translated: [[String: Any]]?
		if #available(macOS 26.0, *) {
			translated = _WKWebExtensionDeclarativeNetRequestTranslator.translateRules(rulesBySet, errorStrings: &nsErrors)
		} else {
			translated = MosaicTranslateDeclarativeNetRequestRules(rulesBySet, sets.map(\.rules), &nsErrors)
		}
		guard let translated else {
			throw AdblockError.translatorUnavailable
		}
		let bounded = bare.isEmpty ? translated : translated.map { rule -> [String: Any] in
			guard
				var trigger = rule["trigger"] as? [String: Any],
				let filter = trigger["url-filter"] as? String,
				filter.hasPrefix(domainFilterPrefix) else { return rule }
			let host = filter.dropFirst(domainFilterPrefix.count)
				.replacing("\\.", with: ".")
				.replacing("\\-", with: "-")
				.lowercased()
			guard bare.contains(host) else { return rule }
			trigger["url-filter"] = filter + "[/:?#]"
			var updated = rule
			updated["trigger"] = trigger
			return updated
		}
		return (bounded, (nsErrors as? [String]) ?? [])
	}

	private static func actionType(_ rule: [String: Any]) -> String? {
		(rule["action"] as? [String: Any])?["type"] as? String
	}

	private static func serializeChunks(_ rules: [[String: Any]], chunkSize: Int) throws -> [String] {
		guard !rules.isEmpty else { return [] }
		let slices = rules.count <= chunkSize ? [rules] : sliceDNR(rules, chunkSize: chunkSize)
		return try slices.map { slice in
			let data = try JSONSerialization.data(withJSONObject: slice)
			guard let json = String(data: data, encoding: .utf8) else { throw AdblockError.serializationFailed }
			return json
		}
	}

	private static func sliceDNR(_ rules: [[String: Any]], chunkSize: Int) -> [[[String: Any]]] {
		var slices: [[[String: Any]]] = []
		var allows: [[String: Any]] = []
		var start = 0
		while start < rules.count {
			let prefix = allows.count <= chunkSize / 2 ? allows : []
			var end = min(start + max(1, chunkSize - prefix.count), rules.count)
			if end < rules.count {
				var cut = end
				while cut > start,
				      actionType(rules[cut - 1]) == "ignore-following-rules"
				      || (actionType(rules[cut - 1]) == "make-https" && actionType(rules[cut]) == "ignore-following-rules")
				{
					cut -= 1
				}
				if cut > start {
					end = cut
				}
			}
			slices.append(prefix + rules[start..<end])
			for i in start..<end where actionType(rules[i]) == "ignore-following-rules" {
				if i == 0 || actionType(rules[i - 1]) != "make-https" {
					allows.append(rules[i])
				}
			}
			start = end
		}
		return slices
	}

	@MainActor
	static func compile(chunks: [String], prefix: String, in store: WKContentRuleListStore) async throws -> [WKContentRuleList] {
		var compiled: [WKContentRuleList] = []
		for (index, json) in chunks.enumerated() {
			let id = "\(chunkPrefix(for: prefix))\(index)"
			let (list, errorMessage) = await store.compileContentRuleList(identifier: id, encoded: json)
			if let errorMessage {
				throw AdblockError.compilationFailed(errorMessage)
			}
			if let list {
				compiled.append(list)
			}
		}
		await removeStaleChunks(prefix: prefix, keepingCount: chunks.count, in: store)
		return compiled
	}

	@MainActor
	static func loadExisting(prefix: String, in store: WKContentRuleListStore) async -> [WKContentRuleList] {
		var loaded: [WKContentRuleList] = []
		for entry in await chunkEntries(prefix: prefix, in: store) {
			if let list = try? await store.contentRuleList(forIdentifier: entry.id) {
				loaded.append(list)
			}
		}
		return loaded
	}

	@MainActor
	static func removeStaleChunks(prefix: String, keepingCount: Int, in store: WKContentRuleListStore) async {
		for entry in await chunkEntries(prefix: prefix, in: store) where entry.index >= keepingCount {
			try? await store.removeContentRuleList(forIdentifier: entry.id)
		}
	}
}
