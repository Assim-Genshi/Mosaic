import AppKit
import Sharing
import SwiftUI

struct ProfilePicker: View {
	let store: BrowserStore
	@Binding var selection: UUID?
	var hideIfSingle = true

	var body: some View {
		if !hideIfSingle || store.profiles.count > 1,
		   let resolved = store.resolvedProfile(for: selection)?.id
		{
			Picker("Profile", selection: Binding(get: { selection ?? resolved }, set: { selection = $0 })) {
				ForEach(store.profiles) { Text($0.name).tag($0.id) }
			}
		}
	}
}

struct MosaicSettingsView: View {
	let store: BrowserStore
	let adblockManager: AdblockManager
	let extensionManager: ExtensionManager
	let mcpController: MCPBridgeController
	let selection: MosaicSettingsSelection

	var body: some View {
		Group {
			switch selection.tab {
				case .general: GeneralSettingsTab(adblockManager: adblockManager)
				case .profiles: ProfilesSettingsTab(store: store)
				case .links: LinksSettingsTab()
				case .extensions: ExtensionsSettingsTab(store: store, extensionManager: extensionManager)
				case .ai: AISettingsTab(mcpController: mcpController)
				case .advanced: AdvancedSettingsTab()
			}
		}
		.toggleStyle(.switch)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}
}

// MARK: - Shared Settings Primitives

struct SettingsSheetContainer<Content: View>: View {
	let width: CGFloat
	let height: CGFloat
	@ViewBuilder let content: () -> Content
	@Environment(\.dismiss) private var dismiss

	var body: some View {
		VStack(spacing: 0) {
			content()
			Divider()
			HStack {
				Spacer()
				Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
			}
			.padding(.horizontal, 20)
			.padding(.vertical, 12)
		}
		.toggleStyle(.switch)
		.frame(width: width, height: height)
	}
}

struct SettingsPromptSheet: View {
	let title: String
	var message: String?
	var optionalPlaceholder: String?
	let placeholder: String
	var initialText = ""
	let confirmTitle: String
	var width: CGFloat = 380
	let onConfirm: (_ primary: String, _ optional: String) -> String?

	@Environment(\.dismiss) private var dismiss
	@State private var primary = ""
	@State private var optional = ""
	@State private var error: String?

	private var canConfirm: Bool {
		!primary.trimmed.isEmpty
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 14) {
			Text(title).font(.headline)
			if let message {
				Text(message).font(.subheadline).foregroundStyle(.secondary)
			}
			if let optionalPlaceholder {
				TextField(optionalPlaceholder, text: $optional).textFieldStyle(.roundedBorder)
			}
			TextField(placeholder, text: $primary)
				.textFieldStyle(.roundedBorder)
				.onSubmit(submit)
			if let error {
				Text(error).font(.caption).foregroundStyle(.red)
			}
			HStack {
				Spacer()
				Button("Cancel", role: .cancel) { dismiss() }
				Button(confirmTitle, action: submit)
					.keyboardShortcut(.defaultAction)
					.disabled(!canConfirm)
			}
		}
		.padding(20)
		.frame(width: width)
		.onAppear { primary = initialText }
	}

	private func submit() {
		guard canConfirm else { return }
		if let err = onConfirm(primary.trimmed, optional.trimmed) {
			error = err
		} else {
			dismiss()
		}
	}
}

struct SettingsAddRowButton: View {
	let title: String
	let action: () -> Void

	var body: some View {
		Button(action: action) {
			Label(title, systemImage: "plus")
				.frame(maxWidth: .infinity, alignment: .leading)
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.foregroundStyle(.primary)
	}
}

struct SettingsDismissIconButton: View {
	var help = ""
	let action: () -> Void

	var body: some View {
		Button(action: action) {
			Image(systemName: "xmark")
				.font(.caption.weight(.semibold))
				.foregroundStyle(.secondary)
				.frame(width: 20, height: 20)
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(help)
	}
}

struct SettingsInfoBadge: View {
	let helpText: String
	@State private var isPresented = false

