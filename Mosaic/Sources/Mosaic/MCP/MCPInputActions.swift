import MCP
import AppKit
import WebKit
import WebKitSPI
import Foundation
import UniformTypeIdentifiers

enum MCPDragEndpoint {
	case node(String)
	case point(CGPoint)
}

struct MCPKeySpec {
	let characters: String
	let charactersIgnoringModifiers: String
	let keyCode: UInt16
	let modifiers: NSEvent.ModifierFlags

	private static func fn(_ scalar: Int, _ code: UInt16, _ mods: NSEvent.ModifierFlags = [.function]) -> (String, UInt16, NSEvent.ModifierFlags) {
		(String(UnicodeScalar(scalar)!), code, mods)
	}

	private static let arrowMods: NSEvent.ModifierFlags = [.numericPad, .function]
	private static let namedKeys: [String: (String, UInt16, NSEvent.ModifierFlags)] = [
		"enter": ("\r", 36, []), "return": ("\r", 36, []), "tab": ("\t", 48, []),
		"escape": ("\u{1b}", 53, []), "esc": ("\u{1b}", 53, []), "backspace": ("\u{7f}", 51, []), "space": (" ", 49, []),
		"delete": fn(NSDeleteFunctionKey, 117), "forwarddelete": fn(NSDeleteFunctionKey, 117),
		"arrowup": fn(NSUpArrowFunctionKey, 126, arrowMods), "up": fn(NSUpArrowFunctionKey, 126, arrowMods),
		"arrowdown": fn(NSDownArrowFunctionKey, 125, arrowMods), "down": fn(NSDownArrowFunctionKey, 125, arrowMods),
		"arrowleft": fn(NSLeftArrowFunctionKey, 123, arrowMods), "left": fn(NSLeftArrowFunctionKey, 123, arrowMods),
		"arrowright": fn(NSRightArrowFunctionKey, 124, arrowMods), "right": fn(NSRightArrowFunctionKey, 124, arrowMods),
		"home": fn(NSHomeFunctionKey, 115), "end": fn(NSEndFunctionKey, 119),
		"pageup": fn(NSPageUpFunctionKey, 116), "pagedown": fn(NSPageDownFunctionKey, 121),
		"f1": fn(NSF1FunctionKey, 122), "f2": fn(NSF2FunctionKey, 120), "f3": fn(NSF3FunctionKey, 99),
		"f4": fn(NSF4FunctionKey, 118), "f5": fn(NSF5FunctionKey, 96), "f6": fn(NSF6FunctionKey, 97),
		"f7": fn(NSF7FunctionKey, 98), "f8": fn(NSF8FunctionKey, 100), "f9": fn(NSF9FunctionKey, 101),
		"f10": fn(NSF10FunctionKey, 109), "f11": fn(NSF11FunctionKey, 103), "f12": fn(NSF12FunctionKey, 111),
	]

	private static let asciiKeyCodes: [Character: UInt16] = [
		"a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
		"b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
		"1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
		"-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
		"l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
		"m": 46, ".": 47, "`": 50, " ": 49,
		"!": 18, "@": 19, "#": 20, "$": 21, "^": 22, "%": 23, "+": 24, "(": 25, "&": 26,
		"_": 27, "*": 28, ")": 29, "}": 30, "{": 33, "\"": 39, ":": 41, "|": 42, "<": 43,
		"?": 44, ">": 47, "~": 50,
	]

	static func parse(_ raw: String) throws -> MCPKeySpec {
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty || raw == " " else { throw MCPToolError(message: "missing key") }

		let parts: [String]
		if raw.count == 1 {
			parts = [raw]
		} else if trimmed.hasSuffix("++") {
			let prefix = String(trimmed.dropLast(2))
			parts = (prefix.isEmpty ? [] : prefix.split(separator: "+", omittingEmptySubsequences: false).map(String.init)) + ["+"]
		} else {
			parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
		}

		guard let rawKey = parts.last, !rawKey.isEmpty else { throw MCPToolError(message: "invalid key: \(raw)") }
		var mods: NSEvent.ModifierFlags = []
		for token in parts.dropLast() {
			switch token.trimmingCharacters(in: .whitespaces).lowercased() {
				case "cmd", "command", "meta", "super": mods.insert(.command)
				case "ctrl", "control": mods.insert(.control)
				case "alt", "opt", "option": mods.insert(.option)
				case "shift": mods.insert(.shift)
				default: throw MCPToolError(message: "unknown modifier '\(token)' in key '\(raw)'")
			}
		}

		let keyToken = rawKey == " " ? " " : rawKey.trimmingCharacters(in: .whitespaces)
		if let (chars, code, extraMods) = namedKeys[keyToken.lowercased()] {
			let effectiveChars = (keyToken.lowercased() == "tab" && mods.contains(.shift)) ? "\u{19}" : chars
			return MCPKeySpec(characters: effectiveChars, charactersIgnoringModifiers: chars, keyCode: code, modifiers: mods.union(extraMods))
		}

		guard keyToken.count == 1, let ch = keyToken.first else {
			throw MCPToolError(message: "unsupported key '\(keyToken)'")
		}
		let lower = Character(String(ch).lowercased())
		if ch.isUppercase {
			mods.insert(.shift)
		}
		let unmod = ch.isLetter ? String(lower) : String(ch)
		let chars = (ch.isLetter && mods.contains(.shift)) ? String(ch).uppercased() : String(ch)
		return MCPKeySpec(characters: chars, charactersIgnoringModifiers: unmod, keyCode: asciiKeyCodes[lower] ?? asciiKeyCodes[ch] ?? 0, modifiers: mods)
	}
}

