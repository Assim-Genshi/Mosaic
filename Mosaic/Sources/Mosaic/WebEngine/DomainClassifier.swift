import Network
import WebKitSPI
import Foundation

enum DomainClassifier: Sendable {
	static func registrableDomain(for host: String) -> String {
		let normalized = normalize(host)
		guard !normalized.isEmpty else { return "" }
		if isIPAddress(normalized) || !normalized.contains(".") {
			return normalized
		}
		let labels = normalized.split(separator: ".", omittingEmptySubsequences: true)
		guard labels.count >= 2 else { return normalized }
		for index in 0..<(labels.count - 1) {
			let candidate = labels[index...].joined(separator: ".")
			if MosaicIsDomainPublicSuffix(candidate) {
				return index == 0 ? candidate : labels[(index - 1)...].joined(separator: ".")
			}
		}
		return labels.suffix(2).joined(separator: ".")
	}

	static func isSameSite(_ lhs: URL, _ rhs: URL) -> Bool {
		guard
			let leftHost = lhs.host(percentEncoded: false),
			let rightHost = rhs.host(percentEncoded: false) else
		{
			return false
		}
		return registrableDomain(for: leftHost) == registrableDomain(for: rightHost)
	}

	private static let authHostSuffixes: [String] = [
		"accounts.google.com",
		"appleid.apple.com",
		"idmsa.apple.com",
		"login.microsoftonline.com",
		"login.live.com",
		"auth0.com",
		"okta.com",
		"oktapreview.com",
		"onelogin.com",
		"duosecurity.com",
		"login.yahoo.com",
		"sso.amazonaws.com",
	]

	private static let authPathTokens: [String] = [
		"/oauth",
		"/authorize",
		"/login",
		"/signin",
		"/sign-in",
		"/sso",
		"/saml",
		"/oidc",
		"/auth/",
	]

	static func isLikelyAuthFlow(_ url: URL) -> Bool {
		guard let host = url.host(percentEncoded: false)?.lowercased() else { return false }
		if authHostSuffixes.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) {
			return true
		}
		let path = url.path(percentEncoded: false).lowercased()
		if authPathTokens.contains(where: { path.contains($0) }) {
			return true
		}
		if let query = url.query(percentEncoded: false)?.lowercased(),
		   query.contains("redirect_uri=") || query.contains("samlrequest=") || query.contains("client_id=")
		{
			return true
		}
		return false
	}

	static func shouldPeekExternalNavigation(from currentURL: URL, to targetURL: URL) -> Bool {
		guard currentURL.isHTTPOrHTTPS, targetURL.isHTTPOrHTTPS, !isSameSite(currentURL, targetURL) else { return false }
		return !isLikelyAuthFlow(targetURL)
	}

	private static func normalize(_ domain: String) -> String {
		var trimmed = domain.trimmed.lowercased()
		while trimmed.hasSuffix(".") {
			trimmed.removeLast()
		}
		return trimmed
	}

	private static func isIPAddress(_ host: String) -> Bool {
		let unbracketed = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
		return IPv4Address(unbracketed) != nil || IPv6Address(unbracketed) != nil
	}
}
