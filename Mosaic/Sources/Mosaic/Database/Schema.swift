import Foundation
import SQLiteData

extension TabKind: QueryBindable {}
extension SitePermissionState: QueryBindable {}

@Table
struct Profile: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var name: String
	var createdAt: Date = Date()
	var searchEngineID: String = SearchEngine.google.id
	var liveSearchSuggestions = true
	var autoArchiveHours = 12
}

@Table
struct Space: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var profileID: Profile.ID
	var name: String
	var iconName = "✨"
	var tintHex: String = SpaceTheme.default.tintHex
	var accentHex: String = SpaceTheme.default.accentHex
	var gradientHexes: String?
	var sortOrder = 0
	var activeTabID: UUID?
	var isPinnedExpanded = true
}

@Table
struct Folder: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var spaceID: Space.ID
	var parentFolderID: Folder.ID?
	var name: String
	var isExpanded = true
	var sortOrder = 0
}

@Table
struct TabRecord: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var profileID: Profile.ID
	var spaceID: Space.ID?
	var folderID: Folder.ID?
	var kind: TabKind = .today
	var title = "New Tab"
	var url: String
	var pinnedURL: String?
	var sortOrder = 0
	var createdAt: Date = Date()
	var lastActivatedAt: Date?
	var lastNavigatedAt: Date?
	var isMuted = false
	var customTitle: String?

	var lastActiveAt: Date {
		Swift.max(createdAt, Swift.max(lastActivatedAt ?? .distantPast, lastNavigatedAt ?? .distantPast))
	}

	func belongs(to space: Space) -> Bool {
		spaceID == space.id || (kind == .favorite && profileID == space.profileID)
	}
}

@Table
struct HistoryVisit: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var profileID: Profile.ID
	var url: String
	var title: String
	var host: String
	var visitedAt: Date = Date()
	var visitCount = 1
	var typedCount = 0
}

@Table
struct PaletteSelection: Identifiable, Equatable, Hashable, Sendable {
	@Selection
	struct ID: Hashable, Sendable {
		let profileID: Profile.ID
		let query: String
	}

	let id: ID
	var targetKey: String
	var selectedAt: Date = Date()
}

@Table("historyVisitsFTS")
struct HistoryVisitFTS: FTS5 {
	@Column(primaryKey: true) let rowid: Int
	let url: String
	let title: String
	let host: String
}

enum SitePermissionState: String, Equatable, Hashable, Sendable, CaseIterable {
	case `default`
	case granted
	case denied

	var displayLabel: String {
		switch self {
			case .default: "Ask"
			case .granted: "Allowed"
			case .denied: "Blocked"
		}
	}
}

enum SitePermissionKind: String, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
	case camera, microphone, location, notifications, speechRecognition

	var id: Self {
		self
	}

	private var spec: (title: String, symbol: String, keyPath: WritableKeyPath<SiteSetting, SitePermissionState>) {
		switch self {
			case .camera: ("Camera", "video.fill", \.cameraPermission)
			case .microphone: ("Microphone", "mic.fill", \.microphonePermission)
			case .location: ("Location", "location.fill", \.locationPermission)
			case .notifications: ("Notifications", "bell.fill", \.notificationPermission)
			case .speechRecognition: ("Speech Recognition", "waveform", \.speechRecognitionPermission)
		}
	}

	var title: String {
		spec.title
	}

	var symbol: String {
		spec.symbol
	}

	var keyPath: WritableKeyPath<SiteSetting, SitePermissionState> {
		spec.keyPath
	}
}

@Table
struct SiteSetting: Identifiable, Equatable, Hashable, Sendable {
	@Selection
	struct ID: Hashable, Sendable {
		let profileID: Profile.ID
		let host: String
	}

	let id: ID
	var adblockEnabled = true
	var pageZoom = 1.0
	var notificationPermission: SitePermissionState = .default
	var cameraPermission: SitePermissionState = .default
	var microphonePermission: SitePermissionState = .default
	var locationPermission: SitePermissionState = .default
	var speechRecognitionPermission: SitePermissionState = .default
	var autoPictureInPicture = true
	var neverTranslate = false
}

struct ExtensionManifestMetadata: Codable, Equatable, Hashable, Sendable {
	var requiredPermissions: [String] = []
	var compatPermissions: [String] = []
	var unsupportedPermissions: [String] = []
	var hasServiceWorker = false

	var usesNativeMessaging: Bool {
		requiredPermissions.contains("nativeMessaging")
	}

	var needsCompatBridge: Bool {
		!compatPermissions.isEmpty || hasServiceWorker
	}
}

@Table
struct InstalledExtension: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var profileID: Profile.ID
	var chromeID: String?
	var name: String
	var version = ""
	var folderName: String
	var isEnabled = true
	var isPinned = false
	var allowInPrivate = false
	var installedAt: Date = Date()
	@Column("siteAccessPolicyJSON", as: ExtensionSiteAccessPolicy.JSONRepresentation.self)
	var siteAccessPolicy = ExtensionSiteAccessPolicy()
	@Column("manifestMetaJSON", as: ExtensionManifestMetadata.JSONRepresentation.self)
	var manifestMeta = ExtensionManifestMetadata()
}

@Table
struct AdblockList: Identifiable, Equatable, Hashable, Sendable {
	let id: UUID
	var name: String
	var sourceURL: String
	var etag: String?
	var lastUpdatedAt: Date?
	var ruleCount = 0
	var isEnabled = true
}
