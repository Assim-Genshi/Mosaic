import AppKit
@testable import Mosaic
import Sharing
import Testing
import Version
import Foundation
import Dependencies
import Synchronization

extension CoreSuite {
	@Suite("AppUpdater", .serialized)
	struct AppUpdaterTests {
		private static let releaseURL = URL(string: "https://github.com/m1guelpf/Mosaic/releases/tag/v1.1.0")!
		private static let zipURL = URL(string: "https://github.com/m1guelpf/Mosaic/releases/download/v1.1.0/Mosaic.zip")!
		private static let dsymURL = URL(string: "https://github.com/m1guelpf/Mosaic/releases/download/v1.1.0/Mosaic.app.dSYM.zip")!

		@Test func `Selects newer published release only when a non-dSYM zip asset is present`() throws {
			let current = try #require(Version(tolerant: "1.0"))
			let zip = GitHubRelease.Asset(name: "Mosaic.zip", browserDownloadURL: Self.zipURL)
			let dsym = GitHubRelease.Asset(name: "Mosaic.app.dSYM.zip", browserDownloadURL: Self.dsymURL)
			let txt = GitHubRelease.Asset(name: "checksums.txt", browserDownloadURL: Self.releaseURL)

			let rejected = [
				GitHubRelease(tagName: "v1.1.0", htmlURL: Self.releaseURL, draft: false, prerelease: false, assets: []),
				GitHubRelease(tagName: "v1.1.0", htmlURL: Self.releaseURL, draft: false, prerelease: false, assets: [dsym, txt]),
				GitHubRelease(tagName: "v1.0.0", htmlURL: Self.releaseURL, draft: false, prerelease: false, assets: [zip]),
				GitHubRelease(tagName: "v1.2.0", htmlURL: Self.releaseURL, draft: true, prerelease: false, assets: [zip]),
				GitHubRelease(tagName: "v1.2.0-beta.1", htmlURL: Self.releaseURL, draft: false, prerelease: true, assets: [zip]),
			]
			for release in rejected {
				#expect(AppUpdater.selectInstallableRelease(from: release, currentVersion: current) == nil)
			}

			let ready = GitHubRelease(tagName: "v1.1.0", htmlURL: Self.releaseURL, draft: false, prerelease: false, assets: [dsym, zip])
			let selected = try #require(AppUpdater.selectInstallableRelease(from: ready, currentVersion: current))
			#expect(selected.version == Version(1, 1, 0) && selected.releaseURL == Self.releaseURL && selected.zipURL == Self.zipURL)
		}

		@Test @MainActor func `Launch ceremony distinguishes first run, post-update launch, and normal launch`() throws {
			try withTempDirectory("mosaic-updater") { tempDir in
				@Shared(.lastLaunchedVersion) var lastLaunchedVersion
				@Shared(.pendingUpdatedReleaseURL) var pendingUpdatedReleaseURL
				let (savedLast, savedURL) = (lastLaunchedVersion, pendingUpdatedReleaseURL)
				defer {
					$lastLaunchedVersion.withLock { $0 = savedLast }
					$pendingUpdatedReleaseURL.withLock { $0 = savedURL }
				}

				$lastLaunchedVersion.withLock { $0 = "" }
				$pendingUpdatedReleaseURL.withLock { $0 = "" }
				let firstRun = AppUpdater(currentVersionString: "1.0", stagingDirectory: tempDir)
				#expect(firstRun.evaluateLaunchCeremony(isUpdateRelaunch: false) == .firstRun)
				#expect(lastLaunchedVersion == "1.0" && firstRun.hint == nil)

				let normal = AppUpdater(currentVersionString: "1.0", stagingDirectory: tempDir)
				#expect(normal.evaluateLaunchCeremony(isUpdateRelaunch: true) == .none && normal.hint == nil)

				$pendingUpdatedReleaseURL.withLock { $0 = Self.releaseURL.absoluteString }
				let updated = AppUpdater(currentVersionString: "1.1.0", stagingDirectory: tempDir)
				#expect(updated.evaluateLaunchCeremony(isUpdateRelaunch: true) == .updated(releaseURL: Self.releaseURL, animatedRelaunch: true))
				#expect(lastLaunchedVersion == "1.1.0" && pendingUpdatedReleaseURL.isEmpty && updated.hint == nil)

				updated.revealUpdatedHint(releaseURL: Self.releaseURL)
				#expect(updated.hint == .updated(releaseURL: Self.releaseURL))
				updated.dismissUpdatedHint()
				#expect(updated.hint == nil)

				let manual = AppUpdater(currentVersionString: "1.2.0", stagingDirectory: tempDir)
				#expect(manual.evaluateLaunchCeremony(isUpdateRelaunch: false) == .updated(releaseURL: AppUpdater.defaultReleaseURL(for: "1.2.0"), animatedRelaunch: false))
			}
		}

