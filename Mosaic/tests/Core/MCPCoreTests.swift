import os
import MCP
import AppKit
import SnapKit
import WebKit
import Testing
import CustomDump
import Foundation
@testable import Mosaic
import UserNotifications

extension CoreSuite {
	@Suite("MCP Trust Store, Snapshot Diff & Cache")
	struct MCPCoreTests {
		private static func fakeCaller(
			name: String, path: String, organizationName: String? = nil, key: MCPClientTrustKey
		) -> MCPCallerIdentity {
			MCPCallerIdentity(
				pid: 4242, pidVersion: 1, directPID: 4242, directPIDVersion: 1, bridgePID: nil,
				binaryPath: path, displayName: name, reportedClientName: nil, organizationName: organizationName, trustKey: key
			)
		}

		@Test @MainActor func `MCPClientTrustStore enforces signed vs unsigned keys, 24h TTL, persistence, and prompt coalescing`() async throws {
			let backing = OSAllocatedUnfairLock<Data?>(initialState: nil)

			@MainActor final class PromptHarness {
				var clock = testBaseDate
				var promptCount = 0
				var nextDecision: MCPClientApprovalDecision = .alwaysAllow
				var blockOnGate = true
			}
			let harness = PromptHarness()
			let gate = TestGate()

			let store = MCPClientTrustStore(
				storage: .inMemory(backing),
				now: { harness.clock },
				promptHandler: { _ in
					harness.promptCount += 1
					if harness.blockOnGate {
						await gate.waitAndPass()
					}
					return harness.nextDecision
				}
			)

			let codex = Self.fakeCaller(
				name: "Codex", path: "/Applications/Codex.app/Contents/MacOS/Codex",
				organizationName: "OpenAI, L.L.C.", key: .signed(teamID: "TEAM111111", signingID: "com.openai.codex")
			)
			let impostor = Self.fakeCaller(
				name: "Codex", path: "/Applications/Codex.app/Contents/MacOS/Codex",
				key: .signed(teamID: "EVIL999999", signingID: "com.openai.codex")
			)

			// Concurrent requests for the same signed key coalesce deterministically into one prompt and persist permanently.
			let t1 = Task { @MainActor in await store.authorize(caller: codex) }
			await gate.waitUntilEntered()
			let t2 = Task { @MainActor in await store.authorize(caller: codex) }
			await Task.yield()
			harness.blockOnGate = false
			gate.release()
			let (r1, r2) = await (t1.value, t2.value)
			#expect(r1 && r2 && harness.promptCount == 1)
			#expect(store.grants.count == 1 && store.grants.first?.expiresAt == nil)

			// Reload from persisted backing: Codex stays allowed; impostor with different Team ID is prompted and denied.
			let reloaded = MCPClientTrustStore(
				storage: .inMemory(backing), now: { harness.clock },
				promptHandler: { _ in harness.promptCount += 1; return .deny }
			)
			let codexAllowed = await reloaded.authorize(caller: codex)
			let impostorAllowed = await reloaded.authorize(caller: impostor)
			#expect(codexAllowed && harness.promptCount == 2)
			#expect(!impostorAllowed)

			// Unsigned binary is capped at 24h even if .alwaysAllow is returned, and pinned to exact path + SHA-256.
			let cliV1 = Self.fakeCaller(name: "my-cli", path: "/usr/local/bin/my-cli", key: .unsigned(path: "/usr/local/bin/my-cli", sha256: "aaaa"))
			let cliTampered = Self.fakeCaller(name: "my-cli", path: "/usr/local/bin/my-cli", key: .unsigned(path: "/usr/local/bin/my-cli", sha256: "bbbb"))
			let cliMoved = Self.fakeCaller(name: "my-cli", path: "/tmp/my-cli", key: .unsigned(path: "/tmp/my-cli", sha256: "aaaa"))

			harness.nextDecision = .alwaysAllow
			#expect(await store.authorize(caller: cliV1))
			let cliGrant = try #require(store.grants.first { $0.key == cliV1.trustKey })
			#expect(cliGrant.expiresAt != nil)

			harness.nextDecision = .deny
			#expect(await store.authorize(caller: cliTampered) == false)
			#expect(await store.authorize(caller: cliMoved) == false)

			harness.clock = harness.clock.addingTimeInterval(23 * 3600)
			#expect(await store.authorize(caller: cliV1))
			harness.clock = harness.clock.addingTimeInterval(2 * 3600)
			let beforeExpiryPrompts = harness.promptCount
			#expect(await store.authorize(caller: cliV1) == false)
			#expect(harness.promptCount == beforeExpiryPrompts + 1)

			store.revokeAll()
			#expect(backing.withLock { $0 == nil })

			let keychainStore = MCPClientTrustStore(storage: .keychain(service: "build.miguel.Mosaic.mcp.test"), promptHandler: { _ in .alwaysAllow })
			#expect(keychainStore.grants.isEmpty)
			let keychainAuth = await keychainStore.authorize(caller: codex)
			#expect(keychainAuth && keychainStore.grants.count == 1)
		}

