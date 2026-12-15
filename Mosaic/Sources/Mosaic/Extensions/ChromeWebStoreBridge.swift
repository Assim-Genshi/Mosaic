import AppKit
import WebKit
import SwiftUI
import Foundation

@MainActor
enum ChromeWebStoreConfirmation {
	case install(ExtensionInstallPrompt)
	case uninstall(name: String)
}

@MainActor
final class ChromeWebStoreBridge: NSObject, WKScriptMessageHandlerWithReply {
	static let handlerName = "mosaicWebStore"
	typealias ConfirmHandler = @MainActor (_ request: ChromeWebStoreConfirmation, _ window: NSWindow?) async -> Bool

	private weak var manager: ExtensionManager?
	private let profileID: UUID
	private let confirm: ConfirmHandler
	private var activeIDs: Set<String> = []

	init(manager: ExtensionManager, profileID: UUID, confirm: @escaping ConfirmHandler = ChromeWebStoreBridge.presentConfirmation) {
		self.manager = manager; self.profileID = profileID; self.confirm = confirm
	}

	func attach(to controller: WKUserContentController) {
		controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
		controller.addUserScript(Self.sharedUserScript)
	}

	func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
		guard message.frameInfo.isMainFrame,
		      message.frameInfo.securityOrigin.protocol.caseInsensitiveCompare("https") == .orderedSame,
		      message.frameInfo.securityOrigin.host.caseInsensitiveCompare(ChromeWebStore.host) == .orderedSame,
		      let body = message.body as? [String: Any] else { return (nil, nil) }
		return (await handle(body: body, window: message.webView?.window), nil)
	}

	func handle(body: [String: Any], window: NSWindow? = nil) async -> Any? {
		guard let manager, let op = body["op"] as? String else { return nil }
		if op == "list" {
			return manager.installed.compactMap { ext -> [String: Any]? in
				guard ext.profileID == profileID, let id = ext.chromeID else { return nil }
				return ["id": id.lowercased(), "enabled": ext.isEnabled]
			}
		}
		guard op == "install" || op == "uninstall" else { return nil }
		let isInstall = op == "install"
		guard let id = (body["id"] as? String)?.lowercased(), ChromeWebStore.isValidExtensionID(id) else {
			return isInstall ? ["result": "invalid_id", "error": "Invalid extension ID."] : ["error": "Invalid extension ID."]
		}
		let existing = manager.installed.first { $0.profileID == profileID && $0.chromeID?.lowercased() == id }
		if isInstall, existing != nil {
			return ["result": "already_installed", "error": "Extension is already installed."]
		}
		if !isInstall, existing == nil {
			return ["ok": true]
		}
		guard activeIDs.insert(id).inserted else {
			return isInstall ? ["result": "install_in_progress", "error": "Install already in progress."] : ["error": "Operation already in progress."]
		}
		defer { activeIDs.remove(id) }

		let hostWindow = window ?? manager.browserHost?.extensionHostWindow()
		if isInstall {
			let cleaned = (body["name"] as? String)?.replacing("\r", with: " ").replacing("\n", with: " ").nonEmptyTrimmed
			do {
				_ = try await manager.installFromChromeWebStore(id, profileID: profileID, fallbackName: cleaned.map { String($0.prefix(120)) } ?? id) { [confirm] in
					await confirm(.install($0), hostWindow)
				}
				return ["result": ""]
			} catch ExtensionInstallError.userCancelled { return ["result": "user_cancelled"] }
			catch { return ["result": "install_error", "error": error.localizedDescription] }
		}
		guard let record = existing, await confirm(.uninstall(name: record.name), hostWindow) else { return ["error": "User cancelled"] }
		await manager.uninstall(record.id)
		return ["ok": true]
	}

	private static func presentConfirmation(_ request: ChromeWebStoreConfirmation, window: NSWindow?) async -> Bool {
		switch request {
			case let .install(prompt):
				let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
				let hosting = NSHostingController(rootView: ExtensionInstallPromptView(prompt: prompt) { approved in
					let code: NSApplication.ModalResponse = approved ? .OK : .cancel
					if let window {
						window.endSheet(sheet, returnCode: code)
					} else {
						NSApp.stopModal(withCode: code); sheet.close()
					}
				})
				sheet.contentViewController = hosting
				sheet.setContentSize(hosting.view.fittingSize)
				let response: NSApplication.ModalResponse = if let window {
					await window.beginSheet(sheet)
				} else {
					{ sheet.center(); return NSApp.runModal(for: sheet) }()
				}
				return response == .OK
			case let .uninstall(name):
				return await NSAlert.confirm(title: "Remove “\(name)” from Mosaic?", message: "This removes the extension and its saved data from Mosaic.", style: .warning, buttons: ["Remove", "Cancel"], destructiveFirst: true, in: window)
		}
	}

	private static let sharedUserScript: WKUserScript = {
		let source = Bundle.module.url(forResource: "chrome-web-store", withExtension: "js")
			.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
			.replacingOccurrences(of: "__CWS_HOST__", with: ChromeWebStore.host)
			.replacingOccurrences(of: "__HANDLER_NAME__", with: handlerName)
			.replacingOccurrences(of: "__CHROME_VERSION__", with: ChromeWebStore.chromeVersion) ?? ""
		return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
	}()
}

private struct ExtensionInstallPromptView: View {
	let prompt: ExtensionInstallPrompt
	let onDecision: @MainActor (Bool) -> Void
	@State private var showAllHosts = false

	var body: some View {
		VStack(alignment: .leading, spacing: 18) {
			HStack(alignment: .top, spacing: 14) {
				ExtensionIconView(image: prompt.icon, size: 44, cornerRadius: 10)
				VStack(alignment: .leading, spacing: 10) {
					Text("Add “\(prompt.name)” to Mosaic?").font(.headline).fixedSize(horizontal: false, vertical: true)
					if prompt.hasWarnings {
						VStack(alignment: .leading, spacing: 6) {
							Text("It can:").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
							ScrollView {
								VStack(alignment: .leading, spacing: 5) {
									if let hostSummary = prompt.hostAccessSummary {
										ExtensionPermissionBulletRow(text: hostSummary, font: .subheadline)
										if prompt.hosts.count >= 4 {
											DisclosureGroup(isExpanded: $showAllHosts) {
												VStack(alignment: .leading, spacing: 2) {
													ForEach(prompt.hosts, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
												}
												.padding(.top, 2).padding(.leading, 4)
											} label: { Text(showAllHosts ? "Hide websites" : "Show websites").font(.caption).foregroundStyle(.secondary) }
												.padding(.leading, 14)
										}
									}
									ForEach(prompt.permissions, id: \.self) { ExtensionPermissionBulletRow(text: $0, font: .subheadline) }
								}
								.frame(maxWidth: .infinity, alignment: .leading)
							}
							.frame(maxHeight: 240).fixedSize(horizontal: false, vertical: true)
						}
					}
				}
			}
			HStack {
				Spacer()
				Button("Cancel", role: .cancel) { onDecision(false) }.keyboardShortcut(.cancelAction)
				Button("Add Extension") { onDecision(true) }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
			}
		}
		.padding(20).frame(width: 420)
	}
}

struct ExtensionPermissionBulletRow: View {
	let text: String
	var font: Font?

	var body: some View {
		HStack(alignment: .firstTextBaseline, spacing: 8) {
			Text("•").foregroundStyle(.secondary)
			Text(text).font(font).fixedSize(horizontal: false, vertical: true)
		}
	}
}
