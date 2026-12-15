import Darwin
import Foundation
import ZIPFoundation

enum SafeZipError: Error, LocalizedError, Equatable, Sendable {
	case invalidArchive, unsupportedCompressionMethod, unsafeEntryPath(String), symlinkRejected(String)
	case tooManyEntries(Int), fileTooLarge(String), totalSizeLimitExceeded, decompressionFailed(String), crcMismatch(String)

	var errorDescription: String? {
		switch self {
			case .invalidArchive: "Extension archive is not a valid ZIP file."
			case .unsupportedCompressionMethod: "Extension archive uses an unsupported compression method."
			case let .unsafeEntryPath(path): "Rejected unsafe path in extension archive: \(path)."
			case let .symlinkRejected(path): "Rejected symbolic link in extension archive: \(path)."
			case let .tooManyEntries(count): "Extension archive contains too many entries (\(count))."
			case let .fileTooLarge(path): "File in extension archive exceeds size limit: \(path)."
			case .totalSizeLimitExceeded: "Extension archive exceeds total extracted size limit."
			case let .decompressionFailed(path): "Failed to decompress entry in extension archive: \(path)."
			case let .crcMismatch(path): "Checksum mismatch in extension archive entry: \(path)."
		}
	}
}

struct SafeZipLimits: Equatable, Sendable {
	var maxEntries = 5000
	var maxFileBytes: UInt64 = 50 * 1024 * 1024
	var maxTotalBytes: UInt64 = 150 * 1024 * 1024
}

enum SafeZipExtractor: Sendable {
	private static func rejectSymlink(at url: URL, entryName: String) throws {
		if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
			throw SafeZipError.symlinkRejected(entryName)
		}
	}

	static func extract(zipData: Data, to destinationURL: URL, limits: SafeZipLimits = SafeZipLimits()) throws {
		let archive: Archive
		do { archive = try Archive(data: zipData, accessMode: .read) }
		catch { throw SafeZipError.invalidArchive }

		try MosaicPaths.ensurePrivateDirectory(at: destinationURL)
		let canonicalRoot = destinationURL.resolvingSymlinksInPath().standardizedFileURL
		var ensuredDirs: Set<URL> = [canonicalRoot]
		var (entryCount, declaredTotal, totalWritten): (Int, UInt64, UInt64) = (0, 0, 0)

		func ensureDir(_ dir: URL, entryName: String) throws {
			guard !ensuredDirs.contains(dir) else { return }
			try rejectSymlink(at: dir, entryName: entryName)
			try MosaicPaths.ensurePrivateDirectory(at: dir)
			ensuredDirs.insert(dir)
		}

		for entry in archive {
			entryCount += 1
			guard entryCount <= limits.maxEntries else { throw SafeZipError.tooManyEntries(entryCount) }
			guard entry.type != .symlink else { throw SafeZipError.symlinkRejected(entry.path) }

			let normalizedName = try validateRelativePath(entry.path)
			let targetURL = canonicalRoot.appending(path: normalizedName).standardizedFileURL
			guard targetURL.isContained(in: canonicalRoot), targetURL != canonicalRoot else {
				throw SafeZipError.unsafeEntryPath(entry.path)
			}
			if entry.type == .directory {
				try ensureDir(targetURL, entryName: normalizedName)
				continue
			}

			guard entry.uncompressedSize <= limits.maxFileBytes else { throw SafeZipError.fileTooLarge(normalizedName) }
			declaredTotal += entry.uncompressedSize
			guard declaredTotal <= limits.maxTotalBytes else { throw SafeZipError.totalSizeLimitExceeded }

			try ensureDir(targetURL.deletingLastPathComponent(), entryName: normalizedName)

			let singleBudget = min(limits.maxFileBytes, limits.maxTotalBytes > totalWritten ? limits.maxTotalBytes - totalWritten : 0)
			var payload = Data()
			payload.reserveCapacity(Int(min(entry.uncompressedSize, singleBudget)))
			let checksum: CRC32
			do {
				checksum = try archive.extract(entry, skipCRC32: false) { chunk in
					let nextTotal = UInt64(payload.count) + UInt64(chunk.count)
					guard nextTotal <= singleBudget else {
						throw nextTotal > limits.maxFileBytes ? SafeZipError.fileTooLarge(normalizedName) : SafeZipError.totalSizeLimitExceeded
					}
					payload.append(chunk)
				}
			} catch let zipError as SafeZipError {
				throw zipError
			} catch Archive.ArchiveError.invalidCompressionMethod {
				throw SafeZipError.unsupportedCompressionMethod
			} catch {
				throw SafeZipError.decompressionFailed(normalizedName)
			}

			guard checksum == entry.checksum else { throw SafeZipError.crcMismatch(normalizedName) }
			totalWritten += UInt64(payload.count)
			try writePrivateStagingFile(payload, to: targetURL, entryName: normalizedName)
		}
	}

	private static func writePrivateStagingFile(_ data: Data, to url: URL, entryName: String) throws {
		let fd = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
		guard fd >= 0 else {
			if errno == ELOOP {
				throw SafeZipError.symlinkRejected(entryName)
			}
			throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
		}
		defer { close(fd) }
		try data.withUnsafeBytes { raw in
			guard let base = raw.baseAddress else { return }
			var written = 0
			while written < raw.count {
				let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
				if n < 0 {
					if errno == EINTR {
						continue
					}
					throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
				}
				written += n
			}
		}
	}

	private static func validateRelativePath(_ rawName: String) throws -> String {
		guard !rawName.isEmpty, !rawName.contains("\0"), !rawName.contains("\\"), !rawName.hasPrefix("/"),
		      !rawName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else
		{
			throw SafeZipError.unsafeEntryPath(rawName)
		}
		let trimmed = rawName.hasSuffix("/") ? String(rawName.dropLast()) : rawName
		let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
		guard !segments.isEmpty else { throw SafeZipError.unsafeEntryPath(rawName) }
		for (idx, seg) in segments.enumerated() where seg.isEmpty || seg == "." || seg == ".." || (idx == 0 && seg.contains(":")) {
			throw SafeZipError.unsafeEntryPath(rawName)
		}
		return trimmed
	}
}