		@Test func `MCPSnapshotDiff produces minimal single and multi-hunk unified diffs`() throws {
			#expect(MCPSnapshotDiff.unified(from: "same\npage", to: "same\npage") == nil)

			let before = (1...10).map { "line \($0)" }.joined(separator: "\n")
			var modified = (1...10).map { "line \($0)" }
			modified[4] = "line 5 updated"
			let singleHunk = try #require(MCPSnapshotDiff.unified(from: before, to: modified.joined(separator: "\n")))
			expectNoDifference(singleHunk, """
			@@ -3,5 +3,5 @@
			 line 3
			 line 4
			-line 5
			+line 5 updated
			 line 6
			 line 7
			""")

			let wideBefore = (1...20).map { "line \($0)" }
			var wideAfter = wideBefore
			wideAfter[0] = "line 1 updated"
			wideAfter[9] = "line 10 updated"
			wideAfter[19] = "line 20 updated"
			let multiHunk = try #require(MCPSnapshotDiff.unified(from: wideBefore.joined(separator: "\n"), to: wideAfter.joined(separator: "\n")))
			#expect(multiHunk.components(separatedBy: "@@ -").count == 4)
		}

		@Test @MainActor func `MCPSnapshotCache enforces byte and entry caps, URL invalidation, TTL, and auto-GC`() async {
			@MainActor final class Clock { var now = testBaseDate }
			let clock = Clock()
			let cache = MCPSnapshotCache(ttl: 120, maxEntries: 2, maxTotalBytes: 20, maxEntryBytes: 12, now: { clock.now })
			defer { cache.clearAll() }

			let (t1, t2, t3) = (UUID(), UUID(), UUID())
			cache.store(tabID: t1, url: "https://a.test/", snapshot: "1234567890123") // 13B > 12B cap
			#expect(cache.isEmpty && cache.totalBytes == 0)

			cache.store(tabID: t1, url: "https://a.test/", snapshot: "aaaaaaaaaa")
			cache.store(tabID: t2, url: "https://b.test/", snapshot: "bbbbbbbbbb")
			#expect(cache.count == 2 && cache.totalBytes == 20)
			#expect(cache.snapshot(for: t1, matchingURL: "https://a.test/") == "aaaaaaaaaa")
			#expect(cache.snapshot(for: t1, matchingURL: "https://a.test/other") == nil)

			cache.store(tabID: t3, url: "https://c.test/", snapshot: "cccccccccccc")
			#expect(cache.snapshot(for: t1, matchingURL: "https://a.test/") == nil)
			#expect(cache.snapshot(for: t2, matchingURL: "https://b.test/") == nil)
			#expect(cache.snapshot(for: t3, matchingURL: "https://c.test/") == "cccccccccccc")
			#expect(cache.totalBytes == 12)

			cache.invalidateIfURLChanged(tabID: t3, newURL: URL(string: "https://c.test/"))
			#expect(cache.count == 1)
			cache.invalidateIfURLChanged(tabID: t3, newURL: URL(string: "https://c.test/next"))
			#expect(cache.isEmpty && cache.totalBytes == 0)

			cache.store(tabID: t1, url: "https://a.test/", snapshot: "fresh")
			clock.now = clock.now.addingTimeInterval(119)
			#expect(cache.snapshot(for: t1, matchingURL: "https://a.test/") == "fresh")
			clock.now = clock.now.addingTimeInterval(2)
			#expect(cache.snapshot(for: t1, matchingURL: "https://a.test/") == nil && cache.isEmpty)

			let autoGC = MCPSnapshotCache(ttl: 0.06)
			defer { autoGC.clearAll() }
			autoGC.store(tabID: t1, url: "https://a.test/", snapshot: "ephemeral")
			#expect(autoGC.count == 1)
			#expect(await eventually { autoGC.isEmpty && autoGC.totalBytes == 0 })
		}

