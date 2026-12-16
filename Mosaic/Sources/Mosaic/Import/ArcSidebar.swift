import Foundation
import IdentifiedCollections

struct ArcSidebarProfile: Identifiable, Equatable, Sendable {
	let id: String
	var favorites: [ArcTab] = []
	var spaces: [ArcSpace] = []
}

struct ArcSpace: Equatable, Sendable {
	var name: String
	var iconName: String = "✨"
	var theme: SpaceTheme = .default
	var pinnedItems: [ArcSidebarItem] = []
	var todayTabs: [ArcTab] = []
}

indirect enum ArcSidebarItem: Equatable, Sendable {
	case tab(ArcTab)
	case folder(name: String, items: [ArcSidebarItem])
}

struct ArcTab: Equatable, Sendable {
	var url: String
	var title: String
	var customTitle: String?
}

enum ArcImportError: Error, LocalizedError, Equatable, Sendable {
	case invalidSidebarData

	var errorDescription: String? {
		"Arc sidebar data could not be read."
	}
}

enum ArcSidebar: Sendable {
	static let defaultProfileID = "Default"

	static func parse(
		_ data: Data,
		localProfileDirectories: Set<String>? = nil
	) throws -> [ArcSidebarProfile] {
		guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let rawContainers = (root["sidebar"] as? [String: Any])?["containers"] as? [Any]
		else { throw ArcImportError.invalidSidebarData }

		let containerPairs = alternatingPairs(rawContainers)
		let container = (containerPairs.first { ($0.0 as? String) == "global" || ($0.0 as? [String: Any])?["global"] != nil }?.1
			?? (containerPairs.isEmpty ? rawContainers.first : nil)) as? [String: Any]
		guard let container,
		      container["spaces"] != nil || container["items"] != nil || container["topAppsContainerIDs"] != nil
		else { return [] }

		let items = keyedObjects(container["items"]).objects
		let (spacesByID, fallbackOrder) = keyedObjects(container["spaces"])

		let orderedIDs = [
			container["orderedSpaceIDs"],
			nested(root, "firebaseSyncState", "syncData", "orderedSpaceIDs", "value"),
			nested(root, "sidebarSyncState", "container", "value", "orderedSpaceIDs"),
		].compactMap { $0 as? [String] }.first { !$0.isEmpty } ?? []

		var seenSpaces: Set<String> = []
		let spaceOrder = (orderedIDs + fallbackOrder)
			.filter { spacesByID[$0] != nil && seenSpaces.insert($0).inserted }

		let rawSpaces: [(raw: [String: Any], key: ProfileKey)] = spaceOrder.compactMap { spaceID in
			guard let raw = spacesByID[spaceID] else { return nil }
			let key: ProfileKey
			if let rawProfile = raw["profile"], !(rawProfile is NSNull) {
				guard let parsed = profileKey(from: rawProfile) else { return nil }
				key = parsed
			} else {
				key = .default
			}
			return (raw, key)
		}

		let localMachineID = currentMachineID(
			in: root,
			containerPairs: containerPairs,
			globalItems: items,
			spaces: rawSpaces,
			localProfileDirectories: localProfileDirectories
		)

		var profiles: IdentifiedArrayOf<ArcSidebarProfile> = []
		func updateProfile(_ id: String, _ update: (inout ArcSidebarProfile) -> Void) {
			var profile = profiles[id: id] ?? ArcSidebarProfile(id: id)
			update(&profile)
			profiles[id: id] = profile
		}

		var activeKeys: Set<ProfileKey> = [.default]
		for (raw, key) in rawSpaces {
			let resolved = (key.machineID == nil || key.machineID == localMachineID) ? key : .default
			activeKeys.insert(resolved)

			let (pinnedID, unpinnedID) = spaceContainers(from: raw)
			let pinnedItems = pinnedID.map { walkContainer($0, items: items) } ?? []
			let todayTabs = unpinnedID.map { flattenTabs(walkContainer($0, items: items)) } ?? []
			let customInfo = raw["customInfo"] as? [String: Any]

			updateProfile(resolved.id) {
				$0.spaces.append(
					ArcSpace(
						name: (raw["title"] as? String)?.nonEmptyTrimmed ?? "Space",
						iconName: icon(from: customInfo),
						theme: theme(from: customInfo),
						pinnedItems: pinnedItems,
						todayTabs: todayTabs
					)
				)
			}
		}

		for (rawKey, rawID) in alternatingPairs(container["topAppsContainerIDs"]) {
			guard let key = profileKey(from: rawKey),
			      activeKeys.contains(key),
			      let containerID = rawID as? String
			else { continue }
			let tabs = flattenTabs(walkContainer(containerID, items: items))
			if !tabs.isEmpty {
				updateProfile(key.id) { $0.favorites.append(contentsOf: tabs) }
			}
		}

		return Array(profiles)
	}

