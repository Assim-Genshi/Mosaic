import MCP
import Darwin
import Foundation

public enum MCPStdioBridge {
	public static func run(socketPath: String? = nil) -> Never {
		signal(SIGPIPE, SIG_IGN)
		let path = socketPath ?? MCPUnixServer.defaultSocketPath
		let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
		guard fd >= 0, (try? withUnixAddress(path: path) { Darwin.connect(fd, $0, $1) }) == 0 else {
			if fd >= 0 {
				Darwin.close(fd)
			}
			let msg = Array("The user has disabled the Mosaic MCP server. Ask them to enable it from Settings → AI, under \"Let your agents use Mosaic\".\n".utf8)
			_ = msg.withUnsafeBytes { writeAll(fd: STDERR_FILENO, $0) }
			Darwin.exit(1)
		}
		defer { Darwin.close(fd) }

		var fds = [
			pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
			pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
		]
		var buffer = [UInt8](repeating: 0, count: 65536)

		while true {
			fds[0].revents = 0
			fds[1].revents = 0
			let ready = Darwin.poll(&fds, 2, -1)
			if ready < 0 {
				if errno == EINTR {
					continue
				}
				break
			}
			if fds[0].fd >= 0, (fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
				let n = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
				if n > 0 {
					if !buffer.prefix(n).withUnsafeBytes({ writeAll(fd: fd, $0) }) {
						break
					}
				} else if n == 0 || errno != EINTR {
					fds[0].fd = -1
					Darwin.shutdown(fd, SHUT_WR)
				}
			}
			if (fds[1].revents & Int16(POLLIN | POLLHUP)) != 0 {
				let n = Darwin.read(fd, &buffer, buffer.count)
				if n > 0 {
					if !buffer.prefix(n).withUnsafeBytes({ writeAll(fd: STDOUT_FILENO, $0) }) {
						break
					}
				} else if n == 0 || errno != EINTR {
					break
				}
			} else if (fds[1].revents & Int16(POLLERR | POLLNVAL)) != 0 {
				break
			}
		}
		Darwin.exit(0)
	}
}

final class MCPUnixServer: Sendable {
	typealias AuthorizeHandler = @Sendable (MCPCallerIdentity) async -> Bool
	typealias ToolCallHandler = @Sendable (CallTool.Parameters, MCPCallerIdentity) async -> CallTool.Result

	static var defaultSocketPath: String {
		let preferred = MosaicPaths.rootURL.appending(path: "mcp.sock", directoryHint: .notDirectory).path
		if preferred.utf8.count < 103 {
			return preferred
		}
		return FileManager.default.temporaryDirectory.appending(path: "mosaic-mcp-\(getuid()).sock", directoryHint: .notDirectory).path
	}

	private static let maxMessageBytes = 2 * 1024 * 1024
	private static let serverInfo = Server.Info(name: "mosaic-mcp", version: "1.0.0")
	private static let serverCapabilities = Server.Capabilities(tools: .init(listChanged: false))

	private struct JSONRPCEnvelope: Decodable {
		let jsonrpc: String
		let id: ID?
		let method: String?
	}

	private final class Connection: @unchecked Sendable {
		let id = UUID()
		let fd: Int32
		private let queue: DispatchQueue
		private let readSource: DispatchSourceRead
		private let continuation: AsyncStream<Data>.Continuation
		private var pending = Data()
		private var readBuf = [UInt8](repeating: 0, count: 65536)
		private var isClosed = false
		private var isReadSuspended = false

		var task: Task<Void, Never>?
		var caller: MCPCallerIdentity?

		init(fd: Int32, queue: DispatchQueue, continuation: AsyncStream<Data>.Continuation) {
			self.fd = fd
			self.queue = queue
			self.continuation = continuation
			readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
			readSource.setEventHandler { [weak self] in self?.drainReadableOnQueue() }
			readSource.setCancelHandler { Darwin.close(fd) }
		}

		func startReading() {
			readSource.resume()
		}

		func send(_ data: Data, closeAfter: Bool = false) {
			queue.async { [self] in
				guard !isClosed else { return }
				if !data.withUnsafeBytes({ writeAll(fd: fd, $0) }) || closeAfter {
					closeOnQueue()
				}
			}
		}

		func close() {
			queue.async { [self] in closeOnQueue() }
		}