		@Test func `MCPKeySpec parses named keys, chords, literal plus, and rejects invalid input`() throws {
			let enter = try MCPKeySpec.parse("Enter")
			#expect(enter.characters == "\r" && enter.keyCode == 36 && enter.modifiers.isEmpty)

			let shiftTab = try MCPKeySpec.parse("Shift+Tab")
			#expect(shiftTab.characters == "\u{19}" && shiftTab.charactersIgnoringModifiers == "\t" && shiftTab.keyCode == 48 && shiftTab.modifiers == [.shift])

			let cmdA = try MCPKeySpec.parse("Cmd+a")
			#expect(cmdA.characters == "a" && cmdA.keyCode == 0 && cmdA.modifiers == [.command])

			let shiftA = try MCPKeySpec.parse("A")
			#expect(shiftA.characters == "A" && shiftA.charactersIgnoringModifiers == "a" && shiftA.modifiers == [.shift])

			let plus = try MCPKeySpec.parse("+")
			#expect(plus.characters == "+" && plus.modifiers.isEmpty)

			let cmdPlus = try MCPKeySpec.parse("Cmd++")
			#expect(cmdPlus.characters == "+" && cmdPlus.modifiers == [.command])

			let down = try MCPKeySpec.parse("ArrowDown")
			#expect(down.keyCode == 125 && down.modifiers.contains(.function))

			#expect(throws: (any Error).self) { _ = try MCPKeySpec.parse("") }
			#expect(throws: (any Error).self) { _ = try MCPKeySpec.parse("Cmd+") }
			#expect(throws: (any Error).self) { _ = try MCPKeySpec.parse("Hyper+a") }
			#expect(throws: (any Error).self) { _ = try MCPKeySpec.parse("NotAKey") }
		}

		@Test @MainActor func `MCPDialogStore parks, races, resolves, and dismisses dialogs without leaking`() async throws {
			let store = MCPDialogStore()
			let tabID = UUID()
			let req = PageDialogRequest(kind: .prompt, message: "Name?", defaultText: "Ada")

			let raceTask = Task { @MainActor in
				try await store.race(tabID: tabID) {
					try await Task.sleep(for: .seconds(5))
					return "never"
				}
			}
			#expect(await eventually { store.isWatching(tabID: tabID) })
			let parkTask = Task { @MainActor in await store.park(tabID: tabID, request: req) }
			let raceResult = try await raceTask.value
			guard case let .dialog(observed) = raceResult else {
				Issue.record("Expected dialog race result")
				return
			}
			#expect(observed == req && !store.isWatching(tabID: tabID))
			#expect(observed.mcpValue == .object(["type": "prompt", "message": "Name?", "defaultText": "Ada"]))

			#expect(store.resolve(tabID: tabID, accepted: true, text: "Grace") == req)
			#expect(await parkTask.value == PageDialogResponse(accepted: true, text: "Grace"))
			#expect(store.pendingRequest(for: tabID) == nil)

			// Dismissing clears parked dialog cleanly with accepted == false and aborts any active race.
			let dismissTask = Task { @MainActor in
				await store.park(tabID: tabID, request: PageDialogRequest(kind: .confirm, message: "Leave?"))
			}
			#expect(await eventually { store.pendingRequest(for: tabID) != nil })
			store.dismiss(tabID: tabID)
			#expect(await dismissTask.value == PageDialogResponse(accepted: false, text: nil))

			let abortedRace = Task { @MainActor in
				try await store.race(tabID: tabID) {
					try await Task.sleep(for: .seconds(5))
					return "never"
				}
			}
			#expect(await eventually { store.isWatching(tabID: tabID) })
			store.dismiss(tabID: tabID)
			await #expect(throws: (any Error).self) { _ = try await abortedRace.value }
			#expect(!store.isWatching(tabID: tabID))

			// Cancelling the calling task externally cancels the inner op and clears isWatching.
			var innerCancelled = false
			let cancelledRace = Task { @MainActor in
				try await store.race(tabID: tabID) {
					do { try await Task.sleep(for: .seconds(5)) }
					catch { innerCancelled = true; throw error }
					return "never"
				}
			}
			#expect(await eventually { store.isWatching(tabID: tabID) })
			cancelledRace.cancel()
			await #expect(throws: CancellationError.self) { _ = try await cancelledRace.value }
			#expect(await eventually { innerCancelled && !store.isWatching(tabID: tabID) })
		}
	}
}

extension CoreSuite.Store {
	@Suite("MCP Tool Policy & Handoff")
	@MainActor
	struct MCPBridgePolicyTests {
		private static func firstText(from content: [Tool.Content]) -> String? {
			for item in content {
				if case let .text(text, _, _) = item {
					return text
				}
			}
			return nil
		}

		private static func decodeJSONObject(from content: [Tool.Content]) throws -> [String: Value] {
			let text = try #require(firstText(from: content))
			return try JSONDecoder().decode([String: Value].self, from: Data(text.utf8))
		}

