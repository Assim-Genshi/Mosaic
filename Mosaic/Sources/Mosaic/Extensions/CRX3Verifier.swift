import Security
import CryptoKit
import Foundation

extension Data {
	func readUInt32LE(at offset: Int) -> UInt32 {
		let i = index(startIndex, offsetBy: offset)
		return UInt32(self[i]) | (UInt32(self[i + 1]) << 8) | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24)
	}
}

enum CRX3Error: Error, LocalizedError, Equatable, Sendable {
	case invalidMagic, unsupportedVersion(UInt32), truncatedHeader, headerTooLarge, malformedProtobuf
	case missingSignedHeaderData, invalidCrxID, missingProofs, invalidPublicKey
	case signatureVerificationFailed, crxIDMismatch, extensionIDMismatch(expected: String, actual: String), emptyArchive

	var errorDescription: String? {
		switch self {
			case .invalidMagic: "Downloaded file is not a valid CRX extension package."
			case let .unsupportedVersion(v): "Unsupported CRX package version (\(v))."
			case .truncatedHeader: "CRX extension package header is empty or truncated."
			case .headerTooLarge: "CRX extension package header exceeds safety limit."
			case .malformedProtobuf: "CRX extension package metadata is malformed."
			case .missingSignedHeaderData: "CRX extension package is missing signed metadata."
			case .invalidCrxID: "CRX extension ID is invalid."
			case .missingProofs: "CRX extension package has no cryptographic signatures."
			case .invalidPublicKey: "CRX extension package has an invalid signing key."
			case .signatureVerificationFailed: "CRX extension signature verification failed."
			case .crxIDMismatch: "CRX extension signing key does not match its ID."
			case let .extensionIDMismatch(expected, actual): "CRX extension ID mismatch (expected \(expected), got \(actual))."
			case .emptyArchive: "CRX extension archive is empty."
		}
	}
}

struct VerifiedCRX3: Sendable {
	let extensionID: String
	let zipData: Data
}

enum ChromeWebStore: Sendable {
	static let host = "chromewebstore.google.com"
	static let chromeVersion = "159.0.8154.59"
	static let maxCRXDownloadBytes = 100 * 1024 * 1024

	static func isValidExtensionID(_ raw: String) -> Bool {
		raw.count == 32 && raw.unicodeScalars.allSatisfy { (0x61...0x70).contains($0.value) }
	}

	static func downloadURL(for extensionID: String) -> URL? {
		let id = extensionID.lowercased()
		guard isValidExtensionID(id) else { return nil }
		return URL(string: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=\(chromeVersion)&acceptformat=crx3&x=id%3D\(id)%26uc")
	}
}

enum CRX3Verifier: Sendable {
	private static let magic: [UInt8] = [0x43, 0x72, 0x32, 0x34]
	private static let signedDataPrefix: [UInt8] = Array("CRX3 SignedData\0".utf8)
	private static let maxHeaderBytes: UInt32 = 16 * 1024 * 1024
	private typealias KeyProof = (publicKey: Data, signature: Data)

	static func verify(_ data: Data, expectedExtensionID: String? = nil) throws -> VerifiedCRX3 {
		guard data.count >= 12 else { throw CRX3Error.truncatedHeader }
		guard data.prefix(4).elementsEqual(magic) else { throw CRX3Error.invalidMagic }
		let version = data.readUInt32LE(at: 4)
		guard version == 3 else { throw CRX3Error.unsupportedVersion(version) }
		let headerSize = data.readUInt32LE(at: 8)
		guard headerSize > 0 else { throw CRX3Error.truncatedHeader }
		guard headerSize <= maxHeaderBytes else { throw CRX3Error.headerTooLarge }
		let headerEnd = 12 + Int(headerSize)
		guard headerEnd <= data.count else { throw CRX3Error.truncatedHeader }

		let base = data.startIndex
		let headerSlice = data[data.index(base, offsetBy: 12)..<data.index(base, offsetBy: headerEnd)]
		let zipData = Data(data[data.index(base, offsetBy: headerEnd)...])
		guard !zipData.isEmpty else { throw CRX3Error.emptyArchive }

		var rsaProofs: [KeyProof] = []
		var ecdsaProofs: [KeyProof] = []
		var signedHeaderData: Data?
		for field in try parseProtobufFields(headerSlice) where field.number == 2 || field.number == 3 || field.number == 10000 {
			guard let payload = field.bytes else { throw CRX3Error.malformedProtobuf }
			switch field.number {
				case 2: try rsaProofs.append(parseKeyProof(payload))
				case 3: try ecdsaProofs.append(parseKeyProof(payload))
				default: signedHeaderData = payload
			}
		}

		guard let signedHeaderData, !signedHeaderData.isEmpty else { throw CRX3Error.missingSignedHeaderData }
		guard let crxID = try parseProtobufFields(signedHeaderData).first(where: { $0.number == 1 })?.bytes, crxID.count == 16 else {
			throw CRX3Error.invalidCrxID
		}
		guard !rsaProofs.isEmpty || !ecdsaProofs.isEmpty else { throw CRX3Error.missingProofs }

		var hasher = SHA256()
		hasher.update(data: signedDataPrefix)
		var signedLen = UInt32(signedHeaderData.count).littleEndian
		withUnsafeBytes(of: &signedLen) { hasher.update(bufferPointer: $0) }
		hasher.update(data: signedHeaderData)
		hasher.update(data: zipData)
		let digest = hasher.finalize()
		let digestData = Data(digest)

		var matchedCrxID = false
		for proof in rsaProofs {
			try verifyRSASignature(proof, digest: digestData)
			if crxIDForPublicKey(proof.publicKey) == crxID {
				matchedCrxID = true
			}
		}
		for proof in ecdsaProofs {
			try verifyECDSASignature(proof, digest: digest)
			if crxIDForPublicKey(proof.publicKey) == crxID {
				matchedCrxID = true
			}
		}
		guard matchedCrxID else { throw CRX3Error.crxIDMismatch }

		let extensionID = encodeExtensionID(from: crxID)
		if let expected = expectedExtensionID?.lowercased(), expected != extensionID {
			throw CRX3Error.extensionIDMismatch(expected: expected, actual: extensionID)
		}
		return VerifiedCRX3(extensionID: extensionID, zipData: zipData)
	}

