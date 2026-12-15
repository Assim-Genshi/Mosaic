import ImageIO
import Foundation
import UniformTypeIdentifiers

struct PersistedTabState: Sendable {
	let interactionState: Data?
	let sessionStorage: Data?
}

actor TabStatePersistence {
	private let directoryURL: URL
	private var didEnsureDirectory = false

	init(directoryURL: URL? = nil) {
		self.directoryURL = directoryURL ?? MosaicPaths.rootURL.appending(path: "TabState", directoryHint: .isDirectory)
	}

	func save(_ state: PersistedTabState, for tabID: UUID) {
		guard let urls = stateURLs(for: tabID, createDirectory: true) else { return }
		if let nav = state.interactionState {
			try? MosaicPaths.writePrivateFile(nav, to: urls.nav)
		}
		if let ss = state.sessionStorage {
			try? MosaicPaths.writePrivateFile(ss, to: urls.sessionStorage)
		}
	}

	func load(for tabID: UUID) -> PersistedTabState {
		guard let urls = stateURLs(for: tabID, createDirectory: false) else {
			return PersistedTabState(interactionState: nil, sessionStorage: nil)
		}
		return PersistedTabState(
			interactionState: try? Data(contentsOf: urls.nav),
			sessionStorage: try? Data(contentsOf: urls.sessionStorage)
		)
	}

	func saveSnapshot(_ image: CGImage, for tabID: UUID) {
		guard let url = stateURLs(for: tabID, createDirectory: true)?.snapshot else { return }
		let data = NSMutableData()
		guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
		CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
		guard CGImageDestinationFinalize(dest) else { return }
		try? MosaicPaths.writePrivateFile(data as Data, to: url)
	}

	func loadSnapshot(for tabID: UUID) -> CGImage? {
		guard let url = stateURLs(for: tabID, createDirectory: false)?.snapshot,
		      let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
		return CGImageSourceCreateImageAtIndex(source, 0, nil)
	}

	func removeSnapshot(for tabID: UUID) {
		guard let url = stateURLs(for: tabID, createDirectory: false)?.snapshot else { return }
		try? FileManager.default.removeItem(at: url)
	}

	func remove(for tabID: UUID, keepSnapshot: Bool = false) {
		guard let urls = stateURLs(for: tabID, createDirectory: false) else { return }
		try? FileManager.default.removeItem(at: urls.nav)
		try? FileManager.default.removeItem(at: urls.sessionStorage)
		if !keepSnapshot {
			try? FileManager.default.removeItem(at: urls.snapshot)
		}
	}

	private func stateURLs(for tabID: UUID, createDirectory: Bool) -> (nav: URL, sessionStorage: URL, snapshot: URL)? {
		if createDirectory, !didEnsureDirectory {
			guard (try? MosaicPaths.ensurePrivateDirectory(at: directoryURL)) != nil else { return nil }
			didEnsureDirectory = true
		}
		return (
			nav: directoryURL.appending(path: "\(tabID.uuidString).nav"),
			sessionStorage: directoryURL.appending(path: "\(tabID.uuidString).ss"),
			snapshot: directoryURL.appending(path: "\(tabID.uuidString).jpg")
		)
	}
}