		@Test func `MCP hides private tabs, rejects dangerous schemes, validates spaceID, and includes favorites in list_tabs`() async throws {
			let host = CoreMCPHost()
			let privateTabID = UUID()
			let controller = host.makeController()

			let listResult = await controller.callTool(name: "list_tabs")
			#expect(listResult.structuredContent == nil)
			let tabsPayload = try Self.decodeJSONObject(from: listResult.content)
			let tabIDs = tabsPayload["tabs"]?.arrayValue?.compactMap { $0.objectValue?["id"]?.stringValue } ?? []
			#expect(!tabIDs.contains(privateTabID.uuidString))

			for method in ["text", "click", "navigate"] {
				var params: [String: Value] = ["tabID": .string(privateTabID.uuidString)]
				if method == "navigate" {
					params["url"] = .string("https://example.com/")
				}
				let res = await controller.callTool(name: method, arguments: params)
				#expect(res.isError == true && Self.firstText(from: res.content) == "tab not found")
			}

			for badURL in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,<h1>x</h1>"] {
				#expect((await controller.callTool(name: "open", arguments: ["url": .string(badURL)])).isError == true)
				#expect((await controller.callTool(name: "navigate", arguments: ["tabID": .string(host.userTab.id.uuidString), "url": .string(badURL)])).isError == true)
				#expect((await controller.callTool(name: "fetch", arguments: ["url": .string(badURL)])).isError == true)
			}

			let badSpace = await controller.callTool(name: "list_tabs", arguments: ["spaceID": .string("not-a-uuid")])
			#expect(badSpace.isError == true && Self.firstText(from: badSpace.content) == "invalid spaceID")

			let missingSpace = await controller.callTool(name: "fetch", arguments: ["url": .string("https://example.com/"), "spaceID": .string(UUID().uuidString)])
			#expect(missingSpace.isError == true && Self.firstText(from: missingSpace.content) == "space not found")

			let agentTab = try #require(host.store.openTab(url: URL(string: "https://example.com/")!, title: "Agent", kind: .agent, in: host.space.id, select: false))
			let tabArg: [String: Value] = ["tabID": .string(agentTab.id.uuidString)]
			#expect((await controller.callTool(name: "choose", arguments: tabArg)).isError == true)
			#expect((await controller.callTool(name: "press", arguments: tabArg)).isError == true)
			#expect((await controller.callTool(name: "drag", arguments: tabArg)).isError == true)
			#expect((await controller.callTool(name: "scroll", arguments: tabArg)).isError == true)
			#expect((await controller.callTool(name: "dialog", arguments: tabArg)).isError == true)
			let noDialog = await controller.callTool(name: "dialog", arguments: ["tabID": .string(agentTab.id.uuidString), "accept": true])
			#expect(noDialog.isError == true && Self.firstText(from: noDialog.content) == "no open dialog on tab")

			let badStartDownload = await controller.callTool(name: "start_download", arguments: tabArg)
			#expect(badStartDownload.isError == true && Self.firstText(from: badStartDownload.content) == "provide nodeID or (x, y)")
			let missingUploadNode = await controller.callTool(name: "upload", arguments: ["tabID": .string(agentTab.id.uuidString), "path": .string("/tmp/nope")])
			#expect(missingUploadNode.isError == true && Self.firstText(from: missingUploadNode.content) == "missing nodeID")
			let missingUploadPath = await controller.callTool(name: "upload", arguments: ["tabID": .string(agentTab.id.uuidString), "nodeID": .string("1")])
			#expect(missingUploadPath.isError == true && Self.firstText(from: missingUploadPath.content) == "missing path")
			let relativeUpload = await controller.callTool(name: "upload", arguments: ["tabID": .string(agentTab.id.uuidString), "nodeID": .string("1"), "path": .string("relative.txt")])
			#expect(relativeUpload.isError == true && Self.firstText(from: relativeUpload.content) == "path must be an absolute path")
			let missingFileUpload = await controller.callTool(name: "upload", arguments: ["tabID": .string(agentTab.id.uuidString), "nodeID": .string("1"), "path": .string("/tmp/mosaic-does-not-exist-\(UUID().uuidString).txt")])
			#expect(missingFileUpload.isError == true && Self.firstText(from: missingFileUpload.content)?.hasPrefix("file not found:") == true)
			let dirUpload = await controller.callTool(name: "upload", arguments: ["tabID": .string(agentTab.id.uuidString), "nodeID": .string("1"), "path": .string("/tmp")])
			#expect(dirUpload.isError == true && Self.firstText(from: dirUpload.content)?.hasPrefix("path is a directory:") == true)
			try await withTempDirectory("mosaic-upload-limit") { dir in
				let big = dir.appending(path: "huge.bin")
				FileManager.default.createFile(atPath: big.path(percentEncoded: false), contents: nil)
				let fh = try FileHandle(forWritingTo: big)
				try fh.truncate(atOffset: 100 * 1024 * 1024 + 1)
				try fh.close()
				let tooBig = await controller.callTool(name: "upload", arguments: ["tabID": .string(agentTab.id.uuidString), "nodeID": .string("1"), "path": .string(big.path(percentEncoded: false))])
				#expect(tooBig.isError == true && Self.firstText(from: tooBig.content) == "file exceeds 100 MB upload limit")
			}
			let missingDL = await controller.callTool(name: "get_download_progress", arguments: [:])
			#expect(missingDL.isError == true && Self.firstText(from: missingDL.content) == "missing downloadID")
			let invalidDL = await controller.callTool(name: "get_download_progress", arguments: ["downloadID": .string("abc")])
			#expect(invalidDL.isError == true && Self.firstText(from: invalidDL.content) == "invalid downloadID")
			let unknownDL = await controller.callTool(name: "get_download_progress", arguments: ["downloadID": .string("999999")])
			#expect(unknownDL.isError == true && Self.firstText(from: unknownDL.content) == "download not found")
			let oldEval = await controller.callTool(name: "eval_js", arguments: ["tabID": .string(agentTab.id.uuidString), "script": .string("1+1")])
			#expect(oldEval.isError == true && Self.firstText(from: oldEval.content) == "unknown method: eval_js")

