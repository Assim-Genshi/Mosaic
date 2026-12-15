  if (typeof location === 'undefined' || location.protocol !== SCHEME + ':') return;
  if (globalThis.__mosaicExtFrameRelayInstalled) return;
  globalThis.__mosaicExtFrameRelayInstalled = true;
  const targets = [globalThis.browser, globalThis.chrome].filter(
    (ns, i, a) => ns && typeof ns === 'object' && a.indexOf(ns) === i
  );
  const runtime = targets[0]?.runtime;
  if (!runtime || typeof runtime.sendMessage !== 'function') return;
  const pinned = [];
  try { Object.defineProperty(globalThis, '__mosaicExtFrameRelayPinned', { value: pinned }); } catch {}
  const noopEvent = Object.freeze({
    addListener() {},
    removeListener() {},
    hasListener() { return false; },
    hasListeners() { return false; },
  });
  const relayCall = (api, method, rawArgs) => {
    const args = Array.from(rawArgs);
    const cb = typeof args[args.length - 1] === 'function' ? args.pop() : null;
    const promise = Promise.resolve()
      .then(() => runtime.sendMessage({ __mosaicExtRelay: 1, api, method, args }))
      .then(res => {
        if (res && typeof res === 'object' && res.ok === true) return res.value;
        const msg = res && typeof res === 'object' && typeof res.error === 'string'
          ? res.error
          : `${api}.${method} is unavailable in embedded extension frames.`;
        throw new Error(msg);
      });
    if (cb) {
      promise.then(value => cb(value), () => cb(undefined));
      return;
    }
    return promise;
  };
  const defineProp = (obj, key, value) => {
    try {
      Object.defineProperty(obj, key, { value, writable: true, configurable: true, enumerable: true });
      if (obj[key] === value) return true;
    } catch {}
    try { obj[key] = value; return obj[key] === value; } catch { return false; }
  };
  const patchTarget = (apiName, existing) => {
    pinned.push(existing);
    const keys = new Set(Object.getOwnPropertyNames(existing));
    if (apiName === 'cookies') keys.add('onChanged');
    if (apiName === 'declarativeNetRequest') keys.add('onRuleMatchedDebug');
    const proto = Object.getPrototypeOf(existing);
    if (proto && proto !== Object.prototype) {
      for (const k of Object.getOwnPropertyNames(proto)) keys.add(k);
    }
    for (const prop of keys) {
      if (prop === 'constructor') continue;
      let value;
      try { value = existing[prop]; } catch { continue; }
      if (typeof value === 'function') {
        const fn = (...args) => relayCall(apiName, prop, args);
        if (!defineProp(existing, prop, fn) && proto) defineProp(proto, prop, fn);
      } else if (prop.startsWith('on') && value && typeof value === 'object' && typeof value.addListener === 'function') {
        pinned.push(value);
        if (!defineProp(existing, prop, noopEvent)) {
          for (const m of ['addListener', 'removeListener', 'hasListener', 'hasListeners']) {
            defineProp(value, m, noopEvent[m]);
          }
        }
      }
    }
  };
  for (const ns of targets) {
    for (const apiName of ['declarativeNetRequest', 'cookies']) {
      const existing = ns[apiName];
      if (!existing || typeof existing !== 'object') continue;
      patchTarget(apiName, existing);
    }
  }
