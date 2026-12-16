import AppKit
import Sharing
import Version
import Foundation
import Observation
import Dependencies

enum UpdateHint: Equatable, Sendable {
	case available
	case updated(releaseURL: URL)
}

enum UpdateCheckResult: Equatable, Sendable {
	case updateAvailable
	case upToDate
	case failed
}

enum LaunchCeremony: Equatable, Sendable {
	case none
	case firstRun
	case updated(releaseURL: URL, animatedRelaunch: Bool = false)
}

struct GitHubRelease: Decodable, Equatable, Sendable {
	struct Asset: Decodable, Equatable, Sendable {
		let name: String
		let browserDownloadURL: URL

		enum CodingKeys: String, CodingKey {
			case name
			case browserDownloadURL = "browser_download_url"
		}
	}

	let tagName: String
	let htmlURL: URL
	let draft: Bool
	let prerelease: Bool
	let assets: [Asset]

	enum CodingKeys: String, CodingKey {
		case tagName = "tag_name"
		case htmlURL = "html_url"
		case draft, prerelease, assets
	}
}

struct InstallableRelease: Equatable, Sendable {
	let version: Version
	let releaseURL: URL
	let zipURL: URL
}

struct StagedUpdate: Codable, Equatable, Sendable {
	let version: String
	let releaseURL: URL
	let appPath: String
}

@MainActor
@Observable
final class AppUpdater {
	nonisolated static let repository = "m1guelpf/Mosaic"
	nonisolated static let expectedBundleID = "build.miguel.Mosaic"
	nonisolated static let expectedTeamID = "LR4RJT6586"
	nonisolated static let latestReleaseEndpoint = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
	nonisolated static let relaunchFlag = "--update-relaunch"

	private static let initialCheckDelay: Duration = .seconds(4)
	private static let pollInterval: Duration = .seconds(30 * 60)

	private(set) var hint: UpdateHint?
	private(set) var isRestartingForUpdate = false

	@ObservationIgnored private let currentVersion: Version
	@ObservationIgnored let currentVersionString: String
	@ObservationIgnored private let bundleURL: URL
	@ObservationIgnored private let stagingDirectory: URL
	@ObservationIgnored private let session: URLSession
	@ObservationIgnored private var stagedUpdate: StagedUpdate?
	@ObservationIgnored private var pollTask: Task<Void, Never>?
	@ObservationIgnored private var activeCheckTask: Task<UpdateCheckResult, Never>?
	@ObservationIgnored private var lastETag: String?
	@ObservationIgnored private var didSpawnInstallHelper = false

	@ObservationIgnored @Shared(.automaticallyUpdate) private var automaticallyUpdate
	@ObservationIgnored @Shared(.lastLaunchedVersion) private var lastLaunchedVersion
	@ObservationIgnored @Shared(.pendingUpdatedReleaseURL) private var pendingUpdatedReleaseURL

	init(
		currentVersionString: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0",
		bundleURL: URL = Bundle.main.bundleURL,
		stagingDirectory: URL = AppUpdater.defaultStagingDirectory(),
		session: URLSession = .shared
	) {
		self.currentVersionString = currentVersionString
		currentVersion = Version(tolerant: currentVersionString) ?? .null
		self.bundleURL = bundleURL
		self.stagingDirectory = stagingDirectory
		self.session = session
	}

	nonisolated static func defaultStagingDirectory() -> URL {
		@Dependency(\.mosaicStorageRoot) var storageRoot
		if let storageRoot {
			return storageRoot.appending(path: "Updates", directoryHint: .isDirectory)
		}
		let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
			?? FileManager.default.temporaryDirectory
		return appSupport.appending(path: "\(expectedBundleID)/Updates", directoryHint: .isDirectory)
	}

	nonisolated static func selectInstallableRelease(from release: GitHubRelease, currentVersion: Version) -> InstallableRelease? {
		guard !release.draft, !release.prerelease,
		      let version = Version(tolerant: release.tagName),
		      version > currentVersion,
		      let zipAsset = release.assets.first(where: { isAppZipAsset($0.name) }) else { return nil }
		return InstallableRelease(version: version, releaseURL: release.htmlURL, zipURL: zipAsset.browserDownloadURL)
	}