			// All tab-targeting MCP tools reject user-owned tabs without waking them, while list_spaces and list_tabs still include user tabs.
			host.readyWebViewCalls = 0
			let userTabID = host.userTab.id.uuidString
			let userToolCalls: [(String, [String: Value])] = [
				("text", ["tabID": .string(userTabID)]),
				("snapshot", ["tabID": .string(userTabID)]),
				("screenshot", ["tabID": .string(userTabID)]),
				("navigate", ["tabID": .string(userTabID), "url": .string("https://example.com/")]),
				("click", ["tabID": .string(userTabID), "x": .double(10), "y": .double(10)]),
				("type", ["tabID": .string(userTabID), "text": .string("hi")]),
				("choose", ["tabID": .string(userTabID), "nodeID": .string("1"), "option": .string("A")]),
				("press", ["tabID": .string(userTabID), "key": .string("Enter")]),
				("hover", ["tabID": .string(userTabID), "x": .double(10), "y": .double(10)]),
				("drag", ["tabID": .string(userTabID), "fromX": .double(1), "fromY": .double(1), "toX": .double(2), "toY": .double(2)]),
				("scroll", ["tabID": .string(userTabID), "deltaY": .double(50)]),
				("dialog", ["tabID": .string(userTabID), "accept": true]),
				("start_download", ["tabID": .string(userTabID), "nodeID": .string("1")]),
				("handoff", ["tabID": .string(userTabID), "reason": .string("Sign in"), "description": .string("Sign in and click Done.")]),
				("show", ["tabID": .string(userTabID)]),
				("close", ["tabID": .string(userTabID)]),
				("eval", ["tabID": .string(userTabID), "script": .string("1+1")]),
			]
			for (toolName, args) in userToolCalls {
				let res = await controller.callTool(name: toolName, arguments: args)
				#expect(res.isError == true && Self.firstText(from: res.content) == "only agent-owned tabs are supported", "Expected \(toolName) to reject user tab")
			}
			try await withTempDirectory("mosaic-user-upload") { dir in
				let f = dir.appending(path: "a.txt")
				try "hi".write(to: f, atomically: true, encoding: .utf8)
				let res = await controller.callTool(name: "upload", arguments: ["tabID": .string(userTabID), "nodeID": .string("1"), "path": .string(f.path(percentEncoded: false))])
				#expect(res.isError == true && Self.firstText(from: res.content) == "only agent-owned tabs are supported")
			}
			#expect(host.readyWebViewCalls == 0)

			let favorite = try #require(host.store.openTab(url: URL(string: "https://mail.example.com/")!, title: "Mail", kind: .favorite, in: host.space.id, select: false))
			let favItem = try Self.decodeJSONObject(from: await controller.callTool(name: "list_tabs").content)["tabs"]?.arrayValue?
				.first { $0.objectValue?["id"]?.stringValue == favorite.id.uuidString }?.objectValue
			#expect(favItem?["profileID"]?.stringValue == host.profileID.uuidString && favItem?["spaceID"] == nil)
		}

