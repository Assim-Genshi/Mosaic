import AppKit
import SwiftUI
import Foundation
import Observation
import IdentifiedCollections

struct HistoryDaySection: Identifiable, Equatable, Sendable {
	let id: Date
	let title: String
	let visits: [HistoryVisit]
}

@MainActor
@Observable
final class HistoryBrowserModel {
	private(set) var sections: [HistoryDaySection] = []
	private(set) var visits: IdentifiedArrayOf<HistoryVisit> = []
	var selectedID: HistoryVisit.ID?
	private(set) var checkedIDs: Set<HistoryVisit.ID> = []
	private(set) var hasHostFilter = false
	private(set) var rawQuery = ""
	var query: String {
		rawQuery.trimmed
	}

	var selectedVisit: HistoryVisit? {
		selectedID.flatMap { visits[id: $0] }
	}

	@ObservationIgnored weak var store: BrowserStore?
	@ObservationIgnored var profileID: UUID?
	@ObservationIgnored var onOpenURLs: (([URL]) -> Void)?
	@ObservationIgnored var onQueryRewrite: ((String) -> Void)?
	@ObservationIgnored var onHeightChanged: (() -> Void)?
	@ObservationIgnored var onSelectionChanged: (() -> Void)?
	@ObservationIgnored var onDismiss: (() -> Void)?

	private static let pageLimit = 200
	static let minHeight: CGFloat = 220
	static let maxHeight: CGFloat = 460

	var targetPanelHeight: CGFloat {
		guard !visits.isEmpty else { return 196 }
		let sectionsHeight = CGFloat(sections.count) * 26
		let rowsHeight = CGFloat(visits.count) * 40 + CGFloat(max(0, visits.count - 1)) * 2
		let bulkBar: CGFloat = checkedIDs.isEmpty ? 0 : 44
		return min(Self.maxHeight, max(Self.minHeight, FloatingGlassPanel.headerHeight + 24 + sectionsHeight + rowsHeight + bulkBar))
	}

	func reset(store: BrowserStore?, profileID: UUID?) {
		self.store = store
		self.profileID = profileID
		checkedIDs = []
		reload(rawQuery: "", preserveSelection: false)
	}

	func reload(rawQuery: String, preserveSelection: Bool, preferredFallbackIndex: Int? = nil) {
		let filter = HistorySearchFilter.parse(rawQuery)
		let previousID = preserveSelection ? selectedID : nil
		let fetched = store?.searchHistory(
			filter.text, limit: Self.pageLimit, profileID: profileID, hostFilter: filter.host, orderByRecency: true
		) ?? []

		let calendar = Calendar.current
		let now = store?.now ?? .now
		let today = calendar.startOfDay(for: now)
		let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
		let currentYear = calendar.component(.year, from: today)

		func sectionTitle(for day: Date) -> String {
			if day == today {
				return "Today"
			}
			if day == yesterday {
				return "Yesterday"
			}
			return calendar.component(.year, from: day) == currentYear
				? day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
				: day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().year())
		}

		var grouped: [HistoryDaySection] = []
		var currentDay: Date?
		var currentBucket: [HistoryVisit] = []
		for visit in fetched {
			let day = calendar.startOfDay(for: visit.visitedAt)
			if day != currentDay {
				if let prevDay = currentDay {
					grouped.append(HistoryDaySection(id: prevDay, title: sectionTitle(for: prevDay), visits: currentBucket))
				}
				currentDay = day
				currentBucket = [visit]
			} else {
				currentBucket.append(visit)
			}
		}
		if let lastDay = currentDay {
			grouped.append(HistoryDaySection(id: lastDay, title: sectionTitle(for: lastDay), visits: currentBucket))
		}

