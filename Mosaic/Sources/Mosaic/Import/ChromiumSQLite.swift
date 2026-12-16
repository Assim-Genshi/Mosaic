import Security
import CryptoKit
import Foundation
import SQLiteData
import CommonCrypto

@Selection
private struct RawHistoryRow {
	let rowid: Int64
	let url: String
	let title: String?
	let visitCount: Int
	let typedCount: Int
	let lastVisitTime: Int64
}

@Selection
private struct RawCookieRow {
	let rowid: Int64
	let hostKey: String
	let name: String
	let value: String
	let encryptedValue: Data
	let path: String
	let expiresUTC: Int64
	let isSecure: Int
	let isHTTPOnly: Int
	let sameSite: Int
}

@Selection
private struct RawIconRow {
	let pageURL: String
	let iconID: Int64
}

@Selection
private struct RawBitmapRow {
	let iconID: Int64
	let imageData: Data
}

enum ChromiumSQLite: Sendable {
	static let maxFaviconBytes = 256 * 1024

	// Seconds between Chromium epoch (1601-01-01 UTC) and Unix epoch (1970-01-01 UTC).
	private static let epochOffset: Double = 11_644_473_600
	private static let maxCookieUnixTime: Double = 4_102_444_800 // 2100-01-01 UTC
	private static let httpOnlyPropertyKey = HTTPCookiePropertyKey("HttpOnly")

	static func date(fromChromiumMicros micros: Int64) -> Date? {
		guard micros > 0 else { return nil }
		let unix = Double(micros) / 1_000_000.0 - epochOffset
		return unix.isFinite ? Date(timeIntervalSince1970: min(unix, maxCookieUnixTime)) : nil
	}

	static func chromiumMicros(from date: Date) -> Int64 {
		let seconds = date.timeIntervalSince1970 + epochOffset
		return seconds > 0 ? Int64(seconds * 1_000_000.0) : 0
	}

