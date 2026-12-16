import AppKit
import WebKit
import Testing
import WebKitSPI
import Foundation
@testable import Mosaic

extension LiveSuite {
	@Suite("WebKit Engine SPI")
	@MainActor
	struct WebKitEngineTests {
		@Test func `Live WKWebView supports audio muting and immediate close`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			try await webView.loadHTMLAndWait("<!doctype html><html><body>Hi</body></html>", baseURL: #require(URL(string: "https://mosaic.local")))

			#expect(!webView.isAudioMuted)
			webView.isAudioMuted = true
			#expect(webView.isAudioMuted)
			webView.isAudioMuted = false
			#expect(!webView.isAudioMuted)

			webView.closeImmediately()
			#expect(webView.isClosedPage)
		}

		@Test func `Blob fetches and blob Web Workers succeed on HTTPS pages`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer { webView.closeImmediately() }

			try await webView.loadHTMLAndWait(
				"<!doctype html><html><body>ok</body></html>",
				baseURL: #require(URL(string: "https://example.com/"))
			)

			let result = try await webView.callAsyncJavaScript(
				"""
				const htmlURL = URL.createObjectURL(new Blob(['<p>blob-ok</p>'], { type: 'text/html' }));
				const fetched = await (await fetch(htmlURL)).text();
				URL.revokeObjectURL(htmlURL);

				const workerURL = URL.createObjectURL(new Blob(["postMessage('worker-ok');"], { type: 'application/javascript' }));
				const workerMsg = await new Promise((resolve, reject) => {
					const w = new Worker(workerURL);
					w.onmessage = (e) => { w.terminate(); resolve(e.data); };
					w.onerror = (e) => { w.terminate(); reject(e.message || 'worker error'); };
				});
				URL.revokeObjectURL(workerURL);
				return fetched + '|' + workerMsg;
				""",
				contentWorld: .page
			) as? String
			#expect(result == "<p>blob-ok</p>|worker-ok")
		}

		@Test func `Unstyled pages keep a white background in dark appearance while matching prefers-color-scheme: dark`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = MosaicWebView(
				frame: CGRect(x: 0, y: 0, width: 200, height: 120),
				configuration: runtime.makeConfiguration(profileID: UUID(), isPrivate: true)
			)
			webView.appearance = NSAppearance(named: .darkAqua)
			defer { webView.closeImmediately() }

			try await webView.loadHTMLAndWait(#"<!doctype html><html><body style="color:#202124">Hi</body></html>"#, baseURL: #require(URL(string: "about:blank")))
			let prefersDark: Bool? = try await webView.js("window.matchMedia('(prefers-color-scheme: dark)').matches")
			#expect(prefersDark == true)

			let snap = try await webView.takeSnapshot(configuration: nil)
			let rep = try #require(snap.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
			let pixel = try #require(rep.colorAt(x: rep.pixelsWide - 10, y: rep.pixelsHigh - 10)?.usingColorSpace(.sRGB))
			#expect(pixel.redComponent > 0.95 && pixel.greenComponent > 0.95 && pixel.blueComponent > 0.95)
		}

		@Test func `Disabling window occlusion detection keeps an occluded MosaicWebView visible`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = MosaicWebView(
				frame: CGRect(x: 0, y: 0, width: 300, height: 200),
				configuration: runtime.makeConfiguration(profileID: UUID(), isPrivate: true)
			)
			defer { webView.closeImmediately() }

			let winA = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
			let winB = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
			defer { winA.orderOut(nil); winB.orderOut(nil) }

			hideTestWindow(winA)
			hideTestWindow(winB)
			#expect(await eventually { !winA.occlusionState.contains(.visible) && !winB.occlusionState.contains(.visible) })

			webView.setWindowOcclusionDetectionEnabled(false)
			winB.contentView = webView
			try await webView.loadHTMLAndWait("<!doctype html><html><body>video</body></html>", baseURL: #require(URL(string: "about:blank")))
			let whileDisabled: String? = try await webView.js("document.visibilityState")
			#expect(!winB.occlusionState.contains(.visible) && whileDisabled == "visible")

			webView.setWindowOcclusionDetectionEnabled(true)
			winA.contentView = webView
			#expect(!winA.occlusionState.contains(.visible))
			#expect(await eventually { (try? await webView.js("document.visibilityState")) as String? == "hidden" })
		}

