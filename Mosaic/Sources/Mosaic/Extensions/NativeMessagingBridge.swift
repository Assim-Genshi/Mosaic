import os
import Darwin
import WebKit
import Foundation

enum NativeMessagingError: Error, LocalizedError, Equatable, Sendable {
	case invalidHostName(String), missingExtensionID, hostNotFound(String), invalidManifest(String)
	case hostNotExecutable(String), originNotAllowed(String), permissionDenied(String)
	case invalidMessage, messageTooLarge(Int), hostExitedWithoutReply, launchFailed(String)
	case tooManySessions, writeBufferExceeded

	var errorDescription: String? {
		switch self {
			case let .invalidHostName(name): "Invalid native messaging host name: \(name)."
			case .missingExtensionID: "Native messaging requires a verified Chrome extension ID."
			case let .hostNotFound(name): "Specified native messaging host not found: \(name)."
			case let .invalidManifest(reason): "Invalid native messaging host manifest: \(reason)."
			case let .hostNotExecutable(path): "Native messaging host is not executable: \(path)."
			case let .originNotAllowed(id): "Access to the specified native messaging host is forbidden for extension \(id)."
			case let .permissionDenied(name): "Native messaging access to \(name) was denied."
			case .invalidMessage: "Native messaging payload is not valid JSON."
			case let .messageTooLarge(size): "Native messaging payload exceeds size limit (\(size) bytes)."
			case .hostExitedWithoutReply: "Native host exited without sending a response."
			case let .launchFailed(reason): "Failed to launch native messaging host: \(reason)."
			case .tooManySessions: "Too many active native messaging host processes."
			case .writeBufferExceeded: "Native messaging write buffer limit exceeded."
		}
	}
}

struct NativeMessagingHostManifest: Codable, Equatable, Sendable {
	let name: String
	var description: String?
	let path: String
	var type = "stdio"
	var allowedOrigins: [String]?

	private enum CodingKeys: String, CodingKey { case name, description, path, type; case allowedOrigins = "allowed_origins" }
}

private struct SendableBox: @unchecked Sendable { let value: Any }

enum NativeMessagingFraming: Sendable {
	static let maxHostMessageBytes = 1 * 1024 * 1024
	static let maxExtensionMessageBytes = 64 * 1024 * 1024

	static func encodeFrame(jsonObject: Any) throws -> Data {
		guard JSONSerialization.isValidJSONObject(jsonObject) || jsonObject is String || jsonObject is NSNumber || jsonObject is NSNull else {
			throw NativeMessagingError.invalidMessage
		}
		if let num = jsonObject as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), !num.doubleValue.isFinite {
			throw NativeMessagingError.invalidMessage
		}
		let payload: Data
		do { payload = try JSONSerialization.data(withJSONObject: jsonObject, options: [.fragmentsAllowed]) }
		catch { throw NativeMessagingError.invalidMessage }
		guard payload.count <= maxExtensionMessageBytes else { throw NativeMessagingError.messageTooLarge(payload.count) }
		var length = UInt32(payload.count).littleEndian
		var frame = Data(capacity: 4 + payload.count)
		withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
		frame.append(payload)
		return frame
	}

	static func drainFrames(from buffer: inout Data, maxBytes: Int = maxHostMessageBytes) throws -> [Data] {
		var frames: [Data] = [], offset = 0
		while buffer.count - offset >= 4 {
			let length = Int(buffer.readUInt32LE(at: offset))
			guard length <= maxBytes else { throw NativeMessagingError.messageTooLarge(length) }
			guard buffer.count - offset - 4 >= length else { break }
			let start = buffer.index(buffer.startIndex, offsetBy: offset + 4)
			frames.append(Data(buffer[start..<buffer.index(start, offsetBy: length)]))
			offset += 4 + length
		}
		if offset == buffer.count {
			buffer = Data()
		} else if offset > 0 {
			buffer = Data(buffer[buffer.index(buffer.startIndex, offsetBy: offset)...])
		}
		return frames
	}

	static func decodeJSON(_ data: Data) throws -> Any {
		do { return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
		catch { throw NativeMessagingError.invalidMessage }
	}
}

@MainActor
final class NativeMessagingBridge {
	static let defaultMaxSessionsPerExtension = 32
	static let defaultMaxTotalSessions = 64
	private nonisolated static let maxManifestBytes = 1 * 1024 * 1024

