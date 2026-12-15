import AppKit
@testable import Mosaic
import Testing
import WebKitSPI
import CustomDump
import Foundation

extension CoreSuite {
	@Suite("Webpage Translation Core")
	struct PageTranslationTests {
		private static let macOS27SupportedLocales: [Locale.Language] = [
			"ar-AE", "ar-SA", "da", "de", "de-AT", "de-CH", "en", "en-AU", "en-CA", "en-GB", "en-IE", "en-IN",
			"en-NZ", "en-SG", "en-ZA", "es", "es-CL", "es-MX", "es-US", "fi", "fr", "fr-BE", "fr-CA", "fr-CH",
			"he", "hi", "id", "it", "it-CH", "ja", "ko", "ms", "nb", "nl", "nl-BE", "pl", "pt", "pt-PT", "ru",
			"sv", "th", "tr", "uk", "vi", "zh", "zh-HK", "zh-TW",
		].map(Locale.Language.init(identifier:))

		@Test func `TextManipulationCodec skips all-excluded and non-letter items`() {
			let codeOnly = MosaicTextManipulationItem(
				identifier: "1",
				tokens: [MosaicTextManipulationToken(identifier: "t0", content: "let x = fooBar()", isExcluded: true, isVisible: true, tagName: "CODE")],
				isSubframe: false,
				isCrossSiteSubframe: false
			)
			let numbersOnly = MosaicTextManipulationItem(
				identifier: "2",
				tokens: [MosaicTextManipulationToken(identifier: "t0", content: "  2026-12-14 · $42.00  ", isExcluded: false, isVisible: true, tagName: "SPAN")],
				isSubframe: false,
				isCrossSiteSubframe: false
			)

			#expect(TextManipulationCodec.encode(codeOnly) == nil)
			#expect(TextManipulationCodec.encode(numbersOnly) == nil)
			#expect(TextManipulationCodec.plainToken(for: codeOnly) == nil)
			#expect(TextManipulationCodec.plainToken(for: numbersOnly) == nil)
		}

		@Test func `TextManipulationCodec separates single-token plain items from rich multi-token items`() throws {
			let plain = MosaicTextManipulationItem(
				identifier: "plain-1",
				tokens: [
					MosaicTextManipulationToken(identifier: "t0", content: "En savoir plus", isExcluded: false, isVisible: true, tagName: "A"),
					MosaicTextManipulationToken(identifier: "t1", content: "", isExcluded: false, isVisible: true, tagName: "A"),
				],
				isSubframe: true,
				isCrossSiteSubframe: false
			)
			let token = try #require(TextManipulationCodec.plainToken(for: plain))
			#expect(token.identifier == "t0" && token.content == "En savoir plus")

			let completed = TextManipulationCodec.plainCompletion(for: plain, token: token, translatedText: "Learn more")
			#expect(completed.identifier == "plain-1" && completed.isSubframe && completed.tokens.count == 1)
			#expect(completed.tokens[0].identifier == "t0" && completed.tokens[0].content == "Learn more" && completed.tokens[0].tagName == "A")

			let rich = MosaicTextManipulationItem(
				identifier: "rich-1",
				tokens: [
					MosaicTextManipulationToken(identifier: "t0", content: "Voir ", isExcluded: false, isVisible: true, tagName: "P"),
					MosaicTextManipulationToken(identifier: "t1", content: "ce lien", isExcluded: false, isVisible: true, tagName: "A"),
				],
				isSubframe: false,
				isCrossSiteSubframe: false
			)
			#expect(TextManipulationCodec.plainToken(for: rich) == nil)
			#expect(TextManipulationCodec.encode(rich) != nil)
		}

