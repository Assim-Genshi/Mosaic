import WebKit
import Foundation

extension ExtensionCompatBridge {
	private static let maxFetchResponseBytes = 16 * 1024 * 1024
	private static let strippedRequestHeaders: Set<String> = ["host", "content-length", "connection", "cookie", "accept-encoding"]
	private static let strippedResponseHeaders: Set<String> = ["set-cookie", "set-cookie2", "content-encoding", "content-length", "transfer-encoding"]
	static let defaultBrowserUserAgent =
		"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(MosaicEngineRuntime.safariUserAgentToken)"

	static func makeCookielessFetchSession() -> URLSession {
		let cfg = URLSessionConfiguration.ephemeral
		cfg.httpShouldSetCookies = false
		cfg.httpCookieAcceptPolicy = .never
		cfg.httpCookieStorage = nil
		cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
		cfg.urlCache = nil
		cfg.timeoutIntervalForRequest = 30
		cfg.timeoutIntervalForResource = 60
		return URLSession(configuration: cfg)
	}

	func cleanupWebSockets(for portKey: ObjectIdentifier) {
		for key in webSockets.keys where key.portKey == portKey {
			_ = removeWebSocket(for: key, cancel: true)
		}
	}

	func stopNetwork() {
		for key in Array(webSockets.keys) {
			_ = removeWebSocket(for: key, cancel: true)
		}
		webSocketSession?.invalidateAndCancel(); webSocketSession = nil
		fetchSession?.invalidateAndCancel(); fetchSession = nil
	}

	// MARK: - Service Worker WebSocket Proxy

#if compiler(>=6.1)
	func handleWebSocketEvent(_ op: String, args: [Any], from port: WKWebExtension.MessagePort, portKey: ObjectIdentifier, baseURL: URL?) {
		guard let id = Self.intValue(args.first) else { return }
		let key = SocketKey(portKey: portKey, id: id)
		switch op {
			case "open":
				guard args.count >= 2, let raw = args[1] as? String, let url = URL(string: raw),
				      let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else
				{
					emit("ws.error", args: [id], to: port); emit("ws.close", args: [id, 1006, "", false], to: port)
					return
				}
				_ = removeWebSocket(for: key, cancel: true)
				var request = URLRequest(url: url)
				if let baseURL {
					request.setValue(baseURL.originKey, forHTTPHeaderField: "Origin")
				}
				if args.count >= 3, let protos = args[2] as? [String], !protos.isEmpty {
					request.setValue(protos.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
				}
				let session = webSocketSession ?? {
					let s = URLSession(configuration: .ephemeral, delegate: WebSocketSessionDelegate(bridge: self), delegateQueue: nil)
					webSocketSession = s
					return s
				}()
				let task = session.webSocketTask(with: request)
				let receiveTask = Task { @MainActor [weak self] in
					while !Task.isCancelled, let message = try? await task.receive() {
						guard let self, let entry = webSockets[key], entry.task === task else { break }
						switch message {
							case let .string(text): emit("ws.message", args: [key.id, text, false], to: entry.port)
							case let .data(data): emit("ws.message", args: [key.id, data.base64EncodedString(), true], to: entry.port)
							@unknown default: break
						}
					}
				}
				webSockets[key] = ActiveWebSocket(port: port, task: task, receiveTask: receiveTask)
				task.resume()

			case "send":
				guard let entry = webSockets[key], args.count >= 3, let payload = args[1] as? String else { return }
				if (args[2] as? Bool) == true {
					if let data = Data(base64Encoded: payload) {
						entry.task.send(.data(data)) { _ in }
					}
				} else {
					entry.task.send(.string(payload)) { _ in }
				}

			case "close":
				guard let entry = webSockets[key] else { return }
				let code = args.count >= 2 ? (Self.intValue(args[1]) ?? 1000) : 1000
				let reason = args.count >= 3 ? ((args[2] as? String) ?? "") : ""
				entry.task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: Data(reason.utf8))
				finishWebSocket(key, hadError: false, code: code, reason: reason, wasClean: true)

			default: break
		}
	}

	fileprivate func handleWebSocketDelegateEvent(taskID: Int, openProto: String? = nil, close: (hadError: Bool, code: Int, reason: String, wasClean: Bool)? = nil) {
		guard let key = webSockets.first(where: { $0.value.task.taskIdentifier == taskID })?.key else { return }
		if let close {
			finishWebSocket(key, hadError: close.hadError, code: close.code, reason: close.reason, wasClean: close.wasClean)
		} else {
			emit("ws.open", args: [key.id, openProto ?? ""], to: webSockets[key]?.port)
		}
	}
#else
	fileprivate func handleWebSocketDelegateEvent(taskID _: Int, openProto _: String? = nil, close _: (hadError: Bool, code: Int, reason: String, wasClean: Bool)? = nil) {}
#endif