	var body: some View {
		Button { isPresented.toggle() } label: {
			Image(systemName: "info.circle").font(.system(size: 12)).foregroundStyle(.secondary)
		}
		.buttonStyle(.plain)
		.help(helpText)
		.popover(isPresented: $isPresented, arrowEdge: .top) {
			Text(helpText)
				.font(.callout)
				.fixedSize(horizontal: false, vertical: true)
				.frame(maxWidth: 260, alignment: .leading)
				.padding(12)
		}
	}
}

// MARK: - General

private struct GeneralSettingsTab: View {
	let adblockManager: AdblockManager
	@Shared(.automaticallyUpdate) private var automaticallyUpdate
	@Shared(.warnBeforeQuitting) private var warnBeforeQuitting
	@State private var isDefaultBrowser = false
	@State private var isUpdatingDefault = false
	@State private var defaultBrowserError: String?
	@State private var isShowingAdvanced = false

	private static let probeURLs = [URL(string: "http://example.com")!, URL(string: "https://example.com")!]

	var body: some View {
		Form {
			Section("Default Browser") {
				HStack {
					Text(isDefaultBrowser ? "Mosaic is your default browser." : "Mosaic is not your default browser.")
						.foregroundStyle(isDefaultBrowser ? .secondary : .primary)
					Spacer()
					if !isDefaultBrowser {
						Button("Make Default Browser…") { Task { await makeDefaultBrowser() } }
							.disabled(isUpdatingDefault)
					}
				}
				if let defaultBrowserError {
					Text(defaultBrowserError).font(.caption).foregroundStyle(.red)
				}
			}
			.onAppear { refreshDefaultBrowserStatus() }
			.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
				refreshDefaultBrowserStatus()
			}

			Section {
				Toggle("Automatically update Mosaic", isOn: Binding($automaticallyUpdate))
				Toggle("Warn before quitting", isOn: Binding($warnBeforeQuitting))
			}

			Section("Mosaic's Ad Blocker") {
				Toggle("Block Ads", isOn: categoryBinding(.ads))
				Toggle("Block Trackers", isOn: categoryBinding(.trackers))
				Toggle(isOn: categoryBinding(.cookieBanners)) {
					HStack(spacing: 5) {
						Text("Block Cookie Banners")
						SettingsInfoBadge(helpText: "Blocking cookie banners may cause pages to load incorrectly.")
					}
				}
				LabeledContent("Advanced Settings") {
					Button("Ad Block Settings…") { isShowingAdvanced = true }
				}
			}
		}
		.formStyle(.grouped)
		.sheet(isPresented: $isShowingAdvanced) {
			AdblockAdvancedSheet(adblockManager: adblockManager)
		}
	}

	private func categoryBinding(_ category: AdblockCategory) -> Binding<Bool> {
		Binding(
			get: { adblockManager.isCategoryEnabled(category) },
			set: { value in Task { await adblockManager.setCategoryEnabled(category, isEnabled: value) } }
		)
	}

	private static func handlerURL(for url: URL) -> URL? {
		NSWorkspace.shared.urlForApplication(toOpen: url)?.resolvingSymlinksInPath().standardizedFileURL
	}

	private func refreshDefaultBrowserStatus() {
		let appURL = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
		isDefaultBrowser = Self.probeURLs.allSatisfy { Self.handlerURL(for: $0) == appURL }
	}

	private func makeDefaultBrowser() async {
		isUpdatingDefault = true
		defaultBrowserError = nil
		defer {
			isUpdatingDefault = false
			refreshDefaultBrowserStatus()
		}
		let appURL = Bundle.main.bundleURL
		let resolved = appURL.resolvingSymlinksInPath().standardizedFileURL
		do {
			try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "http")
			if Self.handlerURL(for: Self.probeURLs[0]) == resolved, Self.handlerURL(for: Self.probeURLs[1]) != resolved {
				try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "https")
			}
		} catch {
			let ns = error as NSError
			let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
			let cancelled = (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError)
				|| [ns, underlying].contains { $0?.domain == NSOSStatusErrorDomain && $0?.code == -128 }
			if !cancelled {
				defaultBrowserError = error.localizedDescription
			}
		}
	}
}