		@Test func `Live WKWebView supports Picture-in-Picture toggling, state tracking, and repeated detach cycles`() async {
			let runtime = MosaicEngineRuntime()
			let config = runtime.makeConfiguration(profileID: UUID(), isPrivate: true)
			config.mediaTypesRequiringUserActionForPlayback = []
			let webView = MosaicWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), configuration: config)
			let session = WebTabSession(tabID: UUID(), profileID: UUID(), isPrivate: true, webView: webView, runtime: runtime, host: nil)
			defer { session.tearDown() }

			let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
			let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
			win.contentView = host
			host.addSubview(webView)
			hideTestWindow(win)
			defer { win.orderOut(nil) }

			let html = """
			<!doctype html><html><body style="margin:0">
			<canvas id="c" width="320" height="240"></canvas>
			<video id="v" width="640" height="360" controls autoplay></video>
			<script>
			const c = document.getElementById('c'), ctx = c.getContext('2d');
			let n = 0; setInterval(() => { ctx.fillStyle = (n++ % 2) ? '#222' : '#444'; ctx.fillRect(0,0,320,240); }, 100);
			const ac = new AudioContext(), osc = ac.createOscillator(), g = ac.createGain(), dst = ac.createMediaStreamDestination();
			g.gain.value = 0; osc.connect(g); g.connect(dst); osc.start();
			const stream = new MediaStream([...c.captureStream(10).getVideoTracks(), ...dst.stream.getAudioTracks()]);
			const v = document.getElementById('v'); v.srcObject = stream; v.play();
			</script></body></html>
			"""
			webView.loadHTMLString(html, baseURL: URL(string: "https://mosaic.local"))

			#expect(await eventually(timeout: .seconds(4)) { webView.isAudioPlaying && webView.canTogglePictureInPicture })
			#expect(!session.isPictureInPicture)

			for cycle in 1...2 {
				webView.togglePictureInPicture()
				webView.removeFromSuperview()
				#expect(await eventually { session.runtimeState.isPictureInPicture }, "Cycle \(cycle): PiP enter")
				#expect(webView.isPictureInPictureActive)

				host.addSubview(webView)
				webView.togglePictureInPicture()
				#expect(await eventually { !session.runtimeState.isPictureInPicture }, "Cycle \(cycle): PiP exit")
				#expect(!webView.isPictureInPictureActive)
			}

			webView.loadHTMLString("<html><body>empty</body></html>", baseURL: nil)
			#expect(await eventually { !webView.canTogglePictureInPicture })
		}

		@Test func `Live WKWebView text manipulation honors code and notranslate exclusions and reorders inline tags`() async throws {
			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer {
				webView.stopTextManipulation()
				runtime.closeWebView(webView)
			}

			let html = """
			<!doctype html><html lang="fr"><head><title>Bonjour le monde</title></head><body>
			  <p id="p1">Cliquez sur <a id="lnk" href="https://example.com" onclick="window.__clicked = true">ce lien</a> et <strong>ce texte</strong> maintenant.</p>
			  <pre><code id="code">let excludedCode = 42;</code></pre>
			  <span id="nt1" translate="no">ExcludedAttrToken</span>
			  <span id="nt2" class="notranslate">ExcludedClassToken</span>
			</body></html>
			"""
			try await webView.loadHTMLAndWait(html, baseURL: #require(URL(string: "https://example.com/fr")))

			var extractedItems: [MosaicTextManipulationItem] = []
			await webView.startTextManipulation(includeSubframes: true) { extractedItems.append(contentsOf: $0) }
			#expect(await eventually { extractedItems.contains { $0.tokens.contains { $0.content.contains("ce lien") } } })

			let visibleText = extractedItems.flatMap(\.tokens).filter { !$0.isExcluded }.map(\.content).joined(separator: "\n")
			#expect(visibleText.contains("Bonjour le monde") && visibleText.contains("ce lien") && visibleText.contains("ce texte"))
			#expect(!visibleText.contains("excludedCode") && !visibleText.contains("ExcludedAttrToken") && !visibleText.contains("ExcludedClassToken"))

			let paragraphItem = try #require(extractedItems.first { $0.tokens.contains { $0.content.contains("ce lien") } })
			let linkToken = try #require(paragraphItem.tokens.first { $0.content.contains("ce lien") })
			let boldToken = try #require(paragraphItem.tokens.first { $0.content.contains("ce texte") })

			var translated = AttributedString("Now ")
			var boldRun = AttributedString("this text"); boldRun[MosaicTokenIDAttribute.self] = boldToken.identifier
			var linkRun = AttributedString("this link"); linkRun[MosaicTokenIDAttribute.self] = linkToken.identifier
			translated += boldRun + AttributedString(" and ") + linkRun + AttributedString(".")

			let completion = MosaicTextManipulationItem(
				identifier: paragraphItem.identifier,
				tokens: TextManipulationCodec.decode(translated, original: paragraphItem),
				isSubframe: paragraphItem.isSubframe,
				isCrossSiteSubframe: paragraphItem.isCrossSiteSubframe
			)
			#expect(await webView.completeTextManipulation(items: [completion]).isEmpty)

			let paragraphText: String? = try await webView.js("document.getElementById('p1').textContent")
			#expect(paragraphText?.contains("this text") == true && paragraphText?.contains("this link") == true)
			#expect(try await webView.js("Boolean(document.querySelector('#p1 strong').compareDocumentPosition(document.querySelector('#p1 a')) & Node.DOCUMENT_POSITION_FOLLOWING)") as Bool? == true)
			#expect(try await webView.js("document.getElementById('lnk').getAttribute('href')") as String? == "https://example.com")
			#expect(try await webView.js("document.getElementById('lnk').onclick(); window.__clicked === true;") as Bool? == true)
			#expect(try await webView.js("document.getElementById('code').textContent") as String? == "let excludedCode = 42;")
			#expect(try await webView.js("document.getElementById('nt1').textContent") as String? == "ExcludedAttrToken")
			#expect(try await webView.js("document.getElementById('nt2').textContent") as String? == "ExcludedClassToken")
		}

		@Test func `PageTranslationController detects foreign page, translates DOM live, and updates html lang`() async throws {
			let source = Locale.Language(identifier: "fr")
			let target = Locale.Language(identifier: "en")
			guard await TranslationLanguages.availabilityStatus(from: source, to: target) == .installed else {
				try Test.cancel("fr->en on-device translation model is not installed")
			}

			let runtime = MosaicEngineRuntime()
			let webView = runtime.makeWebView(profileID: UUID(), isPrivate: true)
			defer {
				webView.translation.reset(clearSiteContinuation: true)
				runtime.closeWebView(webView)
			}

			let html = """
			<!doctype html><html lang="fr"><head><title>Bienvenue dans Mosaic</title></head><body>
			  <h1 id="heading">Bonjour le monde</h1>
			  <p id="body">Ceci est une page en français avec <a id="inline-link" href="https://example.fr/docs">un lien utile</a> pour vérifier la traduction.</p>
			  <button id="dup1">En savoir plus</button>
			  <button id="dup2">En savoir plus</button>
			  <pre><code id="snippet">const untouched = 123;</code></pre>
			</body></html>
			"""
			try await webView.loadHTMLAndWait(html, baseURL: #require(URL(string: "https://example.fr/article")))

			let controller = webView.translation
			controller.handleDidFinish()
			if !TranslationLanguages.isPreferredUserLanguage(source) {
				#expect(await eventually { controller.state != .none })
				guard case let .available(detectedSource, _) = controller.state else {
					Issue.record("Expected .available state, got \(controller.state)")
					return
				}
				#expect(detectedSource.translationGroupKey == "fr")
			}

			controller.translate(to: target)
			#expect(await eventually(timeout: .seconds(8)) {
				if case .translated = controller.state {
					return true
				}
				return false
			})
			guard case let .translated(translatedSource, translatedTarget) = controller.state else {
				Issue.record("Expected .translated state, got \(controller.state)")
				return
			}
			#expect(translatedSource.translationGroupKey == "fr" && translatedTarget.translationGroupKey == "en")

			let heading: String? = try await webView.js("document.getElementById('heading').textContent")
			let body: String? = try await webView.js("document.getElementById('body').textContent")
			let dup1: String? = try await webView.js("document.getElementById('dup1').textContent")
			let dup2: String? = try await webView.js("document.getElementById('dup2').textContent")
			#expect(heading != nil && heading != "Bonjour le monde")
			#expect(body != nil && body != "Ceci est une page en français avec un lien utile pour vérifier la traduction.")
			#expect(try await webView.js("document.getElementById('inline-link')?.getAttribute('href')") as String? == "https://example.fr/docs")
			#expect(dup1 != nil && dup1 != "En savoir plus" && dup1 == dup2)
			#expect(try await webView.js("document.getElementById('snippet').textContent") as String? == "const untouched = 123;")
			let htmlLang: String? = try await webView.js("document.documentElement.lang")
			#expect(htmlLang?.lowercased().hasPrefix("en") == true)
		}
	}
}