	static func crxIDForPublicKey(_ publicKeyDER: Data) -> Data {
		Data(SHA256.hash(data: publicKeyDER).prefix(16))
	}

	static func encodeExtensionID(from crxID: Data) -> String {
		String(decoding: crxID.flatMap { [0x61 + ($0 >> 4), 0x61 + ($0 & 0x0F)] }, as: UTF8.self)
	}

	private static func verifyRSASignature(_ proof: KeyProof, digest: Data) throws {
		let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
		var err: Unmanaged<CFError>?
		guard let secKey = SecKeyCreateWithData(proof.publicKey as CFData, attrs as CFDictionary, &err) else { throw CRX3Error.invalidPublicKey }
		guard SecKeyVerifySignature(secKey, .rsaSignatureDigestPKCS1v15SHA256, digest as CFData, proof.signature as CFData, &err) else {
			throw CRX3Error.signatureVerificationFailed
		}
	}

	private static func verifyECDSASignature(_ proof: KeyProof, digest: SHA256.Digest) throws {
		if let key = (try? P256.Signing.PublicKey(derRepresentation: proof.publicKey)) ?? (try? P256.Signing.PublicKey(x963Representation: proof.publicKey)) {
			guard let sig = try? P256.Signing.ECDSASignature(derRepresentation: proof.signature), key.isValidSignature(sig, for: digest) else {
				throw CRX3Error.signatureVerificationFailed
			}
			return
		}
		if let key = (try? P384.Signing.PublicKey(derRepresentation: proof.publicKey)) ?? (try? P384.Signing.PublicKey(x963Representation: proof.publicKey)) {
			guard let sig = try? P384.Signing.ECDSASignature(derRepresentation: proof.signature), key.isValidSignature(sig, for: digest) else {
				throw CRX3Error.signatureVerificationFailed
			}
			return
		}
		throw CRX3Error.invalidPublicKey
	}

	private static func parseProtobufFields(_ data: Data) throws -> [(number: UInt64, bytes: Data?)] {
		var index = data.startIndex
		let end = data.endIndex
		var fields: [(number: UInt64, bytes: Data?)] = []
		while index < end {
			let tag = try readVarint(data, index: &index)
			let (fieldNumber, wireType) = (tag >> 3, tag & 0x07)
			guard fieldNumber > 0 else { throw CRX3Error.malformedProtobuf }
			switch wireType {
				case 0: _ = try readVarint(data, index: &index); fields.append((fieldNumber, nil))
				case 1: guard end - index >= 8 else { throw CRX3Error.malformedProtobuf }; index += 8; fields.append((fieldNumber, nil))
				case 2:
					let len = try readVarint(data, index: &index)
					guard len <= UInt64(end - index) else { throw CRX3Error.malformedProtobuf }
					let next = index + Int(len)
					fields.append((fieldNumber, data[index..<next]))
					index = next
				case 5: guard end - index >= 4 else { throw CRX3Error.malformedProtobuf }; index += 4; fields.append((fieldNumber, nil))
				default: throw CRX3Error.malformedProtobuf
			}
		}
		return fields
	}

	private static func readVarint(_ data: Data, index: inout Data.Index) throws -> UInt64 {
		var result: UInt64 = 0
		var shift: UInt64 = 0
		while index < data.endIndex {
			let byte = data[index]
			index += 1
			if shift == 63, byte > 1 {
				throw CRX3Error.malformedProtobuf
			}
			result |= UInt64(byte & 0x7F) << shift
			if byte & 0x80 == 0 {
				return result
			}
			shift += 7
			if shift >= 64 {
				throw CRX3Error.malformedProtobuf
			}
		}
		throw CRX3Error.malformedProtobuf
	}

	private static func parseKeyProof(_ data: Data) throws -> KeyProof {
		var publicKey: Data?
		var signature: Data?
		for field in try parseProtobufFields(data) {
			if field.number == 1, let pk = field.bytes {
				publicKey = pk
			}
			if field.number == 2, let sig = field.bytes {
				signature = sig
			}
		}
		guard let publicKey, !publicKey.isEmpty, let signature, !signature.isEmpty else { throw CRX3Error.malformedProtobuf }
		return (publicKey, signature)
	}
}