private struct AdblockAdvancedSheet: View {
	let adblockManager: AdblockManager
	@State private var isShowingAddSheet = false
	@State private var errorMessage: String?

	private var summarySubtitle: String {
		if adblockManager.isRefreshing {
			return "Updating filter lists…"
		}
		let latest = adblockManager.lastUpdatedAt.map { " · updated \($0.formatted(.relative(presentation: .named)))" } ?? ""
		return "\(adblockManager.totalCompiledRuleCount.formatted()) active rules\(latest)"
	}

	var body: some View {
		SettingsSheetContainer(width: 520, height: 490) {
			HStack {
				VStack(alignment: .leading, spacing: 2) {
					Text("Ad Block Settings").font(.headline)
					Text(summarySubtitle).font(.subheadline).foregroundStyle(.secondary)
				}
				Spacer()
				if adblockManager.isRefreshing {
					ProgressView().controlSize(.small)
				} else {
					Button("Update Now") { runAction { await adblockManager.refreshAllEnabled(force: true) } }
				}
			}
			.padding(.horizontal, 20)
			.padding(.vertical, 14)

			Divider()

			Form {
				if let err = errorMessage ?? adblockManager.lastError {
					Section { Text(err).font(.caption).foregroundStyle(.red) }
				}

				Section {
					ForEach(adblockManager.lists) { list in
						HStack(spacing: 12) {
							VStack(alignment: .leading, spacing: 2) {
								Text(list.name)
								Text(URL(string: list.sourceURL)?.host(percentEncoded: false) ?? "Custom filter list")
									.font(.subheadline)
									.foregroundStyle(.secondary)
							}
							Spacer(minLength: 8)
							if list.ruleCount > 0 {
								Text(list.ruleCount, format: .number).foregroundStyle(.secondary).monospacedDigit()
							}
							Toggle("", isOn: Binding(
								get: { list.isEnabled },
								set: { enabled in
									runAction {
										await adblockManager.setListEnabled(list.id, isEnabled: enabled)
										if enabled, list.lastUpdatedAt == nil {
											try await adblockManager.refreshList(list.id, force: true)
										}
									}
								}
							)).labelsHidden()
						}
						.padding(.vertical, 2)
						.contextMenu {
							Button("Update List") { runAction { try await adblockManager.refreshList(list.id, force: true) } }
							Divider()
							Button("Remove List", role: .destructive) { Task { await adblockManager.removeList(list.id) } }
						}
					}

					SettingsAddRowButton(title: "Add List") { isShowingAddSheet = true }
				} header: {
					Text("Custom Filter Lists")
				} footer: {
					Text("All filter lists download automatically and update weekly.")
				}
			}
			.formStyle(.grouped)
		}
		.sheet(isPresented: $isShowingAddSheet) {
			SettingsPromptSheet(
				title: "Add Filter List",
				message: "Enter an HTTPS MV3 Declarative Net Request JSON URL.",
				optionalPlaceholder: "Name (optional)",
				placeholder: "https://example.com/rules.json",
				confirmTitle: "Add",
				width: 400
			) { rawURL, name in
				let validated: URL
				do { validated = try AdblockCatalog.validateSourceURL(rawURL) } catch { return error.localizedDescription }
				if adblockManager.lists.contains(where: { $0.sourceURL == validated.absoluteString }) {
					return "This filter list has already been added."
				}
				runAction {
					let created = try await adblockManager.addCustomList(name: name, sourceURL: validated.absoluteString)
					try await adblockManager.refreshList(created.id, force: true)
				}
				return nil
			}
		}
	}

	private func runAction(_ body: @escaping @MainActor () async throws -> Void) {
		errorMessage = nil
		adblockManager.clearError()
		Task {
			do { try await body() } catch { errorMessage = error.localizedDescription }
		}
	}
}