	private func removeWebSocket(for key: SocketKey, cancel: Bool) -> ActiveWebSocket? {
		guard let entry = webSockets.removeValue(forKey: key) else { return nil }
		entry.receiveTask?.cancel()
		if cancel {
			entry.task.cancel(with: .goingAway, reason: nil)
		}
		return entry
	}

	private func finishWebSocket(_ key: SocketKey, hadError: Bool, code: Int, reason: String, wasClean: Bool) {
		guard let entry = removeWebSocket(for: key, cancel: false) else { return }
#if compiler(>=6.1)
		if hadError {
			emit("ws.error", args: [key.id], to: entry.port)
		}
		emit("ws.close", args: [key.id, code, reason, wasClean], to: entry.port)
#endif
	}

	// MARK: - Service Worker Credentialed Fetch Proxy

	func performCredentialedFetch(params: [String: Any], extensionID: UUID) async throws -> [String: Any] {
		guard let rawURL = params["url"] as? String, let url = URL(string: rawURL), url.isHTTPOrHTTPS,
		      hasHostAccess(for: extensionID, url: url), let dataStore = dataStore(for: extensionID) else { return ["fallback": true] }
		let method = ((params["method"] as? String) ?? "GET").uppercased()
		let redirectMode = (params["redirect"] as? String) ?? "follow"
		var request = URLRequest(url: url)
		request.httpMethod = method
		for pair in (params["headers"] as? [[Any]] ?? []) where pair.count == 2 {
			if let name = pair[0] as? String, let value = pair[1] as? String, !Self.strippedRequestHeaders.contains(name.lowercased()) {
				request.setValue(value, forHTTPHeaderField: name)
			}
		}
		if request.value(forHTTPHeaderField: "User-Agent") == nil {
			request.setValue(Self.defaultBrowserUserAgent, forHTTPHeaderField: "User-Agent")
		}
		if request.value(forHTTPHeaderField: "Origin") == nil, method != "GET", method != "HEAD", let baseURL = registrations[extensionID]?.baseURL {
			request.setValue(baseURL.originKey, forHTTPHeaderField: "Origin")
		}
		if let bodyB64 = params["bodyBase64"] as? String, !bodyB64.isEmpty, let bodyData = Data(base64Encoded: bodyB64) {
			request.httpBody = bodyData
		}

		let cookieStore = dataStore.httpCookieStore
		Self.applyCookies(await cookieStore.allCookies(), for: url, to: &request)

		let delegate = FetchRedirectDelegate { [weak self] delegate, response, nextRequest in
			if let respURL = response.url {
				await Self.persistResponseCookies(from: response, for: respURL, into: cookieStore)
			}
			switch redirectMode {
				case "manual": delegate.state.withLock { $0.outcome = .blockedOpaque }; return nil
				case "error": delegate.state.withLock { $0.outcome = .error }; return nil
				default:
					guard let targetURL = nextRequest.url, targetURL.isHTTPOrHTTPS,
					      await MainActor.run(body: { self?.hasHostAccess(for: extensionID, url: targetURL) == true }) else { return nil }
					delegate.state.withLock { $0.redirected = true }
					return await Self.redirectRequest(from: response, to: nextRequest, cookieStore: cookieStore)
			}
		}

		let session = fetchSession ?? {
			let s = Self.makeCookielessFetchSession()
			fetchSession = s
			return s
		}()

		let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
		var completed = false
		defer {
			if !completed {
				bytes.task.cancel()
			}
		}
		let snapshot = delegate.state.withLock { $0 }
		if snapshot.outcome == .error {
			throw CompatBridgeError("Redirect blocked by fetch redirect='error'.")
		}
		guard let http = response as? HTTPURLResponse else { throw CompatBridgeError("Non-HTTP response.") }
		if snapshot.outcome == .blockedOpaque, (300...399).contains(http.statusCode) {
			return ["opaqueRedirect": true, "url": url.absoluteString]
		}
		if http.expectedContentLength > Int64(Self.maxFetchResponseBytes) {
			throw CompatBridgeError("Response exceeded maximum size.")
		}
		var data = Data()
		if http.expectedContentLength > 0 {
			data.reserveCapacity(Int(http.expectedContentLength))
		}
		for try await byte in bytes {
			if data.count >= Self.maxFetchResponseBytes {
				throw CompatBridgeError("Response exceeded maximum size.")
			}
			data.append(byte)
		}
		completed = true
		let finalURL = http.url ?? url
		await Self.persistResponseCookies(from: http, for: finalURL, into: cookieStore)
		let headers = Self.stringHeaderPairs(from: http).filter { !Self.strippedResponseHeaders.contains($0.0.lowercased()) }.map { [$0.0, $0.1] }
		return [
			"status": http.statusCode, "statusText": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
			"url": finalURL.absoluteString, "redirected": snapshot.redirected,
			"headers": headers, "bodyBase64": data.isEmpty ? "" : data.base64EncodedString(),
		]
	}