	private struct Session {
		let extensionID: UUID
#if compiler(>=6.1)
		let port: WKWebExtension.MessagePort? // Retained strongly because WebKit does not retain MessagePort across async messages.
#else
		let port: AnyObject?
#endif
		let process: NativeMessagingProcess
		let onDisconnect: @MainActor () -> Void
	}

	var searchDirectories: [URL]
	let maxSessionsPerExtension: Int
	let maxTotalSessions: Int
	let eofGrace: Duration
	let sigtermGrace: Duration

	private let logger = Logger(subsystem: "build.miguel.Mosaic", category: "NativeMessaging")
#if compiler(>=6.2)
	private var sessions: [UUID: Session] = [:]
	private var terminating: [ObjectIdentifier: NativeMessagingProcess] = [:]
#else
	nonisolated(unsafe) private var sessions: [UUID: Session] = [:]
	nonisolated(unsafe) private var terminating: [ObjectIdentifier: NativeMessagingProcess] = [:]
#endif
	private var idleWaiters: [@MainActor () -> Void] = []

	var hasPendingProcesses: Bool {
		!sessions.isEmpty || !terminating.isEmpty
	}

	var activeProcessIDs: [pid_t] {
		sessions.values.compactMap { let pid = $0.process.currentPID; return pid > 0 ? pid : nil }
	}

	init(
		searchDirectories: [URL] = NativeMessagingBridge.defaultSearchDirectories(),
		maxSessionsPerExtension: Int = NativeMessagingBridge.defaultMaxSessionsPerExtension,
		maxTotalSessions: Int = NativeMessagingBridge.defaultMaxTotalSessions,
		eofGrace: Duration = .milliseconds(200),
		sigtermGrace: Duration = .seconds(2)
	) {
		self.searchDirectories = searchDirectories
		self.maxSessionsPerExtension = maxSessionsPerExtension
		self.maxTotalSessions = maxTotalSessions
		self.eofGrace = eofGrace
		self.sigtermGrace = sigtermGrace
	}

#if compiler(>=6.2)
	isolated deinit { disconnectAll(immediate: true) }
#else
	deinit {
		for session in sessions.values {
			session.process.stop(immediate: true)
		}
		for proc in terminating.values {
			proc.stop(immediate: true)
		}
	}
#endif

	static func defaultSearchDirectories() -> [URL] {
		let roots = [URL.applicationSupportDirectory, URL(filePath: "/Library/Application Support", directoryHint: .isDirectory)]
		let relative = [
			"Mosaic/NativeMessagingHosts", "Google/Chrome/NativeMessagingHosts", "Google/Chrome Beta/NativeMessagingHosts",
			"Google/Chrome Dev/NativeMessagingHosts", "Google/Chrome Canary/NativeMessagingHosts", "Arc/User Data/NativeMessagingHosts",
			"BraveSoftware/Brave-Browser/NativeMessagingHosts", "Vivaldi/NativeMessagingHosts", "Microsoft Edge/NativeMessagingHosts", "Chromium/NativeMessagingHosts",
		]
		return relative.flatMap { rel in roots.map { $0.appending(path: rel, directoryHint: .isDirectory) } }
	}

	nonisolated static func isValidHostName(_ name: String) -> Bool {
		name.wholeMatch(of: /^[a-z0-9_]+(\.[a-z0-9_]+)*$/) != nil
	}

	private nonisolated static func originString(for chromeID: String) -> String {
		"chrome-extension://\(chromeID.lowercased())/"
	}

	func resolveHost(named name: String, chromeID: String?) throws -> NativeMessagingHostManifest {
		try Self.resolveHost(named: name, chromeID: chromeID, in: searchDirectories)
	}