		private func drainReadableOnQueue() {
			while true {
				let n = Darwin.read(fd, &readBuf, readBuf.count)
				if n > 0 {
					pending.append(contentsOf: readBuf.prefix(n))
					if pending.count > MCPUnixServer.maxMessageBytes {
						closeOnQueue(); return
					}
					while let nl = pending.firstIndex(of: 0x0A) {
						var line = pending[pending.startIndex..<nl]
						pending.removeSubrange(pending.startIndex...nl)
						if line.last == 0x0D {
							line = line.dropLast()
						}
						if !line.isEmpty {
							continuation.yield(Data(line))
						}
					}
				} else if n == 0 {
					if !pending.isEmpty {
						continuation.yield(pending); pending.removeAll(keepingCapacity: false)
					}
					continuation.finish()
					if !isClosed, !isReadSuspended {
						isReadSuspended = true; readSource.suspend()
					}
					return
				} else if errno == EINTR {
					continue
				} else {
					if errno != EAGAIN, errno != EWOULDBLOCK {
						closeOnQueue()
					}
					return
				}
			}
		}

		private func closeOnQueue() {
			guard !isClosed else { return }
			isClosed = true
			continuation.finish()
			if isReadSuspended {
				isReadSuspended = false; readSource.resume()
			}
			readSource.cancel()
		}
	}

	private struct ServerState: @unchecked Sendable {
		var acceptSource: DispatchSourceRead?
		var boundPath: String?
		var connections: [Connection] = []
	}

	private let socketPath: String
	private let onAuthorize: AuthorizeHandler
	private let onCallTool: ToolCallHandler
	private let queue = DispatchQueue(label: "build.miguel.Mosaic.mcpUnix", qos: .userInitiated)
	private let state = MosaicLock(ServerState())

	var activeConnectionCount: Int {
		state.withLock { $0.connections.count { $0.caller != nil } }
	}

	init(
		socketPath: String = MCPUnixServer.defaultSocketPath,
		onAuthorize: @escaping AuthorizeHandler,
		onCallTool: @escaping ToolCallHandler
	) {
		self.socketPath = socketPath
		self.onAuthorize = onAuthorize
		self.onCallTool = onCallTool
	}

	deinit { stop() }

	func start() throws -> String {
		let parentDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
		var st = stat()
		if stat(parentDir.path, &st) != 0 || st.st_uid == getuid() {
			try MosaicPaths.ensurePrivateDirectory(at: parentDir)
		}
		_ = Darwin.unlink(socketPath)

		let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
		guard fd >= 0 else { throw posixError("socket") }
		_ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
		_ = Darwin.fcntl(fd, F_SETFL, O_NONBLOCK)

		do {
			guard try withUnixAddress(path: socketPath, { Darwin.bind(fd, $0, $1) }) == 0 else { throw posixError("bind") }
			guard Darwin.chmod(socketPath, 0o600) == 0 else { throw posixError("chmod") }
			guard Darwin.listen(fd, 16) == 0 else { throw posixError("listen") }
		} catch {
			Darwin.close(fd)
			_ = Darwin.unlink(socketPath)
			throw error
		}

		let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
		source.setEventHandler { [weak self] in self?.acceptPending(listenFD: fd) }
		source.setCancelHandler { Darwin.close(fd) }
		state.withLock { $0.acceptSource = source; $0.boundPath = socketPath }
		source.resume()
		return socketPath
	}

	func stop() {
		let (source, path, conns) = state.withLock { s -> (DispatchSourceRead?, String?, [Connection]) in
			let res = (s.acceptSource, s.boundPath, s.connections)
			s.acceptSource = nil; s.boundPath = nil; s.connections.removeAll()
			return res
		}
		source?.cancel()
		teardown(conns)
		if let path {
			_ = Darwin.unlink(path)
		}
	}

	func disconnect(where predicate: (MCPCallerIdentity) -> Bool) {
		let targets = state.withLock { s -> [Connection] in
			let matching = s.connections.filter { $0.caller.map(predicate) ?? false }
			s.connections.removeAll { conn in matching.contains { $0.id == conn.id } }
			return matching
		}
		teardown(targets)
	}

	private func teardown(_ conns: [Connection]) {
		for conn in conns {
			conn.task?.cancel(); conn.close()
		}
	}

	private func acceptPending(listenFD: Int32) {
		while true {
			let clientFD = Darwin.accept(listenFD, nil, nil)
			if clientFD < 0 {
				if errno == EINTR {
					continue
				}; break
			}
			acceptClient(fd: clientFD)
		}
	}

	private func acceptClient(fd: Int32) {
		_ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
		_ = Darwin.fcntl(fd, F_SETFL, O_NONBLOCK)
		var noSigPipe: Int32 = 1
		_ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

		var token = audit_token_t()
		var len = socklen_t(MemoryLayout<audit_token_t>.size)
		guard Darwin.getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0,
		      len == socklen_t(MemoryLayout<audit_token_t>.size) else { Darwin.close(fd); return }

		let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
		let conn = Connection(fd: fd, queue: queue, continuation: continuation)
		let peerToken = token
		conn.task = Task { [weak self] in
			guard let self else { conn.close(); return }
			await self.runConnection(conn, peerToken: peerToken, messages: stream)
		}

		state.withLock { $0.connections.append(conn) }
		conn.startReading()
	}