		@Test func `TextManipulationCodec encodes token IDs and skipsTranslation cleanly`() throws {
			let item = MosaicTextManipulationItem(
				identifier: "item-1",
				tokens: [
					MosaicTextManipulationToken(identifier: "t0", content: "Lee ", isExcluded: false, isVisible: true, tagName: "P"),
					MosaicTextManipulationToken(identifier: "t1", content: "foo()", isExcluded: true, isVisible: true, tagName: "CODE"),
					MosaicTextManipulationToken(identifier: "t2", content: " hoy.", isExcluded: false, isVisible: true, tagName: "P"),
				],
				isSubframe: false,
				isCrossSiteSubframe: false
			)

			let runs = try Array(#require(TextManipulationCodec.encode(item)).runs)
			expectNoDifference(runs.map { $0[MosaicTokenIDAttribute.self] }, ["t0", "t1", "t2"])
			expectNoDifference(runs.map(\.skipsTranslation), [nil, true, nil])
		}

		@Test func `TextManipulationCodec decodes reordering, split inline tokens, code exclusion, and boundary spaces`() {
			let item = MosaicTextManipulationItem(
				identifier: "item-2",
				tokens: [
					MosaicTextManipulationToken(identifier: "p0", content: "El ", isExcluded: false, isVisible: true, tagName: "P"),
					MosaicTextManipulationToken(identifier: "a1", content: "gato", isExcluded: false, isVisible: true, tagName: "A"),
					MosaicTextManipulationToken(identifier: "b2", content: "negro", isExcluded: false, isVisible: true, tagName: "STRONG"),
					MosaicTextManipulationToken(identifier: "c3", content: "fooBar()", isExcluded: true, isVisible: true, tagName: "CODE"),
					MosaicTextManipulationToken(identifier: "p4", content: " corre.", isExcluded: false, isVisible: true, tagName: "P"),
				],
				isSubframe: false,
				isCrossSiteSubframe: false
			)

			var translated = AttributedString()
			func add(_ text: String, id: String?, skip: Bool = false) {
				var part = AttributedString(text)
				if let id {
					part[MosaicTokenIDAttribute.self] = id
				}
				if skip {
					part.skipsTranslation = true
				}
				translated.append(part)
			}
			add("The ", id: "p0")
			add("very ", id: "b2")
			add("black ", id: "b2") // adjacent same ID -> merges
			add("cat ", id: "a1") // trailing space bled into <a> before <p>
			add("runs ", id: "p4")
			add("fast ", id: "b2") // non-adjacent duplicate ID -> stays distinct for WebKit cloning
			add("fooBar()", id: "c3", skip: true)
			add(" ", id: nil) // unattributed space after excluded <code> -> attaches to following <p>
			add("today.", id: "p4")

			let decoded = TextManipulationCodec.decode(translated, original: item)
			expectNoDifference(decoded.map(\.identifier), ["p0", "b2", "a1", "p4", "b2", "c3", "p4"])
			expectNoDifference(decoded.map(\.content), ["The ", "very black ", "cat", " runs ", "fast ", "fooBar()", " today."])
			#expect(decoded[5].isExcluded)
		}

		@Test(arguments: [
			("ar", "ar-SA"),
			("zh-Hans", "zh"),
			("zh-Hant", "zh-TW"),
			("no", "nb"),
			("en-US", "en"),
			("es-419", "es"),
		])
		func `TranslationLanguages canonicalizes scripts and regions`(input: String, expected: String) {
			let result = TranslationLanguages.canonicalSupported(Locale.Language(identifier: input), in: Self.macOS27SupportedLocales)
			#expect(result?.minimalIdentifier == expected)
		}

		@Test func `TranslationLanguages deduplicates menu groups and selects preferred target`() {
			let supported = Self.macOS27SupportedLocales
			let menu = TranslationLanguages.menuLanguages(from: supported, preferredIdentifiers: ["en-US"], locale: Locale(identifier: "en_US"))
			let groups = (menu.preferred + menu.others).map(\.translationGroupKey)
			#expect(Set(groups).count == groups.count)
			#expect(groups.contains("zh-Hans") && groups.contains("zh-Hant"))
			#expect(groups.filter { $0 == "en" }.count == 1)

			let ja = Locale.Language(identifier: "ja")
			let en = Locale.Language(identifier: "en")
			#expect(TranslationLanguages.preferredTarget(excluding: ja, preferredIdentifiers: ["en-US"], supported: supported)?.minimalIdentifier == "en")
			#expect(TranslationLanguages.preferredTarget(excluding: en, preferredIdentifiers: ["en-US", "es-ES"], supported: supported)?.minimalIdentifier == "es")
			#expect(TranslationLanguages.isPreferredUserLanguage(en, preferredIdentifiers: ["en-US", "es-ES"]))
			#expect(!TranslationLanguages.isPreferredUserLanguage(ja, preferredIdentifiers: ["en-US", "es-ES"]))
		}

		@Test func `TranslationLanguages detects language from body text and falls back to html lang`() {
			let jaFromBody = TranslationLanguages.detectLanguage(
				htmlLang: "en",
				sampleText: "Mosaicへようこそ。これはmacOS向けのWebKitベースの高速なブラウザです。今日のニュースを読みましょう。"
			)
			#expect(jaFromBody?.languageCode?.identifier == "ja")

			let frFromHTML = TranslationLanguages.detectLanguage(htmlLang: "fr-FR", sampleText: "Bonjour")
			#expect(frFromHTML?.languageCode?.identifier == "fr")

			#expect(TranslationLanguages.detectLanguage(htmlLang: "", sampleText: "12345 — / !?") == nil)
		}
	}
}