	// MARK: - Alternating Arrays & Containers

	private struct ProfileKey: Hashable {
		let id: String
		let machineID: String?

		static let `default` = Self(id: ArcSidebar.defaultProfileID, machineID: nil)
	}

	private static func currentMachineID(
		in root: [String: Any],
		containerPairs: [(Any, Any)],
		globalItems: [String: [String: Any]],
		spaces: [(raw: [String: Any], key: ProfileKey)],
		localProfileDirectories: Set<String>?
	) -> String? {
		var dirsByMachine: [String: Set<String>] = [:]
		for (_, key) in spaces {
			if let machineID = key.machineID {
				dirsByMachine[machineID, default: []].insert(key.id)
			}
		}
		guard !dirsByMachine.isEmpty else { return nil }

		// Little Arc (`littleBrowser`) windows are strictly local to this Mac and never synced.
		let littleArcDevice = containerPairs
			.filter { ($0.0 as? [String: Any])?["littleBrowser"] != nil }
			.flatMap { keyedObjects(($0.1 as? [String: Any])?["items"]).objects.values }
			.compactMap { item -> (String, Double)? in
				guard let device = (item["originatingDevice"] as? String)?.nonEmptyTrimmed else { return nil }
				return (device, (item["createdAt"] as? NSNumber)?.doubleValue ?? -.infinity)
			}
			.max { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 < $1.1 }?.0
		if let littleArcDevice { return littleArcDevice }

		let localDirs = localProfileDirectories?.isEmpty == false ? localProfileDirectories : nil
		var candidates = Set(dirsByMachine.keys)
		if let localDirs {
			candidates = candidates.filter { dirsByMachine[$0]?.contains(where: localDirs.contains) == true }
		}
		guard candidates.count > 1 else { return candidates.first }

		var latest: [String: Double] = [:]
		func record(_ device: Any?, at time: Any?) {
			guard let id = (device as? String)?.nonEmptyTrimmed, candidates.contains(id),
			      let ts = (time as? NSNumber)?.doubleValue
			else { return }
			latest[id] = max(latest[id] ?? -.infinity, ts)
		}
		if let sync = nested(root, "firebaseSyncState", "syncData") as? [String: Any] {
			let entries = [sync["orderedSpaceIDs"] as? [String: Any]].compactMap(\.self)
				+ ["spaceModels", "items"].flatMap { keyedObjects(sync[$0]).objects.values }
			for entry in entries {
				record(entry["lastChangedDevice"], at: entry["lastChangeDate"])
			}
		}
		for item in globalItems.values {
			record(item["originatingDevice"], at: item["createdAt"])
		}

		func rank(_ id: String) -> (Int, Double) {
			let allLocal = localDirs.map { dirsByMachine[id]?.isSubset(of: $0) == true } == true ? 1 : 0
			return (allLocal, latest[id] ?? -.infinity)
		}
		return candidates.sorted().max { rank($0) < rank($1) }
	}

	private static func alternatingPairs(_ raw: Any?) -> [(Any, Any)] {
		guard let array = raw as? [Any], array.count >= 2 else { return [] }
		return stride(from: 0, to: array.count - 1, by: 2).map { (array[$0], array[$0 + 1]) }
	}

	private static func keyedObjects(_ raw: Any?) -> (objects: [String: [String: Any]], order: [String]) {
		var objects: [String: [String: Any]] = [:]
		var order: [String] = []
		for (key, value) in alternatingPairs(raw) {
			guard let id = key as? String, let dict = value as? [String: Any] else { continue }
			if objects[id] == nil {
				order.append(id)
			}
			objects[id] = dict
		}
		return (objects, order)
	}