extension WKWebView {
	func callNodeJS(_ body: String, nodeID: String, arguments: [String: Any] = [:]) async throws -> Value {
		let (value, errorMessage): (Value?, String?) = await withCheckedContinuation { cont in
			callAsyncJavaScript(body, nodeIdentifier: nodeID, arguments: arguments) { raw, err in
				cont.resume(returning: (raw.map(Value.fromAny), err))
			}
		}
		if let errorMessage {
			throw MCPToolError(message: errorMessage)
		}
		return value ?? .null
	}

	func nativeClick(nodeID: String? = nil, location: CGPoint? = nil) async throws {
		let (err, _) = await performInteraction(
			.click, nodeIdentifier: nodeID, location: location.map { NSValue(point: $0) },
			text: nil, replaceAll: false, scrollDelta: .zero
		)
		if let err {
			throw MCPToolError(message: err)
		}
	}

	func scrollNodeIntoView(nodeID: String) async throws -> String {
		_ = try await callNodeJS("el.scrollIntoView({ block: 'center', inline: 'center' });", nodeID: nodeID)
		return "Scrolled element into view"
	}

	func pressKey(_ key: String, nodeID: String?) async throws -> String {
		let spec = try MCPKeySpec.parse(key)
		if let nodeID {
			_ = try await callNodeJS("el.scrollIntoView({ block: 'nearest', inline: 'nearest' }); el.focus();", nodeID: nodeID)
		}
		let now = ProcessInfo.processInfo.systemUptime
		let winNum = window?.windowNumber ?? 0
		func makeEvent(_ type: NSEvent.EventType, dt: TimeInterval) -> NSEvent? {
			NSEvent.keyEvent(
				with: type, location: .zero, modifierFlags: spec.modifiers, timestamp: now + dt, windowNumber: winNum,
				context: nil, characters: spec.characters, charactersIgnoringModifiers: spec.charactersIgnoringModifiers,
				isARepeat: false, keyCode: spec.keyCode
			)
		}
		guard let down = makeEvent(.keyDown, dt: 0), let up = makeEvent(.keyUp, dt: 0.01) else {
			throw MCPToolError(message: "failed to construct key event for '\(key)'")
		}
		keyDown(with: down)
		keyUp(with: up)
		await waitForPendingKeyEvents()
		return "Pressed \(key)"
	}

	func chooseOption(_ option: String, nodeID: String) async throws -> String {
		let obj = try (await callNodeJS(Self.chooseNativeOrInspectJS, nodeID: nodeID, arguments: ["option": option])).objectValue ?? [:]
		switch obj["kind"]?.stringValue {
			case "chosen":
				return "Selected \"\(obj["label"]?.stringValue ?? option)\""
			case "notFound":
				let available = obj["available"]?.arrayValue?.compactMap(\.stringValue) ?? []
				throw MCPToolError(message: Self.optionNotFoundMessage(option, available: available))
			case "custom":
				let alreadyOpen = obj["alreadyOpen"]?.boolValue ?? false
				if !alreadyOpen {
					try await nativeClick(nodeID: nodeID)
					await waitForNextPresentationUpdate()
					try? await Task.sleep(for: .milliseconds(80))
				}
				let found: Value
				if let nodeResult = try? await callNodeJS(Self.findCustomOptionJS, nodeID: nodeID, arguments: ["option": option]) {
					found = nodeResult
				} else {
					guard isInteractivePage else { throw MCPToolError(message: "page is unavailable") }
					found = try Value.fromAny(await callAsyncJavaScript(Self.findCustomOptionJS, arguments: ["option": option], in: nil, contentWorld: .page))
				}
				let foundObj = found.objectValue ?? [:]
				if foundObj["kind"]?.stringValue == "click",
				   let x = foundObj["x"].flatMap({ Double($0) }),
				   let y = foundObj["y"].flatMap({ Double($0) })
				{
					try await nativeClick(location: CGPoint(x: x, y: y))
					return "Selected \"\(foundObj["label"]?.stringValue ?? option)\""
				}
				if !alreadyOpen {
					_ = try? await pressKey("Escape", nodeID: nil)
				}
				let available = foundObj["available"]?.arrayValue?.compactMap(\.stringValue) ?? []
				throw MCPToolError(message: Self.optionNotFoundMessage(option, available: available))
			default:
				throw MCPToolError(message: "unable to choose option on element \(nodeID)")
		}
	}