	nonisolated static func resolveHost(named name: String, chromeID: String?, in searchDirectories: [URL]) throws -> NativeMessagingHostManifest {
		guard isValidHostName(name) else { throw NativeMessagingError.invalidHostName(name) }
		guard let rawID = chromeID?.lowercased(), ChromeWebStore.isValidExtensionID(rawID) else { throw NativeMessagingError.missingExtensionID }
		let fm = FileManager.default
		guard let manifestURL = searchDirectories.lazy.map({ $0.appending(path: "\(name).json", directoryHint: .notDirectory) }).first(where: { fm.fileExists(atPath: $0.path(percentEncoded: false)) }) else {
			throw NativeMessagingError.hostNotFound(name)
		}
		let manifest: NativeMessagingHostManifest
		do {
			if let size = try manifestURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxManifestBytes {
				throw NativeMessagingError.invalidManifest("manifest exceeds size limit")
			}
			manifest = try JSONDecoder().decode(NativeMessagingHostManifest.self, from: Data(contentsOf: manifestURL))
		} catch let error as NativeMessagingError { throw error }
		catch { throw NativeMessagingError.invalidManifest(error.localizedDescription) }
		guard manifest.name == name else { throw NativeMessagingError.invalidManifest("name mismatch") }
		guard manifest.type == "stdio" else { throw NativeMessagingError.invalidManifest("unsupported type '\(manifest.type)'") }
		guard manifest.path.hasPrefix("/") else { throw NativeMessagingError.invalidManifest("path must be absolute") }
		var isDir: ObjCBool = false
		guard fm.fileExists(atPath: manifest.path, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: manifest.path) else {
			throw NativeMessagingError.hostNotExecutable(manifest.path)
		}
		guard manifest.allowedOrigins?.contains(where: { $0.lowercased() == originString(for: rawID) }) == true else {
			throw NativeMessagingError.originNotAllowed(rawID)
		}
		return manifest
	}

	// MARK: - Sessions

	func sendOneShot(jsonObject: Any, extensionID: UUID, hostName: String, chromeID: String) async throws -> Any {
		let frame = try NativeMessagingFraming.encodeFrame(jsonObject: jsonObject)
		let dirs = searchDirectories
		return try await runOneShot(
			frame: frame, extensionID: extensionID, chromeID: chromeID,
			resolve: { try Self.resolveHost(named: hostName, chromeID: chromeID, in: dirs) },
			transform: { try SendableBox(value: NativeMessagingFraming.decodeJSON($0)) }
		).value
	}

	func sendOneShot(frame: Data, extensionID: UUID, manifest: NativeMessagingHostManifest, chromeID: String) async throws -> Data {
		let box = try await runOneShot(
			frame: frame, extensionID: extensionID, chromeID: chromeID,
			resolve: { manifest }, transform: { SendableBox(value: $0) }
		)
		guard let data = box.value as? Data else { throw NativeMessagingError.invalidMessage }
		return data
	}

	private func runOneShot(
		frame: Data, extensionID: UUID, chromeID: String,
		resolve: @escaping @Sendable () throws -> NativeMessagingHostManifest,
		transform: @escaping @Sendable (Data) throws -> SendableBox
	) async throws -> SendableBox {
		try checkCapacity(for: extensionID)
		let sessionID = UUID()
		let cancelBox = MosaicLock<(cancelled: Bool, handler: (@MainActor @Sendable () -> Void)?)>((false, nil))
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				var finished = false, process: NativeMessagingProcess?
				let finish: @MainActor @Sendable (Result<SendableBox, any Error>) -> Void = { [weak self] result in
					guard !finished else { return }
					finished = true
					cancelBox.withLock { $0.handler = nil }
					let immediate = if case .failure(_ as CancellationError) = result {
						true
					} else {
						false
					}
					if let self {
						if let removed = self.sessions.removeValue(forKey: sessionID) {
							self.trackStopping(removed.process, immediate: immediate)
						}
					} else {
						process?.stop(immediate: true)
					}
					continuation.resume(with: result)
				}
				let cancelled = cancelBox.withLock { s -> Bool in
					if s.cancelled {
						return true
					}
					s.handler = { finish(.failure(CancellationError())) }
					return false
				}
				if cancelled || Task.isCancelled {
					finish(.failure(CancellationError())); return
				}

				let proc = makeProcess(
					chromeID: chromeID, resolve: resolve, transform: transform,
					onFrames: {
						if let first = $0.first {
							finish(.success(first))
						}
					},
					onClose: { finish(.failure($0 ?? NativeMessagingError.hostExitedWithoutReply)) }
				)
				process = proc
				sessions[sessionID] = Session(extensionID: extensionID, port: nil, process: proc) { finish(.failure(NativeMessagingError.hostExitedWithoutReply)) }
				proc.write(frame, closeAfterWrite: true)
				proc.start()
			}
		} onCancel: {
			if let handler = cancelBox.withLock({ s -> (@MainActor @Sendable () -> Void)? in s.cancelled = true; defer { s.handler = nil }; return s.handler }) {
				Task { @MainActor in handler() }
			}
		}
	}

