import Network
import Foundation

enum PrivacyNetwork: Sendable {
	@discardableResult
	static func configureDefaultEncryptedDNS(provider: EncryptedDNSProvider, customURLString: String) -> Bool {
		switch provider {
			case .cloudflare:
				applyDoH(url: URL(string: "https://cloudflare-dns.com/dns-query")!, bootstrapIPv4: "1.1.1.1")
				return true
			case .quad9:
				applyDoH(url: URL(string: "https://dns.quad9.net/dns-query")!, bootstrapIPv4: "9.9.9.9")
				return true
			case .custom:
				if let url = URL(string: customURLString.trimmed), url.isHTTPS, url.normalizedHost != nil {
					applyDoH(url: url, bootstrapIPv4: nil)
					return true
				}
				NWParameters.PrivacyContext.default.requireEncryptedNameResolution(false, fallbackResolver: nil)
				return false
			case .system:
				NWParameters.PrivacyContext.default.requireEncryptedNameResolution(false, fallbackResolver: nil)
				return true
		}
	}

	private static func applyDoH(url: URL, bootstrapIPv4: String?) {
		let addresses: [NWEndpoint] = bootstrapIPv4.map { [.hostPort(host: .init($0), port: 443)] } ?? []
		let config = NWParameters.PrivacyContext.ResolverConfiguration.https(url, serverAddresses: addresses)
		NWParameters.PrivacyContext.default.requireEncryptedNameResolution(true, fallbackResolver: config)
	}
}