	nonisolated static func isAppZipAsset(_ name: String) -> Bool {
		let lower = name.lowercased()
		return lower.hasSuffix(".zip") && !lower.hasSuffix(".dsym.zip")
	}

	nonisolated static func defaultReleaseURL(for versionString: String) -> URL {
		let tag = versionString.hasPrefix("v") ? versionString : "v\(versionString)"
		return URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!
	}

	// MARK: - Launch Ceremony & Lifecycle

	func evaluateLaunchCeremony(
		isUpdateRelaunch: Bool = CommandLine.arguments.contains(AppUpdater.relaunchFlag)
	) -> LaunchCeremony {
		let previousString = lastLaunchedVersion
		if previousString.isEmpty {
			$lastLaunchedVersion.withLock { $0 = currentVersionString }
			clearStagingDirectory()
			return .firstRun
		}

		let previousVersion = Version(tolerant: previousString) ?? .null
		if currentVersion > previousVersion {
			$lastLaunchedVersion.withLock { $0 = currentVersionString }
			clearStagingDirectory()
			let url = URL(string: pendingUpdatedReleaseURL) ?? Self.defaultReleaseURL(for: currentVersionString)
			$pendingUpdatedReleaseURL.withLock { $0 = "" }
			return .updated(releaseURL: url, animatedRelaunch: isUpdateRelaunch)
		}

		if previousString != currentVersionString {
			$lastLaunchedVersion.withLock { $0 = currentVersionString }
		}
		restoreStagedUpdateIfValid()
		return .none
	}

	func revealUpdatedHint(releaseURL: URL) {
		guard stagedUpdate == nil else { return }
		hint = .updated(releaseURL: releaseURL)
	}

	func dismissUpdatedHint() {
		if case .updated = hint {
			hint = nil
		}
	}

	func start() {
		guard pollTask == nil else { return }
		pollTask = Task { [weak self] in
			try? await Task.sleep(for: Self.initialCheckDelay)
			while !Task.isCancelled {
				await self?.checkForUpdates()
				try? await Task.sleep(for: Self.pollInterval)
			}
		}
	}

	func stop() {
		pollTask?.cancel()
		pollTask = nil
		activeCheckTask?.cancel()
		activeCheckTask = nil
	}

	@discardableResult
	func restartAndUpdate() -> URL? {
		guard let staged = stagedUpdate else { return nil }
		guard Self.canInstallInPlace(targetApp: bundleURL, stagedApp: URL(fileURLWithPath: staged.appPath)) else {
			return staged.releaseURL
		}
		isRestartingForUpdate = true
		NSApp.terminate(nil)
		return nil
	}

	func cancelRestartForUpdate() {
		isRestartingForUpdate = false
	}

	var shouldInstallStagedUpdateOnQuit: Bool {
		guard !didSpawnInstallHelper, isRestartingForUpdate || automaticallyUpdate, let staged = stagedUpdate else { return false }
		return Self.canInstallInPlace(targetApp: bundleURL, stagedApp: URL(fileURLWithPath: staged.appPath))
	}

	func installStagedUpdateOnQuitIfNeeded() {
		guard shouldInstallStagedUpdateOnQuit, let staged = stagedUpdate else { return }
		let stagedApp = URL(fileURLWithPath: staged.appPath)

		didSpawnInstallHelper = true
		$pendingUpdatedReleaseURL.withLock { $0 = staged.releaseURL.absoluteString }
		_ = Self.spawnInstallHelper(
			pid: ProcessInfo.processInfo.processIdentifier,
			stagedApp: stagedApp,
			targetApp: bundleURL,
			stagingDir: stagingDirectory,
			relaunch: isRestartingForUpdate
		)
	}

	// MARK: - Background Check, Download & Staging