#if compiler(>=6.1)
	func connect(
		port: WKWebExtension.MessagePort, extensionID: UUID, hostName: String, chromeID: String,
		completionHandler: @escaping ((any Error)?) -> Void
	) {
		do { try checkCapacity(for: extensionID) }
		catch { completionHandler(error); return }
		guard !port.isDisconnected else { completionHandler(nil); return }

		let sessionID = UUID(), dirs = searchDirectories
		let teardown: @MainActor (WKWebExtension.MessagePort?, (any Error)?) -> Void = { [weak self] port, error in
			if let removed = self?.sessions.removeValue(forKey: sessionID) {
				self?.trackStopping(removed.process, immediate: false)
			}
			port?.closeSafely(error: error)
		}
		let proc = makeProcess(
			chromeID: chromeID,
			resolve: { try Self.resolveHost(named: hostName, chromeID: chromeID, in: dirs) },
			transform: { try SendableBox(value: NativeMessagingFraming.decodeJSON($0)) },
			onFrames: { [weak port] frames in
				guard let port, !port.isDisconnected else { teardown(port, nil); return }
				for box in frames {
					port.sendMessage(box.value) { [weak port] sendError in
						if sendError != nil {
							Task {
								@MainActor in if let port, port.isDisconnected {
									teardown(port, nil)
								}
							}
						}
					}
				}
			},
			onClose: { [weak port] error in teardown(port, error) }
		)
		sessions[sessionID] = Session(extensionID: extensionID, port: port, process: proc) { [weak port] in port?.closeSafely() }
		// Install handlers and complete synchronously so WebKit registers the native port before same-tick
		// JS `postMessage` calls arrive; `proc` buffers writes until its off-MainActor launch completes.
		port.messageHandler = { [weak self, weak proc] message, error in
			guard error == nil, let message, let proc else { return }
			do { try proc.write(NativeMessagingFraming.encodeFrame(jsonObject: message), closeAfterWrite: false) }
			catch { self?.logger.debug("Dropped invalid outgoing native message: \(error.localizedDescription, privacy: .public)") }
		}
		port.disconnectHandler = { [weak port] _ in teardown(port, nil) }
		completionHandler(nil)
		proc.start()
	}
#endif

	// MARK: - Teardown & Reaping

	func disconnectAll(for extensionID: UUID? = nil, immediate: Bool = false) {
		for (id, session) in sessions where extensionID == nil || session.extensionID == extensionID {
			sessions.removeValue(forKey: id)
			trackStopping(session.process, immediate: immediate)
			session.onDisconnect()
		}
		if extensionID == nil, immediate {
			terminating.values.forEach { $0.stop(immediate: true) }
		}
	}

	func shutdownAndWait(timeout: Duration = .milliseconds(400)) async {
		disconnectAll(immediate: true)
		await waitForIdle(timeout: timeout)
		if !terminating.isEmpty {
			Array(terminating.values).forEach { $0.forceKillNow() }
			await waitForIdle(timeout: .milliseconds(100))
		}
	}

	private func makeProcess(
		chromeID: String,
		resolve: @escaping @Sendable () throws -> NativeMessagingHostManifest,
		transform: @escaping @Sendable (Data) throws -> SendableBox,
		onFrames: @escaping @MainActor @Sendable ([SendableBox]) -> Void,
		onClose: @escaping @MainActor @Sendable ((any Error)?) -> Void
	) -> NativeMessagingProcess {
		NativeMessagingProcess(
			originArgument: Self.originString(for: chromeID), eofGrace: eofGrace, sigtermGrace: sigtermGrace,
			resolve: resolve, transform: transform, onFrames: onFrames, onClose: onClose,
			onFinished: { [weak self] key in
				self?.terminating.removeValue(forKey: key)
				self?.notifyIfIdle()
			}
		)
	}

	private func checkCapacity(for extensionID: UUID) throws {
		guard sessions.values.count(where: { $0.extensionID == extensionID }) < maxSessionsPerExtension,
		      sessions.count < maxTotalSessions else { throw NativeMessagingError.tooManySessions }
	}

	private func trackStopping(_ process: NativeMessagingProcess, immediate: Bool) {
		terminating[ObjectIdentifier(process)] = process
		process.stop(immediate: immediate)
	}

	private func waitForIdle(timeout: Duration) async {
		guard !terminating.isEmpty else { return }
		var resumed = false
		await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
			let done: @MainActor () -> Void = { guard !resumed else { return }; resumed = true; continuation.resume() }
			let timer = Task { @MainActor in try? await Task.sleep(for: timeout); done() }
			idleWaiters.append { timer.cancel(); done() }
		}
	}

	private func notifyIfIdle() {
		guard terminating.isEmpty, !idleWaiters.isEmpty else { return }
		let waiters = idleWaiters; idleWaiters.removeAll(keepingCapacity: false)
		waiters.forEach { $0() }
	}
}

