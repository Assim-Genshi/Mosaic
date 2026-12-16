import SwiftUI

struct SpaceEditorView: View {
	let store: BrowserStore
	let editingSpace: Space?
	let onDismiss: @MainActor () -> Void

	@State private var name: String
	@State private var iconName: String
	@State private var selectedTheme: SpaceTheme
	@State private var selectedProfileID: UUID?
	@State private var newProfileName = ""
	@State private var showingNewProfile = false

	private static let iconChoices = ["🏠", "✨", "💼", "🛠️", "📚", "🌐", "⚡️", "💻", "🎮", "🎵", "🛒", "🌿"]
	private static let iconColumns = Array(repeating: GridItem(.fixed(28), spacing: 6), count: 6)

	init(store: BrowserStore, editingSpace: Space? = nil, onDismiss: @escaping @MainActor () -> Void) {
		self.store = store
		self.editingSpace = editingSpace
		self.onDismiss = onDismiss
		_name = State(initialValue: editingSpace?.name ?? "")
		_iconName = State(initialValue: editingSpace?.iconName ?? "✨")
		_selectedTheme = State(initialValue: editingSpace.map { SpaceTheme.resolve(tintHex: $0.tintHex, accentHex: $0.accentHex) } ?? .ocean)
		_selectedProfileID = State(initialValue: editingSpace?.profileID ?? store.activeProfile?.id)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 14) {
			Text(editingSpace == nil ? "New Space" : "Edit Space").font(.headline)
			TextField("Space name", text: $name).textFieldStyle(.roundedBorder)

			VStack(alignment: .leading, spacing: 6) {
				HStack {
					Text("Icon").font(.caption).foregroundStyle(.secondary)
					Spacer()
					TextField("", text: $iconName)
						.textFieldStyle(.roundedBorder).multilineTextAlignment(.center).frame(width: 40)
						.onChange(of: iconName) {
							_, newValue in if let last = newValue.trimmed.last {
								iconName = String(last)
							}
						}
				}
				LazyVGrid(columns: Self.iconColumns, spacing: 6) {
					ForEach(Self.iconChoices, id: \.self) { emoji in
						Button { iconName = emoji } label: {
							Text(emoji).font(.system(size: 16)).frame(width: 28, height: 28)
								.background(iconName == emoji ? Color.accentColor.opacity(0.22) : .clear)
								.clipShape(RoundedRectangle(cornerRadius: 6))
						}
						.buttonStyle(.plain)
					}
				}
			}

			VStack(alignment: .leading, spacing: 6) {
				HStack {
					Text("Theme").font(.caption).foregroundStyle(.secondary)
					Spacer()
					ColorPicker("Custom Color", selection: customColorBinding, supportsOpacity: false)
						.labelsHidden()
				}
				HStack(spacing: 8) {
					ForEach(SpaceTheme.presets) { preset in
						Button { selectedTheme = preset } label: {
							Circle().fill(Color(nsColor: NSColor(mosaicHex: preset.tintHex))).frame(width: 22, height: 22)
								.overlay {
									Circle().strokeBorder(
										selectedTheme.id == preset.id ? Color.accentColor : Color.primary.opacity(0.25),
										lineWidth: selectedTheme.id == preset.id ? 2.5 : 1
									)
								}
						}
						.buttonStyle(.plain).help(preset.name)
					}
				}
			}

			VStack(alignment: .leading, spacing: 6) {
				HStack {
					Text("Profile").font(.caption).foregroundStyle(.secondary)
					Spacer()
					Button(showingNewProfile ? "Cancel" : "+ Profile") { showingNewProfile.toggle() }.font(.caption).buttonStyle(.link)
				}
				if showingNewProfile {
					HStack {
						TextField("Profile name (e.g. Work)", text: $newProfileName).textFieldStyle(.roundedBorder)
						Button("Add") {
							selectedProfileID = store.createProfile(name: newProfileName).id
							newProfileName = ""; showingNewProfile = false
						}
						.disabled(newProfileName.trimmed.isEmpty)
					}
				} else {
					ProfilePicker(store: store, selection: $selectedProfileID, hideIfSingle: false).labelsHidden()
				}
			}

			HStack {
				if let editingSpace, store.spaces.count > 1 {
					Button("Delete", role: .destructive) {
						let tabIDs = store.tabs.elements.filter { $0.spaceID == editingSpace.id }.map(\.id)
						store.guardUnload(of: tabIDs) { _ in store.deleteSpace(editingSpace.id); onDismiss() }
					}
				}
				Spacer()
				Button("Cancel", action: onDismiss).keyboardShortcut(.cancelAction)
				Button(editingSpace == nil ? "Create" : "Save") {
					let finalIcon = iconName.nonEmptyTrimmed ?? "✨"
					let profileID = store.resolvedProfile(for: selectedProfileID)?.id
					if let editingSpace {
						let finalName = name.nonEmptyTrimmed ?? editingSpace.name
						let affected = (profileID != nil && profileID != editingSpace.profileID)
							? store.tabs.elements.filter { $0.spaceID == editingSpace.id }.map(\.id) : []
						store.guardUnload(of: affected) { _ in
							store.updateSpace(editingSpace.id, name: finalName, iconName: finalIcon, theme: selectedTheme, profileID: profileID)
							onDismiss()
						}
					} else {
						_ = store.createSpace(name: name.nonEmptyTrimmed ?? "Space", iconName: finalIcon, theme: selectedTheme, profileID: profileID)
						onDismiss()
					}
				}
				.keyboardShortcut(.defaultAction)
			}
		}
		.padding(16)
		.frame(width: 268)
	}

	private var customColorBinding: Binding<Color> {
		Binding(
			get: { Color(nsColor: NSColor(mosaicHex: selectedTheme.tintHex)) },
			set: { newColor in
				guard let srgb = NSColor(newColor).usingColorSpace(.sRGB) else { return }
				let hex = SpaceTheme.formatHexRGB(r: srgb.redComponent, g: srgb.greenComponent, b: srgb.blueComponent)
				selectedTheme = SpaceTheme.resolve(tintHex: hex)
			}
		)
	}
}