	@concurrent
	static func streamHistory(
		from dbURL: URL,
		profileID: Profile.ID = UUID(),
		batchSize: Int = 5_000,
		onBatch: @Sendable ([HistoryVisit]) async throws -> Void
	) async throws {
		try await withSnapshot(at: dbURL) { queue in
			try await forEachPage(in: queue, batchSize: batchSize, onBatch: onBatch) { db, after, limit in
				let rows = try #sql(
					"""
					SELECT rowid, url, title, visit_count, typed_count, last_visit_time
					FROM urls WHERE rowid > \(bind: after) AND visit_count > 0
					ORDER BY rowid ASC LIMIT \(bind: limit)
					""",
					as: RawHistoryRow.self
				).fetchAll(db)

				let visits: [HistoryVisit] = rows.compactMap { row in
					guard let url = URL(string: row.url), url.isHTTPOrHTTPS, let host = url.normalizedHost, !host.isEmpty else { return nil }
					return HistoryVisit(
						id: UUID(),
						profileID: profileID,
						url: url.absoluteString,
						title: URLResolver.resolvedTitle(row.title, for: url),
						host: host,
						visitedAt: date(fromChromiumMicros: row.lastVisitTime) ?? Date(timeIntervalSince1970: 0),
						visitCount: max(1, row.visitCount),
						typedCount: max(0, row.typedCount)
					)
				}
				return (visits, rows.last?.rowid ?? after, rows.count)
			}
		}
	}

	@concurrent
	static func streamCookies(
		from dbURL: URL,
		key: Data,
		now: Date = .now,
		batchSize: Int = 1_000,
		onBatch: @Sendable ([HTTPCookie]) async throws -> Void
	) async throws {
		let nowMicros = chromiumMicros(from: now)
		try await withSnapshot(at: dbURL) { queue in
			let (stripHostHash, hasPartition) = try await queue.read { db -> (Bool, Bool) in
				let version = (try? #sql("SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'version'", as: Int.self).fetchOne(db)) ?? 0
				let cols = (try? #sql("SELECT name FROM pragma_table_info('cookies')", as: String.self).fetchAll(db)) ?? []
				return (version >= 24, cols.contains("top_frame_site_key"))
			}
			let partitionClause: QueryFragment = hasPartition ? "AND (top_frame_site_key IS NULL OR top_frame_site_key = '')" : ""

			try await forEachPage(in: queue, batchSize: batchSize, onBatch: onBatch) { db, after, limit in
				let rows = try #sql(
					"""
					SELECT rowid, COALESCE(host_key, ''), COALESCE(name, ''), COALESCE(value, ''),
					       COALESCE(encrypted_value, X''), COALESCE(path, '/'), COALESCE(expires_utc, 0),
					       COALESCE(is_secure, 0), COALESCE(is_httponly, 0), COALESCE(samesite, -1)
					FROM cookies
					WHERE rowid > \(bind: after) AND (expires_utc = 0 OR expires_utc > \(bind: nowMicros)) \(partitionClause)
					ORDER BY rowid ASC LIMIT \(bind: limit)
					""",
					as: RawCookieRow.self
				).fetchAll(db)

				let cookies: [HTTPCookie] = rows.compactMap { row in
					let value: String
					if !row.encryptedValue.isEmpty {
						guard let decrypted = ChromiumCrypto.decrypt(row.encryptedValue, key: key, hostKey: row.hostKey, stripHostHash: stripHostHash) else { return nil }
						value = decrypted
					} else {
						value = row.value
					}
					let expiresAt = row.expiresUTC > 0 ? date(fromChromiumMicros: row.expiresUTC) : nil
					return makeHTTPCookie(
						hostKey: row.hostKey, name: row.name, value: value, path: row.path,
						expiresAt: expiresAt, isSecure: row.isSecure != 0, isHTTPOnly: row.isHTTPOnly != 0, sameSite: row.sameSite
					)
				}
				return (cookies, rows.last?.rowid ?? after, rows.count)
			}
		}
	}

	@concurrent
	static func readFavicons(
		from dbURL: URL,
		matchingHosts: Set<String>
	) async throws -> [(host: String, data: Data)] {
		let wanted = Set(matchingHosts.map { $0.lowercased() }.filter { !$0.isEmpty })
		guard !wanted.isEmpty else { return [] }

		return try await withSnapshot(at: dbURL) { queue in
			try await queue.read { db in
				var iconIDByHost: [String: Int64] = [:]
				let rows = try #sql(
					"SELECT page_url, icon_id FROM icon_mapping ORDER BY rowid ASC",
					as: RawIconRow.self
				).fetchCursor(db)
				while let row = try rows.next() {
					guard let host = URL(string: row.pageURL)?.normalizedHost,
					      wanted.contains(host),
					      iconIDByHost[host] == nil
					else { continue }
					iconIDByHost[host] = row.iconID
					if iconIDByHost.count == wanted.count { break }
				}
				guard !iconIDByHost.isEmpty else { return [] }

				let uniqueIconIDs = Array(Set(iconIDByHost.values))
				var dataByIconID: [Int64: Data] = [:]
				for start in stride(from: 0, to: uniqueIconIDs.count, by: 500) {
					let chunk = uniqueIconIDs[start..<min(start + 500, uniqueIconIDs.count)]
					let idList: QueryFragment = chunk.map { "\(bind: $0)" as QueryFragment }.joined(separator: ", ")
					let bitmaps = try #sql(
						"""
						SELECT icon_id, image_data FROM favicon_bitmaps
						WHERE icon_id IN (\(idList)) AND image_data IS NOT NULL AND length(image_data) BETWEEN 1 AND \(bind: maxFaviconBytes)
						ORDER BY icon_id, abs(width - 32), width DESC
						""",
						as: RawBitmapRow.self
					).fetchCursor(db)
					while let row = try bitmaps.next() {
						if dataByIconID[row.iconID] == nil {
							dataByIconID[row.iconID] = row.imageData
						}
					}
				}
				return iconIDByHost.compactMap { host, iconID in
					dataByIconID[iconID].map { (host: host, data: $0) }
				}
			}
		}
	}

	static func makeHTTPCookie(
		hostKey: String,
		name: String,
		value: String,
		path: String = "/",
		expiresAt: Date? = nil,
		isSecure: Bool = false,
		isHTTPOnly: Bool = false,
		sameSite: Int = -1
	) -> HTTPCookie? {
		let host = hostKey.trimmed.lowercased()
		guard !name.isEmpty, !host.isEmpty else { return nil }
		if sameSite == 0, !isSecure { return nil } // SameSite=None requires Secure

		let isDomain = host.hasPrefix(".")
		let cleanHost = isDomain ? String(host.dropFirst()) : host
		guard !cleanHost.isEmpty else { return nil }

		var props: [HTTPCookiePropertyKey: Any] = [
			.name: name,
			.value: value,
			.path: path.isEmpty ? "/" : path,
		]
		if isDomain {
			props[.domain] = host
		} else {
			guard let origin = URL(string: "\(isSecure ? "https" : "http")://\(cleanHost)/") else { return nil }
			props[.originURL] = origin
		}
		if isSecure { props[.secure] = "TRUE" }
		if isHTTPOnly { props[httpOnlyPropertyKey] = "TRUE" }
		if let expiresAt { props[.expires] = expiresAt } else { props[.discard] = "TRUE" }
		if sameSite == 1 { props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax }
		else if sameSite == 2 { props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict }
		return HTTPCookie(properties: props)
	}

	private static func forEachPage<Item: Sendable>(
		in queue: DatabaseQueue,
		batchSize: Int,
		onBatch: @Sendable ([Item]) async throws -> Void,
		fetch: @Sendable @escaping (Database, Int64, Int) throws -> (items: [Item], lastRowID: Int64, fetched: Int)
	) async throws {
		let limit = max(1, batchSize)
		var cursor: Int64 = 0
		while true {
			try Task.checkCancellation()
			let after = cursor
			let page = try await queue.read { try fetch($0, after, limit) }
			if !page.items.isEmpty {
				try await onBatch(page.items)
			}
			cursor = page.lastRowID
			if page.fetched < limit { break }
		}
	}

	@concurrent
	private static func withSnapshot<T>(
		at sourceURL: URL,
		_ body: (DatabaseQueue) async throws -> T
	) async throws -> T {
		let fm = FileManager.default
		let tempDir = fm.temporaryDirectory.appending(path: "mosaic-import-\(UUID().uuidString)", directoryHint: .isDirectory)
		try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		defer { try? fm.removeItem(at: tempDir) }

		let copy = tempDir.appending(path: sourceURL.lastPathComponent, directoryHint: .notDirectory)
		try fm.copyItem(at: sourceURL, to: copy)
		let wal = URL(filePath: sourceURL.path(percentEncoded: false) + "-wal")
		if fm.fileExists(atPath: wal.path(percentEncoded: false)) {
			try? fm.copyItem(at: wal, to: URL(filePath: copy.path(percentEncoded: false) + "-wal"))
		}
		let queue = try DatabaseQueue(path: copy.path(percentEncoded: false))
		defer { try? queue.close() }
		return try await body(queue)
	}
}