		@Test func `Agent tabs drive BrowserStore activity, promote cleanly via show, and isolate user tabs`() async throws {
			let store = BrowserStore()
			let host = CoreMCPHost(store: store)
			try host.updateTabURL(host.userTab.id, to: #require(URL(string: "https://example.com/")))
			let controller = host.makeController()

			// Opening an agent tab creates it in background and updates sidebar indicator without moving focus.
			let opened = await controller.callTool(name: "open", arguments: ["url": .string("https://example.com/start")], callerName: "Codex")
			#expect(opened.isError != true)
			let openedObj = try Self.decodeJSONObject(from: opened.content)
			let agentTabIDString = try #require(openedObj["tabID"]?.stringValue)
			let agentTabID = try #require(UUID(uuidString: agentTabIDString))
			#expect(store.tabs[id: agentTabID]?.kind == .agent)
			#expect(store.activeTabID == host.userTab.id)
			#expect(store.sidebarAgentIndicatorLabel == "Codex")
			#expect(store.agentActivities[agentTabID]?.isAtWork(at: testBaseDate) == true)

			#expect((await controller.callTool(name: "navigate", arguments: ["tabID": .string(agentTabIDString), "url": .string("https://other.example.org/")])).isError != true)
			#expect((await controller.callTool(name: "close", arguments: ["tabID": .string(agentTabIDString)])).isError != true)
			#expect(store.sidebarAgentIndicatorLabel == nil)

			// show(tabID) promotes an agent tab into a persisted Today user tab without focusing it, clearing transient agent state.
			let openedForShow = try Self.decodeJSONObject(from: await controller.callTool(
				name: "open", arguments: ["url": .string("https://example.com/promoted")], callerName: "Codex"
			).content)
			let showTabIDString = try #require(openedForShow["tabID"]?.stringValue)
			let showTabID = try #require(UUID(uuidString: showTabIDString))
			let spaceID = try #require(store.activeSpaceID)
			#expect(store.agentTabs.map(\.id) == [showTabID] && !store.todayTabs(in: spaceID).contains { $0.id == showTabID })
			controller.snapshotCache.store(tabID: showTabID, url: "https://example.com/promoted", snapshot: "cached")
			#expect(controller.snapshotCache.count == 1)

			let parkedDialog = Task { @MainActor in
				await controller.dialogStore.park(tabID: showTabID, request: PageDialogRequest(kind: .alert, message: "Hi"))
			}
			#expect(await eventually { controller.dialogStore.pendingRequest(for: showTabID) != nil })

			let shownRes = await controller.callTool(name: "show", arguments: ["tabID": .string(showTabIDString)])
			#expect(shownRes.isError != true)
			let shownObj = try Self.decodeJSONObject(from: shownRes.content)
			#expect(shownObj["shown"] == .bool(true) && shownObj["tabID"]?.stringValue == showTabIDString && shownObj["spaceID"]?.stringValue == spaceID.uuidString)
			#expect(await parkedDialog.value == PageDialogResponse(accepted: false, text: nil))
			#expect(controller.snapshotCache.isEmpty)
			#expect(store.agentTabs.isEmpty && store.todayTabs(in: spaceID).contains { $0.id == showTabID })
			#expect(store.activeTabID == host.userTab.id && store.activeSpace?.activeTabID == host.userTab.id)
			#expect(store.agentActivities[showTabID] == nil && store.sidebarAgentIndicatorLabel == nil)
			// Calling MCP tools on user tabs or invalid UUIDs must never pollute agentActivities.
			_ = await controller.callTool(name: "text", arguments: ["tabID": .string(host.userTab.id.uuidString)], callerName: "Codex")
			_ = await controller.callTool(name: "text", arguments: ["tabID": .string(UUID().uuidString)], callerName: "Codex")
			#expect(store.agentActivities.isEmpty)
			let reloaded = BrowserStore(database: store.database)
			#expect(reloaded.tabs[id: showTabID]?.kind == .today)
			let listAfterShow = try Self.decodeJSONObject(from: await controller.callTool(name: "list_tabs").content)["tabs"]?.arrayValue?
				.first { $0.objectValue?["id"]?.stringValue == showTabIDString }?.objectValue
			#expect(listAfterShow?["owner"]?.stringValue == "user")

			// User tabs (including promoted tabs) cannot be controlled by MCP tools.
			let userShow = await controller.callTool(name: "show", arguments: ["tabID": .string(showTabIDString)])
			#expect(userShow.isError == true && Self.firstText(from: userShow.content) == "only agent-owned tabs are supported")
			let userClose = await controller.callTool(name: "close", arguments: ["tabID": .string(host.userTab.id.uuidString)])
			#expect(userClose.isError == true && Self.firstText(from: userClose.content) == "only agent-owned tabs are supported")
			#expect(store.tabs[id: host.userTab.id] != nil)
		}

		@Test func `handoff locks agent tab, notifies user, focuses on click, times out while staying locked, and unlocks on Done`() async throws {
			let store = BrowserStore()
			let host = CoreMCPHost(store: store)
			let notifications = TestNotificationClient()
			let controller = host.makeController(notifications: notifications)
			controller.handoffTimeout = .milliseconds(80)

			let opened = try Self.decodeJSONObject(from: await controller.callTool(
				name: "open", arguments: ["url": .string("https://example.com/login")], callerName: "Codex"
			).content)
			let tabIDString = try #require(opened["tabID"]?.stringValue)
			let tabID = try #require(UUID(uuidString: tabIDString))

			let missingReason = await controller.callTool(name: "handoff", arguments: ["tabID": .string(tabIDString), "description": .string("Sign in.")])
			#expect(missingReason.isError == true && Self.firstText(from: missingReason.content) == "missing reason")
			let missingDesc = await controller.callTool(name: "handoff", arguments: ["tabID": .string(tabIDString), "reason": .string("Sign in")])
			#expect(missingDesc.isError == true && Self.firstText(from: missingDesc.content) == "missing description")

			// 1. Handoff times out after handoffTimeout, sends "{agent} needs you" notification, and keeps tab locked.
			let timedOutRes = await controller.callTool(
				name: "handoff",
				arguments: [
					"tabID": .string(tabIDString),
					"reason": .string("Sign in to GitHub"),
					"description": .string("Complete 2FA and click Done."),
				],
				callerName: "Codex"
			)
			#expect(timedOutRes.isError != true)
			let timedOutObj = try Self.decodeJSONObject(from: timedOutRes.content)
			#expect(timedOutObj["handedBack"] == .bool(false) && timedOutObj["message"]?.stringValue?.contains("check Mosaic") == true)
			#expect(controller.handoffStore.isHandedOff(tabID))
			#expect(store.tabs[id: tabID]?.kind == .agent)

			#expect(await eventually { notifications.deliveries.count == 1 })
			let delivered = try #require(notifications.deliveries.first)
			#expect(delivered.title == "Codex needs you" && delivered.body == "Sign in to GitHub")

			// Clicking notification focuses the handed-off agent tab.
			#expect(host.focusedTabIDs.isEmpty)
			notifications.simulateAction(UNNotificationDefaultActionIdentifier, identifier: delivered.identifier)
			#expect(host.focusedTabIDs == [tabID] && store.activeTabID == tabID)

			// While handed off, list_tabs marks handedOff: true, dialogs pass through to the user, and all tab tools are blocked.
			let listed = try Self.decodeJSONObject(from: await controller.callTool(name: "list_tabs").content)["tabs"]?.arrayValue?
				.first { $0.objectValue?["id"]?.stringValue == tabIDString }?.objectValue
			#expect(listed?["handedOff"] == .bool(true) && listed?["owner"]?.stringValue == "agent")
			#expect(await controller.interceptPageDialog(tabID: tabID, isAgentTab: true, request: PageDialogRequest(kind: .alert, message: "Hi")) == nil)

			for blockedTool in ["text", "snapshot", "screenshot", "click", "navigate", "show", "close", "eval"] {
				var args: [String: Value] = ["tabID": .string(tabIDString)]
				if blockedTool == "navigate" {
					args["url"] = .string("https://example.com/")
				}
				if blockedTool == "eval" {
					args["script"] = .string("1+1")
				}
				let res = await controller.callTool(name: blockedTool, arguments: args)
				#expect(res.isError == true && Self.firstText(from: res.content)?.contains("handed off") == true)
			}

			// Clicking Done unlocks the tab and removes the notification.
			controller.handoffStore.complete(tabID: tabID)
			#expect(!controller.handoffStore.isHandedOff(tabID))
			#expect(notifications.removedIDs.contains(delivered.identifier))
			let navAfterDone = await controller.callTool(name: "navigate", arguments: ["tabID": .string(tabIDString), "url": .string("https://example.com/after")])
			#expect(navAfterDone.isError != true)

			// 2. Completing handoff before timeout wakes the waiting handoff call immediately with handedBack: true.
			controller.handoffTimeout = .seconds(5)
			let waitTask = Task { @MainActor in
				await controller.callTool(
					name: "handoff",
					arguments: ["tabID": .string(tabIDString), "reason": .string("Review"), "description": .string("Click Done to continue.")],
					callerName: "Codex"
				)
			}
			#expect(await eventually { controller.handoffStore.isHandedOff(tabID) })
			controller.handoffStore.complete(tabID: tabID)
			let doneRes = await waitTask.value
			#expect(doneRes.isError != true)
			let doneObj = try Self.decodeJSONObject(from: doneRes.content)
			#expect(doneObj["handedBack"] == .bool(true) && doneObj["tabID"]?.stringValue == tabIDString)

			// 3. Closing a handed-off tab cancels the handoff and clears its notification.
			let closeWaitTask = Task { @MainActor in
				await controller.callTool(
					name: "handoff",
					arguments: ["tabID": .string(tabIDString), "reason": .string("Check"), "description": .string("Verify.")],
					callerName: "Codex"
				)
			}
			#expect(await eventually { controller.handoffStore.isHandedOff(tabID) })
			controller.notifyTabClosed(tabID: tabID)
			#expect((await closeWaitTask.value).isError == true && !controller.handoffStore.isHandedOff(tabID))
		}

		@Test func `SidebarAgentPopoverOverlay sizes naturally for few tabs and caps at maxHeight for many tabs`() throws {
			let store = BrowserStore()
			let window = NSWindow(
				contentRect: NSRect(x: 0, y: 0, width: 280, height: 600),
				styleMask: [.titled], backing: .buffered, defer: false
			)
			let root = try #require(window.contentView)
			let anchor = NSView()
			let popover = SidebarAgentPopoverOverlay()
			root.addSubview(anchor)
			root.addSubview(popover)
			anchor.snp.makeConstraints {
				$0.leading.trailing.bottom.equalToSuperview().inset(8)
				$0.height.equalTo(37)
			}
			popover.snp.makeConstraints {
				$0.leading.trailing.equalToSuperview().inset(8)
				$0.bottom.equalTo(anchor.snp.top).offset(-6)
			}

			let one = try #require(store.openTab(url: URL(string: "https://example.com/1")!, title: "First Tab", kind: .agent, select: false))
			store.beginAgentActivity(tabID: one.id, status: "Reading page", agentName: "Codex")
			popover.present(
				content: SidebarAgentPopoverView(store: store, onSelectTab: { _ in }, onCloseTab: { _ in }),
				anchorView: anchor
			)
			root.layoutSubtreeIfNeeded()
			let singleHeight = popover.frame.height
			#expect(singleHeight > 65 && singleHeight < 180, "Expected compact height for 1 tab, got \(singleHeight)")

			for i in 2...14 {
				let tab = try #require(store.openTab(url: URL(string: "https://example.com/\(i)")!, title: "Agent Tab \(i)", kind: .agent, select: false))
				store.beginAgentActivity(tabID: tab.id, status: "Step \(i)", agentName: "Codex")
			}
			popover.present(
				content: SidebarAgentPopoverView(store: store, onSelectTab: { _ in }, onCloseTab: { _ in }),
				anchorView: anchor
			)
			root.layoutSubtreeIfNeeded()
			let manyHeight = popover.frame.height
			#expect(manyHeight > singleHeight && manyHeight <= SidebarAgentPopoverView.maxHeight + 0.5, "Expected capped height <= \(SidebarAgentPopoverView.maxHeight), got \(manyHeight)")
			#expect(manyHeight >= SidebarAgentPopoverView.maxHeight - 1, "Expected 14 tabs to fill maxHeight \(SidebarAgentPopoverView.maxHeight), got \(manyHeight)")
			popover.dismiss(animated: false)
		}
	}
}