	private static func profileKey(from raw: Any) -> ProfileKey? {
		if let str = raw as? String {
			if str == "default" { return .default }
			return str.nonEmptyTrimmed.map { ProfileKey(id: $0, machineID: nil) }
		}
		guard let dict = raw as? [String: Any] else { return nil }
		if dict["default"] != nil {
			return .default
		}
		if let custom = dict["custom"] as? [String: Any] {
			let payload = (custom["_0"] as? [String: Any]) ?? custom
			guard let directory = (payload["directoryBasename"] as? String)?.nonEmptyTrimmed
				?? (payload["directoryName"] as? String)?.nonEmptyTrimmed
			else { return nil }
			return ProfileKey(id: directory, machineID: (payload["machineID"] as? String)?.nonEmptyTrimmed)
		}
		return nil
	}

	private static func spaceContainers(from rawSpace: [String: Any]) -> (pinned: String?, unpinned: String?) {
		var pinned: String?
		var unpinned: String?
		for key in ["newContainerIDs", "containerIDs"] {
			for (rawKey, rawValue) in alternatingPairs(rawSpace[key]) {
				guard let id = rawValue as? String else { continue }
				let dict = rawKey as? [String: Any]
				if (rawKey as? String) == "pinned" || dict?["pinned"] != nil {
					pinned = pinned ?? id
				} else if (rawKey as? String) == "unpinned" || dict?["unpinned"] != nil {
					unpinned = unpinned ?? id
				}
			}
		}
		return (pinned, unpinned)
	}

	// MARK: - Tree Walk

	private static func walkContainer(_ id: String, items: [String: [String: Any]]) -> [ArcSidebarItem] {
		var visited: Set<String> = []
		guard visited.insert(id).inserted, let childIDs = items[id]?["childrenIds"] as? [String] else { return [] }
		return childIDs.flatMap { walkItem($0, items: items, visited: &visited) }
	}

	private static func walkItem(_ id: String, items: [String: [String: Any]], visited: inout Set<String>) -> [ArcSidebarItem] {
		guard visited.insert(id).inserted, let item = items[id], let data = item["data"] as? [String: Any] else { return [] }

		if let tabData = data["tab"] as? [String: Any] {
			guard let rawURL = (tabData["savedURL"] as? String)?.nonEmptyTrimmed,
			      let url = URL(string: rawURL), url.isHTTPOrHTTPS, url.normalizedHost != nil
			else { return [] }
			let title = URLResolver.resolvedTitle(tabData["savedTitle"] as? String, for: url)
			let renamed = (item["title"] as? String)?.nonEmptyTrimmed
			return [.tab(ArcTab(url: url.absoluteString, title: title, customTitle: renamed == title ? nil : renamed))]
		}
		if let list = data["list"] as? [String: Any] {
			guard list["automaticLiveFolderData"] == nil else { return [] }
			let children = (item["childrenIds"] as? [String] ?? []).flatMap { walkItem($0, items: items, visited: &visited) }
			return [.folder(name: (item["title"] as? String)?.nonEmptyTrimmed ?? "Folder", items: children)]
		}
		if data["splitView"] != nil || data["itemContainer"] != nil {
			return (item["childrenIds"] as? [String] ?? []).flatMap { walkItem($0, items: items, visited: &visited) }
		}
		return []
	}

	static func flattenTabs(_ items: [ArcSidebarItem]) -> [ArcTab] {
		items.flatMap {
			switch $0 {
				case let .tab(tab): [tab]
				case let .folder(_, children): flattenTabs(children)
			}
		}
	}

	// MARK: - Icons & Themes

