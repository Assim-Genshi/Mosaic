import os
import AppKit
import Darwin
import WebKit
import Testing
import WebKitSPI
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("Site Permissions SPI", .serialized)
	@MainActor
	struct SitePermissionsTests {
		@MainActor
		private final class PromptRecorder {
			struct Entry: Equatable {
				let title: String
				let message: String
				let buttons: [String]
			}

			var nextResponse: NSApplication.ModalResponse = .alertSecondButtonReturn
			private(set) var entries: [Entry] = []

			func makePrompter() -> @MainActor (String, String, [String]) async -> NSApplication.ModalResponse {
				{ [self] title, message, buttons in
					entries.append(Entry(title: title, message: message, buttons: buttons))
					return nextResponse
				}
			}
		}

		private func setWebFeatureEnabled(_ preferences: WKPreferences, _ key: String, _ enabled: Bool) throws {
			let features = try #require(WKPreferences.perform(Selector(("_features")))?.takeUnretainedValue() as? [AnyObject])
			let feature = try #require(features.first { ($0.value(forKey: "key") as? String) == key })
			typealias Fn = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
			let sel = Selector(("_setEnabled:forFeature:"))
			let imp = try #require(class_getMethodImplementation(type(of: preferences), sel))
			unsafeBitCast(imp, to: Fn.self)(preferences, sel, enabled, feature)
		}

		@Test func `Geolocation navigator.permissions.query and getCurrentPosition fire live SPI and persist denial`() async throws {
			let store = BrowserStore()
			let profileA = try #require(store.profiles.first?.id)
			let profileB = store.createProfile(name: "Work").id
			let url = try #require(URL(string: "https://geo.example.com/"))

			@MainActor func queryGeo(_ view: MosaicWebView) async throws -> String? {
				try await view.asyncJS("return (await navigator.permissions.query({ name: 'geolocation' })).state;")
			}

			try await withWebView(profileID: profileA, isPrivate: true, store: store) { viewA, _, _ in
				try await viewA.loadHTMLAndWait("<!doctype html><html><body>geo</body></html>", baseURL: url)
				#expect(try await queryGeo(viewA) == "prompt")
				store.setSitePermission(.location, to: .granted, for: "geo.example.com", profileID: profileA)
				#expect(try await queryGeo(viewA) == "granted")
			}

			try await withWebView(profileID: profileB, isPrivate: true, store: store) { viewB, delegateB, _ in
				let prompts = PromptRecorder()
				prompts.nextResponse = .alertSecondButtonReturn
				delegateB.permissionPrompter = prompts.makePrompter()

				try await withActiveWindow(for: viewB) {
					let html = """
					<!doctype html><html><body style="margin:0">
					<button id="geo" style="width:400px;height:240px">Geo</button>
					<script>
					document.getElementById('geo').onclick = () => {
						window.__geoResult = null;
						navigator.geolocation.getCurrentPosition(
							() => { window.__geoResult = 'ok'; },
							err => { window.__geoResult = 'err:' + err.code + ':' + err.message; }
						);
					};
					</script></body></html>
					"""
					viewB.loadHTMLString(html, baseURL: url)
					await viewB.waitUntilLoaded(timeout: .seconds(5))
					#expect(try await queryGeo(viewB) == "prompt")

					await clickWebView(viewB)
					#expect(await eventually { (try? await viewB.js("typeof window.__geoResult === 'string'")) as Bool? == true })
					let geoError: String? = try await viewB.js("window.__geoResult")
					#expect(geoError?.hasPrefix("err:1:") == true)
					#expect(prompts.entries.count == 1 && prompts.entries[0].title.contains("geo.example.com"))
					#expect(store.sitePermission(.location, for: "geo.example.com", profileID: profileB) == .denied)
					#expect(try await queryGeo(viewB) == "denied")
				}
			}
		}

		@Test func `Display capture prompts ephemerally for Screen, Window, or Deny and updates capture state via KVO`() async throws {
			let store = BrowserStore()
			let tab = try #require(store.openTab(url: URL(string: "https://meet.example.com/")!, kind: .today, select: true))
			let runtime = MosaicEngineRuntime()
			let config = runtime.makeConfiguration(profileID: tab.profileID, isPrivate: true)
			try setWebFeatureEnabled(config.preferences, "MockCaptureDevicesEnabled", true)
			try setWebFeatureEnabled(config.preferences, "MockCaptureDevicesPromptEnabled", true)

			let webView = MosaicWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 320), configuration: config)
			let session = WebTabSession(tabID: tab.id, profileID: tab.profileID, isPrivate: true, webView: webView, store: store, runtime: runtime, host: nil)
			defer { session.tearDown() }

			try await withActiveWindow(for: webView) {
				let prompts = PromptRecorder()
				session.permissionPrompter = prompts.makePrompter()

				let html = """
				<!doctype html><html><body style="margin:0">
				<button id="share" style="width:400px;height:240px">Share</button>
				<script>
				document.getElementById('share').onclick = async () => {
					window.__displayDone = false; window.__displayError = null; window.__displayLabel = null;
					try {
						const stream = await navigator.mediaDevices.getDisplayMedia({ video: true });
						window.__displayStream = stream;
						window.__displayLabel = stream.getVideoTracks()[0]?.label ?? '';
					} catch (e) {
						window.__displayError = e.name || String(e);
					} finally { window.__displayDone = true; }
				};
				</script></body></html>
				"""
				webView.loadHTMLString(html, baseURL: URL(string: "https://meet.example.com/")!)
				await webView.waitUntilLoaded(timeout: .seconds(5))

				prompts.nextResponse = .alertThirdButtonReturn
				await clickWebView(webView)
				#expect(await eventually { (try? await webView.js("window.__displayDone === true")) as Bool? == true })
				#expect((try? await webView.js("window.__displayError")) as String? == "NotAllowedError")
				#expect(prompts.entries.count == 1 && prompts.entries[0].title.contains("meet.example.com") && prompts.entries[0].buttons.count == 3)
				#expect(webView.displayCaptureState == .none && !session.runtimeState.hasActiveMediaCapture)
				#expect(store.requestedSitePermissions(for: "meet.example.com", profileID: tab.profileID).isEmpty)

				for (idx, response, expectedLabel): (Int, NSApplication.ModalResponse, String) in [
					(2, .alertFirstButtonReturn, "screen"),
					(3, .alertSecondButtonReturn, "window"),
				] {
					prompts.nextResponse = response
					await clickWebView(webView)
					#expect(await eventually { (try? await webView.js("window.__displayDone === true")) as Bool? == true })
					let label: String? = try? await webView.js("window.__displayLabel")
					#expect(label?.localizedCaseInsensitiveContains(expectedLabel) == true)
					#expect(prompts.entries.count == idx)
					#expect(await eventually { webView.displayCaptureState == .active && session.runtimeState.hasActiveMediaCapture })

					_ = try? await webView.evaluateJavaScript("window.__displayStream?.getTracks().forEach(t => t.stop()); window.__displayStream = null;")
					#expect(await eventually { webView.displayCaptureState == .none && !session.runtimeState.hasActiveMediaCapture })
				}
				#expect(store.requestedSitePermissions(for: "meet.example.com", profileID: tab.profileID).isEmpty)
			}
		}

		@Test func `Storage Access prompts with embedded and top-level domains and controls requestStorageAccess`() async throws {
			let store = BrowserStore()
			let profileID = try #require(store.profiles.first?.id)

			let portBox = OSAllocatedUnfairLock<UInt16>(initialState: 0)
			let server = try await LoopbackHTTPServer.start { req in
				let activePort = portBox.withLock { $0 }
				if req.path.hasPrefix("/embed") {
					return LoopbackHTTPServer.response(body: """
					<!doctype html><html><body style="margin:0">
					<button id="sa" style="width:400px;height:240px">Grant</button>
					<script>
					document.getElementById('sa').onclick = async () => {
						try {
							await document.requestStorageAccess();
							parent.postMessage({ ok: true, has: await document.hasStorageAccess() }, '*');
						} catch (e) {
							parent.postMessage({ ok: false, error: e.name || String(e) }, '*');
						}
					};
					parent.postMessage({ ready: true }, '*');
					</script></body></html>
					""")
				}
				return LoopbackHTTPServer.response(body: """
				<!doctype html><html><body style="margin:0">
				<script>
				window.__saResults = []; window.__saReady = false;
				window.addEventListener('message', e => {
					if (e.data?.ready) window.__saReady = true;
					else window.__saResults.push(e.data);
				});
				</script>
				<iframe src="http://localhost:\(activePort)/embed" style="width:440px;height:280px;border:0"></iframe>
				</body></html>
				""")
			}
			portBox.withLock { $0 = server.port }
			defer { server.stop() }

			try await withWebView(profileID: profileID, isPrivate: true, store: store) { webView, delegate, _ in
				try await withActiveWindow(for: webView) {
					let prompts = PromptRecorder()
					delegate.permissionPrompter = prompts.makePrompter()

					let embedOrigin = URL(string: "http://localhost:\(server.port)/embed")!
					await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
						webView.configuration.websiteDataStore.logUserInteraction(for: embedOrigin) { cont.resume() }
					}
					webView.load(URLRequest(url: embedOrigin))
					await webView.waitUntilLoaded(timeout: .seconds(5))

					webView.load(URLRequest(url: server.url("/top")))
					#expect(await eventually { (try? await webView.js("window.__saReady === true")) as Bool? == true })

					prompts.nextResponse = .alertSecondButtonReturn
					await clickWebView(webView)
					#expect(await eventually { ((try? await webView.js("window.__saResults.length")) as Int? ?? 0) >= 1 })
					#expect(prompts.entries.count == 1 && prompts.entries[0].title.contains("localhost") && prompts.entries[0].title.contains("127.0.0.1"))
					#expect((try? await webView.js("window.__saResults[0].ok")) as Bool? == false)
					#expect((try? await webView.js("window.__saResults[0].error")) as String? == "NotAllowedError")

					prompts.nextResponse = .alertFirstButtonReturn
					await clickWebView(webView)
					#expect(await eventually { ((try? await webView.js("window.__saResults.length")) as Int? ?? 0) >= 2 })
					#expect(prompts.entries.count == 2)
					#expect((try? await webView.js("window.__saResults[1].ok")) as Bool? == true)
					#expect((try? await webView.js("window.__saResults[1].has")) as Bool? == true)
					#expect(store.requestedSitePermissions(for: "localhost", profileID: profileID).isEmpty)
					#expect(store.requestedSitePermissions(for: "127.0.0.1", profileID: profileID).isEmpty)
				}
			}
		}

		@Test func `Pointer lock denies detached views, displays banner while active, and clears on exit or detach`() async throws {
			try await withWebView { webView, delegate, _ in
				let detachedGranted = await withCheckedContinuation { cont in
					delegate._webViewDidRequestPointerLock(webView) { cont.resume(returning: $0) }
				}
				#expect(!detachedGranted && webView.overlayState.banner == nil)

				try await withActiveWindow(for: webView) {
					let html = """
					<!doctype html><html><body style="margin:0">
					<button id="lock" style="width:400px;height:240px">Lock</button>
					<script>document.getElementById('lock').onclick = () => document.body.requestPointerLock();</script>
					</body></html>
					"""
					webView.loadHTMLString(html, baseURL: URL(string: "https://game.example.com/")!)
					await webView.waitUntilLoaded(timeout: .seconds(5))

					await clickWebView(webView)
					#expect(await eventually { webView.overlayState.banner == .pointerLocked })
					#expect((try? await webView.js("document.pointerLockElement === document.body")) as Bool? == true)

					_ = try? await webView.evaluateJavaScript("document.exitPointerLock()")
					#expect(await eventually { webView.overlayState.banner == nil })
					#expect((try? await webView.js("document.pointerLockElement === null")) as Bool? == true)

					webView.overlayState.banner = .pointerLocked
					webView.removeFromSuperview()
					#expect(webView.overlayState.banner == nil)
				}
			}
		}

		@Test func `External app deeplinks prompt without leaking credentials, handle _blank/window.open, and block detached/agent views`() async throws {
			let store = BrowserStore()
			let profileID = try #require(store.profiles.first?.id)
			let pgURL = try #require(URL(string: "postgres://user:secret@db.example.com:5432/mydb"))

			try await withWebView(profileID: profileID, isPrivate: true, store: store) { webView, delegate, _ in
				let prompts = PromptRecorder()
				var openedURLs: [URL] = []
				var resolvedSchemes: [String] = []
				var createdChildCount = 0
				delegate.permissionPrompter = prompts.makePrompter()
				delegate.onCreateChildWebView = { _, _, _, _ in createdChildCount += 1; return nil }
				delegate.externalAppOpener = ExternalAppOpener(
					resolveAppName: { url in
						let scheme = url.scheme?.lowercased() ?? ""
						resolvedSchemes.append(scheme)
						return scheme == "postgres" ? "TablePlus" : nil
					},
					open: { openedURLs.append($0) }
				)

				// Detached webView consumes custom scheme silently.
				webView.load(URLRequest(url: pgURL))
				await webView.waitUntilSettled(gracePeriod: .milliseconds(100))
				#expect(prompts.entries.isEmpty && openedURLs.isEmpty && webView.pageError == nil)

				try await withActiveWindow(for: webView) {
					let html = """
					<!doctype html><html><body style="margin:0">
					<a id="pg" href="postgres://user:secret@db.example.com:5432/mydb" style="display:block;width:200px;height:60px">PG</a>
					<a id="blank" href="postgres://localhost:5432/blank" target="_blank" style="display:block;width:200px;height:60px">Blank</a>
					<a id="missing" href="nonexistent-app://open" style="display:block;width:200px;height:60px">Missing</a>
					<button id="winopen" onclick="window.open('postgres://localhost:5432/winopen')" style="display:block;width:200px;height:60px">WinOpen</button>
					</body></html>
					"""
					webView.loadHTMLString(html, baseURL: URL(string: "https://app.example.com/")!)
					await webView.waitUntilLoaded(timeout: .seconds(5))

					prompts.nextResponse = .alertSecondButtonReturn
					await clickWebView(webView, at: NSPoint(x: 40, y: 30))
					#expect(await eventually { prompts.entries.count == 1 })
					#expect(prompts.entries[0].title.contains("app.example.com") && prompts.entries[0].title.contains("TablePlus"))
					#expect(!prompts.entries[0].title.contains("secret") && !prompts.entries[0].message.contains("secret"))
					#expect(openedURLs.isEmpty && webView.pageError == nil)

					prompts.nextResponse = .alertFirstButtonReturn
					await clickWebView(webView, at: NSPoint(x: 40, y: 30))
					#expect(await eventually { openedURLs == [pgURL] })
					#expect(webView.pageError == nil)

					await clickWebView(webView, at: NSPoint(x: 40, y: 90))
					#expect(await eventually { openedURLs.count == 2 })
					#expect(openedURLs.last == URL(string: "postgres://localhost:5432/blank")!)
					await clickWebView(webView, at: NSPoint(x: 40, y: 210))
					#expect(await eventually { openedURLs.count == 3 })
					#expect(openedURLs.last == URL(string: "postgres://localhost:5432/winopen")!)
					#expect(createdChildCount == 0)

					let countBeforeMissing = prompts.entries.count
					await clickWebView(webView, at: NSPoint(x: 40, y: 150))
					#expect(await eventually { resolvedSchemes.contains("nonexistent-app") })
					#expect(prompts.entries.count == countBeforeMissing && openedURLs.count == 3 && webView.pageError == nil)
				}
			}

			// Agent-owned tabs never prompt or open external apps.
			let runtime = MosaicEngineRuntime()
			let agentTab = try #require(store.openTab(url: URL(string: "https://app.example.com/")!, kind: .agent, select: false))
			let agentWebView = runtime.makeWebView(profileID: profileID, isPrivate: false)
			let agentDelegate = MosaicWebViewDelegate(
				webView: agentWebView, profileID: profileID, isPrivate: false, ownerTabID: agentTab.id, store: store, runtime: runtime
			)
			defer { agentDelegate.detach(closing: true) }
			let agentPrompts = PromptRecorder()
			var agentOpened: [URL] = []
			agentDelegate.permissionPrompter = agentPrompts.makePrompter()
			agentDelegate.externalAppOpener = ExternalAppOpener(resolveAppName: { _ in "TablePlus" }, open: { agentOpened.append($0) })
			try await withActiveWindow(for: agentWebView) {
				agentWebView.load(URLRequest(url: pgURL))
				await agentWebView.waitUntilSettled(gracePeriod: .milliseconds(100))
				#expect(agentPrompts.entries.isEmpty && agentOpened.isEmpty && agentWebView.pageError == nil)
			}
		}
	}
}