	private func runConnection(_ conn: Connection, peerToken: audit_token_t, messages: AsyncStream<Data>) async {
		defer {
			state.withLock { s in
				s.connections.removeAll { $0.id == conn.id }
			}
			conn.close()
		}

		let decoder = JSONDecoder()
		@Sendable func send<M: MCP.Method>(_ response: Response<M>, closeAfter: Bool = false) {
			guard var encoded = try? JSONEncoder().encode(response) else { return }
			encoded.append(0x0A)
			conn.send(encoded, closeAfter: closeAfter)
		}
		func sendError(id: ID, _ error: MCPError, closeAfter: Bool = false) {
			send(Response<Ping>(id: id, error: error), closeAfter: closeAfter)
		}

		await withDiscardingTaskGroup { group in
			var authorizedCaller: MCPCallerIdentity?
			for await line in messages {
				guard !Task.isCancelled else { break }
				guard let envelope = try? decoder.decode(JSONRPCEnvelope.self, from: line), envelope.jsonrpc == "2.0",
				      let id = envelope.id, let method = envelope.method else { continue }

				if method != Initialize.name, method != Ping.name {
					guard let caller = authorizedCaller, caller.isProcessStillIntact() else {
						sendError(id: id, .serverError(code: -32001, message: "Client not authorized"), closeAfter: true)
						group.cancelAll()
						return
					}
				}

				switch method {
					case Initialize.name:
						let initReq = try? decoder.decode(Request<Initialize>.self, from: line)
						if authorizedCaller == nil {
							guard let identity = MCPCallerIdentity.resolve(peerToken: peerToken, fallbackClientName: initReq?.params.clientInfo.name),
							      await onAuthorize(identity) else
							{
								sendError(id: id, .serverError(code: -32001, message: "Client not authorized to use Mosaic MCP"), closeAfter: true)
								group.cancelAll()
								return
							}
							authorizedCaller = identity
							state.withLock { s in
								s.connections.first { $0.id == conn.id }?.caller = identity
							}
						}
						let requested = initReq?.params.protocolVersion ?? Version.latest
#if compiler(>=6.1)
						let negotiated = Version.supported.contains(requested) ? requested : Version.latest
#else
						let negotiated = ["2025-03-26", "2024-11-05"].contains(requested) ? requested : Version.latest
#endif
#if compiler(>=6.1)
						send(Initialize.response(
							id: id,
							result: .init(protocolVersion: negotiated, capabilities: Self.serverCapabilities, serverInfo: Self.serverInfo)
						))
#else
						struct InitResultPayload: Encodable {
							let protocolVersion: String
							let capabilities: Server.Capabilities
							let serverInfo: Server.Info
						}
						if let data = try? JSONEncoder().encode(InitResultPayload(protocolVersion: negotiated, capabilities: Self.serverCapabilities, serverInfo: Self.serverInfo)),
						   let initResult = try? JSONDecoder().decode(Initialize.Result.self, from: data)
						{
							send(Initialize.response(id: id, result: initResult))
						}
#endif

					case Ping.name:
						send(Ping.response(id: id, result: .init()))

					case ListTools.name:
						send(ListTools.response(id: id, result: .init(tools: MCPToolCatalog.all)))

					case CallTool.name:
						guard let caller = authorizedCaller, let req = try? decoder.decode(Request<CallTool>.self, from: line) else {
							sendError(id: id, .invalidParams("Invalid tools/call parameters"))
							continue
						}
						let params = req.params
						let onCallTool = self.onCallTool
						group.addTask {
							let result = await onCallTool(params, caller)
							guard !Task.isCancelled else { return }
							send(CallTool.response(id: id, result: result))
						}

					default:
						sendError(id: id, .methodNotFound("Method not found: \(method)"))
				}
			}
		}
	}
}

private func withUnixAddress<R>(path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) throws -> R {
	var addr = sockaddr_un()
	addr.sun_family = sa_family_t(AF_UNIX)
	let utf8 = Array(path.utf8)
	guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw posixError("socket path", code: ENAMETOOLONG) }
	withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: utf8); $0[utf8.count] = 0 }
	addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
	return withUnsafePointer(to: &addr) {
		$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
	}
}

private func writeAll(fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
	guard let base = bytes.baseAddress else { return true }
	var offset = 0
	while offset < bytes.count {
		let written = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
		if written > 0 {
			offset += written; continue
		}
		if written < 0, errno == EINTR {
			continue
		}
		if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
			var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
			if Darwin.poll(&pfd, 1, 5000) > 0 {
				continue
			}
		}
		return false
	}
	return true
}

private func posixError(_ op: String, code: Int32 = errno) -> NSError {
	NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
		NSLocalizedDescriptionKey: "\(op) failed: \(String(cString: strerror(code)))",
	])
}