	func uploadFile(at fileURL: URL, nodeID: String) async throws -> String {
		let delegate = navigationDelegate as? MosaicWebViewDelegate
		var intercepted = false
		var onPanelOpened: (@MainActor () -> Void)?
		let previousInterceptor = delegate?.onInterceptOpenPanel
		delegate?.onInterceptOpenPanel = { _ in
			guard !intercepted else { return nil }
			intercepted = true
			onPanelOpened?()
			return [fileURL]
		}
		defer {
			onPanelOpened = nil
			delegate?.onInterceptOpenPanel = previousInterceptor
		}

		let clickError: (any Swift.Error)?
		do {
			try await nativeClick(nodeID: nodeID)
			clickError = nil
		} catch {
			clickError = error
		}

		if clickError == nil, delegate != nil, !intercepted {
			await CallbackRace<Void>().run(timeout: .milliseconds(150), fallback: ()) { finish in
				onPanelOpened = { finish(()) }
				return { onPanelOpened = nil }
			}
		}

		if intercepted {
			await waitForNextPresentationUpdate()
			return "Uploaded \(fileURL.lastPathComponent)"
		}

		let payload: (base64: String, mime: String, lastModified: Double) = try await Task.detached(priority: .userInitiated) {
			let data = try Data(contentsOf: fileURL)
			let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
			let mtime = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path(percentEncoded: false))[.modificationDate] as? Date) ?? .now).timeIntervalSince1970 * 1000
			return (data.base64EncodedString(), mime, mtime)
		}.value

		do {
			_ = try await callNodeJS(
				Self.dropOrAssignFileJS,
				nodeID: nodeID,
				arguments: [
					"name": fileURL.lastPathComponent,
					"mime": payload.mime,
					"base64": payload.base64,
					"lastModified": payload.lastModified,
				]
			)
		} catch {
			throw clickError ?? error
		}
		return "Uploaded \(fileURL.lastPathComponent)"
	}

	func drag(from: MCPDragEndpoint, to: MCPDragEndpoint) async throws -> String {
		var (startPoint, isHTML5Draggable) = try await resolveDragEndpoint(from, checkDraggable: true, scrollIntoView: true)
		let (endPoint, _) = try await resolveDragEndpoint(to, checkDraggable: false, scrollIntoView: true)
		if case .node = from, case .node = to {
			(startPoint, isHTML5Draggable) = try await resolveDragEndpoint(from, checkDraggable: true, scrollIntoView: false)
		}

		if isHTML5Draggable {
			guard isInteractivePage else { throw MCPToolError(message: "page is unavailable") }
			let raw = try await callAsyncJavaScript(
				Self.html5DragJS,
				arguments: ["x1": startPoint.x, "y1": startPoint.y, "x2": endPoint.x, "y2": endPoint.y],
				in: nil, contentWorld: .page
			)
			if let err = Value.fromAny(raw).objectValue?["error"]?.stringValue {
				throw MCPToolError(message: err)
			}
		} else {
			let p1 = windowPoint(forViewportPoint: startPoint)
			let p2 = windowPoint(forViewportPoint: endPoint)
			let winNum = window?.windowNumber ?? 0
			func makeMouse(_ type: NSEvent.EventType, at pt: NSPoint, number: Int, clicks: Int = 0, pressure: Float = 1) -> NSEvent? {
				NSEvent.mouseEvent(
					with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
					windowNumber: winNum, context: nil, eventNumber: number, clickCount: clicks, pressure: pressure
				)
			}
			if let down = makeMouse(.leftMouseDown, at: p1, number: 1, clicks: 1) {
				mouseDown(with: down)
			}
			let steps = 8
			for step in 1...steps {
				let frac = CGFloat(step) / CGFloat(steps)
				let pt = NSPoint(x: p1.x + (p2.x - p1.x) * frac, y: p1.y + (p2.y - p1.y) * frac)
				try? await Task.sleep(for: .milliseconds(8))
				if let dragged = makeMouse(.leftMouseDragged, at: pt, number: 1 + step) {
					mouseDragged(with: dragged)
				}
			}
			if let up = makeMouse(.leftMouseUp, at: p2, number: 2 + steps, clicks: 1, pressure: 0) {
				mouseUp(with: up)
			}
			await waitForPendingMouseEvents()
		}
		return "Dragged from (\(Int(startPoint.x.rounded())), \(Int(startPoint.y.rounded()))) to (\(Int(endPoint.x.rounded())), \(Int(endPoint.y.rounded())))"
	}

	private func resolveDragEndpoint(
		_ endpoint: MCPDragEndpoint,
		checkDraggable: Bool,
		scrollIntoView: Bool
	) async throws -> (CGPoint, Bool) {
		switch endpoint {
			case let .node(nodeID):
				let obj = try (await callNodeJS(Self.resolveNodePointJS, nodeID: nodeID, arguments: ["scroll": scrollIntoView])).objectValue ?? [:]
				guard let x = obj["x"].flatMap({ Double($0) }), let y = obj["y"].flatMap({ Double($0) }),
				      (obj["visible"]?.boolValue ?? true) else { throw MCPToolError(message: "element \(nodeID) is not visible") }
				return (CGPoint(x: x, y: y), checkDraggable && (obj["draggable"]?.boolValue ?? false))
			case let .point(pt):
				guard checkDraggable, isInteractivePage else { return (pt, false) }
				let raw = try? await callAsyncJavaScript(Self.pointDraggableJS, arguments: ["x": pt.x, "y": pt.y], in: nil, contentWorld: .page)
				return (pt, Value.fromAny(raw).boolValue ?? false)
		}
	}

	private func windowPoint(forViewportPoint point: CGPoint) -> NSPoint {
		window != nil ? convert(NSPoint(x: point.x, y: point.y), to: nil) : NSPoint(x: point.x, y: bounds.height - point.y)
	}

	private static func optionNotFoundMessage(_ option: String, available: [String]) -> String {
		guard !available.isEmpty else { return "option '\(option)' not found (no visible options)" }
		return "option '\(option)' not found. Available options: \(available.prefix(20).joined(separator: ", "))"
	}

	private static let viewportCenterJS = """
	const viewportCenter = node => {
		const r = node.getBoundingClientRect();
		let ox = 0, oy = 0;
		try { if (window !== window.top && window.frameElement) { const fr = window.frameElement.getBoundingClientRect(); ox = fr.left; oy = fr.top; } } catch {}
		return { x: ox + r.left + r.width / 2, y: oy + r.top + r.height / 2, visible: r.width > 0 || r.height > 0 };
	};
	"""

	private static let chooseNativeOrInspectJS = """
	const q = String(option).trim(), qLow = q.toLowerCase();
	if (el.tagName === 'SELECT') {
		const opts = Array.from(el.options).filter(o => !o.disabled);
		const match = opts.find(o => o.value === option || o.value === q)
			|| opts.find(o => o.label.trim() === q || o.textContent.trim() === q)
			|| opts.find(o => o.value.toLowerCase() === qLow || o.label.trim().toLowerCase() === qLow || o.textContent.trim().toLowerCase() === qLow);
		if (!match) return { kind: 'notFound', available: opts.map(o => o.textContent.trim() || o.value) };
		if (el.multiple) {
			match.selected = true;
		} else {
			const setter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value')?.set;
			if (setter) setter.call(el, match.value); else el.value = match.value;
		}
		el.dispatchEvent(new Event('input', { bubbles: true }));
		el.dispatchEvent(new Event('change', { bubbles: true }));
		return { kind: 'chosen', label: match.textContent.trim() || match.value };
	}
	const role = (el.getAttribute('role') || '').toLowerCase();
	return { kind: 'custom', alreadyOpen: role === 'listbox' || role === 'menu' || el.getAttribute('aria-expanded') === 'true' };
	"""

	private static let findCustomOptionJS = viewportCenterJS + """
	const q = String(option).trim(), qLow = q.toLowerCase();
	const isVisible = node => {
		if (!node || node.getAttribute?.('aria-disabled') === 'true' || node.disabled) return false;
		const st = getComputedStyle(node);
		if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') return false;
		const r = node.getBoundingClientRect();
		return r.width > 0 && r.height > 0;
	};
	const semanticSel = '[role="option"],[role="menuitem"],[role="menuitemradio"],[data-radix-collection-item]';
	const seen = new Set(), items = [];
	const pushFrom = (root, sel) => {
		if (!root) return;
		for (const n of root.querySelectorAll(sel)) {
			if (!seen.has(n) && isVisible(n)) { seen.add(n); items.push(n); }
		}
	};
	const roots = [], anchor = typeof el !== 'undefined' ? el : null;
	if (anchor) {
		const rootNode = anchor.getRootNode?.() || document;
		for (const attr of ['aria-controls', 'aria-owns']) {
			for (const id of (anchor.getAttribute(attr) || '').split(/\\s+/).filter(Boolean)) {
				const target = rootNode.getElementById?.(id) || document.getElementById(id);
				if (target) roots.push(target);
			}
		}
		if (rootNode !== document) {
			for (const box of rootNode.querySelectorAll?.('[role="listbox"],[role="menu"]') || []) if (isVisible(box)) roots.push(box);
		}
	}
	for (const box of document.querySelectorAll('[role="listbox"],[role="menu"]')) if (isVisible(box)) roots.push(box);
	for (const r of roots) pushFrom(r, semanticSel);
	if (items.length === 0) for (const r of roots) pushFrom(r, '[data-value],li,button');
	if (items.length === 0) pushFrom(document, semanticSel);
	if (items.length === 0 && anchor) pushFrom(anchor, semanticSel + ',[data-value],li');
	if (items.length === 0 && anchor?.parentElement) {
		for (const n of anchor.parentElement.querySelectorAll('[data-value],li,button')) {
			if (n !== anchor && !anchor.contains(n) && !seen.has(n) && isVisible(n)) { seen.add(n); items.push(n); }
		}
	}
	const labelOf = n => (n.getAttribute('aria-label') || n.textContent || '').trim();
	const valOf = n => n.getAttribute('data-value') || '';
	const match = items.find(n => valOf(n) === option || valOf(n) === q)
		|| items.find(n => labelOf(n) === q)
		|| items.find(n => valOf(n).toLowerCase() === qLow || labelOf(n).toLowerCase() === qLow);
	if (!match) return { kind: 'notFound', available: items.map(n => labelOf(n) || valOf(n)).filter(Boolean) };
	match.scrollIntoView({ block: 'nearest', inline: 'nearest' });
	return { kind: 'click', ...viewportCenter(match), label: labelOf(match) || valOf(match) };
	"""

	private static let resolveNodePointJS = viewportCenterJS + """
	if (scroll) el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
	return { ...viewportCenter(el), draggable: Boolean(el.closest('[draggable="true"]')) };
	"""

	private static let deepElementAtJS = """
	const deepElementAt = (x, y) => {
		let cur = document.elementFromPoint(x, y);
		while (cur && cur.shadowRoot) {
			const next = cur.shadowRoot.elementFromPoint(x, y);
			if (!next || next === cur) break;
			cur = next;
		}
		return cur;
	};
	"""

	private static let pointDraggableJS = deepElementAtJS + "\nreturn Boolean(deepElementAt(x, y)?.closest('[draggable=\"true\"]'));"

	private static let dropOrAssignFileJS = """
	const bytes = Uint8Array.fromBase64(base64);
	const file = new File([bytes], name, { type: mime, lastModified });
	const dt = new DataTransfer();
	dt.items.add(file);
	if (el.tagName === 'INPUT' && el.type === 'file') {
		el.files = dt.files;
		el.dispatchEvent(new Event('input', { bubbles: true }));
		el.dispatchEvent(new Event('change', { bubbles: true }));
		return 'input';
	}
	const r = el.getBoundingClientRect();
	const x = r.left + r.width / 2, y = r.top + r.height / 2;
	const mk = type => new DragEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, dataTransfer: dt });
	el.dispatchEvent(mk('dragenter'));
	el.dispatchEvent(mk('dragover'));
	el.dispatchEvent(mk('drop'));
	return 'drop';
	"""

	private static let html5DragJS = deepElementAtJS + """
	const hitSrc = deepElementAt(x1, y1);
	const src = hitSrc?.closest('[draggable="true"]') || hitSrc;
	const dst = deepElementAt(x2, y2);
	if (!src || !dst) return { error: 'drag source or target element not found at coordinates' };
	const dt = new DataTransfer();
	const mk = (type, x, y) => new DragEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, dataTransfer: dt });
	src.dispatchEvent(mk('dragstart', x1, y1));
	dst.dispatchEvent(mk('dragenter', x2, y2));
	dst.dispatchEvent(mk('dragover', x2, y2));
	dst.dispatchEvent(mk('drop', x2, y2));
	src.dispatchEvent(mk('dragend', x2, y2));
	return { ok: true };
	"""
}