	@discardableResult
	func checkForUpdates() async -> UpdateCheckResult {
		if let existing = activeCheckTask {
			return await existing.value
		}
		let task = Task { @MainActor [weak self] () -> UpdateCheckResult in
			guard let self else { return .failed }
			return await self.performCheckForUpdates()
		}
		activeCheckTask = task
		let result = await task.value
		if activeCheckTask == task {
			activeCheckTask = nil
		}
		return result
	}

	private func performCheckForUpdates() async -> UpdateCheckResult {
		if let existing = stagedUpdate, !FileManager.default.fileExists(atPath: existing.appPath) {
			stagedUpdate = nil
			lastETag = nil
		}

		do {
			var request = URLRequest(url: Self.latestReleaseEndpoint)
			request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
			request.setValue("Mosaic/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
			if let lastETag {
				request.setValue(lastETag, forHTTPHeaderField: "If-None-Match")
			}

			let (data, response) = try await session.data(for: request)
			guard let http = response as? HTTPURLResponse else { return .failed }
			if http.statusCode == 304 {
				if let existing = stagedUpdate, FileManager.default.fileExists(atPath: existing.appPath) {
					hint = .available
					return .updateAvailable
				}
				return .upToDate
			}
			guard (200..<300).contains(http.statusCode) else { return .failed }

			let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
			let candidate = Self.selectInstallableRelease(from: release, currentVersion: currentVersion)

			// Don't cache ETag while a newer release exists without a zip asset yet.
			let awaitingAsset = candidate == nil && !release.draft && !release.prerelease
				&& (Version(tolerant: release.tagName).map { $0 > currentVersion } ?? false)
			lastETag = awaitingAsset ? nil : http.value(forHTTPHeaderField: "ETag")

			guard let candidate else { return .upToDate }
			if let existing = stagedUpdate,
			   Version(tolerant: existing.version) == candidate.version,
			   FileManager.default.fileExists(atPath: existing.appPath)
			{
				hint = .available
				return .updateAvailable
			}

			let staged = try await downloadAndStage(candidate)
			stagedUpdate = staged
			hint = .available
			return .updateAvailable
		} catch {
			return .failed
		}
	}

	private func downloadAndStage(_ release: InstallableRelease) async throws -> StagedUpdate {
		let (tempZip, response) = try await session.download(from: release.zipURL)
		defer { try? FileManager.default.removeItem(at: tempZip) }
		guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
			throw URLError(.badServerResponse)
		}

		let stagingDir = stagingDirectory
		let currentVer = currentVersion
		let stagedApp = try await Task.detached(priority: .utility) {
			try Self.unpackAndVerify(zipURL: tempZip, stagingDirectory: stagingDir, currentVersion: currentVer)
		}.value

		let staged = StagedUpdate(version: release.version.description, releaseURL: release.releaseURL, appPath: stagedApp.path)
		try Self.writeStagedMetadata(staged, in: stagingDir)
		return staged
	}

	private func restoreStagedUpdateIfValid() {
		guard let staged = Self.readStagedMetadata(in: stagingDirectory),
		      let stagedVersion = Version(tolerant: staged.version),
		      stagedVersion > currentVersion,
		      FileManager.default.fileExists(atPath: staged.appPath) else
		{
			clearStagingDirectory()
			return
		}
		stagedUpdate = staged
		hint = .available
	}

	private func clearStagingDirectory() {
		stagedUpdate = nil
		try? FileManager.default.removeItem(at: stagingDirectory)
	}

	// MARK: - Verification, Metadata & Atomic Swap

	private nonisolated static var metadataFilename: String {
		"staged.json"
	}

	private nonisolated static func writeStagedMetadata(_ staged: StagedUpdate, in directory: URL) throws {
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		let data = try JSONEncoder().encode(staged)
		try data.write(to: directory.appending(path: metadataFilename), options: .atomic)
	}

	private nonisolated static func readStagedMetadata(in directory: URL) -> StagedUpdate? {
		guard let data = try? Data(contentsOf: directory.appending(path: metadataFilename)) else { return nil }
		return try? JSONDecoder().decode(StagedUpdate.self, from: data)
	}

