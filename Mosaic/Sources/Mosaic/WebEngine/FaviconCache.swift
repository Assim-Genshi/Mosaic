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
	@ObservationIgnored private(set) var lastUpdatedHost: String?

	@ObservationIgnored private let memoryCache: NSCache<NSString, NSImage> = {
		let cache = NSCache<NSString, NSImage>()
		cache.countLimit = 256
		return cache
	}()

	@ObservationIgnored private let diskStore = FaviconDiskStore()
	@ObservationIgnored private var missingHosts: Set<String> = []
	@ObservationIgnored private var inFlightHosts: Set<String> = []
	@ObservationIgnored private var storedFingerprints: [String: Int] = [:]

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
		Task.detached(priority: .utility) { [weak self] in
			let cg = await store.loadCGImage(forHost: key)
			await MainActor.run {
				guard let self else { return }
				self.inFlightHosts.remove(key)
				if let cg {
					let image = NSImage(cgImage: cg, size: NSSize(width: 16, height: 16))
					self.memoryCache.setObject(image, forKey: key as NSString)
					self.lastUpdatedHost = key
					self.revision &+= 1
				} else {
					self.missingHosts.insert(key)
				}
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
		lastUpdatedHost = key
		revision &+= 1
		let store = diskStore
		Task.detached(priority: .utility) { await store.save(data: data, forHost: key) }
		return image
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
	private var directory: URL?
	private var existingFiles: Set<String>?

	private func ensureInitialized() -> URL? {
		if existingFiles == nil {
			directory = try? MosaicPaths.subdirectory("Favicons")
			let names = directory.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []
			existingFiles = Set(names)
		}
		return directory
	}

	func loadCGImage(forHost host: String) -> CGImage? {
		guard let dir = ensureInitialized() else { return nil }
		let filename = "\(SHA256.hash(data: Data(host.utf8)).hexString).ico"
		guard existingFiles?.contains(filename) == true else { return nil }
		let url = dir.appending(path: filename)
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
		return CGImageSourceCreateImageAtIndex(source, 0, nil)
	}

	func save(data: Data, forHost host: String) {
		guard let dir = ensureInitialized() else { return }
		let filename = "\(SHA256.hash(data: Data(host.utf8)).hexString).ico"
		let url = dir.appending(path: filename)
		if (try? MosaicPaths.writePrivateFile(data, to: url)) != nil {
			existingFiles?.insert(filename)
		}
	}
}