private final class NativeMessagingProcess: @unchecked Sendable {
	private enum Phase: Int, Comparable {
		case launching, running, closingEOF, sentSIGTERM, sentSIGKILL, finished
		static func < (lhs: Self, rhs: Self) -> Bool {
			lhs.rawValue < rhs.rawValue
		}
	}

	private static let ioQueue = DispatchQueue(label: "build.miguel.Mosaic.nativeMessaging.io", qos: .userInitiated)
	private static let launchQueue = DispatchQueue(label: "build.miguel.Mosaic.nativeMessaging.launch", qos: .userInitiated, attributes: .concurrent)
	private static let readChunkBytes = 65536
	private static let maxReadChunksPerWakeup = 16

	private let originArgument: String
	private let eofGrace: Duration
	private let sigtermGrace: Duration
	private let resolve: @Sendable () throws -> NativeMessagingHostManifest
	private let pidLock = MosaicLock<pid_t>(0)
	private let stoppedLock = MosaicLock<Bool>(false)

	// Confined to `Self.ioQueue`.
	private var phase: Phase = .launching
	private var pid: pid_t = 0
	private var reaped = false
	private var stdinIO: DispatchIO?
	private var stdinClosed = false
	private var pendingWriteBytes = 0
	private var earlyWrites: [(Data, Bool)] = []
	private var stdoutFD: Int32 = -1
	private var readSource: (any DispatchSourceRead)?
	private var readBuffer = Data()
	private var procSource: (any DispatchSourceProcess)?
	private var escalationTimer: DispatchWorkItem?

	private var transform: (@Sendable (Data) throws -> SendableBox)?
	private var onFrames: (@MainActor @Sendable ([SendableBox]) -> Void)?
	private var onClose: (@MainActor @Sendable ((any Error)?) -> Void)?
	private var onFinished: (@MainActor @Sendable (ObjectIdentifier) -> Void)?

	var currentPID: pid_t {
		pidLock.withLock { $0 }
	}

	init(
		originArgument: String, eofGrace: Duration, sigtermGrace: Duration,
		resolve: @escaping @Sendable () throws -> NativeMessagingHostManifest,
		transform: @escaping @Sendable (Data) throws -> SendableBox,
		onFrames: @escaping @MainActor @Sendable ([SendableBox]) -> Void,
		onClose: @escaping @MainActor @Sendable ((any Error)?) -> Void,
		onFinished: @escaping @MainActor @Sendable (ObjectIdentifier) -> Void
	) {
		self.originArgument = originArgument; self.eofGrace = eofGrace; self.sigtermGrace = sigtermGrace
		self.resolve = resolve; self.transform = transform
		self.onFrames = onFrames; self.onClose = onClose; self.onFinished = onFinished
	}

	deinit {
		if stdoutFD >= 0 {
			Darwin.close(stdoutFD)
		}
	}

	func start() {
		Self.launchQueue.async {
			if self.stoppedLock.withLock({ $0 }) {
				Self.ioQueue.async { self.finish() }; return
			}
			let result = Result {
				try Self.spawnChild(executablePath: self.resolve().path, originArgument: self.originArgument)
			}
			Self.ioQueue.async { self.didFinishLaunch(result) }
		}
	}

