(() => {
  if (location.origin !== "https://__CWS_HOST__" || window.chrome) return;
  const handler = window.webkit?.messageHandlers?.__HANDLER_NAME__;
  if (!handler) return;
  const call = (p) => handler.postMessage(p);
  const listeners = { onInstalled: [], onUninstalled: [] };
  const event = (k) => ({
    addListener(fn) { if (typeof fn === "function") listeners[k].push(fn); },
    removeListener(fn) { listeners[k] = listeners[k].filter((f) => f !== fn); },
  });
  const emit = (k, a) => listeners[k].forEach((fn) => fn(a));
  const runtime = { lastError: undefined };
  const finish = (cb, err, ...args) => {
    runtime.lastError = err ? { message: String(err) } : undefined;
    try { if (typeof cb === "function") cb(...args); } finally { runtime.lastError = undefined; }
  };
  const isUnsupported = (raw) => { try { const m = raw ? JSON.parse(raw) : null; return Boolean(m && (m.theme || m.app)); } catch { return false; } };
  Object.defineProperty(window, "chrome", {
    value: {
      runtime,
      webstorePrivate: {
        isInIncognitoMode(cb) { finish(cb, null, false); },
        getFullChromeVersion(cb) { finish(cb, null, { version_number: "__CHROME_VERSION__" }); },
        getExtensionStatus(id, manifest, cb) {
          if (isUnsupported(manifest)) { finish(cb, null, "blocklisted"); return; }
          const key = String(id ?? "").toLowerCase();
          call({ op: "list" }).then(
            (items) => { const f = Array.isArray(items) && items.find((x) => x.id === key); finish(cb, null, f ? (f.enabled ? "enabled" : "disabled") : "installable"); },
            () => finish(cb, null, "installable")
          );
        },
        beginInstallWithManifest3(details, cb) {
          if (isUnsupported(details?.manifest)) { finish(cb, "Only browser extensions are supported in Mosaic.", "unsupported_extension_type"); return; }
          call({ op: "install", id: details?.id ?? "", name: details?.localizedName ?? "" }).then(
            (r) => finish(cb, r?.error, r?.result ?? "install_error"),
            (e) => finish(cb, e?.message || "Install failed.", "install_error")
          );
        },
        completeInstall(id, cb) { emit("onInstalled", { id, enabled: true }); finish(cb, null); },
      },
      management: {
        getAll(cb) { call({ op: "list" }).then((items) => finish(cb, null, Array.isArray(items) ? items : []), () => finish(cb, null, [])); },
        uninstall(id, opts, cb) {
          const done = typeof opts === "function" ? opts : cb;
          call({ op: "uninstall", id: id ?? "" }).then(
            (r) => { if (!r?.error) emit("onUninstalled", id); finish(done, r?.error); },
            (e) => finish(done, e?.message || "Uninstall failed.")
          );
        },
        onInstalled: event("onInstalled"),
        onUninstalled: event("onUninstalled"),
      },
    },
  });
  const relabel = () => {
    for (const btn of document.querySelectorAll('[jscontroller="ri2s0b"] button')) {
      const w = document.createTreeWalker(btn, NodeFilter.SHOW_TEXT);
      for (let n; (n = w.nextNode()); ) { if (n.nodeValue?.includes("Chrome")) n.nodeValue = n.nodeValue.replaceAll("Chrome", "Mosaic"); }
    }
  };
  let relabelScheduled = false;
  const scheduleRelabel = (mutations) => {
    if (relabelScheduled) return;
    let relevant = false;
    for (const m of mutations) {
      if (m.type === "characterData") {
        if (m.target?.nodeValue?.includes("Chrome")) { relevant = true; break; }
      } else if (m.addedNodes?.length) {
        for (const n of m.addedNodes) { if (n.nodeType === 1 || n.nodeValue?.includes("Chrome")) { relevant = true; break; } }
        if (relevant) break;
      }
    }
    if (!relevant) return;
    relabelScheduled = true;
    queueMicrotask(() => { relabelScheduled = false; relabel(); });
  };
  const mount = () => {
    const s = document.createElement("style");
    s.textContent = '.gSrP5d:has(button[jslog^="276336;"]){display:none!important}';
    (document.head || document.documentElement).appendChild(s);
    relabel();
    new MutationObserver(scheduleRelabel).observe(document.body || document.documentElement, { childList: true, subtree: true, characterData: true });
  };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", mount, { once: true }); else mount();
})();