		sections = grouped
		let indexed = IdentifiedArray(uniqueElements: fetched)
		visits = indexed
		if !checkedIDs.isEmpty {
			checkedIDs = checkedIDs.filter { indexed[id: $0] != nil }
		}
		hasHostFilter = filter.host != nil || HistorySearchFilter.hasHostToken(in: rawQuery)
		self.rawQuery = rawQuery
		applySelection(previousID: previousID, fallbackIndex: preferredFallbackIndex)
	}

	private func applySelection(previousID: HistoryVisit.ID?, fallbackIndex: Int?) {
		if let previousID, let match = visits[id: previousID] {
			selectedID = match.id
		} else if let idx = fallbackIndex, !visits.isEmpty {
			selectedID = visits[min(idx, visits.count - 1)].id
		} else {
			selectedID = visits.first?.id
		}
		onHeightChanged?()
		onSelectionChanged?()
	}

	private func pruneInMemory(_ removed: Set<HistoryVisit.ID>, fallbackIndex: Int?) {
		let previousID = selectedID
		visits.removeAll { removed.contains($0.id) }
		sections = sections.compactMap { section in
			let remaining = section.visits.filter { !removed.contains($0.id) }
			return remaining.isEmpty ? nil : HistoryDaySection(id: section.id, title: section.title, visits: remaining)
		}
		applySelection(previousID: previousID, fallbackIndex: fallbackIndex)
	}

	func moveSelection(delta: Int) {
		guard let next = visits.stepping(selectedID: selectedID, by: delta) else { return }
		selectedID = next
		onSelectionChanged?()
	}

	func activateSelected() {
		guard let visit = selectedVisit else { onDismiss?(); return }
		clickRow(visit)
	}

	func clickRow(_ visit: HistoryVisit) {
		if !checkedIDs.isEmpty {
			toggleCheck(visit.id)
		} else {
			openVisit(visit)
		}
	}

	func openVisit(_ visit: HistoryVisit) {
		guard let url = URL(string: visit.url) else { return }
		onOpenURLs?([url])
	}

	func toggleCheck(_ visitID: HistoryVisit.ID) {
		guard visits[id: visitID] != nil else { return }
		if !checkedIDs.insert(visitID).inserted {
			checkedIDs.remove(visitID)
		}
		onHeightChanged?()
	}

	func clearChecked() {
		checkedIDs.removeAll()
		onHeightChanged?()
	}

	func openChecked() {
		let urls = visits.filter { checkedIDs.contains($0.id) }.compactMap { URL(string: $0.url) }
		guard !urls.isEmpty else { return }
		onOpenURLs?(urls)
	}

	func deleteChecked() {
		deleteVisits(checkedIDs, fallbackID: selectedID)
	}

	func deleteVisit(_ visitID: HistoryVisit.ID) {
		deleteVisits([visitID], fallbackID: visitID)
	}

	private func deleteVisits(_ removed: Set<HistoryVisit.ID>, fallbackID: HistoryVisit.ID?) {
		guard !removed.isEmpty else { return }
		let wasCapped = visits.count >= Self.pageLimit
		let fallbackIndex = fallbackID.flatMap { visits.index(id: $0) }
		store?.deleteHistoryVisits(removed)
		checkedIDs.subtract(removed)
		if wasCapped {
			reload(rawQuery: rawQuery, preserveSelection: true, preferredFallbackIndex: fallbackIndex)
		} else {
			pruneInMemory(removed, fallbackIndex: fallbackIndex)
		}
	}

	func filterBySite(_ host: String) {
		guard !hasHostFilter else { return }
		onQueryRewrite?(HistorySearchFilter.addingHost(host, to: rawQuery))
	}
}

struct HistoryBrowserView: View {
	let model: HistoryBrowserModel

