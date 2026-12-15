import os
import WebKit
import Testing
import Foundation
@testable import Mosaic
import Dependencies

extension LiveSuite {
	@Suite("Live Adblock Manager & WKContentRuleListStore")
	@MainActor
	struct AdblockEngineTests {
		@Test func `AdblockManager compiles baseline offline, refreshes with ETag 200/304, and toggles live WKWebView blocking`() async throws {
			try await withTempDirectory("mosaic-adblock") { tempRoot in
				let compiledDir = tempRoot.appending(path: "Compiled", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: compiledDir, withIntermediateDirectories: true)

				let server = try await LoopbackHTTPServer.start { req in
					if req.path == "/ad.js" {
						return LoopbackHTTPServer.response(
							contentType: "application/javascript",
							extraHeaders: ["Access-Control-Allow-Origin: *"],
							body: "ok"
						)
					}
					let title = req.path == "/2" ? "OK2" : "OK"
					return LoopbackHTTPServer.response(
						extraHeaders: ["Access-Control-Allow-Origin: *"],
						body: "<!doctype html><html><title>\(title)</title></html>"
					)
				}
				defer { server.stop() }

				let ruleStore = try #require(WKContentRuleListStore(url: compiledDir))
				let fetchCount = OSAllocatedUnfairLock(initialState: 0)
				let lastSentETag = OSAllocatedUnfairLock<String?>(initialState: nil)
				let customBlockRules = Data("""
				[{"id": 1, "priority": 1, "action": {"type": "block"}, "condition": {"urlFilter": "||127.0.0.1:\(server.port)/ad.js"}}]
				""".utf8)

				let manager = AdblockManager(ruleStore: ruleStore, cacheDirectory: tempRoot) { _, etag in
					let attempt = fetchCount.withLock { $0 += 1; return $0 }
					lastSentETag.withLock { $0 = etag }
					return attempt == 1 ? .data(customBlockRules, etag: "\"v1\"") : .notModified
				}
				#expect(manager.lists.isEmpty)

				await manager.loadCachedAndBaselineLists()
				#expect(fetchCount.withLock { $0 } == 0 && !manager.compiledRuleLists.isEmpty)
				#expect(manager.totalCompiledRuleCount >= AdblockCatalog.baselineBlockedDomains.count)

				let custom = try await manager.addCustomList(name: "Test Block", sourceURL: "https://filters.example.com/block.json")
				try await manager.refreshList(custom.id, force: true)
				#expect(fetchCount.withLock { $0 } == 1)
				let refreshed = try #require(manager.lists.first { $0.id == custom.id })
				#expect(refreshed.etag == "\"v1\"" && refreshed.ruleCount == 1 && refreshed.lastUpdatedAt == testBaseDate)

				try await manager.refreshList(custom.id, force: true)
				#expect(fetchCount.withLock { $0 } == 2 && lastSentETag.withLock { $0 } == "\"v1\"")

				let runtime = MosaicEngineRuntime()
				runtime.updateContentRuleLists(manager.compiledRuleLists, generation: manager.ruleGeneration)
				let webView = MosaicWebView(configuration: runtime.makeConfiguration(profileID: UUID(), isPrivate: true))
				defer { webView.closeImmediately() }

				let probeJS = "return await fetch('\(server.url("/ad.js").absoluteString)').then(r => r.text()).catch(e => 'err:' + e.message);"

				webView.load(URLRequest(url: server.url("/")))
				#expect(await eventually { webView.title == "OK" })
				let blockedResult: String? = try await webView.asyncJS(probeJS)
				#expect(blockedResult?.hasPrefix("err:") == true)

				webView.applyContentRuleLists(manager.compiledRuleLists, enabled: false)
				webView.load(URLRequest(url: server.url("/2")))
				#expect(await eventually { webView.title == "OK2" })
				#expect(try await webView.asyncJS(probeJS) as String? == "ok")

				await manager.removeList(custom.id)
				#expect(!manager.lists.contains { $0.id == custom.id })
			}
		}

