import Testing
import CustomDump
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("Adblock Compiler & Source Validation")
	struct AdblockCompilerTests {
		@Test(arguments: [
			"http://example.com/rules.json",
			"file:///etc/passwd",
			"javascript:alert(1)",
			"https://localhost/rules.json",
			"https://127.0.0.1/rules.json",
			"https://printer.local/rules.json",
			"https://user:pass@example.com/rules.json",
			"https://intranet/rules.json",
			"not a url",
			"",
		])
		func `validateSourceURL rejects non-HTTPS, loopback, local, credentialed, and malformed URLs`(raw: String) {
			#expect(throws: AdblockError.insecureOrInvalidURL) {
				_ = try AdblockCatalog.validateSourceURL(raw)
			}
		}

		@Test func `validateSourceURL accepts public HTTPS URLs`() throws {
			let valid = try AdblockCatalog.validateSourceURL("https://example.com/rules/default.json")
			#expect(valid.scheme == "https")
		}

		@Test func `AdblockCompiler rejects unsupported formats, drops unsupported DNR rules, and bounds bare requestDomains`() throws {
			for unsupported in [
				#"[{"trigger": {"url-filter": ".*tracker\\.test.*"}, "action": {"type": "block"}}]"#,
				#"[{"foo":"bar"}]"#,
			] {
				#expect(throws: AdblockError.invalidRuleFormat) {
					_ = try AdblockCompiler.prepare(rawJSONData: Data(unsupported.utf8))
				}
			}

			let dnr = Data("""
			[
			  {"id":1,"priority":10,"action":{"type":"block"},"condition":{"domainType":"thirdParty","resourceTypes":["script","xmlhttprequest"],"responseHeaders":[{"header":"popads-node"}],"urlFilter":"||cloudfront.net/*.min.js|"}},
			  {"id":2,"priority":1,"action":{"type":"block"},"condition":{"requestHeaders":[{"header":"x-t"}],"urlFilter":"||reqhdr.example/"}},
			  {"id":3,"priority":1,"action":{"type":"block"},"condition":{"topDomains":["top.example"],"urlFilter":"||topdom.example/"}},
			  {"id":4,"priority":1,"action":{"type":"block"},"condition":{"tabIds":[1],"urlFilter":"||tabid.example/"}},
			  {"id":5,"priority":1,"action":{"type":"redirect","redirect":{"extensionPath":"/noop.js"}},"condition":{"urlFilter":"||redir.example/"}},
			  {"id":6,"priority":1,"action":{"type":"modifyHeaders","requestHeaders":[{"header":"x-f","operation":"remove"}]},"condition":{"urlFilter":"||hdr.example/"}},
			  {"id":7,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["ads.example"],"regexFilter":"/banner"}},
			  {"id":8,"priority":1,"action":{"type":"block"},"condition":{"domains":["a.example"],"initiatorDomains":["b.example"],"urlFilter":"||both.example/"}},
			  {"id":9,"priority":1,"action":{"type":"block"},"condition":{"resourceTypes":["object"],"urlFilter":"||obj-only.example/"}},
			  {"id":10,"priority":1,"action":{"type":"block"},"condition":{"resourceTypes":["object","script"],"urlFilter":"||mixed.example/"}},
			  {"id":11,"priority":1,"action":{"type":"block"},"condition":{"excludedResourceTypes":["object"],"urlFilter":"||excl-obj.example/"}},
			  {"id":12,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["google-analytics.com"],"domainType":"thirdParty"}},
			  {"id":13,"priority":1,"action":{"type":"block"},"condition":{"urlFilter":"||prefix.example"}}
			]
			""".utf8)
			let prep = try AdblockCompiler.prepare(rawJSONData: dnr, rulesetName: "sanitize")
			#expect(prep.droppedRuleCount == 9 && prep.ruleCount == 4 && prep.warningStrings.isEmpty)

			let firstChunk = try #require(prep.jsonChunks.first)
			let decoded = try #require(try JSONSerialization.jsonObject(with: Data(firstChunk.utf8)) as? [[String: Any]])
			let filters = decoded.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
			#expect(filters.count == 4)
			#expect(!filters.contains { $0.contains("cloudfront") || $0.contains("/banner") || $0.contains("obj-only") })
			#expect(filters.contains { $0.contains("mixed") } && filters.contains { $0.contains("excl-obj") })
			let googleFilter = try #require(filters.first { $0.contains("google") })
			let prefixFilter = try #require(filters.first { $0.contains("prefix") })
			#expect(googleFilter.hasSuffix("[/:?#]"))
			#expect(!prefixFilter.hasSuffix("[/:?#]"))
		}

		@Test func `Exception-preserving chunking replicates allow rules across splits and merged DNR orders allow before block`() throws {
			let allowAndBlocks = Data("""
			[
			  {"id":1,"priority":10,"action":{"type":"allow"},"condition":{"requestDomains":["safe.example"]}},
			  {"id":2,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["ad1.example"]}},
			  {"id":3,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["ad2.example"]}}
			]
			""".utf8)
			let split = try AdblockCompiler.prepare(rawJSONData: allowAndBlocks, chunkSize: 2)
			#expect(split.ruleCount == 3 && split.jsonChunks.count == 2)
			#expect(split.jsonChunks.allSatisfy { $0.contains("ignore-following-rules") && $0.contains("safe") })

			let listA = Data(#"[{"id":1,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["shared-ad.example"],"domainType":"thirdParty"}}]"#.utf8)
			let listB = Data(#"[{"id":1,"priority":2,"action":{"type":"allow"},"condition":{"requestDomains":["shared-ad.example"],"domainType":"thirdParty"}}]"#.utf8)
			let listC = Data(#"[{"id":1,"priority":1,"action":{"type":"block"},"condition":{"requestDomains":["third-ad.example"]}}]"#.utf8)

			let merged = try AdblockCompiler.prepareMergedDNR(inputs: [AdblockDNRInput(name: "a", data: listA), AdblockDNRInput(name: "b", data: listB)])
			let items = try #require(JSONSerialization.jsonObject(with: Data(merged.jsonChunks[0].utf8)) as? [[String: Any]])
			expectNoDifference(items.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }, ["ignore-following-rules", "block"])

			let packed = try AdblockCompiler.prepareMergedDNR(inputs: [AdblockDNRInput(name: "a", data: listA), AdblockDNRInput(name: "b", data: listB), AdblockDNRInput(name: "c", data: listC)], chunkSize: 2)
			#expect(packed.ruleCount == 3 && packed.jsonChunks.count == 2)
		}
	}
}