	var body: some View {
		let selectedID = model.selectedID
		let checkedIDs = model.checkedIDs
		let inSelectionMode = !checkedIDs.isEmpty
		let hasHostFilter = model.hasHostFilter
		VStack(spacing: 0) {
			if model.visits.isEmpty {
				VStack(spacing: 6) {
					Image(systemName: "clock").font(.system(size: 20, weight: .regular)).foregroundStyle(.tertiary)
					Text(model.query.isEmpty ? "No History Yet" : "No Matching History")
						.font(.system(size: 13.5, weight: .medium)).foregroundStyle(.secondary)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
			} else {
				ScrollViewReader { proxy in
					ScrollView(.vertical) {
						LazyVStack(alignment: .leading, spacing: 2) {
							ForEach(model.sections) { section in
								Text(section.title)
									.font(.system(size: 11.5, weight: .semibold))
									.foregroundStyle(.secondary)
									.padding(.horizontal, 12)
									.padding(.top, section.id == model.sections.first?.id ? 2 : 10)
									.padding(.bottom, 3)

								ForEach(section.visits) { visit in
									HistoryBrowserRow(
										model: model, visit: visit,
										isSelected: visit.id == selectedID,
										isChecked: checkedIDs.contains(visit.id),
										inSelectionMode: inSelectionMode,
										hasHostFilter: hasHostFilter
									)
									.id(visit.id)
								}
							}
						}
					}
					.scrollIndicators(.hidden)
					.onChange(of: model.selectedID) {
						_, id in if let id {
							proxy.scrollTo(id)
						}
					}
				}
			}

			if inSelectionMode {
				let count = checkedIDs.count
				Divider().padding(.horizontal, 4).padding(.top, 6)
				HStack(spacing: 10) {
					Text("\(count) selected").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
					Button("Clear") { model.clearChecked() }
						.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(.tertiary)
					Spacer()
					Button { model.openChecked() } label: {
						Label("Open \(count)", systemImage: "arrow.up.right.square").font(.system(size: 12, weight: .medium))
					}
					.buttonStyle(.bordered).controlSize(.small)
					Button(role: .destructive) { model.deleteChecked() } label: {
						Label("Delete", systemImage: "trash").font(.system(size: 12, weight: .medium))
					}
					.buttonStyle(.bordered).controlSize(.small)
				}
				.padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
			}
		}
	}
}

private struct HistoryBrowserRow: View {
	let model: HistoryBrowserModel
	let visit: HistoryVisit
	let isSelected: Bool
	let isChecked: Bool
	let inSelectionMode: Bool
	let hasHostFilter: Bool
	@State private var isHovered = false

	private var domain: String {
		visit.host.isEmpty ? URLResolver.displayHost(for: visit.url) : URLResolver.stripWWW(visit.host)
	}

	private var displayTitle: String {
		visit.title.nonEmptyTrimmed ?? domain
	}

	var body: some View {
		HStack(spacing: 10) {
			Text(visit.visitedAt, format: .dateTime.hour().minute())
				.font(.system(size: 12)).foregroundStyle(.tertiary).monospacedDigit()
				.frame(width: 58, alignment: .leading)

			Button { model.toggleCheck(visit.id) } label: {
				if isChecked || isHovered || inSelectionMode {
					Image(systemName: isChecked ? "checkmark.circle.fill" : "checkmark.circle")
						.font(.system(size: 15, weight: .regular))
						.foregroundStyle(isChecked ? Color.accentColor : Color.secondary.opacity(isHovered ? 0.9 : 0.45))
						.frame(width: 22, height: 22)
				} else {
					PaletteFavicon(host: visit.host, fallbackSymbol: "globe", symbolSize: 14, isSelected: isSelected)
						.frame(width: 22, height: 22)
				}
			}
			.buttonStyle(.plain)

			PaletteTitleSubtitle(title: displayTitle, subtitle: domain == displayTitle ? "" : domain, titleSize: 13.5, subtitleSize: 13)
		}
		.padding(.horizontal, 12)
		.frame(height: 40)
		.background(
			RoundedRectangle(cornerRadius: 10, style: .continuous)
				.fill(isSelected ? Color.primary.opacity(0.14) : (isHovered ? Color.primary.opacity(0.06) : .clear))
		)
		.contentShape(Rectangle())
		.onTapGesture { model.clickRow(visit) }
		.onHover { isHovered = $0 }
		.contextMenu {
			Button("Open") { model.openVisit(visit) }
			if !hasHostFilter, !domain.isEmpty {
				Button("More from this Site") { model.filterBySite(domain) }
			}
			Divider()
			Button("Remove from History", role: .destructive) { model.deleteVisit(visit.id) }
		}
	}
}

extension IdentifiedArray {
	func stepping(selectedID: ID?, by delta: Int) -> ID? {
		guard !isEmpty else { return nil }
		let nextIndex: Int = if let selectedID, let current = index(id: selectedID) {
			(current + delta + count) % count
		} else {
			delta >= 0 ? 0 : count - 1
		}
		return ids[nextIndex]
	}
}
