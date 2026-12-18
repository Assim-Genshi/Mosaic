import AppKit
import ImageIO
import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class FaviconCache {
	static let shared = FaviconCache()

	private(set) var revision = 0

	@ObservationIgnored private let memoryCache: NSCache<NSString, NSImage> = {
		let cache = NSCache<NSString, NSImage>()
		cache.countLimit = 256
		return cache
	}()

	@ObservationIgnored private let diskStore: FaviconDiskStore
	@ObservationIgnored private var missingHosts: Set<String> = []
	@ObservationIgnored private var inFlightHosts: Set<String> = []
	@ObservationIgnored private var storedFingerprints: [String: Int] = [:]

	init(rootURL: URL = MosaicPaths.rootURL) {
		diskStore = FaviconDiskStore(rootURL: rootURL)
	}

	func cachedImage(for tab: TabRecord, isPrivate: Bool = false) -> NSImage? {
		guard !isPrivate else { return nil }
		let pinnedHost = (tab.kind == .favorite || tab.isPinnedURLDrifted)
			? tab.pinnedURL.flatMap { URL(string: $0)?.host(percentEncoded: false) }
			: nil
		let currentHost = URL(string: tab.url)?.host(percentEncoded: false) ?? ""
		return pinnedHost.flatMap { cachedImage(for: $0) } ?? cachedImage(for: currentHost)
	}

	func cachedImage(for host: String) -> NSImage? {
		let key = host.lowercased()
		guard !key.isEmpty else { return nil }
		if let hit = memoryCache.object(forKey: key as NSString) {
			return hit
		}
		guard !missingHosts.contains(key), inFlightHosts.insert(key).inserted else { return nil }

		let store = diskStore
		Task { @MainActor [weak self] in
			let cg = await Task.detached(priority: .utility) {
				await store.loadCGImage(forHost: key)
			}.value
			guard let self else { return }
			self.inFlightHosts.remove(key)
			if let cg {
				let image = NSImage(cgImage: cg, size: NSSize(width: 16, height: 16))
				self.memoryCache.setObject(image, forKey: key as NSString)
				self.revision &+= 1
			} else {
				self.missingHosts.insert(key)
			}
		}
		return nil
	}

	@discardableResult
	func store(data: Data, forHost host: String) -> NSImage? {
		let key = host.lowercased()
		guard !key.isEmpty else { return nil }
		let fingerprint = Self.fingerprint(data)
		if storedFingerprints[key] == fingerprint, let existing = memoryCache.object(forKey: key as NSString) {
			return existing
		}
		guard let image = NSImage(data: data), image.isValid else { return nil }
		missingHosts.remove(key)
		storedFingerprints[key] = fingerprint
		image.size = NSSize(width: 16, height: 16)
		memoryCache.setObject(image, forKey: key as NSString)
		revision &+= 1
		let store = diskStore
		Task.detached(priority: .utility) { await store.save(data: data, forHost: key) }
		return image
	}

	func seedMissing(_ icons: [(host: String, data: Data)], warmMemory: Bool = false) async {
		let normalized = icons.compactMap { host, data -> (host: String, data: Data)? in
			let key = host.lowercased()
			return (!key.isEmpty && !data.isEmpty) ? (key, data) : nil
		}
		guard !normalized.isEmpty else { return }
		let (seeded, decoded) = await diskStore.saveMissing(normalized, decode: warmMemory)
		guard !seeded.isEmpty else { return }
		missingHosts.subtract(seeded)
		for (host, cg) in decoded {
			let image = NSImage(cgImage: cg, size: NSSize(width: 16, height: 16))
			memoryCache.setObject(image, forKey: host as NSString)
		}
		revision &+= 1
	}

	private static func fingerprint(_ data: Data) -> Int {
		var hasher = Hasher()
		hasher.combine(data.count)
		hasher.combine(data.prefix(64))
		hasher.combine(data.suffix(64))
		return hasher.finalize()
	}
}

private actor FaviconDiskStore {
	private let rootURL: URL
	private var directory: URL?
	private var existingFiles: Set<String>?

	init(rootURL: URL) {
		self.rootURL = rootURL
	}

	private func ensureInitialized() -> URL? {
		if existingFiles == nil {
			let dir = rootURL.appending(path: "Favicons", directoryHint: .isDirectory)
			if (try? MosaicPaths.ensurePrivateDirectory(at: dir)) != nil {
				directory = dir
			}
			let names = directory.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []
			existingFiles = Set(names)
		}
		return directory
	}

	private static func filename(forHost host: String) -> String {
		"\(SHA256.hash(data: Data(host.utf8)).hexString).ico"
	}

	func loadCGImage(forHost host: String) -> CGImage? {
		guard let dir = ensureInitialized() else { return nil }
		let filename = Self.filename(forHost: host)
		guard existingFiles?.contains(filename) == true else { return nil }
		let url = dir.appending(path: filename)
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
		return CGImageSourceCreateImageAtIndex(source, 0, nil)
	}

	func save(data: Data, forHost host: String) {
		guard let dir = ensureInitialized() else { return }
		let filename = Self.filename(forHost: host)
		let url = dir.appending(path: filename)
		if (try? MosaicPaths.writePrivateFile(data, to: url)) != nil {
			existingFiles?.insert(filename)
		}
	}

	func saveMissing(_ icons: [(host: String, data: Data)], decode: Bool = false) -> (seeded: Set<String>, decoded: [(host: String, image: CGImage)]) {
		guard let dir = ensureInitialized() else { return ([], []) }
		var seeded: Set<String> = []
		var decoded: [(host: String, image: CGImage)] = []
		for (host, data) in icons {
			let filename = Self.filename(forHost: host)
			guard existingFiles?.contains(filename) != true else { continue }
			let url = dir.appending(path: filename)
			if (try? MosaicPaths.writePrivateFile(data, to: url)) != nil {
				existingFiles?.insert(filename)
				seeded.insert(host)
				if decode,
				   let source = CGImageSourceCreateWithData(data as CFData, nil),
				   let cg = CGImageSourceCreateImageAtIndex(source, 0, nil)
				{
					decoded.append((host, cg))
				}
			}
		}
		return (seeded, decoded)
	}
}