		@Test @MainActor func `Normal launch restores a valid newer staged update and prunes stale staging`() throws {
			try withTempDirectory("mosaic-updater-stage") { tempDir in
				@Shared(.lastLaunchedVersion) var lastLaunchedVersion
				let savedLast = lastLaunchedVersion
				defer { $lastLaunchedVersion.withLock { $0 = savedLast } }

				let fakeApp = tempDir.appending(path: "Mosaic.app", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
				let staged = StagedUpdate(version: "1.2.0", releaseURL: Self.releaseURL, appPath: fakeApp.path)
				try JSONEncoder().encode(staged).write(to: tempDir.appending(path: "staged.json"))

				$lastLaunchedVersion.withLock { $0 = "1.0" }
				let translocated = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/ABC/d/Mosaic.app")
				let updater = AppUpdater(currentVersionString: "1.0", bundleURL: translocated, stagingDirectory: tempDir)
				#expect(updater.evaluateLaunchCeremony() == .none)
				#expect(updater.hint == .available)
				#expect(updater.restartAndUpdate() == Self.releaseURL)
				#expect(!updater.isRestartingForUpdate)

				$lastLaunchedVersion.withLock { $0 = "1.2.0" }
				let currentUpdater = AppUpdater(currentVersionString: "1.2.0", stagingDirectory: tempDir)
				#expect(currentUpdater.evaluateLaunchCeremony() == .none)
				#expect(currentUpdater.hint == nil)
				#expect(!FileManager.default.fileExists(atPath: tempDir.path))
			}
		}

		@Test func `canInstallInPlace rejects App Translocation, non-app targets, and missing staged bundles`() throws {
			try withTempDirectory("mosaic-install-guard") { tempDir in
				let stagedApp = tempDir.appending(path: "Staged.app", directoryHint: .isDirectory)
				let targetApp = tempDir.appending(path: "Mosaic.app", directoryHint: .isDirectory)
				#expect(!AppUpdater.canInstallInPlace(targetApp: targetApp, stagedApp: stagedApp))

				try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
				#expect(AppUpdater.canInstallInPlace(targetApp: targetApp, stagedApp: stagedApp))

				let translocated = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/ABC/d/Mosaic.app")
				#expect(!AppUpdater.canInstallInPlace(targetApp: translocated, stagedApp: stagedApp))
				#expect(!AppUpdater.canInstallInPlace(targetApp: tempDir.appending(path: "Mosaic"), stagedApp: stagedApp))
			}
		}

		@Test @MainActor func `checkForUpdates skips caching ETag for assetless release and downloads once zip appears`() async throws {
			final class StubURLProtocol: URLProtocol, @unchecked Sendable {
				nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
				override class func canInit(with _: URLRequest) -> Bool {
					true
				}

				override class func canonicalRequest(for request: URLRequest) -> URLRequest {
					request
				}

				override func startLoading() {
					guard let handler = Self.handler else { return }
					do {
						let (response, data) = try handler(request)
						client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
						client?.urlProtocol(self, didLoad: data)
						client?.urlProtocolDidFinishLoading(self)
					} catch {
						client?.urlProtocol(self, didFailWithError: error)
					}
				}

				override func stopLoading() {}
			}

			struct PollState {
				var seenETags: [String?] = []
				var downloadRequested = false
				var includeZipAsset = false
			}
			let pollState = Mutex(PollState())

			try await withTempDirectory("mosaic-poll") { tempDir in
				let config = URLSessionConfiguration.ephemeral
				config.protocolClasses = [StubURLProtocol.self]
				defer { StubURLProtocol.handler = nil }

				StubURLProtocol.handler = { request in
					let url = request.url!
					if url == AppUpdater.latestReleaseEndpoint {
						let includeZip = pollState.withLock { state in
							state.seenETags.append(request.value(forHTTPHeaderField: "If-None-Match"))
							return state.includeZipAsset
						}
						let assetsJSON = includeZip
							? #"[{"name":"Mosaic.zip","browser_download_url":"https://example.com/Mosaic.zip"}]"#
							: "[]"
						let body = """
						{"tag_name":"v1.1.0","html_url":"https://github.com/m1guelpf/Mosaic/releases/tag/v1.1.0","draft":false,"prerelease":false,"assets":\(assetsJSON)}
						"""
						return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"etag-1\""])!, Data(body.utf8))
					}
					pollState.withLock { $0.downloadRequested = true }
					return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
				}