enum ChromiumCrypto: Sendable {
	static let arcKeychainService = "Arc Safe Storage"

	private static let salt = Data("saltysalt".utf8)
	private static let v10Prefix = Data("v10".utf8)
	private static let cbcIV = Data(repeating: 0x20, count: kCCBlockSizeAES128)

	static func fetchKeychainPassword(service: String = arcKeychainService) -> String? {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne,
		]
		var result: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
		return String(data: data, encoding: .utf8)
	}

	static func deriveKey(password: String) -> Data? {
		let passwordData = Data(password.utf8)
		var derived = Data(count: kCCKeySizeAES128)
		let status = derived.withUnsafeMutableBytes { out in
			passwordData.withUnsafeBytes { pass in
				salt.withUnsafeBytes { saltBuf in
					CCKeyDerivationPBKDF(
						CCPBKDFAlgorithm(kCCPBKDF2),
						pass.bindMemory(to: CChar.self).baseAddress, passwordData.count,
						saltBuf.bindMemory(to: UInt8.self).baseAddress, salt.count,
						CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
						out.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128
					)
				}
			}
		}
		return status == kCCSuccess ? derived : nil
	}

	static func decrypt(_ encrypted: Data, key: Data, hostKey: String, stripHostHash: Bool) -> String? {
		guard key.count == kCCKeySizeAES128, encrypted.count > 3, encrypted.prefix(3) == v10Prefix else { return nil }
		let ciphertext = encrypted.dropFirst(3)
		guard !ciphertext.isEmpty, ciphertext.count % kCCBlockSizeAES128 == 0 else { return nil }

		var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
		var moved = 0
		let capacity = out.count
		let status = out.withUnsafeMutableBytes { outBuf in
			key.withUnsafeBytes { keyBuf in
				cbcIV.withUnsafeBytes { ivBuf in
					ciphertext.withUnsafeBytes { inBuf in
						CCCrypt(
							CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
							keyBuf.baseAddress, key.count, ivBuf.baseAddress,
							inBuf.baseAddress, ciphertext.count, outBuf.baseAddress, capacity, &moved
						)
					}
				}
			}
		}
		guard status == kCCSuccess else { return nil }

		var payload = out.prefix(moved)[...]
		if stripHostHash {
			let expectedHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
			guard payload.count >= expectedHash.count, payload.prefix(expectedHash.count) == expectedHash else { return nil }
			payload = payload.dropFirst(expectedHash.count)
		}
		return String(data: Data(payload), encoding: .utf8)
	}
}