	private static let iconMap: [(prefix: String, emoji: String)] = [
		("house", "🏠"), ("home", "🏠"), ("star", "⭐️"), ("sparkles", "✨"),
		("briefcase", "💼"), ("bag", "💼"), ("building", "🏢"), ("graduationcap", "🎓"),
		("bookmark", "🔖"), ("book", "📚"), ("terminal", "💻"), ("laptop", "💻"), ("code", "💻"),
		("wrench", "🛠️"), ("hammer", "🛠️"), ("gear", "⚙️"), ("bolt", "⚡️"), ("flash", "⚡️"), ("flame", "🔥"),
		("globe", "🌐"), ("gamecontroller", "🎮"), ("music", "🎵"), ("headphones", "🎧"), ("film", "🎬"), ("camera", "📷"),
		("cart", "🛒"), ("leaf", "🌿"), ("sun", "☀️"), ("moon", "🌙"), ("heart", "❤️"),
		("paperplane", "✈️"), ("envelope", "✉️"), ("bubble", "💬"), ("folder", "📁"), ("tray", "📥"), ("filetray", "📥"),
		("layers", "🗂️"), ("palette", "🎨"), ("paintbrush", "🎨"), ("lightbulb", "💡"), ("rocket", "🚀"), ("person", "👤"),
	]

	private static func icon(from customInfo: [String: Any]?) -> String {
		guard let iconType = customInfo?["iconType"] as? [String: Any] else { return "✨" }
		for key in ["emoji_v2", "emoji"] {
			if let first = (iconType[key] as? String)?.nonEmptyTrimmed?.first {
				return String(first)
			}
		}
		if let rawEmoji = iconType["emoji"], !(rawEmoji is Bool),
		   let codePoint = (rawEmoji as? NSNumber)?.uint32Value,
		   codePoint > 0x20,
		   let scalar = UnicodeScalar(codePoint) {
			return String(scalar)
		}
		if let raw = (iconType["icon"] as? String)?.nonEmptyTrimmed {
			let normalized = raw.lowercased().replacing(".fill", with: "").replacing(".circle", with: "").replacing(".", with: "")
			if let match = iconMap.first(where: { normalized.hasPrefix($0.prefix) }) {
				return match.emoji
			}
		}
		return "✨"
	}

	private static func nested(_ value: Any?, _ path: String...) -> Any? {
		path.reduce(value) { ($0 as? [String: Any])?[$1] }
	}

	private static func theme(from customInfo: [String: Any]?) -> SpaceTheme {
		guard let windowTheme = customInfo?["windowTheme"] as? [String: Any] else { return .default }
		let palette = windowTheme["primaryColorPalette"] as? [String: Any]
		let styleColor = nested(windowTheme, "background", "single", "_0", "style", "color", "_0") as? [String: Any]

		let singleRGB = parseRGB(nested(styleColor, "blendedSingleColor", "_0", "color"))
		let gradientRGBs = (nested(styleColor, "blendedGradient", "_0", "baseColors") as? [[String: Any]])?
			.compactMap(parseRGB) ?? []

		guard let base = singleRGB
			?? gradientRGBs.first
			?? parseRGB(palette?["shaded"])
			?? parseRGB(palette?["shadedDark"])
			?? parseRGB(styleColor?["blendedSingleColor"])
			?? parseRGB(palette?["midTone"])
		else { return .default }

		let isDark = SpaceTheme.isDarkRGB(r: base.r, g: base.g, b: base.b)
		let accentRGB = isDark ? parseRGB(palette?["midTone"]) : parseRGB(palette?["shaded"])
		let gradientHexes = singleRGB == nil && gradientRGBs.count >= 2
			? gradientRGBs.map { SpaceTheme.formatHexRGB(r: $0.r, g: $0.g, b: $0.b) }
			: []
		return SpaceTheme.resolve(
			tintHex: SpaceTheme.formatHexRGB(r: base.r, g: base.g, b: base.b),
			accentHex: accentRGB.map { SpaceTheme.formatHexRGB(r: $0.r, g: $0.g, b: $0.b) },
			gradientHexes: gradientHexes
		)
	}

	private static func parseRGB(_ value: Any?) -> (r: Double, g: Double, b: Double)? {
		guard let dict = value as? [String: Any],
		      let r = (dict["red"] as? NSNumber)?.doubleValue,
		      let g = (dict["green"] as? NSNumber)?.doubleValue,
		      let b = (dict["blue"] as? NSNumber)?.doubleValue
		else { return nil }
		if let alpha = (dict["alpha"] as? NSNumber)?.doubleValue, alpha <= 0 {
			return nil
		}
		return (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
	}
}