	nonisolated static func cookiesMatching(_ url: URL, from all: [HTTPCookie], now: Date = Date()) -> [HTTPCookie] {
		guard let host = url.normalizedHost else { return [] }
		let (isHTTPS, path) = (url.isHTTPS, url.path.isEmpty ? "/" : url.path)
		return all.filter { cookie in
			if let expires = cookie.expiresDate, expires <= now {
				return false
			}
			if cookie.isSecure, !isHTTPS {
				return false
			}
			let domain = cookie.domain.lowercased()
			if domain.hasPrefix(".") {
				let bare = String(domain.dropFirst())
				guard host == bare || host.hasSuffix("." + bare) else { return false }
			} else if host != domain {
				return false
			}
			let cp = cookie.path.isEmpty ? "/" : cookie.path
			return path == cp || (cp.hasSuffix("/") ? path.hasPrefix(cp) : path.hasPrefix(cp + "/"))
		}.sorted { $0.path.count > $1.path.count }
	}

	static func redirectRequest(from response: HTTPURLResponse, to nextRequest: URLRequest, cookieStore: WKHTTPCookieStore) async -> URLRequest? {
		guard let targetURL = nextRequest.url, targetURL.isHTTPOrHTTPS else { return nil }
		var updated = nextRequest
		updated.setValue(nil, forHTTPHeaderField: "Cookie")
		if response.url?.normalizedHost != targetURL.normalizedHost {
			updated.setValue(nil, forHTTPHeaderField: "Authorization")
		}
		applyCookies(await cookieStore.allCookies(), for: targetURL, to: &updated)
		return updated
	}

	nonisolated static func applyCookies(_ all: [HTTPCookie], for url: URL, to request: inout URLRequest) {
		let matched = cookiesMatching(url, from: all)
		if !matched.isEmpty, let header = HTTPCookie.requestHeaderFields(with: matched)["Cookie"], !header.isEmpty {
			request.setValue(header, forHTTPHeaderField: "Cookie")
		}
	}

	private nonisolated static func stringHeaderPairs(from response: HTTPURLResponse) -> [(String, String)] {
		response.allHeaderFields.compactMap { k, v in (k as? String).map { ($0, String(describing: v)) } }
	}

	private static func persistResponseCookies(from response: HTTPURLResponse, for url: URL, into store: WKHTTPCookieStore) async {
		let pairs = stringHeaderPairs(from: response)
		guard pairs.contains(where: { let k = $0.0.lowercased(); return k == "set-cookie" || k == "set-cookie2" }) else { return }
		let headers = Dictionary(pairs, uniquingKeysWith: { _, new in new })
		for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
			await store.setCookie(cookie)
		}
	}
}

final class FetchRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
	enum Outcome: Sendable { case none, blockedOpaque, error }
	let state = MosaicLock((redirected: false, outcome: Outcome.none))
	let onRedirect: @Sendable (FetchRedirectDelegate, HTTPURLResponse, URLRequest) async -> URLRequest?
	init(onRedirect: @escaping @Sendable (FetchRedirectDelegate, HTTPURLResponse, URLRequest) async -> URLRequest?) {
		self.onRedirect = onRedirect
	}

	func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
		await onRedirect(self, response, request)
	}
}

private final class WebSocketSessionDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
	private nonisolated(unsafe) weak var bridge: ExtensionCompatBridge?
	init(bridge: ExtensionCompatBridge) {
		self.bridge = bridge
	}

	func urlSession(_: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol proto: String?) {
		let id = webSocketTask.taskIdentifier
		Task { @MainActor [weak bridge] in bridge?.handleWebSocketDelegateEvent(taskID: id, openProto: proto) }
	}

	func urlSession(_: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
		let (id, code, text) = (webSocketTask.taskIdentifier, closeCode.rawValue, reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
		Task { @MainActor [weak bridge] in bridge?.handleWebSocketDelegateEvent(taskID: id, close: (false, code, text, true)) }
	}

	func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
		let (id, err) = (task.taskIdentifier, error != nil)
		Task { @MainActor [weak bridge] in bridge?.handleWebSocketDelegateEvent(taskID: id, close: (err, err ? 1006 : 1000, "", !err)) }
	}
}
