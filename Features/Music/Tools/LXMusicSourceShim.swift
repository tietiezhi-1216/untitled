let lxMusicSourceShim = #"""
(function (post, utility, clock, scriptInfo) {
  'use strict';
  const parse = JSON.parse, stringify = JSON.stringify;
  const from = Array.from, keys = Object.keys, isArray = Array.isArray;
  const resolved = Promise.resolve.bind(Promise);
  const defer = (callback) => resolved().then(callback);
  const maxBuffer = 262144;
  const maxURL = 8192;
  const eventNames = Object.freeze({ inited: 'inited', request: 'request', updateAlert: 'updateAlert' });
  const sources = ['kw', 'kg', 'tx', 'wy', 'mg'];
  const qualities = ['128k', '320k', 'flac', 'flac24bit'];
  const requests = new Map();
  const timers = new Map();
  let nextID = 0, requestBudget = 0;
  let capabilities, handler, operation, ready = false, finished = false;
  let pendingResolves = [];

  function emit(kind, value = {}) { post(stringify({ kind, ...value })); }
  function finish(kind, value) {
    if (finished) return;
    finished = true;
    emit(kind, value);
  }
  function fail(code) { finish('error', { code }); }

  function scriptMeta() {
    return {
      name: scriptInfo.name || '',
      version: scriptInfo.version || '',
      author: scriptInfo.author || '',
      description: scriptInfo.description || '',
      homepage: scriptInfo.homepage || '',
    };
  }

  function runResolve(task) {
    if (finished) return;
    const rid = task.resolveID;
    if (!capabilities[task.platform]?.includes(task.quality)) {
      emit('resolveError', { resolveID: rid, code: 'unsupported' });
      return;
    }
    requestBudget = 0;
    try {
      const result = handler({
        source: task.platform,
        action: 'musicUrl',
        info: { type: task.quality, musicInfo: parse(task.musicInfo) },
      });
      resolved(result).then(url => {
        if (finished) return;
        if (typeof url !== 'string' || !url.length || url.length > maxURL) {
          emit('resolveError', { resolveID: rid, code: 'badURL' });
          return;
        }
        emit('url', { resolveID: rid, url });
      }, () => {
        if (!finished) emit('resolveError', { resolveID: rid, code: 'playback' });
      });
    } catch (_) {
      emit('resolveError', { resolveID: rid, code: 'playback' });
    }
  }

  function maybeReady() {
    if (finished || ready || !operation || !capabilities || !handler) return;
    if (!keys(capabilities).length) return fail('noPlayback');
    ready = true;
    if (operation.operation === 'inspect') {
      return finish('capabilities', { platforms: capabilities, meta: scriptMeta() });
    }
    if (operation.operation === 'resolve') {
      runResolve({
        resolveID: 0,
        platform: operation.platform,
        quality: operation.quality,
        musicInfo: operation.musicInfo,
      });
      return;
    }
    emit('capabilities', { platforms: capabilities, meta: scriptMeta() });
    const queued = pendingResolves;
    pendingResolves = [];
    for (const task of queued) runResolve(task);
  }

  function on(event, callback) {
    if (event !== eventNames.request || typeof callback !== 'function' || handler) {
      throw new TypeError('Invalid LX request listener');
    }
    handler = callback;
    defer(maybeReady);
  }

  function send(event, info) {
    if (event === eventNames.updateAlert) return;
    if (event !== eventNames.inited || capabilities) throw new TypeError('Invalid LX event');
    const declared = Object.create(null);
    for (const source of sources) {
      const entry = info?.sources?.[source];
      if (entry?.type !== 'music' || !isArray(entry.actions) || !entry.actions.includes('musicUrl') ||
          !isArray(entry.qualitys)) continue;
      const supported = qualities.filter(quality => entry.qualitys.includes(quality));
      if (supported.length) declared[source] = supported;
    }
    capabilities = declared;
    defer(maybeReady);
  }

  function request(url, options, callback) {
    if (typeof options === 'function') { callback = options; options = {}; }
    if (typeof callback !== 'function') throw new TypeError('LX request callback is required');
    let active = true;
    let id;
    const cancel = () => {
      active = false;
      if (requests.delete(id)) emit('cancel', { id });
    };
    const reject = () => defer(() => {
      if (active && !finished) {
        try { callback(new Error('Untitled could not make this LX request')); }
        catch (_) { if (!ready) fail('script'); }
      }
    });
    if (typeof url !== 'string' || url.length > maxURL ||
        ++requestBudget > 120 || requests.size >= 24) {
      reject();
      return cancel;
    }
    try {
      const input = options ?? {};
      const method = typeof input.method === 'string' ? input.method : 'GET';
      const headers = Object.create(null);
      for (const key of keys(input.headers ?? {}).slice(0, 24)) {
        const value = input.headers[key];
        if (key.length > 64 || (typeof value !== 'string' && typeof value !== 'number')) throw new TypeError();
        if (String(value).length > 1024) throw new TypeError();
        headers[key] = String(value);
      }
      let body = input.body;
      if (input.formData != null) throw new TypeError();
      if (input.form != null) {
        const fields = [];
        for (const key of keys(input.form).slice(0, 64)) {
          const value = input.form[key];
          if (key.length > 256 || !['string', 'number', 'boolean'].includes(typeof value) ||
              String(value).length > 2048) throw new TypeError();
          fields.push(encodeURIComponent(key) + '=' + encodeURIComponent(String(value)));
        }
        body = fields.join('&');
        headers['content-type'] = 'application/x-www-form-urlencoded';
      } else if (body != null && typeof body !== 'string') {
        body = stringify(body);
        if (!keys(headers).some(key => key.toLowerCase() === 'content-type')) headers['content-type'] = 'application/json';
      }
      if (body?.length > 32768) throw new TypeError();
      id = ++nextID;
      requests.set(id, callback);
      emit('request', { id, request: { url, method, headers, body,
        timeout: Number.isFinite(input.timeout) ? Math.trunc(Math.min(30000, Math.max(100, input.timeout))) : 15000 } });
    } catch (_) { requests.delete(id); reject(); }
    return cancel;
  }

  function acceptResponse(packet) {
    const callback = requests.get(packet.id);
    if (!callback || finished) return;
    requests.delete(packet.id);
    try {
      if (packet.error) return callback(new Error('Untitled could not make this LX request'));
      let body = packet.body;
      if (typeof body === 'string') {
        try { body = parse(body); } catch (_) { }
      }
      callback(null, { statusCode: packet.statusCode, headers: packet.headers, body }, body);
    } catch (_) { if (!ready) fail('script'); }
  }

  function dispatch(json) {
    const packet = parse(json);
    if (packet.kind === 'shutdown') {
      finished = true;
      return;
    }
    if (packet.kind === 'resolve') {
      if (ready) runResolve(packet);
      else pendingResolves.push(packet);
      return;
    }
    acceptResponse(packet);
  }

  function setTimer(repeat, callback, delay, args) {
    if (typeof callback !== 'function' || timers.size >= 64) throw new TypeError('Invalid LX timer');
    const wait = Math.min(30000, Math.max(1, Number(delay) || 0));
    const id = ++nextID;
    timers.set(id, { callback, args, at: clock() + wait, wait: repeat ? wait : 0 });
    return id;
  }
  function tick() {
    for (const [id, timer] of from(timers)) {
      if (finished || !timers.has(id) || timer.at > clock()) continue;
      if (timer.wait) timer.at = clock() + timer.wait;
      else timers.delete(id);
      try { timer.callback(...timer.args); } catch (_) { if (!ready) fail('script'); }
    }
    let wait = -1;
    for (const timer of timers.values()) {
      const remaining = Math.max(1, Math.ceil(timer.at - clock()));
      wait = wait < 0 ? remaining : Math.min(wait, remaining);
    }
    return wait;
  }

  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function encode(bytes) {
    if (!(bytes instanceof Uint8Array) || bytes.length > maxBuffer) throw new TypeError('Invalid LX buffer');
    let text = '';
    for (let index = 0; index < bytes.length; index += 3) {
      const first = bytes[index], second = bytes[index + 1] ?? 0, third = bytes[index + 2] ?? 0;
      text += alphabet[first >> 2] + alphabet[((first & 3) << 4) | (second >> 4)] +
        (index + 1 < bytes.length ? alphabet[((second & 15) << 2) | (third >> 6)] : '=') +
        (index + 2 < bytes.length ? alphabet[third & 63] : '=');
    }
    return text;
  }
  function decode(text) {
    if (typeof text !== 'string' || text.length > Math.ceil(maxBuffer / 3) * 4) throw new TypeError('Invalid LX buffer');
    text = text.replace(/\s+/g, '').replace(/=+$/, '');
    const bytes = new Uint8Array(Math.floor(text.length * 3 / 4));
    let accumulator = 0, bits = 0, offset = 0;
    for (const char of text) {
      const idx = alphabet.indexOf(char);
      if (idx < 0) continue;
      accumulator = (accumulator << 6) | idx;
      bits += 6;
      if (bits >= 8) { bits -= 8; bytes[offset++] = (accumulator >>> bits) & 255; }
    }
    return bytes.subarray(0, offset);
  }
  function tool(action, data, first = '', second = '', third = '') {
    const result = utility(action, data, first, second, third);
    if (typeof result !== 'string') throw new TypeError('Invalid LX utility input');
    return result;
  }
  const buffer = Object.freeze({
    from(value, format = 'utf8') {
      if (typeof value === 'string' && value.length <= maxBuffer) return decode(tool('encode', value, format));
      if ((isArray(value) || ArrayBuffer.isView(value)) && value.length <= maxBuffer) return Uint8Array.from(value);
      if (value instanceof ArrayBuffer && value.byteLength <= maxBuffer) return new Uint8Array(value);
      throw new TypeError('Invalid LX buffer');
    },
    bufToString(bytes, format = 'utf8') { return tool('decode', encode(bytes), format); },
  });
  const crypto = Object.freeze({
    md5(text) {
      if (typeof text !== 'string' || text.length > maxBuffer) throw new TypeError('Invalid LX MD5 input');
      return tool('md5', text);
    },
    randomBytes(size) { return decode(tool('random', String(size))); },
    aesEncrypt(bytes, mode, key, iv = new Uint8Array()) {
      return decode(tool('aes', encode(bytes), mode, encode(key), encode(iv)));
    },
    rsaEncrypt(bytes, key) {
      if (typeof key !== 'string' || key.length > 8192) throw new TypeError('Invalid LX RSA key');
      return decode(tool('rsa', encode(bytes), key));
    },
  });
  const zlib = Object.freeze({
    async inflate(bytes) { return decode(tool('inflate', encode(bytes))); },
    async deflate(bytes) { return decode(tool('deflate', encode(bytes))); },
  });
  const BufferShim = Object.freeze({
    from(value, encoding = 'utf8') {
      const bytes = buffer.from(value, encoding);
      bytes.toString = function (fmt = 'utf8') { return buffer.bufToString(this, fmt); };
      return bytes;
    },
    alloc(size) {
      const n = Math.min(maxBuffer, Math.max(0, Number(size) || 0));
      const bytes = new Uint8Array(n);
      bytes.toString = function (fmt = 'utf8') { return buffer.bufToString(this, fmt); };
      return bytes;
    },
    isBuffer(v) { return v instanceof Uint8Array; },
  });
  Object.defineProperties(globalThis, {
    lx: { value: Object.freeze({ version: '2.0.0', env: 'desktop', currentScriptInfo: Object.freeze(scriptInfo),
      EVENT_NAMES: eventNames, on, send, request, utils: Object.freeze({ buffer, crypto, zlib }) }) },
    Buffer: { value: BufferShim },
    btoa: { value: (str) => encode(buffer.from(String(str), 'latin1')) },
    atob: { value: (b64) => buffer.bufToString(decode(String(b64)), 'latin1') },
    console: { value: Object.freeze({ log() {}, info() {}, warn() {}, error() {}, debug() {} }) },
    setTimeout: { value: (fn, delay, ...args) => setTimer(false, fn, delay, args) },
    setInterval: { value: (fn, delay, ...args) => setTimer(true, fn, delay, args) },
    clearTimeout: { value: id => { timers.delete(id); } },
    clearInterval: { value: id => { timers.delete(id); } },
  });
  return {
    initialize(json) { operation = parse(json); },
    start() { maybeReady(); },
    dispatch,
    tick,
    done: () => finished,
  };
})
"""#