	func write(_ frame: Data, closeAfterWrite: Bool) {
		Self.ioQueue.async {
			guard self.phase <= .running, !self.reaped, !self.stdinClosed else { return }
			guard self.pendingWriteBytes + frame.count <= NativeMessagingFraming.maxExtensionMessageBytes else {
				self.advance(to: .closingEOF, notify: true, error: NativeMessagingError.writeBufferExceeded)
				return
			}
			self.pendingWriteBytes += frame.count
			if closeAfterWrite {
				self.stdinClosed = true
			}
			if self.phase == .launching {
				self.earlyWrites.append((frame, closeAfterWrite))
			} else {
				self.submitWrite(frame, closeAfter: closeAfterWrite)
			}
		}
	}

	func stop(immediate: Bool = false) {
		stoppedLock.withLock { $0 = true }
		Self.ioQueue.async { self.advance(to: immediate ? .sentSIGTERM : .closingEOF) }
	}

	func forceKillNow() {
		stoppedLock.withLock { $0 = true }
		Self.ioQueue.async { self.advance(to: .sentSIGKILL) }
	}

	// MARK: - Launch & I/O (ioQueue)

	private func didFinishLaunch(_ result: Result<(pid: pid_t, stdinFD: Int32, stdoutFD: Int32), any Error>) {
		switch result {
			case let .failure(error):
				clearIO(notify: phase == .launching, error: error)
				finish()
			case let .success((childPID, inFD, outFD)):
				pid = childPID
				pidLock.withLock { $0 = childPID }
				let ps = DispatchSource.makeProcessSource(identifier: childPID, eventMask: .exit, queue: Self.ioQueue)
				ps.setEventHandler { self.handleExit() } // Retains `self` until `tryReap()` succeeds.
				procSource = ps
				ps.resume()

				if phase >= .closingEOF {
					// Stopped while launching; re-apply pending termination phase now that `pid` exists.
					Darwin.close(inFD); Darwin.close(outFD)
					let target = phase; phase = .running
					advance(to: target)
					return
				}

				phase = .running
				stdinIO = DispatchIO(type: .stream, fileDescriptor: inFD, queue: Self.ioQueue) { _ in Darwin.close(inFD) }
				stdoutFD = outFD
				let rs = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: Self.ioQueue)
				rs.setEventHandler { [weak self] in self?.drainStdout(toCompletion: false) }
				rs.setCancelHandler { Darwin.close(outFD) }
				readSource = rs
				rs.resume()

				let queued = earlyWrites; earlyWrites.removeAll(keepingCapacity: false)
				for (frame, closeAfter) in queued {
					submitWrite(frame, closeAfter: closeAfter)
				}
		}
	}

	private func submitWrite(_ frame: Data, closeAfter: Bool) {
		guard let io = stdinIO else { return }
		let count = frame.count
		if count > 0 {
			let data = frame.withUnsafeBytes { DispatchData(bytes: $0) }
			io.write(offset: 0, data: data, queue: Self.ioQueue) { [weak self] done, _, err in
				guard let self, done else { return }
				self.pendingWriteBytes = max(0, self.pendingWriteBytes - count)
				if closeAfter, self.stdinIO === io {
					self.stdinIO = nil
				}
				if err != 0, err != ECANCELED {
					self.closeStdin()
					self.drainStdout(toCompletion: true, fallbackError: POSIXError(POSIXErrorCode(rawValue: err) ?? .EPIPE))
				}
			}
		}
		if closeAfter {
			io.close()
		}
	}

	private func drainStdout(toCompletion: Bool, fallbackError: (any Error)? = nil) {
		guard phase == .running else { return }
		var batch: [SendableBox] = []
		var reachedEnd = toCompletion
		var readError: (any Error)? = nil

		if stdoutFD >= 0 {
			withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Self.readChunkBytes) { scratch in
				guard let base = scratch.baseAddress else { return }
				var chunks = 0
				let limit = toCompletion ? Int.max : Self.maxReadChunksPerWakeup
				while chunks < limit {
					let n = Darwin.read(stdoutFD, base, Self.readChunkBytes)
					if n > 0 {
						chunks += 1
						readBuffer.append(base, count: n)
						do {
							let frames = try NativeMessagingFraming.drainFrames(from: &readBuffer)
							if let transform {
								for frame in frames {
									try batch.append(transform(frame))
								}
							}
						} catch { readError = error; reachedEnd = true; return }
					} else if n == 0 {
						reachedEnd = true; return
					} else if errno == EINTR {
						continue
					} else {
						if errno != EAGAIN, errno != EWOULDBLOCK {
							reachedEnd = true
						}
						return
					}
				}
			}
		}

		if !batch.isEmpty, let callback = onFrames {
			let items = batch
			DispatchQueue.main.async { MainActor.assumeIsolated { callback(items) } }
		}
		if reachedEnd {
			let err = readError ?? fallbackError ?? (readBuffer.isEmpty ? nil : NativeMessagingError.invalidMessage)
			advance(to: .closingEOF, notify: true, error: err)
		}
	}

	private func closeStdin() {
		stdinClosed = true; pendingWriteBytes = 0; earlyWrites.removeAll(keepingCapacity: false)
		stdinIO?.close(flags: .stop); stdinIO = nil
	}

	private func clearIO(notify: Bool, error: (any Error)?) {
		let closeCallback = notify ? onClose : nil
		transform = nil; onFrames = nil; onClose = nil
		readBuffer = Data()
		if let rs = readSource {
			readSource = nil; stdoutFD = -1; rs.setEventHandler {}; rs.cancel()
		} else if stdoutFD >= 0 {
			Darwin.close(stdoutFD); stdoutFD = -1
		}
		closeStdin()
		if let closeCallback {
			DispatchQueue.main.async { MainActor.assumeIsolated { closeCallback(error) } }
		}
	}

	// MARK: - Termination & Reaping (ioQueue)

	private func advance(to target: Phase, notify: Bool = false, error: (any Error)? = nil) {
		guard phase < .finished else { return }
		if phase <= .running {
			clearIO(notify: notify, error: error)
		}
		if target > phase {
			escalationTimer?.cancel(); escalationTimer = nil
			phase = target
			if pid > 0, target == .sentSIGTERM || target == .sentSIGKILL {
				sendSignal(target == .sentSIGTERM ? SIGTERM : SIGKILL)
			}
		}
		guard pid > 0 else { return }
		if reaped, !pgrpAlive() {
			finish(); return
		}
		if phase == .sentSIGKILL {
			if tryReap() {
				finish()
			} else {
				Self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(15)) {
					if self.tryReap() {
						self.finish()
					}
				}
			}
			return
		}
		guard escalationTimer == nil else { return }
		let delay = phase == .closingEOF ? eofGrace : sigtermGrace
		let next: Phase = phase == .closingEOF ? .sentSIGTERM : .sentSIGKILL
		let item = DispatchWorkItem {
			self.escalationTimer = nil
			guard self.phase < .finished else { return }
			if !self.pgrpAlive() && self.tryReap() {
				self.finish(); return
			}
			self.advance(to: next)
		}
		escalationTimer = item
		Self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(max(0, Int((delay / .milliseconds(1)).rounded()))), execute: item)
	}

	private func handleExit() {
		guard tryReap() else {
			Self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(10)) { self.handleExit() }
			return
		}
		closeStdin()
		if phase == .running {
			drainStdout(toCompletion: true); return
		}
		if phase < .sentSIGKILL, pgrpAlive() {
			advance(to: phase); return
		}
		finish()
	}

	private func tryReap() -> Bool {
		if reaped {
			return true
		}
		guard pid > 0 else { return false }
		var status: Int32 = 0
		while true {
			let rc = Darwin.waitpid(pid, &status, WNOHANG)
			if rc == -1 && errno == EINTR {
				continue
			}
			guard rc == pid || (rc == -1 && errno == ECHILD) else { return false }
			reaped = true
			if let ps = procSource {
				procSource = nil; ps.setEventHandler {}; ps.cancel()
			}
			return true
		}
	}

	private func finish() {
		guard phase < .finished else { return }
		phase = .finished
		escalationTimer?.cancel(); escalationTimer = nil
		let callback = onFinished; onFinished = nil
		if let callback {
			let key = ObjectIdentifier(self)
			DispatchQueue.main.async { MainActor.assumeIsolated { callback(key) } }
		}
	}

	private func sendSignal(_ sig: Int32) {
		_ = Darwin.kill(-pid, sig)
		if !reaped {
			_ = Darwin.kill(pid, sig)
		}
	}

	private func pgrpAlive() -> Bool {
		Darwin.kill(-pid, 0) == 0 || errno == EPERM
	}

	// MARK: - POSIX Spawn

	private static func spawnChild(executablePath: String, originArgument: String) throws -> (pid: pid_t, stdinFD: Int32, stdoutFD: Int32) {
		let inPipe = try makePipe()
		let outPipe: (read: Int32, write: Int32)
		do { outPipe = try makePipe() }
		catch { Darwin.close(inPipe.read); Darwin.close(inPipe.write); throw error }

		var (parentIn, parentOut, childIn, childOut, ok) = (inPipe.write, outPipe.read, inPipe.read, outPipe.write, false)
		defer {
			if childIn >= 0 {
				Darwin.close(childIn)
			}
			if childOut >= 0 {
				Darwin.close(childOut)
			}
			if !ok {
				if parentIn >= 0 {
					Darwin.close(parentIn)
				}
				if parentOut >= 0 {
					Darwin.close(parentOut)
				}
			}
		}

		var actions: posix_spawn_file_actions_t?
		guard posix_spawn_file_actions_init(&actions) == 0 else { throw launchError(errno) }
		defer { posix_spawn_file_actions_destroy(&actions) }
		let cwd = URL(filePath: executablePath, directoryHint: .notDirectory).deletingLastPathComponent().path(percentEncoded: false)
		guard posix_spawn_file_actions_adddup2(&actions, childIn, STDIN_FILENO) == 0,
		      posix_spawn_file_actions_adddup2(&actions, childOut, STDOUT_FILENO) == 0,
		      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, mode_t(0)) == 0,
		      posix_spawn_file_actions_addchdir_np(&actions, cwd) == 0 else { throw NativeMessagingError.launchFailed("Failed to configure process I/O.") }

		var attr: posix_spawnattr_t?
		guard posix_spawnattr_init(&attr) == 0 else { throw launchError(errno) }
		defer { posix_spawnattr_destroy(&attr) }
		var sigDef = sigset_t(); sigfillset(&sigDef); sigdelset(&sigDef, SIGKILL); sigdelset(&sigDef, SIGSTOP)
		var sigMask = sigset_t(); sigemptyset(&sigMask)
		let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
		guard posix_spawnattr_setflags(&attr, flags) == 0,
		      posix_spawnattr_setpgroup(&attr, 0) == 0,
		      posix_spawnattr_setsigdefault(&attr, &sigDef) == 0,
		      posix_spawnattr_setsigmask(&attr, &sigMask) == 0 else { throw NativeMessagingError.launchFailed("Failed to configure process attributes.") }

		let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executablePath), strdup(originArgument), nil]
		let envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
		defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

		let outFlags = fcntl(parentOut, F_GETFL, 0)
		guard outFlags >= 0, fcntl(parentOut, F_SETFL, outFlags | O_NONBLOCK) == 0 else { throw launchError(errno) }
		_ = fcntl(parentIn, F_SETNOSIGPIPE, 1)

		var childPID: pid_t = 0
		let rc = posix_spawn(&childPID, executablePath, &actions, &attr, argv, envp)
		guard rc == 0, childPID > 0 else { throw launchError(rc) }
		Darwin.close(childIn); childIn = -1
		Darwin.close(childOut); childOut = -1

		ok = true
		return (childPID, parentIn, parentOut)
	}

	private static func launchError(_ code: Int32) -> NativeMessagingError {
		.launchFailed(String(cString: strerror(code)))
	}

	private static func makePipe() throws -> (read: Int32, write: Int32) {
		var fds: [Int32] = [-1, -1]
		guard Darwin.pipe(&fds) == 0 else { throw launchError(errno) }
		var (r, w, ok) = (fds[0], fds[1], false)
		defer {
			if !ok {
				if r >= 0 {
					Darwin.close(r)
				}; if w >= 0 {
					Darwin.close(w)
				}
			}
		}
		func prepare(_ fd: Int32) throws -> Int32 {
			if fd <= STDERR_FILENO {
				let moved = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
				guard moved >= 0 else { throw launchError(errno) }
				Darwin.close(fd); return moved
			}
			guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw launchError(errno) }
			return fd
		}
		r = try prepare(r); w = try prepare(w); ok = true
		return (r, w)
	}
}