		@Test func `Built-in lists stay out of SQLite and respect category toggles`() async throws {
			let suiteName = "MosaicAdblockCat-\(UUID().uuidString)"
			let defaults = try #require(UserDefaults(suiteName: suiteName))
			defer { defaults.removePersistentDomain(forName: suiteName) }

			try await withTempDirectory("mosaic-adblock-cat") { tempRoot in
				let compiledDir = tempRoot.appending(path: "Compiled", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: compiledDir, withIntermediateDirectories: true)
				let ruleStore = try #require(WKContentRuleListStore(url: compiledDir))
				let trackerRule = Data(#"[{"id":1,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["tracker.example"],"domainType":"thirdParty"}}]"#.utf8)

				await withDependencies {
					$0.defaultAppStorage = defaults
				} operation: {
					let manager = AdblockManager(ruleStore: ruleStore, cacheDirectory: tempRoot) { url, _ in
						url.absoluteString.contains("easyprivacy.json") ? .data(trackerRule, etag: "\"ep1\"") : .notModified
					}
					await manager.setCategoryEnabled(.ads, isEnabled: true)
					await manager.setCategoryEnabled(.trackers, isEnabled: true)
					await manager.setCategoryEnabled(.cookieBanners, isEnabled: true)
					#expect(manager.lists.isEmpty)

					await manager.refreshAllEnabled(force: true)
					#expect(manager.lastUpdatedAt == testBaseDate)
					#expect(manager.totalCompiledRuleCount == AdblockCatalog.baselineBlockedDomains.count + 1)

					await manager.setCategoryEnabled(.ads, isEnabled: false)
					await manager.setCategoryEnabled(.trackers, isEnabled: false)
					await manager.setCategoryEnabled(.cookieBanners, isEnabled: false)
					#expect(manager.compiledRuleLists.isEmpty && manager.totalCompiledRuleCount == 0)

					await manager.setCategoryEnabled(.trackers, isEnabled: true)
					#expect(manager.lists.isEmpty && !manager.isCategoryEnabled(.ads) && manager.isCategoryEnabled(.trackers) && !manager.isCategoryEnabled(.cookieBanners))
					#expect(manager.totalCompiledRuleCount == AdblockCatalog.baselineBlockedDomains.count + 1)
				}
			}
		}

		@Test func `AdblockManager merges custom DNR lists with baseline, rejects malformed lists, and reuses cached bundles`() async throws {
			try await withTempDirectory("mosaic-adblock-merged") { tempRoot in
				let compiledDir = tempRoot.appending(path: "Compiled", directoryHint: .isDirectory)
				try FileManager.default.createDirectory(at: compiledDir, withIntermediateDirectories: true)
				let ruleStore = try #require(WKContentRuleListStore(url: compiledDir))

				let listA = Data(#"[{"id":1,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["shared-ad.example"],"domainType":"thirdParty"}}]"#.utf8)
				let listB = Data(#"[{"id":1,"priority":2,"action":{"type":"allow"},"condition":{"requestDomains":["shared-ad.example"],"domainType":"thirdParty"}}]"#.utf8)
				let badDNR = Data(#"[{"foo":"bar"}]"#.utf8)
				let sentETags = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])

				let manager = AdblockManager(ruleStore: ruleStore, cacheDirectory: tempRoot, builtInLists: []) { url, etag in
					sentETags.withLock { $0[url.absoluteString] = etag }
					if url.absoluteString.hasSuffix("/a.json") {
						return etag == "\"a1\"" ? .notModified : .data(listA, etag: "\"a1\"")
					}
					if url.absoluteString.hasSuffix("/b.json") {
						return .data(listB, etag: "\"b1\"")
					}
					return .data(badDNR, etag: "\"bad\"")
				}

				let recA = try await manager.addCustomList(name: "DNR A", sourceURL: "https://filters.example.com/a.json")
				let recB = try await manager.addCustomList(name: "DNR B", sourceURL: "https://filters.example.com/b.json")
				await manager.refreshAllEnabled(force: true)
				#expect(manager.compiledRuleLists.count == 1)
				#expect(manager.totalCompiledRuleCount == AdblockCatalog.baselineBlockedDomains.count + 2)

				try await manager.refreshList(recA.id, force: true)
				#expect(sentETags.withLock { $0["https://filters.example.com/a.json"] ?? nil } == "\"a1\"")

				let reloaded = AdblockManager(ruleStore: ruleStore, cacheDirectory: tempRoot, builtInLists: []) { _, _ in .notModified }
				await reloaded.loadCachedAndBaselineLists()
				#expect(reloaded.compiledRuleLists.count == 1 && reloaded.totalCompiledRuleCount == AdblockCatalog.baselineBlockedDomains.count + 2)

				let bad = try await manager.addCustomList(name: "Bad", sourceURL: "https://filters.example.com/bad.json")
				await #expect(throws: AdblockError.invalidRuleFormat) {
					try await manager.refreshList(bad.id, force: true)
				}

				await manager.setListEnabled(recB.id, isEnabled: false)
				#expect(manager.totalCompiledRuleCount == AdblockCatalog.baselineBlockedDomains.count + 1)
				await manager.removeList(recA.id)
				#expect(manager.totalCompiledRuleCount == AdblockCatalog.baselineBlockedDomains.count)
			}
		}
	}
}