@MainActor
private final class CoreMCPHost: MCPBrowserHost {
	let store: BrowserStore
	let profileID: UUID
	let space: Space
	var userTab: TabRecord
	var readyWebViewCalls = 0
	var downloadManager = DownloadManager()
	var focusedTabIDs: [UUID] = []

	init(store: BrowserStore = BrowserStore()) {
		self.store = store
		let activeSpace = store.activeSpace!
		profileID = activeSpace.profileID
		space = activeSpace
		userTab = store.tabs.first ?? store.openTab(url: URL(string: "https://example.com/")!, kind: .today, select: true)!
	}

	func makeController(notifications: (any NotificationCenterClient)? = nil) -> MCPBridgeController {
		let controller = MCPBridgeController(
			store: store,
			downloadManager: downloadManager,
			socketPath: "/tmp/mosaic-core-mcp-\(UUID().uuidString.prefix(8)).sock",
			trustStorage: .memory,
			notifications: notifications
		)
		controller.host = self
		return controller
	}

	func updateTabURL(_ id: UUID, to url: URL) {
		store.recordNavigation(tabID: id, url: url, title: nil, recordHistory: false)
		if userTab.id == id {
			userTab.url = url.absoluteString
		}
	}

	func mcpLiveWebView(for _: UUID) -> WKWebView? {
		nil
	}

	func mcpReadyWebView(for _: UUID) async -> WKWebView? {
		readyWebViewCalls += 1; return nil
	}

	func mcpDataStore(spaceID _: UUID?) -> WKWebsiteDataStore? {
		nil
	}

	func mcpOpenAgentTab(url: URL, spaceID: UUID?) -> TabRecord? {
		store.openTab(url: url, kind: .agent, in: spaceID, select: false)
	}

	func mcpFocusTab(_ tabID: UUID) {
		focusedTabIDs.append(tabID)
		store.selectTab(tabID)
	}

	func mcpNavigateTab(_ tabID: UUID, to url: URL) {
		updateTabURL(tabID, to: url)
	}

	func mcpCloseTab(_ tabID: UUID) {
		_ = store.closeTab(tabID, forceDelete: true)
	}
}
