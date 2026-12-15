import Foundation

@MainActor
final class MCPSnapshotCache {
	struct Entry {
		let url: String
		let snapshot: String
		let byteCount: Int
		let capturedAt: Date
	}

	static let defaultTTL: TimeInterval = 120
	static let defaultMaxEntries = 8
	static let defaultMaxTotalBytes = 512 * 1024
	static let defaultMaxEntryBytes = 256 * 1024

	private let ttl: TimeInterval
	private let maxEntries: Int
	private let maxTotalBytes: Int
	private let maxEntryBytes: Int
	private let now: () -> Date

	private var entries: [UUID: Entry] = [:]
	private var order: [UUID] = []
	private var gcTask: Task<Void, Never>?

	var count: Int {
		entries.count
	}

	var isEmpty: Bool {
		entries.isEmpty
	}

	var totalBytes: Int {
		entries.values.reduce(0) { $0 + $1.byteCount }
	}

	init(
		ttl: TimeInterval = defaultTTL,
		maxEntries: Int = defaultMaxEntries,
		maxTotalBytes: Int = defaultMaxTotalBytes,
		maxEntryBytes: Int = defaultMaxEntryBytes,
		now: @escaping () -> Date = { .now }
	) {
		self.ttl = ttl
		self.maxEntries = maxEntries
		self.maxTotalBytes = maxTotalBytes
		self.maxEntryBytes = maxEntryBytes
		self.now = now
	}

	func store(tabID: UUID, url: String, snapshot: String) {
		pruneExpired()
		removeEntry(for: tabID)
		let bytes = snapshot.utf8.count
		guard bytes <= maxEntryBytes else {
			rescheduleGC()
			return
		}
		entries[tabID] = Entry(url: url, snapshot: snapshot, byteCount: bytes, capturedAt: now())
		order.append(tabID)
		while entries.count > maxEntries || totalBytes > maxTotalBytes, let oldest = order.first {
			removeEntry(for: oldest)
		}
		rescheduleGC()
	}

	enum Delta: Equatable, Sendable {
		case unchanged
		case diff(String)
		case full(String)
	}

	func snapshot(for tabID: UUID, matchingURL url: String?) -> String? {
		pruneExpired()
		guard let url, let entry = entries[tabID], entry.url == url else { return nil }
		return entry.snapshot
	}

	func recordAndDiff(tabID: UUID, url: String?, snapshot: String) -> Delta {
		let baseline = self.snapshot(for: tabID, matchingURL: url)
		if let url {
			store(tabID: tabID, url: url, snapshot: snapshot)
		} else {
			invalidate(tabID: tabID)
		}
		if baseline == snapshot {
			return .unchanged
		}
		if let baseline, let diff = MCPSnapshotDiff.unified(from: baseline, to: snapshot), diff.utf8.count * 2 < snapshot.utf8.count {
			return .diff(diff)
		}
		return .full(snapshot)
	}

	func invalidate(tabID: UUID) {
		guard entries[tabID] != nil else { return }
		removeEntry(for: tabID)
		rescheduleGC()
	}

	func invalidateIfURLChanged(tabID: UUID, newURL: URL?) {
		guard let entry = entries[tabID], entry.url != newURL?.absoluteString else { return }
		invalidate(tabID: tabID)
	}

	func clearAll() {
		entries.removeAll()
		order.removeAll()
		gcTask?.cancel()
		gcTask = nil
	}

	func pruneExpired() {
		let current = now()
		var removedAny = false
		while let oldest = order.first, let entry = entries[oldest], current.timeIntervalSince(entry.capturedAt) >= ttl {
			removeEntry(for: oldest)
			removedAny = true
		}
		if removedAny {
			rescheduleGC()
		}
	}

	private func removeEntry(for tabID: UUID) {
		if entries.removeValue(forKey: tabID) != nil {
			order.removeAll { $0 == tabID }
		}
	}

	private func rescheduleGC() {
		gcTask?.cancel()
		gcTask = nil
		guard let oldestID = order.first, let oldest = entries[oldestID] else { return }
		let delay = max(0.01, ttl - now().timeIntervalSince(oldest.capturedAt))
		gcTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .seconds(delay))
			guard !Task.isCancelled, let self else { return }
			self.gcTask = nil
			self.pruneExpired()
			if self.gcTask == nil, !self.entries.isEmpty {
				self.rescheduleGC()
			}
		}
	}
}

enum MCPSnapshotDiff {
	private enum Edit { case same(Substring), remove(Substring), insert(Substring) }

	static func unified(from old: String, to new: String, context: Int = 2) -> String? {
		guard old != new else { return nil }
		let oldLines = old.split(separator: "\n", omittingEmptySubsequences: false)
		let newLines = new.split(separator: "\n", omittingEmptySubsequences: false)
		let diff = newLines.difference(from: oldLines)

		var removed = Set<Int>()
		var inserted = Set<Int>()
		for change in diff {
			switch change {
				case let .remove(offset, _, _): removed.insert(offset)
				case let .insert(offset, _, _): inserted.insert(offset)
			}
		}

		var edits: [Edit] = []
		edits.reserveCapacity(oldLines.count + inserted.count)
		var (oi, ni) = (0, 0)
		while oi < oldLines.count || ni < newLines.count {
			if oi < oldLines.count, removed.contains(oi) {
				edits.append(.remove(oldLines[oi])); oi += 1
			} else if ni < newLines.count, inserted.contains(ni) {
				edits.append(.insert(newLines[ni])); ni += 1
			} else {
				edits.append(.same(oldLines[oi])); oi += 1; ni += 1
			}
		}

		var hunks: [ClosedRange<Int>] = []
		for (i, edit) in edits.enumerated() {
			if case .same = edit {
				continue
			}
			let lo = max(0, i - context)
			let hi = min(edits.count - 1, i + context)
			if let last = hunks.last, lo <= last.upperBound + 1 {
				hunks[hunks.count - 1] = last.lowerBound...max(last.upperBound, hi)
			} else {
				hunks.append(lo...hi)
			}
		}
		guard !hunks.isEmpty else { return nil }

		var out: [String] = []
		var (oldLine, newLine, cursor) = (1, 1, 0)
		for hunk in hunks {
			while cursor < hunk.lowerBound {
				switch edits[cursor] {
					case .same: oldLine += 1; newLine += 1
					case .remove: oldLine += 1
					case .insert: newLine += 1
				}
				cursor += 1
			}
			let (oldStart, newStart) = (oldLine, newLine)
			var (oldCount, newCount) = (0, 0)
			var body: [String] = []
			while cursor <= hunk.upperBound {
				switch edits[cursor] {
					case let .same(line): body.append(" \(line)"); oldCount += 1; newCount += 1; oldLine += 1; newLine += 1
					case let .remove(line): body.append("-\(line)"); oldCount += 1; oldLine += 1
					case let .insert(line): body.append("+\(line)"); newCount += 1; newLine += 1
				}
				cursor += 1
			}
			out.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@")
			out.append(contentsOf: body)
		}
		return out.joined(separator: "\n")
	}
}