	private nonisolated static func unpackAndVerify(zipURL: URL, stagingDirectory: URL, currentVersion: Version) throws -> URL {
		let fm = FileManager.default
		try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

		let unpackDir = stagingDirectory.appending(path: "unpack-\(UUID().uuidString)", directoryHint: .isDirectory)
		try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
		defer { try? fm.removeItem(at: unpackDir) }

		let ditto = runProcessSync("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, unpackDir.path])
		guard ditto.status == 0 else { throw CocoaError(.fileReadCorruptFile) }

		let contents = try fm.contentsOfDirectory(at: unpackDir, includingPropertiesForKeys: nil)
		guard let extractedApp = contents.first(where: { $0.pathExtension == "app" }),
		      let bundle = Bundle(url: extractedApp),
		      bundle.bundleIdentifier == expectedBundleID,
		      bundle.version > currentVersion else { throw CocoaError(.fileReadCorruptFile) }

		let verify = runProcessSync("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedApp.path])
		guard verify.status == 0 else { throw CocoaError(.fileReadNoPermission) }

		let info = runProcessSync("/usr/bin/codesign", arguments: ["-dv", extractedApp.path])
		guard info.status == 0, info.stderr.contains("TeamIdentifier=\(expectedTeamID)") else {
			throw CocoaError(.fileReadNoPermission)
		}

		let destination = stagingDirectory.appending(path: extractedApp.lastPathComponent, directoryHint: .isDirectory)
		if fm.fileExists(atPath: destination.path) {
			try fm.removeItem(at: destination)
		}
		try fm.moveItem(at: extractedApp, to: destination)
		return destination
	}

	private nonisolated static func runProcessSync(_ executablePath: String, arguments: [String]) -> (status: Int32, stderr: String) {
		let process = Process()
		let errPipe = Pipe()
		process.executableURL = URL(fileURLWithPath: executablePath)
		process.arguments = arguments
		process.standardOutput = FileHandle.nullDevice
		process.standardError = errPipe
		do {
			try process.run()
			let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
			process.waitUntilExit()
			return (process.terminationStatus, String(decoding: errData, as: UTF8.self))
		} catch {
			return (-1, "")
		}
	}

	nonisolated static func canInstallInPlace(targetApp: URL, stagedApp: URL) -> Bool {
		let fm = FileManager.default
		guard targetApp.pathExtension == "app",
		      !targetApp.path.contains("/AppTranslocation/"),
		      fm.fileExists(atPath: stagedApp.path),
		      fm.isWritableFile(atPath: targetApp.deletingLastPathComponent().path) else { return false }
		return true
	}

	private static let installScript = #"""
	trap '' HUP
	PID="$1"
	STAGED="$2"
	TARGET="$3"
	STAGING_DIR="$4"
	RELAUNCH="$5"
	BACKUP="${TARGET}.previous.$$"

	i=0
	while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 300 ]; do
		sleep 0.05
		i=$((i + 1))
	done
	kill -0 "$PID" 2>/dev/null && exit 1

	xattr -dr com.apple.quarantine "$STAGED" 2>/dev/null || true

	if mv "$TARGET" "$BACKUP"; then
		if mv "$STAGED" "$TARGET"; then
			rm -rf "$BACKUP" "$STAGING_DIR"
		else
			mv "$BACKUP" "$TARGET"
			exit 1
		fi
	else
		exit 1
	fi

	if [ "$RELAUNCH" = "1" ]; then
		open "$TARGET" --args --update-relaunch
	fi
	"""#

	@discardableResult
	private static func spawnInstallHelper(
		pid: Int32, stagedApp: URL, targetApp: URL, stagingDir: URL, relaunch: Bool
	) -> Bool {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: "/bin/sh")
		process.arguments = [
			"-c", installScript, "--",
			String(pid), stagedApp.path, targetApp.path, stagingDir.path, relaunch ? "1" : "0",
		]
		process.standardInput = FileHandle.nullDevice
		process.standardOutput = FileHandle.nullDevice
		process.standardError = FileHandle.nullDevice
		do {
			try process.run()
			return true
		} catch {
			return false
		}
	}
}
