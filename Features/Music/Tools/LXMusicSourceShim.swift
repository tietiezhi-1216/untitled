let lxMusicSourceShim = #"""
(function (post, utility, clock, scriptInfo) {
  'use strict';
  const parse = JSON.parse, stringify = JSON.stringify;
  const from = Array.from, keys = Object.keys, isArray = Array.isArray;
  const PromiseValue = Promise;
  const resolved = Promise.resolve.bind(Promise);
  const defer = (callback) => resolved().then(callback);
  const maxBuffer = 262144;
  const maxURL = 8192;
  const eventNames = Object.freeze({ inited: 'inited', request: 'request', updateAlert: 'updateAlert' });
  const sources = ['kw', 'kg', 'tx', 'wy', 'mg'];
  const qualities = ['128k', '320k', 'flac', 'flac24bit'];
  const requests = new Map();
  const timers = new Map();
  let nextID = 0, requestCount = 0;
  let capabilities, handler, operation, started = false, finished = false;

  function emit(kind, value = {}) { post(stringify({ kind, ...value })); }
  function finish(kind, value) {
    if (finished) return;
    finished = true;
    emit(kind, value);
  }
  function fail(code) { finish('error', { code }); }

  function run() {
    if (finished || started || !operation || !capabilities || !handler) return;
    started = true;
    if (!keys(capabilities).length) return fail('noPlayback');
    if (operation.operation === 'inspect') return finish('capabilities', { platforms: capabilities });
    if (!capabilities[operation.platform]?.includes(operation.quality)) return fail('unsupported');
    try {
      const result = handler({ source: operation.platform, action: 'musicUrl', info: {
        type: operation.quality, musicInfo: parse(operation.musicInfo),
      } });
      resolved(result).then(url => {
        if (typeof url !== 'string' || !url.length || url.length > maxURL) return fail('badURL');
        finish('url', { url });
      }, () => fail('playback'));
    } catch (_) { fail('playback'); }
  }

  function on(event, callback) {
    if (event !== eventNames.request || typeof callback !== 'function' || handler) {
      throw new TypeError('Invalid LX request listener');
    }
    handler = callback;
    defer(run);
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
    defer(run);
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
        catch (_) { fail('script'); }
      }
    });
    if (operation?.operation === 'inspect' || typeof url !== 'string' || url.length > maxURL ||
        ++requestCount > 6 || requests.size >= 2) {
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
        timeout: Number.isFinite(input.timeout) ? Math.trunc(Math.min(5000, Math.max(100, input.timeout))) : 5000 } });
    } catch (_) { requests.delete(id); reject(); }
    return cancel;
  }

  function accept(packet) {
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
    } catch (_) { fail('script'); }
  }

  function setTimer(repeat, callback, delay, args) {
    if (typeof callback !== 'function' || timers.size >= 64) throw new TypeError('Invalid LX timer');
    const wait = Math.min(10000, Math.max(1, Number(delay) || 0));
    const id = ++nextID;
    timers.set(id, { callback, args, at: clock() + wait, wait: repeat ? wait : 0 });
    return id;
  }
  function tick() {
    for (const [id, timer] of from(timers)) {
      if (finished || !timers.has(id) || timer.at > clock()) continue;
      if (timer.wait) timer.at = clock() + timer.wait;
      else timers.delete(id);
      try { timer.callback(...timer.args); } catch (_) { fail('script'); }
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
    text = text.replace(/=+$/, '');
    const bytes = new Uint8Array(Math.floor(text.length * 3 / 4));
    let accumulator = 0, bits = 0, offset = 0;
    for (const char of text) {
      accumulator = (accumulator << 6) | alphabet.indexOf(char);
      bits += 6;
      if (bits >= 8) { bits -= 8; bytes[offset++] = (accumulator >>> bits) & 255; }
    }
    return bytes;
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
  Object.defineProperties(globalThis, {
    lx: { value: Object.freeze({ version: '2.0.0', env: 'desktop', currentScriptInfo: Object.freeze(scriptInfo),
      EVENT_NAMES: eventNames, on, send, request, utils: Object.freeze({ buffer, crypto, zlib }) }) },
    console: { value: Object.freeze({ log() {}, info() {}, warn() {}, error() {}, debug() {} }) },
    setTimeout: { value: (fn, delay, ...args) => setTimer(false, fn, delay, args) },
    setInterval: { value: (fn, delay, ...args) => setTimer(true, fn, delay, args) },
    clearTimeout: { value: id => { timers.delete(id); } },
    clearInterval: { value: id => { timers.delete(id); } },
  });
  return {
    initialize(json) { operation = parse(json); },
    start() { run(); },
    response(json) { accept(parse(json)); },
    tick,
    done: () => finished,
  };
})
"""#