				let updater = AppUpdater(currentVersionString: "1.0", stagingDirectory: tempDir, session: URLSession(configuration: config))

				#expect(await updater.checkForUpdates() == .upToDate)
				#expect(updater.hint == nil)
				#expect(pollState.withLock { !$0.downloadRequested && $0.seenETags == [nil] })

				pollState.withLock { $0.includeZipAsset = true }
				#expect(await updater.checkForUpdates() == .failed)
				#expect(pollState.withLock { $0.seenETags == [nil, nil] && $0.downloadRequested })
			}
		}

		@Test @MainActor func `checkForUpdates reports upToDate, updateAvailable across 304, and failed`() async throws {
			final class StubURLProtocol: URLProtocol, @unchecked Sendable {
				nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
				override class func canInit(with _: URLRequest) -> Bool { true }
				override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
				override func startLoading() {
					guard let handler = Self.handler else { return }
					do {
						let (response, data) = try handler(request)
						client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
						client?.urlProtocol(self, didLoad: data)
						client?.urlProtocolDidFinishLoading(self)
					} catch {
						client?.urlProtocol(self, didFailWithError: error)
					}
				}
				override func stopLoading() {}
			}

			try await withTempDirectory("mosaic-check-results") { tempDir in
				let config = URLSessionConfiguration.ephemeral
				config.protocolClasses = [StubURLProtocol.self]
				defer { StubURLProtocol.handler = nil }

				let mode = Mutex(0)
				StubURLProtocol.handler = { request in
					let url = request.url!
					switch mode.withLock({ $0 }) {
						case 0:
							let body = #"{"tag_name":"v1.0.0","html_url":"https://github.com/m1guelpf/Mosaic/releases/tag/v1.0.0","draft":false,"prerelease":false,"assets":[{"name":"Mosaic.zip","browser_download_url":"https://example.com/Mosaic.zip"}]}"#
							return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"e1\""])!, Data(body.utf8))
						case 1:
							return (HTTPURLResponse(url: url, statusCode: 304, httpVersion: nil, headerFields: nil)!, Data())
						default:
							return (HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
					}
				}

				let updater = AppUpdater(currentVersionString: "1.0.0", stagingDirectory: tempDir, session: URLSession(configuration: config))
				#expect(await updater.checkForUpdates() == .upToDate)
				#expect(updater.hint == nil)

				mode.withLock { $0 = 1 }
				#expect(await updater.checkForUpdates() == .upToDate)
				#expect(updater.hint == nil)

				mode.withLock { $0 = 2 }
				#expect(await updater.checkForUpdates() == .failed)

				// Pre-staged newer version stays updateAvailable on 304.
				let fakeApp = tempDir.appending(path: "Mosaic.app", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
				let staged = StagedUpdate(version: "1.2.0", releaseURL: Self.releaseURL, appPath: fakeApp.path)
				try JSONEncoder().encode(staged).write(to: tempDir.appending(path: "staged.json"))

				@Shared(.lastLaunchedVersion) var lastLaunchedVersion
				let savedLast = lastLaunchedVersion
				defer { $lastLaunchedVersion.withLock { $0 = savedLast } }
				$lastLaunchedVersion.withLock { $0 = "1.0.0" }

				let stagedUpdater = AppUpdater(currentVersionString: "1.0.0", stagingDirectory: tempDir, session: URLSession(configuration: config))
				_ = stagedUpdater.evaluateLaunchCeremony()
				mode.withLock { $0 = 1 }
				#expect(await stagedUpdater.checkForUpdates() == .updateAvailable)
				#expect(stagedUpdater.hint == .available)
			}
		}

		@Test @MainActor func `Check for Updates menu item sits directly below Import from Another Browser`() throws {
			let menuController = MainMenuController { _ in MainMenuContext() }
			let appMenu = try #require(menuController.mainMenu.items.first?.submenu)
			let importIndex = try #require(appMenu.items.firstIndex { $0.title == "Import from Another Browser…" })
			let checkItem = appMenu.items[importIndex + 1]
			#expect(checkItem.title == "Check for Updates")
			#expect(AppAction(sender: checkItem) == .checkForUpdates)
			#expect(CommandRegistry.all.contains { $0.id == "checkForUpdates" && $0.actionTag == AppAction.checkForUpdates.rawValue })
		}

		@Test @MainActor func `automaticallyUpdate defaults to true and gates installing staged updates on normal quit`() throws {
			try withTempDirectory("mosaic-auto-update") { tempDir in
				@Shared(.automaticallyUpdate) var automaticallyUpdate
				@Shared(.lastLaunchedVersion) var lastLaunchedVersion
				let (savedAuto, savedLast) = (automaticallyUpdate, lastLaunchedVersion)
				defer {
					$automaticallyUpdate.withLock { $0 = savedAuto }
					$lastLaunchedVersion.withLock { $0 = savedLast }
				}

				let suite = "mosaic-auto-update-\(UUID().uuidString)"
				let defaults = try #require(UserDefaults(suiteName: suite))
				defer { defaults.removePersistentDomain(forName: suite) }
				withDependencies { $0.defaultAppStorage = defaults } operation: {
					@Shared(.automaticallyUpdate) var freshDefault
					#expect(freshDefault)
				}

				let stagedApp = tempDir.appending(path: "Staged.app", directoryHint: .isDirectory)
				let targetApp = tempDir.appending(path: "Mosaic.app", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
				let staged = StagedUpdate(version: "1.2.0", releaseURL: Self.releaseURL, appPath: stagedApp.path)
				try JSONEncoder().encode(staged).write(to: tempDir.appending(path: "staged.json"))

				$lastLaunchedVersion.withLock { $0 = "1.0" }
				let updater = AppUpdater(currentVersionString: "1.0", bundleURL: targetApp, stagingDirectory: tempDir)
				_ = updater.evaluateLaunchCeremony()

				$automaticallyUpdate.withLock { $0 = true }
				#expect(updater.shouldInstallStagedUpdateOnQuit)

				$automaticallyUpdate.withLock { $0 = false }
				#expect(!updater.shouldInstallStagedUpdateOnQuit)
			}
		}
	}
}
