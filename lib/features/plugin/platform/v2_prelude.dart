/// v2 插件运行时在 JS 侧注入的前导脚本。
///
/// CeruMusic v2 的插件只认识两样东西：
///   1. `globalThis.__ceruRequire(name)` —— 宿主提供的受控模块；
///   2. `exports.activate(ctx)` 里的 `ctx` —— 宿主注入的能力上下文。
///
/// 这里用 flutter_js 的 `sendMessage` 复刻了这两条边界：插件不能直接碰
/// Dart/F/Electron/Node 原生 API，所有宿主能力都经 `v2HostCall` 白名单通道，
/// 由 Dart 侧 [V2PluginService] 鉴权后返回。
class V2Prelude {
  /// 只注入一次，放在插件代码执行之前。
  static String bootstrap() => r'''
// v2 制品以 CommonJS 形式导出 `exports.manifest` / `exports.activate` /
// `exports.modules`。宿主必须先提供这两个变量，否则执行阶段直接失败。
var module = { exports: {} };
var exports = module.exports;

// 旧版 QuickJS（flutter_js）缺少部分 ES2019+ API，而 v2 产物大量使用。
if (typeof Promise !== 'undefined') {
  if (!Promise.prototype.catch) {
    Promise.prototype.catch = function(onRejected) { return this.then(undefined, onRejected); };
  }
  if (!Promise.prototype.finally) {
    Promise.prototype.finally = function(fn) {
      return this.then(function(v) { return Promise.resolve(fn()).then(function(){ return v; }); },
                       function(e) { return Promise.resolve(fn()).then(function(){ throw e; }); });
    };
  }
}
if (!Object.fromEntries) {
  Object.fromEntries = function(entries) {
    var out = {};
    for (var i = 0; i < entries.length; i++) out[entries[i][0]] = entries[i][1];
    return out;
  };
}
if (!Object.hasOwn) {
  Object.hasOwn = function(obj, key) { return Object.prototype.hasOwnProperty.call(obj, key); };
}
if (!Array.prototype.at) {
  Array.prototype.at = function(index) {
    var i = index < 0 ? this.length + index : index;
    return i < 0 || i >= this.length ? undefined : this[i];
  };
}
if (!String.prototype.replaceAll) {
  String.prototype.replaceAll = function(search, replacement) {
    return this.split(search).join(replacement);
  };
}

// QuickJS（flutter_js）缺少 Encoding / URL 标准库，而 v2 制品与 LX 音源大量使用。
if (typeof globalThis === 'undefined') {
  try { globalThis = Function('return this')(); } catch (e) {}
}
if (typeof btoa === 'undefined') {
  globalThis.btoa = function(binary) {
    var s = String(binary);
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var out = '';
    for (var i = 0; i < s.length; i += 3) {
      var a = s.charCodeAt(i), b = i + 1 < s.length ? s.charCodeAt(i + 1) : -1,
          c = i + 2 < s.length ? s.charCodeAt(i + 2) : -1;
      out += chars.charAt(a >> 2);
      out += chars.charAt(((a & 3) << 4) | (b < 0 ? 0 : b >> 4));
      out += b < 0 ? '=' : chars.charAt(((b & 15) << 2) | (c < 0 ? 0 : c >> 6));
      out += c < 0 ? '=' : chars.charAt(c & 63);
    }
    return out;
  };
}
if (typeof atob === 'undefined') {
  globalThis.atob = function(text) {
    var s = String(text).replace(/[^A-Za-z0-9+/=]/g, '');
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var out = '';
    for (var i = 0; i < s.length; i += 4) {
      var a = chars.indexOf(s.charAt(i)), b = chars.indexOf(s.charAt(i + 1)),
          c = chars.indexOf(s.charAt(i + 2)), d = chars.indexOf(s.charAt(i + 3));
      out += String.fromCharCode(((a << 2) | (b >> 4)) & 255);
      if (c >= 0) out += String.fromCharCode((((b & 15) << 4) | (c >> 2)) & 255);
      if (d >= 0) out += String.fromCharCode((((c & 3) << 6) | d) & 255);
    }
    return out;
  };
}
if (typeof TextEncoder === 'undefined') {
  globalThis.TextEncoder = function TextEncoder() {};
  globalThis.TextEncoder.prototype.encode = function(input) {
    var s = String(input == null ? '' : input);
    var bytes = [];
    for (var i = 0; i < s.length; i++) {
      var c = s.charCodeAt(i);
      if (c < 128) { bytes.push(c); continue; }
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
        var c2 = s.charCodeAt(i + 1);
        if (c2 >= 0xdc00 && c2 <= 0xdfff) {
          i++;
          var cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
          bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63),
                     0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
          continue;
        }
      }
      if (c < 2048) bytes.push(0xc0 | (c >> 6), 0x80 | (c & 63));
      else bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    }
    return new Uint8Array(bytes);
  };
}
if (typeof TextDecoder === 'undefined') {
  globalThis.TextDecoder = function TextDecoder(label, options) {
    this.label = label || 'utf-8';
    this.fatal = !!(options && options.fatal);
  };
  globalThis.TextDecoder.prototype.decode = function(view) {
    if (view == null) return '';
    if (typeof view === 'string') return view;
    var bytes = (view instanceof Uint8Array) ? view
      : new Uint8Array(view.buffer || view, view.byteOffset || 0, view.byteLength);
    var out = '';
    for (var i = 0; i < bytes.length;) {
      var b = bytes[i++];
      if (b < 128) { out += String.fromCharCode(b); continue; }
      var cp, more;
      if ((b & 224) === 192) { cp = b & 31; more = 1; }
      else if ((b & 240) === 224) { cp = b & 15; more = 2; }
      else if ((b & 248) === 240) { cp = b & 7; more = 3; }
      else { cp = 0xfffd; more = 0; }
      for (var j = 0; j < more && i < bytes.length; j++) cp = (cp << 6) | (bytes[i++] & 63);
      if (cp <= 0xffff) out += String.fromCharCode(cp);
      else {
        cp -= 0x10000;
        out += String.fromCharCode(0xd800 | (cp >> 10), 0xdc00 | (cp & 63));
      }
    }
    return out;
  };
}
// QuickJS 自带的 URL 在部分版本里 href 不是 live getter：
// `new URL(path).searchParams.set(...)` 之后读 href 仍拿不到查询串，
// B站/歌单类 v2 插件会因此把所有参数丢掉、接口返回空数据。
// 这里探测一次；不可靠时用宿主实现的 URL/URLSearchParams 整组替换。
var __mintNeedUrlPolyfill = false;
if (typeof URL === 'undefined') {
  __mintNeedUrlPolyfill = true;
} else {
  try {
    var __mintUrlProbe = new URL('https://mint.local/probe');
    __mintUrlProbe.searchParams.set('__mint_probe', '1');
    if (String(__mintUrlProbe.href).indexOf('__mint_probe=1') < 0)
      __mintNeedUrlPolyfill = true;
  } catch (e) {
    __mintNeedUrlPolyfill = true;
  }
}
if (typeof URLSearchParams === 'undefined' || __mintNeedUrlPolyfill) {
  globalThis.URLSearchParams = function URLSearchParams(input) {
    var self = this;
    self._pairs = [];
    var add = function(k, v) { self._pairs.push([String(k), String(v)]); };
    if (input instanceof URLSearchParams) {
      self._pairs = input._pairs.slice();
    } else if (typeof input === 'string') {
      var s = input.charAt(0) === '?' ? input.substring(1) : input;
      var parts = s.split('&');
      for (var i = 0; i < parts.length; i++) {
        if (!parts[i]) continue;
        var idx = parts[i].indexOf('=');
        var k = idx < 0 ? parts[i] : parts[i].substring(0, idx);
        var v = idx < 0 ? '' : parts[i].substring(idx + 1);
        add(decodeURIComponent(k.replace(/\+/g, ' ')), decodeURIComponent(v.replace(/\+/g, ' ')));
      }
    } else if (input) {
      if (Array.isArray(input)) {
        for (var a = 0; a < input.length; a++) add(input[a][0], input[a][1]);
      } else {
        Object.keys(input).forEach(function(k) { add(k, input[k]); });
      }
    }
  };
  globalThis.URLSearchParams.prototype.toString = function() {
    var out = [];
    for (var i = 0; i < this._pairs.length; i++) {
      out.push(encodeURIComponent(this._pairs[i][0]).replace(/%20/g, '+') + '=' +
               encodeURIComponent(this._pairs[i][1]).replace(/%20/g, '+'));
    }
    return out.join('&');
  };
  globalThis.URLSearchParams.prototype.get = function(k) {
    for (var i = 0; i < this._pairs.length; i++) if (this._pairs[i][0] === k) return this._pairs[i][1];
    return null;
  };
  globalThis.URLSearchParams.prototype.has = function(k) { return this.get(k) !== null; };
  globalThis.URLSearchParams.prototype.set = function(k, v) {
    var found = false;
    for (var i = 0; i < this._pairs.length; i++) {
      if (this._pairs[i][0] === k) {
        if (!found) { this._pairs[i][1] = String(v); found = true; }
        else this._pairs.splice(i--, 1);
      }
    }
    if (!found) this._pairs.push([String(k), String(v)]);
  };
  globalThis.URLSearchParams.prototype.append = function(k, v) { this._pairs.push([String(k), String(v)]); };
  globalThis.URLSearchParams.prototype.delete = function(k) {
    this._pairs = this._pairs.filter(function(p) { return p[0] !== k; });
  };
  globalThis.URLSearchParams.prototype.forEach = function(fn) {
    for (var i = 0; i < this._pairs.length; i++) fn(this._pairs[i][1], this._pairs[i][0], this);
  };
}
if (typeof URL === 'undefined' || __mintNeedUrlPolyfill) {
  globalThis.URL = function URL(href, base) {
    var full = String(href);
    if (base && !/^[a-z][a-z0-9+.-]*:/i.test(full)) {
      var b = String(base);
      var originMatch =
          /^([a-z][a-z0-9+.-]*:\/\/[^/?#]*)/i.exec(b);
      if (full.charAt(0) === '/') {
        // new URL('/x/foo', 'https://api.bilibili.com') 必须取 base 的 origin，
        // 不能简单截取 lastIndexOf('/')，否则会得到 'https://x/foo'。
        full = (originMatch ? originMatch[1] : b) + full;
      } else {
        var cut = b.length;
        var queryIndex = b.indexOf('?');
        var hashIndex = b.indexOf('#');
        if (queryIndex >= 0 && queryIndex < cut) cut = queryIndex;
        if (hashIndex >= 0 && hashIndex < cut) cut = hashIndex;
        var clean = b.substring(0, cut);
        if (!/\/$/.test(clean)) {
          clean = clean.substring(0, clean.lastIndexOf('/') + 1);
        }
        full = clean + full;
      }
    }
    this.href = full;
    var m = /^([a-z][a-z0-9+.-]*):\/\/([^\/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/i.exec(full);
    if (!m) {
      this.protocol = ''; this.host = ''; this.hostname = ''; this.port = '';
      this.pathname = full; this.search = ''; this.hash = '';
      this.origin = ''; this.searchParams = new URLSearchParams('');
      return;
    }
    this.protocol = m[1].toLowerCase() + ':';
    this.host = m[2];
    var hostParts = m[2].split(':');
    this.hostname = hostParts[0];
    this.port = hostParts.length > 1 ? hostParts[1] : '';
    this.pathname = m[3] || '/';
    this.search = m[4] || '';
    this.hash = m[5] || '';
    this.origin = this.protocol + '//' + this.host;
    this.searchParams = new URLSearchParams(this.search);
    // href 必须是 live getter：修改 searchParams 后读 href 应反映最新查询串。
    // QuickJS polyfill 里之前是构造时写死的字符串，导致参数丢失。
    Object.defineProperty(this, 'href', {
      get: function() { return this.toString(); },
      configurable: true
    });
  };
  globalThis.URL.prototype.toString = function() {
    var q = this.searchParams.toString();
    return this.protocol + '//' + this.host + this.pathname + (q ? '?' + q : '') + this.hash;
  };
}

// B站扫码登录等插件会直接 new AbortController()。QuickJS 没内置时补一个
// 最小可用版本，保证 operation.signal.addEventListener/abort 正常工作。
if (typeof AbortController === 'undefined') {
  globalThis.AbortController = function AbortController() {
    var self = this;
    var listeners = [];
    var signal = {
      aborted: false,
      reason: undefined,
      addEventListener: function(type, fn) {
        if (type === 'abort' && typeof fn === 'function') listeners.push(fn);
      },
      removeEventListener: function(type, fn) {
        if (type !== 'abort') return;
        var idx = listeners.indexOf(fn);
        if (idx >= 0) listeners.splice(idx, 1);
      },
      throwIfAborted: function() {
        if (signal.aborted) throw new Error('Aborted');
      }
    };
    self.signal = signal;
    self.abort = function(reason) {
      if (signal.aborted) return;
      signal.aborted = true;
      signal.reason = reason;
      var copy = listeners.slice();
      for (var i = 0; i < copy.length; i++) {
        try { copy[i](); } catch (e) {}
      }
    };
  };
}

var __mintV2Pending = {};
var __mintV2Seq = 0;
var __mintV2Providers = {};
var __mintV2Actions = {};
var __mintV2Importers = {};
var __mintV2Events = {};
var __mintV2Effects = [];
var __mintV2Guests = [];
var __mintV2PluginId = '';
var __mintV2Manifest = {};

function __mintV2NextId(prefix) {
  return prefix + '-' + (Date.now().toString(36)) + '-' + (++__mintV2Seq);
}

function __mintV2HostCall(method, data) {
  return new Promise(function(resolve, reject) {
    var id = __mintV2NextId('host');
    __mintV2Pending[id] = { resolve: resolve, reject: reject };
    var payload = { id: id, method: method, data: data || {} };
    try {
      sendMessage('v2HostCall', JSON.stringify(payload));
    } catch (e) {
      delete __mintV2Pending[id];
      reject(e);
    }
  });
}

function __mintV2HostResult(id, ok, value) {
  var entry = __mintV2Pending[id];
  if (!entry) return;
  delete __mintV2Pending[id];
  if (ok) {
    entry.resolve(value);
  } else {
    var err = new Error((value && value.message) || String(value));
    if (value && value.code) err.code = value.code;
    entry.reject(err);
  }
}

function __mintV2Register(kind, id, extra) {
  try {
    sendMessage('v2Register', JSON.stringify({
      kind: kind,
      id: id,
      extra: extra || {}
    }));
  } catch (e) {}
}

function __mintV2Unregister(kind, id) {
  try {
    sendMessage('v2Unregister', JSON.stringify({ kind: kind, id: id }));
  } catch (e) {}
}

function __mintV2EmitEvent(name, value) {
  var list = __mintV2Events[name] || [];
  for (var i = 0; i < list.length; i++) {
    try { list[i](value); } catch (e) {}
  }
}

function __mintV2DisposeEffects() {
  for (var i = 0; i < __mintV2Effects.length; i++) {
    try { __mintV2Effects[i](); } catch (e) {}
  }
  __mintV2Effects = [];
  __mintV2Events = {};
}

function __mintV2SurfaceSource(surfaceId) {
  var surfaces = (typeof exports !== 'undefined' && exports.surfaces) ? exports.surfaces : {};
  var surface = surfaces[surfaceId];
  return typeof surface === 'function' ? surface.toString() : null;
}

function __mintV2Operation(input) {
  var source = input || {};
  var incoming = source.signal || {};
  // 宿主通过 JSON 传来的 signal 只有 {aborted:false}，插件按 Web 标准调用
  // signal.throwIfAborted() 时会得到 "not a function"。QuickJS 没有该方法，
  // 这里显式补齐完整 AbortSignal 表面，不依赖环境是否提供 AbortController。
  var listeners = [];
  var signal = {
    aborted: incoming.aborted === true,
    reason: incoming.reason,
    onabort: null,
    addEventListener: function (type, fn) {
      if (type === 'abort' && typeof fn === 'function') listeners.push(fn);
    },
    removeEventListener: function (type, fn) {
      var index = listeners.indexOf(fn);
      if (index >= 0) listeners.splice(index, 1);
    },
    dispatchEvent: function (event) {
      if (event && event.type === 'abort') {
        var copy = listeners.slice();
        for (var i = 0; i < copy.length; i++) {
          try { copy[i](event); } catch (e) {}
        }
      }
      return true;
    },
    throwIfAborted: function () {
      if (!signal.aborted) return;
      if (signal.reason instanceof Error) throw signal.reason;
      var err = new Error(signal.reason ? String(signal.reason) : 'Aborted');
      err.name = 'AbortError';
      throw err;
    }
  };
  return {
    id: source.id || __mintV2NextId('op'),
    deadlineAt: source.deadlineAt || (Date.now() + 120000),
    signal: signal,
    userIntent: source.userIntent || null
  };
}

// 同步 zlib inflate：QQ 音乐 QRC 歌词解密后调用 unzipSync（必须同步），
// 旧桥走 Dart 异步 Promise 导致失败。这里用纯 JS 实现 DEFLATE 解压。
function __mintInflateSync(input) {
  var src = input instanceof Uint8Array ? input : new Uint8Array(input || []);
  var pos = 0;
  // 跳过 zlib 头（CMF/FLG），若为 raw deflate 则从 0 开始。
  if (src.length > 2 && (src[0] & 0x0f) === 8) pos = 2;
  var bitBuf = 0, bitCnt = 0;
  function bits(n) {
    while (bitCnt < n) {
      bitBuf |= (src[pos++] || 0) << bitCnt;
      bitCnt += 8;
    }
    var v = bitBuf & ((1 << n) - 1);
    bitBuf >>>= n; bitCnt -= n;
    return v;
  }
  var lengthBase = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
  var lengthExtra = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
  var distBase = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
  var distExtra = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
  var clcidx = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
  function buildTree(lengths) {
    var maxBits = 0;
    for (var i = 0; i < lengths.length; i++) if (lengths[i] > maxBits) maxBits = lengths[i];
    var count = new Int32Array(maxBits + 1);
    for (var i2 = 0; i2 < lengths.length; i2++) if (lengths[i2]) count[lengths[i2]]++;
    // 规范 Huffman：firstCode[len] 为该长度的最小码，firstSymbol[len] 为首个符号索引，
    // index[len] 为符号表偏移。解码用 zlib puff 算法，按 MSB 优先逐位读取。
    var firstCode = new Int32Array(maxBits + 2);
    var firstSymbol = new Int32Array(maxBits + 2);
    var index = new Int32Array(maxBits + 2);
    var code = 0, sum = 0;
    for (var b = 1; b <= maxBits; b++) {
      code = (code + count[b-1]) << 1;
      firstCode[b] = code;
      firstSymbol[b] = sum;
      index[b] = sum;
      sum += count[b];
    }
    var symbols = new Int32Array(sum);
    for (var s = 0; s < lengths.length; s++)
      if (lengths[s]) symbols[index[lengths[s]]++] = s;
    return { count: count, firstCode: firstCode, firstSymbol: firstSymbol, symbols: symbols, maxBits: maxBits };
  }
  // zlib puff 算法：从 LSB-first 位流逐位读，构造 MSB-first 的规范码。
  function decodeSym(tree) {
    var code = 0, first = 0, index = 0;
    for (var len = 1; len <= tree.maxBits; len++) {
      code |= bits(1);
      var count = tree.count[len];
      if (code - count < first)
        return tree.symbols[tree.firstSymbol[len] + (code - first)];
      index += count;
      first = (first + count) << 1;
      code <<= 1;
    }
    throw new Error('无效压缩数据');
  }
  var litLenTree = null, distTree = null;
  function fixedTrees() {
    var ll = new Uint8Array(288), dd = new Uint8Array(30);
    for (var i = 0; i < 144; i++) ll[i] = 8;
    for (var i2 = 144; i2 < 256; i2++) ll[i2] = 9;
    for (var i3 = 256; i3 < 280; i3++) ll[i3] = 7;
    for (var i4 = 280; i4 < 288; i4++) ll[i4] = 8;
    for (var d = 0; d < 30; d++) dd[d] = 5;
    litLenTree = buildTree(ll); distTree = buildTree(dd);
  }
  function dynamicTrees() {
    var hlit = bits(5) + 257, hdist = bits(5) + 1, hclen = bits(4) + 4;
    var cl = new Uint8Array(19);
    for (var i = 0; i < hclen; i++) cl[clcidx[i]] = bits(3);
    var clTree = buildTree(cl);
    var all = new Uint8Array(hlit + hdist), idx = 0;
    while (idx < hlit + hdist) {
      var sym = decodeSym(clTree);
      if (sym < 16) all[idx++] = sym;
      else if (sym === 16) { var r = bits(2) + 3, v = all[idx-1]; while (r--) all[idx++] = v; }
      else if (sym === 17) { var r2 = bits(3) + 3; while (r2--) all[idx++] = 0; }
      else { var r3 = bits(7) + 11; while (r3--) all[idx++] = 0; }
    }
    litLenTree = buildTree(all.slice(0, hlit));
    distTree = buildTree(all.slice(hlit));
  }
  var out = [], outLen = 0;
  while (true) {
    var last = bits(1), type = bits(2);
    if (type === 0) {
      bitBuf = 0; bitCnt = 0;
      var len = src[pos++] | (src[pos++] << 8);
      for (var i = 0; i < len; i++) { out.push(src[pos++]); outLen++; }
    } else if (type === 1) { fixedTrees(); }
    else if (type === 2) { dynamicTrees(); }
    else throw new Error('无效压缩块');
    if (type !== 0) {
      while (true) {
        var sym = decodeSym(litLenTree);
        if (sym < 256) { out.push(sym); outLen++; }
        else if (sym === 256) break;
        else {
          var li = sym - 257;
          if (li >= lengthBase.length) throw new Error('无效长度');
          var len2 = lengthBase[li] + bits(lengthExtra[li]);
          var dsym = decodeSym(distTree);
          var dist = distBase[dsym] + bits(distExtra[dsym]);
          for (var k = 0; k < len2; k++) { out.push(out[outLen - dist]); outLen++; }
        }
      }
    }
    if (last) break;
  }
  return new Uint8Array(out);
}

// 同步 AES-128（ECB/CBC 加密）：v2 插件的网易 eapi 走 createCipheriv 同步调用，
// 旧桥 __aesEncrypt 是 Promise（异步），导致 createCipheriv().final() 拿到 Promise、
// Buffer.concat 得到空数据 → 网易云请求全部失败（try max num / 超时）。
// 这里用纯 JS 实现 AES-128 加解密，保证同步返回字节。
var __AES_SBOX = (function() {
  // GF(2^8) 乘法求逆 + 仿射变换，程序生成，避免手抄 S-box 出错。
  function mul(a, b) {
    var p = 0;
    for (var i = 0; i < 8; i++) {
      if (b & 1) p ^= a;
      var hi = a & 0x80;
      a = (a << 1) & 0xff;
      if (hi) a ^= 0x1b;
      b >>= 1;
    }
    return p;
  }
  function inv(a) {
    if (a === 0) return 0;
    for (var x = 1; x < 256; x++) if (mul(a, x) === 1) return x;
    return 0;
  }
  var box = new Uint8Array(256);
  for (var n = 0; n < 256; n++) {
    var s = inv(n);
    box[n] = (s ^ ((s << 1) | (s >>> 7)) ^ ((s << 2) | (s >>> 6)) ^
              ((s << 3) | (s >>> 5)) ^ ((s << 4) | (s >>> 4)) ^ 0x63) & 0xff;
  }
  return box;
})();
function __aesMul2(x) { return ((x << 1) ^ (x & 0x80 ? 0x1b : 0)) & 0xff; }
function __aesExpandKey(key) {
  var nk = key.length / 4;
  var rounds = nk + 6;
  var w = [];
  for (var i = 0; i < nk; i++)
    w.push([key[i*4], key[i*4+1], key[i*4+2], key[i*4+3]]);
  var rcon = 1;
  for (var i2 = nk; i2 < 4 * (rounds + 1); i2++) {
    var t = w[i2 - 1].slice();
    if (i2 % nk === 0) {
      var tmp = t[0];
      t[0] = __AES_SBOX[t[1]] ^ rcon;
      t[1] = __AES_SBOX[t[2]];
      t[2] = __AES_SBOX[t[3]];
      t[3] = __AES_SBOX[tmp];
      rcon = __aesMul2(rcon);
    } else if (nk > 6 && i2 % nk === 4) {
      for (var k = 0; k < 4; k++) t[k] = __AES_SBOX[t[k]];
    }
    var prev = w[i2 - nk];
    w.push([prev[0]^t[0], prev[1]^t[1], prev[2]^t[2], prev[3]^t[3]]);
  }
  return { w: w, rounds: rounds };
}
function __aesEncryptBlock(block, sched) {
  var s = block.slice();
  var w = sched.w;
  function addRoundKey(r) {
    // state 按列存储 s[col*4+row]，轮密钥字 w[r*4+col] 对应同一列。
    for (var col = 0; col < 4; col++)
      for (var row = 0; row < 4; row++) s[col*4+row] ^= w[r*4+col][row];
  }
  addRoundKey(0);
  for (var round = 1; round <= sched.rounds; round++) {
    for (var i2 = 0; i2 < 16; i2++) s[i2] = __AES_SBOX[s[i2]];
    // ShiftRows：state 为列主序 s[col*4+row]，第 row 行左移 row 列。
    var tmp = new Uint8Array(16);
    for (var col = 0; col < 4; col++)
      for (var row = 0; row < 4; row++)
        tmp[col*4 + row] = s[((col + row) % 4)*4 + row];
    for (var q = 0; q < 16; q++) s[q] = tmp[q];
    if (round !== sched.rounds) {
      for (var c = 0; c < 4; c++) {
        var o = c*4;
        var a0=s[o],a1=s[o+1],a2=s[o+2],a3=s[o+3];
        s[o]   = __aesMul2(a0) ^ (__aesMul2(a1)^a1) ^ a2 ^ a3;
        s[o+1] = a0 ^ __aesMul2(a1) ^ (__aesMul2(a2)^a2) ^ a3;
        s[o+2] = a0 ^ a1 ^ __aesMul2(a2) ^ (__aesMul2(a3)^a3);
        s[o+3] = (__aesMul2(a0)^a0) ^ a1 ^ a2 ^ __aesMul2(a3);
      }
    }
    addRoundKey(round);
  }
  return s;
}
function __aesEncryptSync(data, mode, key, iv) {
  var keyBytes = __mintBufferLike(key);
  var ivBytes = __mintBufferLike(iv);
  var sched = __aesExpandKey(keyBytes);
  var useCbc = String(mode).toLowerCase().indexOf('cbc') >= 0;
  // Node 的 createCipheriv 默认 autoPadding=true，即 PKCS#7 填充。
  // 网易云 eapi（api/linux/forward / weapi）的 params 就是这么加密的。
  // 旧实现只把不足 16 字节的尾部补 0、且不多补一个块，生成的密文与 Node
  // 不一致，服务端返回 400；插件重试几次后抛出 "try max num"，表现为
  // 网易云搜索/歌单/榜单全部无数据。CeruMusic 走 Node crypto 所以正常。
  var padLen = 16 - (data.length % 16);
  if (padLen === 0) padLen = 16;
  var total = data.length + padLen;
  var out = new Uint8Array(total);
  // 关键：IV 必须拷贝一份再使用。
  // __mintBufferLike 对 Uint8Array/Buffer 直接返回原对象，而 Buffer#slice
  // 在 Node 与 buffer@6 里返回的是**共享内存的视图**，随后 prev[k] = enc[k]
  // 会把密文写回调用方的 iv 缓冲区。网易云 weapi 的内外两层 AES 共用同一个
  // iv 常量（见插件 weapi() 实现），内层加密污染 iv 后，外层就用被改写的
  // iv 继续加密，params 与 encSecKey 全部对不上，服务端返回 code!=200，
  // 插件重试耗尽后抛 "try max num" —— 表现为网易云推荐歌单/排行榜/封面全挂。
  // 这里显式复制，保证不改动调用方传入的缓冲区。
  var prev = new Uint8Array(16);
  for (var p = 0; p < 16; p++) prev[p] = ivBytes[p] || 0;
  for (var off = 0; off < total; off += 16) {
    var block = [];
    for (var i = 0; i < 16; i++) {
      var idx = off + i;
      block.push(idx < data.length ? data[idx] : padLen);
    }
    if (useCbc) {
      for (var j = 0; j < 16; j++) block[j] ^= prev[j] || 0;
    }
    var enc = __aesEncryptBlock(block, sched);
    for (var k = 0; k < 16; k++) {
      out[off + k] = enc[k];
      if (useCbc) prev[k] = enc[k];
    }
  }
  return out;
}

// 逆 S-box：用于 AES 解密（createDecipheriv）。
var __AES_INV_SBOX = (function() {
  var box = new Uint8Array(256);
  for (var n = 0; n < 256; n++) box[__AES_SBOX[n]] = n;
  return box;
})();
function __aesMul(a, b) {
  var p = 0;
  for (var i = 0; i < 8; i++) {
    if (b & 1) p ^= a;
    var hi = a & 0x80;
    a = (a << 1) & 0xff;
    if (hi) a ^= 0x1b;
    b >>= 1;
  }
  return p & 0xff;
}
// 等价逆密码（Equivalent Inverse Cipher）：直接复用正向密钥编排，
// 但轮密钥按 Nr, Nr-1, ..., 0 的逆序使用，且 InvMixColumns 作用于状态而非密钥。
// 对应 NIST SP 800-38A F.6.5。
function __aesDecryptBlock(block, sched) {
  var s = block.slice();
  var w = sched.w;
  var rounds = sched.rounds;
  function addRoundKeyOf(index) {
    for (var col = 0; col < 4; col++)
      for (var row = 0; row < 4; row++) s[col*4+row] ^= w[index*4+col][row];
  }
  function invShiftRows() {
    var tmp = new Uint8Array(16);
    for (var col = 0; col < 4; col++)
      for (var row = 0; row < 4; row++)
        tmp[col*4 + row] = s[((col - row + 4) % 4)*4 + row];
    for (var q = 0; q < 16; q++) s[q] = tmp[q];
  }
  function invMixColumns() {
    for (var c = 0; c < 4; c++) {
      var o = c*4;
      var a0=s[o],a1=s[o+1],a2=s[o+2],a3=s[o+3];
      s[o]   = __aesMul(a0, 14) ^ __aesMul(a1, 11) ^ __aesMul(a2, 13) ^ __aesMul(a3, 9);
      s[o+1] = __aesMul(a0, 9)  ^ __aesMul(a1, 14) ^ __aesMul(a2, 11) ^ __aesMul(a3, 13);
      s[o+2] = __aesMul(a0, 13) ^ __aesMul(a1, 9)  ^ __aesMul(a2, 14) ^ __aesMul(a3, 11);
      s[o+3] = __aesMul(a0, 11) ^ __aesMul(a1, 13) ^ __aesMul(a2, 9)  ^ __aesMul(a3, 14);
    }
  }
  addRoundKeyOf(rounds);
  for (var round = 1; round <= rounds - 1; round++) {
    invShiftRows();
    for (var i2 = 0; i2 < 16; i2++) s[i2] = __AES_INV_SBOX[s[i2]];
    addRoundKeyOf(rounds - round);
    invMixColumns();
  }
  invShiftRows();
  for (var i3 = 0; i3 < 16; i3++) s[i3] = __AES_INV_SBOX[s[i3]];
  addRoundKeyOf(0);
  return s;
}
function __aesDecryptSync(data, mode, key, iv) {
  var keyBytes = __mintBufferLike(key);
  var ivBytes = __mintBufferLike(iv);
  var sched = __aesExpandKey(keyBytes);
  var useCbc = String(mode).toLowerCase().indexOf('cbc') >= 0;
  var total = data.length - (data.length % 16);
  var out = new Uint8Array(total);
  // 与加密侧同理：IV 必须拷贝，不能在调用方缓冲区内写回。
  var prev = new Uint8Array(16);
  for (var p = 0; p < 16; p++) prev[p] = ivBytes[p] || 0;
  for (var off = 0; off < total; off += 16) {
    var block = [];
    for (var i = 0; i < 16; i++) block.push(data[off + i]);
    var dec = __aesDecryptBlock(block, sched);
    if (useCbc) {
      for (var j = 0; j < 16; j++) dec[j] ^= prev[j] || 0;
      for (var k = 0; k < 16; k++) prev[k] = block[k];
    }
    for (var m = 0; m < 16; m++) out[off + m] = dec[m];
  }
  // Node 的 createDecipheriv 默认 autoPadding=true：去掉 PKCS#7 填充。
  if (total > 0) {
    var pad = out[total - 1];
    if (pad >= 1 && pad <= 16 && pad <= total) {
      var valid = true;
      for (var z = total - pad; z < total; z++) {
        if (out[z] !== pad) { valid = false; break; }
      }
      if (valid) out = out.subarray(0, total - pad);
    }
  }
  return out;
}

// —— 受控模块：__ceruRequire ——
// 字节级 MD5：宿主旧桥的 md5() 把入参当 UTF-8 字符串，处理二进制 Buffer
// 时会得到错误签名。v2 的 @ceru/crypto 语义等同 Node crypto，必须按字节算。
function __mintMd5Digest(bytes) {
  var input = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);
  var len = input.length;
  var bitLen = len * 8;
  var withPad = (((len + 8) >> 6) + 1) * 64;
  var buf = new Uint8Array(withPad);
  buf.set(input);
  buf[len] = 0x80;
  var lo = bitLen >>> 0;
  var hi = Math.floor(bitLen / 4294967296) >>> 0;
  buf[withPad - 8] = lo & 255;
  buf[withPad - 7] = (lo >>> 8) & 255;
  buf[withPad - 6] = (lo >>> 16) & 255;
  buf[withPad - 5] = (lo >>> 24) & 255;
  buf[withPad - 4] = hi & 255;
  buf[withPad - 3] = (hi >>> 8) & 255;
  buf[withPad - 2] = (hi >>> 16) & 255;
  buf[withPad - 1] = (hi >>> 24) & 255;

  var X = new Int32Array(16);
  var a0 = 0x67452301 | 0, b0 = 0xefcdab89 | 0, c0 = 0x98badcfe | 0, d0 = 0x10325476 | 0;
  var S = [7,12,17,22, 7,12,17,22, 7,12,17,22, 7,12,17,22,
           5,9,14,20, 5,9,14,20, 5,9,14,20, 5,9,14,20,
           4,11,16,23, 4,11,16,23, 4,11,16,23, 4,11,16,23,
           6,10,15,21, 6,10,15,21, 6,10,15,21, 6,10,15,21];
  var K = [];
  for (var ki = 0; ki < 64; ki++) K[ki] = Math.floor(Math.abs(Math.sin(ki + 1)) * 4294967296) >>> 0;
  function rotl(x, n) { return (x << n) | (x >>> (32 - n)); }
  // MD5 单步公式：step = b + rotl(a + F + X[i] + K[i], s)。
  // 旧实现写成 rotl(a + F + b + X[i], s) + K[i]，把 b 加在旋转之前、
  // K 加在旋转之后，导致所有字节的 MD5 都错误（网易 eapi、咪咕 sign 全挂）。
  function cmn(q, a, b, x, s, t) { return (b + rotl((a + q + x + t) | 0, s)) | 0; }
  function ff(a,b,c,d,x,s,t) { return cmn((b & c) | ((~b) & d), a, b, x, s, t); }
  function gg(a,b,c,d,x,s,t) { return cmn((b & d) | (c & (~d)), a, b, x, s, t); }
  function hh(a,b,c,d,x,s,t) { return cmn(b ^ c ^ d, a, b, x, s, t); }
  function ii(a,b,c,d,x,s,t) { return cmn(c ^ (b | (~d)), a, b, x, s, t); }

  for (var off = 0; off < withPad; off += 64) {
    for (var j = 0; j < 16; j++) {
      X[j] = (buf[off + j * 4] | (buf[off + j * 4 + 1] << 8) |
              (buf[off + j * 4 + 2] << 16) | (buf[off + j * 4 + 3] << 24));
    }
    var a = a0, b = b0, c = c0, d = d0;
    for (var k = 0; k < 64; k++) {
      var step;
      if (k < 16) step = ff(a,b,c,d,X[k],S[k],K[k]);
      else if (k < 32) step = gg(a,b,c,d,X[(5*k+1)%16],S[k],K[k]);
      else if (k < 48) step = hh(a,b,c,d,X[(3*k+5)%16],S[k],K[k]);
      else step = ii(a,b,c,d,X[(7*k)%16],S[k],K[k]);
      a = d; d = c; c = b; b = step;
    }
    a0 = (a0 + a) | 0; b0 = (b0 + b) | 0; c0 = (c0 + c) | 0; d0 = (d0 + d) | 0;
  }
  // MD5 摘要按小端字节序输出每个状态字（Node digest() 的字节序）。
  var out = new Uint8Array(16);
  var words = [a0, b0, c0, d0];
  for (var wi = 0; wi < 4; wi++) {
    for (var bi = 0; bi < 4; bi++) {
      out[wi * 4 + bi] = (words[wi] >>> (bi * 8)) & 255;
    }
  }
  return out;
}

// SHA-1（纯 JS，对齐 Node crypto.createHash('sha1').digest() 的字节输出）。
// 澜音 v2 的 QQ 音乐签名 zzcSign 依赖 sha1；之前 createHash 一律走 MD5，
// 导致签名错误、QQ 搜索/热搜返回 code=500001。
function __mintSha1Digest(bytes) {
  var input = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);
  var len = input.length;
  var bitLen = len * 8;
  var withPad = ((((len + 8) >> 6) + 1) << 6);
  var buf = new Uint8Array(withPad);
  buf.set(input);
  buf[len] = 0x80;
  // 大端 64 位长度
  var hi = Math.floor(bitLen / 4294967296);
  var lo = bitLen >>> 0;
  buf[withPad - 8] = (hi >>> 24) & 255;
  buf[withPad - 7] = (hi >>> 16) & 255;
  buf[withPad - 6] = (hi >>> 8) & 255;
  buf[withPad - 5] = hi & 255;
  buf[withPad - 4] = (lo >>> 24) & 255;
  buf[withPad - 3] = (lo >>> 16) & 255;
  buf[withPad - 2] = (lo >>> 8) & 255;
  buf[withPad - 1] = lo & 255;
  var h0 = 0x67452301 | 0, h1 = 0xefcdab89 | 0, h2 = 0x98badcfe | 0,
      h3 = 0x10325476 | 0, h4 = 0xc3d2e1f0 | 0;
  var w = new Int32Array(80);
  function rotl(x, n) { return (x << n) | (x >>> (32 - n)); }
  for (var off = 0; off < withPad; off += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = (buf[off + t * 4] << 24) | (buf[off + t * 4 + 1] << 16) |
             (buf[off + t * 4 + 2] << 8) | (buf[off + t * 4 + 3]);
    }
    for (var t2 = 16; t2 < 80; t2++) {
      w[t2] = rotl(w[t2 - 3] ^ w[t2 - 8] ^ w[t2 - 14] ^ w[t2 - 16], 1);
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4;
    for (var k = 0; k < 80; k++) {
      var f, kc;
      if (k < 20) { f = (b & c) | ((~b) & d); kc = 0x5a827999 | 0; }
      else if (k < 40) { f = b ^ c ^ d; kc = 0x6ed9eba1 | 0; }
      else if (k < 60) { f = (b & c) | (b & d) | (c & d); kc = 0x8f1bbcdc | 0; }
      else { f = b ^ c ^ d; kc = 0xca62c1d6 | 0; }
      var temp = (rotl(a, 5) + f + e + kc + w[k]) | 0;
      e = d; d = c; c = rotl(b, 30); b = a; a = temp;
    }
    h0 = (h0 + a) | 0; h1 = (h1 + b) | 0; h2 = (h2 + c) | 0;
    h3 = (h3 + d) | 0; h4 = (h4 + e) | 0;
  }
  var out = new Uint8Array(20);
  var hs = [h0, h1, h2, h3, h4];
  for (var hi = 0; hi < 5; hi++) {
    out[hi * 4] = (hs[hi] >>> 24) & 255;
    out[hi * 4 + 1] = (hs[hi] >>> 16) & 255;
    out[hi * 4 + 2] = (hs[hi] >>> 8) & 255;
    out[hi * 4 + 3] = hs[hi] & 255;
  }
  return out;
}

// SHA-256（纯 JS，对齐 Node crypto.createHash('sha256').digest()）。
// 咪咕等平台的 sign 参数用 sha256，此前宿主只实现了 md5/sha1，
// 插件调用 createHash('sha256') 会直接抛错。
function __mintSha256Digest(bytes) {
  var input = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);
  var len = input.length;
  var bitLen = len * 8;
  var withPad = (((len + 8) >> 6) + 1) << 6;
  var buf = new Uint8Array(withPad);
  buf.set(input);
  buf[len] = 0x80;
  var hi = Math.floor(bitLen / 4294967296);
  var lo = bitLen >>> 0;
  buf[withPad - 8] = (hi >>> 24) & 255;
  buf[withPad - 7] = (hi >>> 16) & 255;
  buf[withPad - 6] = (hi >>> 8) & 255;
  buf[withPad - 5] = hi & 255;
  buf[withPad - 4] = (lo >>> 24) & 255;
  buf[withPad - 3] = (lo >>> 16) & 255;
  buf[withPad - 2] = (lo >>> 8) & 255;
  buf[withPad - 1] = lo & 255;

  var K = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ];
  var H = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  ];
  var w = new Int32Array(64);
  function rotr(x, n) { return (x >>> n) | (x << (32 - n)); }
  for (var off = 0; off < withPad; off += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = (buf[off + t * 4] << 24) | (buf[off + t * 4 + 1] << 16) |
             (buf[off + t * 4 + 2] << 8) | (buf[off + t * 4 + 3]);
    }
    for (var t2 = 16; t2 < 64; t2++) {
      var s0 = rotr(w[t2 - 15], 7) ^ rotr(w[t2 - 15], 18) ^ (w[t2 - 15] >>> 3);
      var s1 = rotr(w[t2 - 2], 17) ^ rotr(w[t2 - 2], 19) ^ (w[t2 - 2] >>> 10);
      w[t2] = (w[t2 - 16] + s0 + w[t2 - 7] + s1) | 0;
    }
    var a = H[0], b = H[1], c = H[2], d = H[3];
    var e = H[4], f = H[5], g = H[6], h = H[7];
    for (var k = 0; k < 64; k++) {
      var S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      var ch = (e & f) ^ ((~e) & g);
      var temp1 = (h + S1 + ch + K[k] + w[k]) | 0;
      var S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      var maj = (a & b) ^ (a & c) ^ (b & c);
      var temp2 = (S0 + maj) | 0;
      h = g; g = f; f = e; e = (d + temp1) | 0;
      d = c; c = b; b = a; a = (temp1 + temp2) | 0;
    }
    H[0] = (H[0] + a) | 0; H[1] = (H[1] + b) | 0;
    H[2] = (H[2] + c) | 0; H[3] = (H[3] + d) | 0;
    H[4] = (H[4] + e) | 0; H[5] = (H[5] + f) | 0;
    H[6] = (H[6] + g) | 0; H[7] = (H[7] + h) | 0;
  }
  var out = new Uint8Array(32);
  for (var oi = 0; oi < 8; oi++) {
    out[oi * 4] = (H[oi] >>> 24) & 255;
    out[oi * 4 + 1] = (H[oi] >>> 16) & 255;
    out[oi * 4 + 2] = (H[oi] >>> 8) & 255;
    out[oi * 4 + 3] = H[oi] & 255;
  }
  return out;
}

// 字节 → 文本编码工具（不依赖宿主 Buffer，避免真机 Array 版 Buffer 垫片丢字节）。
var __MINT_BASE64_CHARS =
  'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
function __bytesToHexLocal(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i++) {
    var b = bytes[i] & 255;
    out += (b < 16 ? '0' : '') + b.toString(16);
  }
  return out;
}
function __bytesToLatin1Local(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i] & 255);
  return out;
}
function __bytesToUtf8Local(bytes) {
  var out = '';
  var i = 0;
  while (i < bytes.length) {
    var b = bytes[i] & 255;
    var cp;
    if (b < 0x80) { cp = b; i += 1; }
    else if (b >= 0xc0 && b < 0xe0) {
      cp = ((b & 0x1f) << 6) | (bytes[i + 1] & 0x3f);
      i += 2;
    } else if (b >= 0xe0 && b < 0xf0) {
      cp = ((b & 0x0f) << 12) | ((bytes[i + 1] & 0x3f) << 6) | (bytes[i + 2] & 0x3f);
      i += 3;
    } else {
      cp = ((b & 0x07) << 18) | ((bytes[i + 1] & 0x3f) << 12) |
           ((bytes[i + 2] & 0x3f) << 6) | (bytes[i + 3] & 0x3f);
      i += 4;
    }
    if (cp > 0xffff) {
      cp -= 0x10000;
      out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
    } else {
      out += String.fromCharCode(cp);
    }
  }
  return out;
}
// 摘要字节对象：既是 Uint8Array（可直接当字节用），又能像 Node Buffer 一样
// 按 encoding 转成文本。插件里常见 `digest().toString('hex').toUpperCase()`
// （QQ 音乐 zzcSign 签名）这种写法，Uint8Array 自带的 toString 不认参数，
// 必须自己覆盖，否则签名会变成 "123,45,..."，导致 QQ 搜索/热搜全部失败。
function __mintDigestBytes(bytes) {
  var out = new Uint8Array(bytes.length);
  out.set(bytes);
  out.toString = function(encoding) {
    var enc = encoding ? String(encoding).toLowerCase() : '';
    if (enc === 'hex') return __bytesToHexLocal(out);
    if (enc === 'base64') return __bytesToBase64Local(out);
    if (enc === 'base64url') return __bytesToBase64UrlLocal(out);
    if (enc === 'latin1' || enc === 'binary') return __bytesToLatin1Local(out);
    return __bytesToUtf8Local(out);
  };
  // slice / subarray 必须保留上面的 toString 语义：
  // Uint8Array 自带的 slice/subarray 会新建一个「没有」自定义 toString 的数组，
  // 于是 buf.subarray(4).toString('utf-8') 又会退化成 "239,187,191,..."，
  // 歌词正文直接变乱码。
  out.slice = function(begin, end) {
    return __mintDigestBytes(Uint8Array.prototype.slice.call(out, begin, end));
  };
  out.subarray = function(begin, end) {
    return __mintDigestBytes(Uint8Array.prototype.subarray.call(out, begin, end));
  };
  return out;
}
// base64 是分片音频/DRM 解密的热路径：CDN 每个 Range 分片、WASM 每帧 PCM
// 都要过一次编解码。旧实现逐字符拼字符串 / 逐字节 push 进 JS 数组，在真机
// QuickJS 上 512KB 分片要几百毫秒，播放首帧与拖动进度都被它拖慢，大文件
// 还会因为几十万个数组元素把 JS 堆撑爆（高品质曲目闪退的根因）。
// 这里改为「码表 + Uint8Array 直写 + 分块 fromCharCode」的定长实现。
var __MINT_B64_CODES = null;
var __MINT_B64_LOOKUP = null;
function __mintB64Codes() {
  if (__MINT_B64_CODES) return __MINT_B64_CODES;
  var table = new Uint8Array(64);
  for (var i = 0; i < 64; i++) table[i] = __MINT_BASE64_CHARS.charCodeAt(i);
  __MINT_B64_CODES = table;
  return table;
}
function __mintB64Lookup() {
  if (__MINT_B64_LOOKUP) return __MINT_B64_LOOKUP;
  var table = new Int16Array(128);
  for (var i = 0; i < 128; i++) table[i] = -1;
  for (var j = 0; j < 64; j++) table[__MINT_BASE64_CHARS.charCodeAt(j)] = j;
  // base64url：'-' 等价 '+'、'_' 等价 '/'；其余字符（'='、换行）按非法跳过。
  table[45] = 62;
  table[95] = 63;
  __MINT_B64_LOOKUP = table;
  return table;
}
function __mintAsciiFromCodes(codes) {
  var length = codes.length;
  var parts = [];
  var step = 8192;
  for (var at = 0; at < length; at += step) {
    var end = Math.min(length, at + step);
    var piece = String.fromCharCode.apply(null, codes.subarray(at, end));
    // 少数引擎不接受 typed array 作为 apply 的第二参数，长度对不上就退回数组。
    if (typeof piece !== 'string' || piece.length !== end - at) {
      var chunk = [];
      for (var i = at; i < end; i++) chunk.push(codes[i]);
      piece = String.fromCharCode.apply(null, chunk);
    }
    parts.push(piece);
  }
  return parts.join('');
}
function __bytesToBase64Local(bytes) {
  var length = bytes.length;
  if (!length) return '';
  var codes = __mintB64Codes();
  var outLength = ((length + 2) / 3 | 0) * 4;
  var chars = new Uint8Array(outLength);
  var at = 0;
  var i = 0;
  var end = length - (length % 3);
  for (; i < end; i += 3) {
    var b0 = bytes[i] & 255;
    var b1 = bytes[i + 1] & 255;
    var b2 = bytes[i + 2] & 255;
    chars[at++] = codes[b0 >> 2];
    chars[at++] = codes[((b0 & 3) << 4) | (b1 >> 4)];
    chars[at++] = codes[((b1 & 15) << 2) | (b2 >> 6)];
    chars[at++] = codes[b2 & 63];
  }
  var rest = length - i;
  if (rest > 0) {
    var r0 = bytes[i] & 255;
    var r1 = rest > 1 ? bytes[i + 1] & 255 : 0;
    chars[at++] = codes[r0 >> 2];
    chars[at++] = codes[((r0 & 3) << 4) | (r1 >> 4)];
    chars[at++] = rest > 1 ? codes[(r1 & 15) << 2] : 61;
    chars[at++] = 61;
  }
  return __mintAsciiFromCodes(chars);
}
function __bytesToBase64UrlLocal(bytes) {
  return __bytesToBase64Local(bytes)
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
}
function __mintBase64ToBytesLocal(text) {
  var input = String(text || '');
  var length = input.length;
  if (!length) return new Uint8Array(0);
  var lookup = __mintB64Lookup();
  var out = new Uint8Array((((length + 3) >> 2) * 3) + 3);
  var at = 0;
  var buffer = 0;
  var bits = 0;
  for (var i = 0; i < length; i++) {
    var code = input.charCodeAt(i);
    var value = code < 128 ? lookup[code] : -1;
    if (value < 0) continue;
    buffer = ((buffer << 6) | value) & 0xffffff;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out[at++] = (buffer >> bits) & 255;
    }
  }
  if (at === out.length) return out;
  var exact = new Uint8Array(at);
  exact.set(out.subarray(0, at));
  return exact;
}
function __mintBase64ToArrayBuffer(text) {
  // 解码结果长度精确，直接交出底层 buffer，避免再逐字节复制一遍。
  return __mintBase64ToBytesLocal(text).buffer;
}
function __mintWantsBinary(responseType) {
  var value = String(responseType || '').toLowerCase();
  return value === 'arraybuffer' || value === 'bytearray' ||
    value === 'binary' || value === 'bytes';
}

function __mintBufferLike(value) {
  if (value == null) return new Uint8Array(0);
  if (typeof value === 'string') {
    // Node 的 crypto.update(string) 按 UTF-8 编码。旧实现用 charCodeAt & 0xff
    // 把中文截成单字节，导致含中文的网易 eapi digest / 咪咕 sign 全部错误。
    var out = [];
    for (var i = 0; i < value.length; i++) {
      var c = value.charCodeAt(i);
      if (c < 0x80) { out.push(c); continue; }
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < value.length) {
        var c2 = value.charCodeAt(i + 1);
        if (c2 >= 0xdc00 && c2 <= 0xdfff) {
          i++;
          var cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
          out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63),
                   0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
          continue;
        }
      }
      if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
      else out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    }
    return new Uint8Array(out);
  }
  if (value instanceof Uint8Array) return value;
  if (Array.isArray(value)) return new Uint8Array(value);
  return new Uint8Array(0);
}

var __mintCryptoModule = {
  createHash: function(algorithm) {
    var algo = String(algorithm || 'md5').toLowerCase();
    var chunks = [];
    return {
      update: function(data) {
        chunks.push(__mintBufferLike(data));
        return this;
      },
      // 对齐 Node crypto 的 digest(encoding) 语义：
      //   digest('hex')    -> hex 字符串
      //   digest('base64') -> base64 字符串
      //   digest()         -> 字节（Buffer/Uint8Array）
      // 官方 SDK（@shiqianjiang/ceru-plugin-sdk）就是这套语义；此前宿主一律
      // 返回 hex 字符串，插件里 "需要字节" 的地方（如 QQ 签名、酷狗 hash）
      // 会拿到字符串而算错。
      digest: function(encoding) {
        var total = 0;
        for (var i = 0; i < chunks.length; i++) total += chunks[i].length;
        var merged = new Uint8Array(total);
        var offset = 0;
        for (var j = 0; j < chunks.length; j++) {
          merged.set(chunks[j], offset);
          offset += chunks[j].length;
        }
        // 按算法分发：QQ 音乐签名用 sha1，其余默认 md5。
        var bytes = algo === 'sha256'
            ? __mintSha256Digest(merged)
            : (algo === 'sha1' || algo === 'sha-1')
                ? __mintSha1Digest(merged)
                : __mintMd5Digest(merged);
        var enc = encoding ? String(encoding).toLowerCase() : '';
        if (enc === 'base64') return __bytesToBase64Local(bytes);
        if (enc === 'base64url') return __bytesToBase64UrlLocal(bytes);
        if (enc === 'latin1' || enc === 'binary') return __bytesToLatin1Local(bytes);
        if (enc === 'utf8' || enc === 'utf-8') return __bytesToUtf8Local(bytes);
        if (!enc) return __mintDigestBytes(bytes);
        return __bytesToHexLocal(bytes);
      }
    };
  },
  randomBytes: function(size) {
    return __mintDigestBytes(__mintBufferLike(cerumusic.utils.crypto.randomBytes(size)));
  },
  randomUUID: function() {
    try {
      if (typeof crypto !== 'undefined' && crypto && typeof crypto.randomUUID === 'function') {
        return crypto.randomUUID();
      }
    } catch (e) {}
    var hex = '0123456789abcdef';
    var out = '';
    for (var i = 0; i < 36; i++) {
      if (i === 8 || i === 13 || i === 18 || i === 23) { out += '-'; continue; }
      if (i === 14) { out += '4'; continue; }
      var r = Math.floor(Math.random() * 16);
      if (i === 19) r = (r & 0x3) | 0x8;
      out += hex.charAt(r);
    }
    return out;
  },
  publicEncrypt: function(options, buffer) {
    // 同步 RSA：网易 eapi 的 encSecKey 必须同步拿到字节，且返回值需是真正的
    // Buffer（带 toString('hex')），否则插件 .toString("hex") 会得到 "212,115,..."。
    var res = sendMessage('syncCrypto', JSON.stringify({
      action: 'rsaEncrypt',
      data: binaryToBase64(__mintBufferLike(buffer)),
      key: options.key
    }));
    return Buffer.from(__base64ToBytes(typeof res === 'string' ? res : ''));
  },
  constants: { RSA_NO_PADDING: 3, RSA_PKCS1_PADDING: 1 },
  // Node 风格 Cipher：插件会 `Buffer.concat([cipher.update(buf), cipher.final()])`。
  // 必须同步返回字节：网易 eapi 依赖此路径。旧实现走 Dart 异步桥返回 Promise，
  // 导致 Buffer.concat 拿到空数据、加密失败。改用纯 JS 同步 AES-128 实现。
  //
  // 返回值必须是「Buffer 语义」而不是裸 Uint8Array：Uint8Array.prototype.toString
  // 忽略参数，插件里 `cipher.final().toString('hex')` 会得到 "188,43,203,..."
  // 这种逗号串。网易云 eapi 的 params 正是这样拼的
  // （cipher.update(text).toString('hex') + cipher.final().toString('hex')），
  // 逗号串会让服务端解密失败并返回**空 body**，插件侧 JSON.parse('') 抛
  // "unexpected end of input"，表现为扫码登录二维码加载不出来。
  createCipheriv: function(algorithm, key, iv) {
    var chunks = [];
    var total = 0;
    return {
      update: function(data) {
        var bytes = __mintBufferLike(data);
        chunks.push(bytes);
        total += bytes.length;
        // 与 Node 一致：update() 只吐出已凑满的整块，剩余字节留给 final()。
        // 这里统一在 final() 里一次性加密并补 PKCS#7 填充，因此 update() 返回空
        // 字节；`update().toString('hex') + final().toString('hex')` 与
        // `Buffer.concat([update(), final()])` 得到的密文与 Node 完全一致。
        return __mintDigestBytes(new Uint8Array(0));
      },
      final: function() {
        var merged = new Uint8Array(total);
        var off = 0;
        for (var i = 0; i < chunks.length; i++) {
          merged.set(chunks[i], off);
          off += chunks[i].length;
        }
        return __mintDigestBytes(
          __aesEncryptSync(merged, algorithm, key, iv));
      }
    };
  },
  // 官方 SDK 提供 createDecipheriv；酷我（kw）的榜单/歌词用 AES-128-ECB 解密，
  // 缺少该方法会直接抛 "createDecipheriv is not a function"。
  createDecipheriv: function(algorithm, key, iv) {
    var chunks = [];
    var total = 0;
    return {
      update: function(data) {
        var bytes = __mintBufferLike(data);
        chunks.push(bytes);
        total += bytes.length;
        return __mintDigestBytes(new Uint8Array(0));
      },
      final: function() {
        var merged = new Uint8Array(total);
        var off = 0;
        for (var i = 0; i < chunks.length; i++) {
          merged.set(chunks[i], off);
          off += chunks[i].length;
        }
        return __mintDigestBytes(
          __aesDecryptSync(merged, algorithm, key, iv));
      }
    };
  }
};

function binaryToBase64(bytes) {
  // 不依赖 btoa：真机 QuickJS 没有 btoa，且部分实现对二进制字符串处理不一致。
  return __bytesToBase64Local(bytes);
}

var __mintLegacyHttp = null;

// CeruMusic 的 http.get/post 返回带 headers/status 的响应对象，但部分宿主
// 插件习惯直接拿 data。这里在 data 上挂非枚举的 headers/status/data，
// 两种写法都能用，且 JSON.stringify(response) 不包含这些附加字段。
// 宿主在网络失败/权限被拒时会返回 {status, headers, body, error}。
// CeruMusic 的宿主是直接抛错的（http.request 失败 → Promise reject），
// 插件因此能拿到「网络请求失败」这类可读原因。若把 error 当成正常响应返回，
// 插件会继续解析空 body：JSON.parse('') 在 QuickJS 里抛
// "unexpected end of input"，用户只看到一句无意义的红字。
// 这里对齐 CeruMusic：宿主带 error 时直接 reject。
function __mintV2HttpHostError(response) {
  if (!response || !response.error) return null;
  var raw = response.error;
  var message = (typeof raw === 'string') ? raw : (raw.message || String(raw));
  var error = new Error(message || '网络请求失败');
  if (raw && raw.code) error.code = raw.code;
  return error;
}

function __mintV2WrapHttpData(r) {
  var data = (r && r.data !== undefined) ? r.data : null;
  var isObject = data !== null &&
    (typeof data === 'object' || typeof data === 'function');
  var wrapped = isObject ? data : Object(data);
  try {
    Object.defineProperty(wrapped, 'headers', {
      value: (r && r.headers) || {}, enumerable: false, configurable: true
    });
    Object.defineProperty(wrapped, 'status', {
      value: (r && r.status) || 0, enumerable: false, configurable: true
    });
    // 只给原始值补 data；对象本身可能已有 data 字段，覆盖会破坏响应结构。
    if (!isObject) {
      Object.defineProperty(wrapped, 'data', {
        value: data, enumerable: false, configurable: true
      });
    }
  } catch (e) {}
  return wrapped;
}

function __mintCreateLegacyHttpBridge(ctx) {
  return {
    httpFetch: function(url, options) {
      var opts = options || {};
      // 对齐 CeruMusic SDK legacy-http：对象 body 必须 JSON.stringify 并设
      // Content-Type: application/json，否则 Dart 宿主会把 Map 当表单编码，
      // 而插件的签名（如 QQ zzcSign）是按 JSON.stringify 算的 → 500001。
      var headers = {};
      if (opts.headers) {
        Object.keys(opts.headers).forEach(function(k) {
          if (opts.headers[k] != null) headers[k] = String(opts.headers[k]);
        });
      }
      var body = opts.body != null ? opts.body : (opts.form != null ? opts.form : null);
      if (opts.form != null && typeof opts.form !== 'string') {
        var parts = [];
        Object.keys(opts.form).forEach(function(k) {
          if (opts.form[k] != null)
            parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(opts.form[k])));
        });
        body = parts.join('&');
        if (!Object.keys(headers).some(function(k) { return k.toLowerCase() === 'content-type'; }))
          headers['Content-Type'] = 'application/x-www-form-urlencoded';
      } else if (body != null && typeof body !== 'string') {
        body = JSON.stringify(body);
        if (!Object.keys(headers).some(function(k) { return k.toLowerCase() === 'content-type'; }))
          headers['Content-Type'] = 'application/json';
      }
      var promise = ctx.http.create({ permissionKey: 'network', requestPermission: true })
        .request(String(url), {
          method: opts.method || 'GET',
          headers: headers,
          body: body,
          timeoutMs: opts.timeout || 15000
        })
        .then(function(response) {
          // create().request() 现在返回 {status, headers, data}
          var body = (response && response.data !== undefined) ? response.data : response;
          return {
            body: body,
            statusCode: (response && response.status) || 200,
            headers: (response && response.headers) || {},
            raw: body,
            url: String(url),
            promise: Promise.resolve({
              body: body,
              status: (response && response.status) || 200,
              headers: (response && response.headers) || {}
            })
          };
        });
      return { promise: promise, cancelHttp: function() {} };
    },
    withOperation: function(operation, fn) {
      return Promise.resolve().then(function() { return fn(); });
    }
  };
}

// Node 的 zlib 同时支持「同步返回值」和「回调」两种用法，插件里两种都有：
// QQ 歌词用同步的 unzipSync，酷狗 krc 用回调的 inflate(buf, cb)。
// 回调版必须真的把回调调起来，否则插件里包着它的 Promise 永远不会 settle，
// 歌词请求会一直挂到插件调用超时。
function __mintMaybeCallback(callback, fn) {
  if (typeof callback === 'function') {
    try {
      callback(null, fn());
    } catch (e) {
      callback(e, null);
    }
    return undefined;
  }
  return fn();
}

// zlib 结果按 Node 的 Buffer 语义返回：既是字节，又能 toString(enc) 取文本。
//
// 直接把 Uint8Array 交出去会出事：Uint8Array.toString() 忽略参数，
// 插件里的 decompressed.toString("utf-8") 会得到 "239,187,191,..." 这种
// 逗号串 —— QQ 的 QRC 逐字歌词、酷狗的 krc 歌词都会变成乱码。
function __mintInflateBytes(input) {
  return __mintDigestBytes(__mintInflateSync(input));
}

var __mintHostModules = {
  '@ceru/crypto': __mintCryptoModule,
  '@ceru/compression': {
    zlibSync: function(data) { return cerumusic.utils.zlib.deflate(data); },
    // QQ 歌词解密用 unzipSync，必须同步返回字节；走 Dart 异步桥会失败。
    unzlibSync: function(data) { return __mintInflateBytes(data); },
    unzipSync: function(data) { return __mintInflateBytes(data); },
    inflateSync: function(data) { return __mintInflateBytes(data); },
    // Node 的 zlib 同时支持回调风格：inflate(buf, (err, result) => {})。
    // 酷狗 krc 歌词解密用的就是回调版
    //   inflate(buf, (err, result) => { err ? reject(err) : resolve(result) })
    // 宿主此前只提供同步版，插件那个 Promise 永远不会 settle，
    // 歌词请求会一直挂到插件调用超时（30s），表现为「酷狗有歌无词」。
    inflate: function(data, callback) {
      return __mintMaybeCallback(callback, function() {
        return __mintInflateBytes(data);
      });
    },
    unzip: function(data, callback) {
      return __mintMaybeCallback(callback, function() {
        return __mintInflateBytes(data);
      });
    },
    unzlib: function(data, callback) {
      return __mintMaybeCallback(callback, function() {
        return __mintInflateBytes(data);
      });
    },
    deflate: function(data, callback) {
      return __mintMaybeCallback(callback, function() {
        return cerumusic.utils.zlib.deflate(data);
      });
    }
  },
  '@ceru/encoding': {
    buffer: { from: function(v, e) { return Buffer.from(v, e); } }
  },
  '@ceru/legacy-http': {
    createLegacyHttpBridge: __mintCreateLegacyHttpBridge
  },
  '@ceru/http': {
    create: function() {
      return {
        request: function(url, opts) {
          return __mintV2HostCall('http.request', {
            url: String(url), options: opts || {}
          }).then(function(result) {
            // create().request() 的标准返回是 {status, headers, data}。
            // 宿主错误返回可能只有 {error}，插件读 response.headers.location
            // 会崩，这里统一补齐。
            var body = result && result.body !== undefined ? result.body : null;
            if (opts && __mintWantsBinary(opts.responseType) &&
                result && result.bodyEncoding === 'base64') {
              body = __mintBase64ToArrayBuffer(body);
            }
            if (result && result.headers && result.status !== undefined &&
                result.body !== undefined) {
              return {
                status: result.status,
                headers: result.headers,
                data: body
              };
            }
            return {
              status: (result && result.status !== undefined) ? result.status : 0,
              headers: (result && result.headers) || {},
              data: body,
              error: result && result.error
            };
          });
        }
      };
    }
  },
  '@ceru/ui': { notify: function(input) { return __mintV2HostCall('ui.notify', input); } },
  '@ceru/socket': {},
  '@ceru/library': {},
  '@ceru/account': {},
  '@ceru/player': {},
  '@ceru/tools': { lodash: {} }
};

globalThis.__ceruRequire = function(name) {
  var key = String(name || '');
  // 与 CeruMusic v2 sandbox 一致：'ceru' 返回当前上下文，'lodash' 返回宿主
  // 注入的 Lodash 兼容层，其余为受控内建模块。
  if (key === 'ceru') {
    return globalThis.__ceruContext || globalThis.__mintV2Ctx || {};
  }
  if (key === 'lodash') {
    return globalThis.__mintLodash ||
      (globalThis.__ceruContext && globalThis.__ceruContext.utils
        ? globalThis.__ceruContext.utils.lodash
        : {}) ||
      {};
  }
  if (!Object.prototype.hasOwnProperty.call(__mintHostModules, name)) {
    throw new Error('Module is not provided by this Host: ' + name);
  }
  return __mintHostModules[name];
};

function __mintV2LogMessage(args) {
  return Array.prototype.slice.call(args).map(function (value) {
    if (typeof value === 'string') return value;
    try { return JSON.stringify(value); } catch (e) { return String(value); }
  }).join(' ');
}

function __mintV2MakeCtx(config) {
  var manifest = config.manifest || {};
  var self = {
    plugin: {
      id: __mintV2PluginId,
      version: manifest.version || '',
      manifest: manifest,
      info: { id: manifest.id, name: manifest.name, version: manifest.version }
    },
    host: { getInfo: function() { return Promise.resolve({ hostApi: '2.0.0', version: 'mintmusic-v2' }); } },
    app: { getInfo: function() { return __mintV2HostCall('app.getInfo', {}); } },
    capabilities: {
      list: function() { return __mintV2HostCall('capabilities.list', {}); },
      get: function(name) { return __mintV2HostCall('capabilities.get', { name: String(name || '') }); }
    },
    events: {
      on: function(name, handler) {
        var key = String(name || '');
        if (typeof handler !== 'function') return { dispose: function() {} };
        var list = __mintV2Events[key] || (__mintV2Events[key] = []);
        list.push(handler);
        var dispose = function() {
          var index = list.indexOf(handler);
          if (index >= 0) list.splice(index, 1);
        };
        __mintV2Effects.push(dispose);
        return { dispose: dispose };
      }
    },
    config: {
      get: function(key, fallback) {
        var cfg = (config && config.config && typeof config.config === 'object')
          ? config.config : (config || {});
        if (key === undefined || key === null) return Promise.resolve(cfg);
        var value = cfg[key];
        return Promise.resolve(value === undefined ? fallback : value);
      },
      has: function(key) {
        var cfg = (config && config.config && typeof config.config === 'object')
          ? config.config : (config || {});
        return Promise.resolve(Object.prototype.hasOwnProperty.call(cfg, key));
      },
      set: function(key, value) {
        return __mintV2HostCall('config.set', { key: key, value: value });
      }
    },
    storage: {
      // CeruMusic v2 的 ctx.storage.get() 直接返回存储值；宿主返回的
      // {value: ...} 必须在这里拆包，否则账号插件读不到已保存的 Cookie。
      get: function(key) {
        return __mintV2HostCall('storage.get', { key: key }).then(function(result) {
          return result && typeof result === 'object' && 'value' in result
            ? result.value : result;
        });
      },
      set: function(key, value) { return __mintV2HostCall('storage.set', { key: key, value: value }); },
      delete: function(key) { return __mintV2HostCall('storage.delete', { key: key }); }
    },
    log: {
      debug: function() { sendMessage('pluginLog', JSON.stringify({ level: 'debug', message: __mintV2LogMessage(arguments) })); },
      info: function() { sendMessage('pluginLog', JSON.stringify({ level: 'info', message: __mintV2LogMessage(arguments) })); },
      warn: function() { sendMessage('pluginLog', JSON.stringify({ level: 'warn', message: __mintV2LogMessage(arguments) })); },
      error: function() { sendMessage('pluginLog', JSON.stringify({ level: 'error', message: __mintV2LogMessage(arguments) })); }
    },
    utils: { lodash: {} },
    effects: {
      add: function(disposer) {
        if (typeof disposer === 'function') __mintV2Effects.push(disposer);
        return disposer;
      }
    },
    // 对齐 CeruMusic v2 HTTP 协议：
    // - http.request(...) -> Promise<{status, headers, body}>（body 已被宿主 JSON 解析）
    // - http.create(opts).request(...) -> Promise<{status, headers, data}>
    // - http.create(opts).get/post(...) -> 直接返回 data
    http: {
      request: function(input) {
        return __mintV2HostCall('http.request', input || {}).then(function(result) {
          // 权限拒绝等错误返回可能只有 {error}；插件按标准响应对象读
          // response.headers.location，这里统一补齐 status/headers/body。
          var response = (result && result.headers &&
              result.status !== undefined && result.body !== undefined)
            ? result
            : {
                status: (result && result.status !== undefined) ? result.status : 0,
                headers: (result && result.headers) || {},
                body: (result && result.body !== undefined) ? result.body : null,
                error: result && result.error
              };
          // 宿主带 error 时按 CeruMusic 语义 reject：插件能拿到可读原因，
          // 而不是继续解析一个空 body 然后抛 "unexpected end of input"。
          var hostError = __mintV2HttpHostError(response);
          if (hostError) throw hostError;
          // Apple Music 等插件用 responseType=arraybuffer 读取 CDN 分片，
          // 宿主用 base64 传字节，JS 侧必须还原为真正的 ArrayBuffer。
          if (input && __mintWantsBinary(input.responseType) &&
              response.bodyEncoding === 'base64') {
            var copy = {
              status: response.status,
              headers: response.headers,
              body: __mintBase64ToArrayBuffer(response.body),
              error: response.error
            };
            return copy;
          }
          return response;
        });
      },
      create: function(options) {
        var opts = options || {};
        function buildUrl(address) {
          var u = String(address || '');
          if (opts.baseURL) {
            try { u = new URL(u, opts.baseURL).href; } catch (e) {}
          }
          return u;
        }
        function appendQueryParams(url, query) {
          if (!query || typeof query !== 'object') return url;
          var pairs = [];
          Object.keys(query).forEach(function(key) {
            var values = Array.isArray(query[key]) ? query[key] : [query[key]];
            values.forEach(function(value) {
              if (value != null) {
                pairs.push(encodeURIComponent(key) + '=' + encodeURIComponent(String(value)));
              }
            });
          });
          if (!pairs.length) return url;
          return url + (url.indexOf('?') >= 0 ? '&' : '?') + pairs.join('&');
        }
        function httpRequest(address, input) {
          var inp = input || {};
          var url = buildUrl(address);
          // 不依赖 URL/searchParams polyfill：QuickJS 里 URL.href 不是 live getter，
          // 改 searchParams 后 href 不会更新，导致查询参数丢失、服务返回 403。
          url = appendQueryParams(url, inp.query);
          var headers = Object.assign({}, opts.headers || {}, inp.headers || {});
          var body = inp.body;
          if (inp.json !== undefined) {
            body = JSON.stringify(inp.json);
            if (!Object.keys(headers).some(function(k) { return k.toLowerCase() === 'content-type'; }))
              headers['Content-Type'] = 'application/json';
          }
          if (inp.form) {
            body = new URLSearchParams(Object.entries(inp.form)
              .filter(function(item) { return item[1] != null; })
              .map(function(item) { return [item[0], String(item[1])]; })).toString();
            if (!Object.keys(headers).some(function(k) { return k.toLowerCase() === 'content-type'; }))
              headers['Content-Type'] = 'application/x-www-form-urlencoded';
          }
          var permissionKey = inp.permissionKey ??
            (typeof opts.permissionKey === 'function'
              ? opts.permissionKey(url)
              : (opts.permissionKey || 'network'));
          return __mintV2HostCall('http.request', {
            permissionKey: permissionKey,
            url: url,
            method: String(inp.method || 'GET').toUpperCase(),
            headers: headers,
            body: body,
            credential: inp.credential,
            timeoutMs: inp.timeoutMs,
            operation: inp.operation || __mintV2Operation()
          }).then(function(result) {
            var response = {
              status: result && result.status !== undefined ? result.status : 0,
              headers: result && result.headers ? result.headers : {},
              data: result && result.body !== undefined ? result.body : null
            };
            // 诊断：非 2xx 或业务码非 0/200 时把真实响应打到 logcat，
            // 便于定位 401/403/429（鉴权/限流）这类触发插件冷却的根因。
            if (response.status < 200 || response.status >= 300 ||
                (response.data && typeof response.data === 'object' &&
                 response.data.code !== undefined &&
                 [0, 200].indexOf(Number(response.data.code)) < 0)) {
              try {
                sendMessage('pluginLog', JSON.stringify({
                  level: 'warn',
                  message: '[V2Http] ' + String(inp.method || 'GET') + ' ' + url +
                    ' => status=' + response.status +
                    ' code=' + (response.data && response.data.code !== undefined ? response.data.code : '-') +
                    ' body=' + JSON.stringify(response.data).slice(0, 240)
                }));
              } catch (e) {}
            }
            if (inp.throwHttpErrors !== false && (response.status < 200 || response.status >= 300)) {
              throw new Error('HTTP ' + response.status);
            }
            return response;
          });
        }
        return {
          request: httpRequest,
          authorize: function() { return Promise.resolve(); },
          get: function(address, input) {
            var next = Object.assign({}, input || {}, { method: 'GET' });
            return httpRequest(address, next).then(__mintV2WrapHttpData);
          },
          post: function(address, input) {
            var next = Object.assign({}, input || {}, { method: 'POST' });
            return httpRequest(address, next).then(__mintV2WrapHttpData);
          }
        };
      }
    },
    request: function(url, options) {
      return __mintV2HostCall('http.request',
        Object.assign({}, options || {}, { url: String(url) }))
        .then(function(result) {
          // 宿主的权限/网络错误返回可能只有 {error}，插件按标准响应对象读
          // response.headers.location，这里统一补齐 status/headers/body。
          var response;
          if (result && result.headers && result.status !== undefined &&
              result.body !== undefined) {
            response = result;
          } else {
            response = {
              status: (result && result.status !== undefined) ? result.status : 0,
              headers: (result && result.headers) || {},
              body: (result && result.body !== undefined) ? result.body : null,
              error: result && result.error
            };
          }
          var hostError = __mintV2HttpHostError(response);
          if (hostError) throw hostError;
          return response;
        });
    },
    playback: {
      success: function(result) { return Object.assign({ ok: true }, result || {}); },
      failure: function(error) { return { ok: false, error: error || { code: 'UNKNOWN', message: '未知错误' } }; }
    },
    // 对齐 CeruMusic v2：权限查询/申请返回 {status}，返回裸对象而非抛异常。
    // 宿主未实现细粒度权限时一律返回 denied（绝不返回 granted），
    // 这样插件内部的 `status !== 'granted'` 分支会走安全降级，不会崩。
    permissions: {
      getGranted: function() { return Promise.resolve([]); },
      query: function(input) {
        return __mintV2HostCall('permissions.query', input || {})
          .then(function(r) { return (r && typeof r.status === 'string') ? r : { status: 'denied' }; })
          ['catch'](function() { return { status: 'denied' }; });
      },
      request: function(input) {
        return __mintV2HostCall('permissions.request', input || {})
          .then(function(r) { return (r && typeof r.status === 'string') ? r : { status: 'denied' }; })
          ['catch'](function() { return { status: 'denied' }; });
      },
      requestGroup: function(input) {
        return Promise.resolve({ status: 'denied', grants: [] });
      }
    },
    ui: {
      notify: function(input) { return __mintV2HostCall('ui.notify', input); },
      // toast 在 CeruMusic 里是本地消息、立即 resolve，不抛异常。
      toast: function(input) {
        var message = (input && input.message) ? String(input.message) : '';
        if (message) sendMessage('pluginLog', JSON.stringify({ level: (input && input.level) || 'info', message: message }));
        return __mintV2HostCall('ui.notify', { message: message, level: (input && input.level) || 'info' })
          ['catch'](function() { return null; });
      },
      openView: function(surfaceId) { return __mintV2HostCall('ui.openView', { surfaceId: String(surfaceId || '') }); },
      closeView: function(surfaceId) { return __mintV2HostCall('ui.closeView', { surfaceId: String(surfaceId || '') }); },
      setState: function(surfaceId, state) {
        return __mintV2HostCall('ui.setState', { surfaceId: String(surfaceId || ''), state: state || {} });
      },
      progress: {
        create: function(input) { return __mintV2HostCall('ui.progress.create', input || {}); },
        update: function(id, input) { return __mintV2HostCall('ui.progress.update', Object.assign({ id: id }, input || {})); },
        close: function(id) { return __mintV2HostCall('ui.progress.close', { id: id }); }
      },
      dialogs: {
        confirm: function(input) {
          return __mintV2HostCall('ui.dialogs.confirm', input || {})['then'](function(v) { return v === true; })['catch'](function() { return false; });
        },
        prompt: function() { return Promise.resolve(null); },
        pickPlaylist: function(input) { return __mintV2HostCall('ui.dialogs.pickPlaylist', input || {})['catch'](function() { return null; }); }
      },
      playlistImport: {
        open: function(input) { return __mintV2HostCall('ui.playlistImport.open', input || {})['catch'](function() { return null; }); }
      },
      pluginUpdate: {
        request: function() { return Promise.resolve(); }
      }
    },
    lyricConverters: {
      register: function(id, impl) {
        __mintV2Register('lyric-converter', id, {});
        return { dispose: function() { __mintV2Unregister('lyric-converter', id); } };
      }
    },
    files: {
      pick: function(input, operation) {
        return __mintV2HostCall('files.pick', Object.assign({}, input || {}, { operation: operation || __mintV2Operation() }));
      },
      readBase64: function(handle, options) {
        return __mintV2HostCall('files.readBase64', Object.assign({}, options || {}, { handle: handle }));
      },
      readText: function(handle, options) {
        return __mintV2HostCall('files.readText', Object.assign({}, options || {}, { handle: handle }));
      }
    },
    library: {
      playlists: {
        list: function() { return __mintV2HostCall('library.playlists.list', {}); },
        getTracks: function(input) { return __mintV2HostCall('library.playlists.getTracks', input || {}); },
        import: function(input) { return __mintV2HostCall('library.playlists.import', input || {}); }
      }
    },
    playlistImporters: {
      register: function(id, impl) {
        __mintV2Importers[id] = impl;
        __mintV2Register('playlist-importer', id, {});
        return { dispose: function() { __mintV2Unregister('playlist-importer', id); delete __mintV2Importers[id]; } };
      }
    },
    actions: {
      register: function(id, handler) {
        __mintV2Register('action', id, {});
        __mintV2Actions[id] = handler;
        return { dispose: function() { __mintV2Unregister('action', id); delete __mintV2Actions[id]; } };
      }
    },
    providers: {
      register: function(id, implementation) {
        var methods = [];
        var groups = implementation || {};
        Object.keys(groups).forEach(function(group) {
          var value = groups[group];
          if (value && typeof value === 'object') {
            Object.keys(value).forEach(function(name) {
              if (typeof value[name] === 'function') methods.push(group + '.' + name);
            });
          }
        });
        __mintV2Providers[id] = implementation;
        __mintV2Register('provider', id, { methods: methods });
        return { dispose: function() { __mintV2Unregister('provider', id); delete __mintV2Providers[id]; } };
      }
    },
    guests: {
      list: function() { return __mintV2HostCall('guests.list', {}).then(function(list) { __mintV2Guests = list || []; return __mintV2Guests; }); },
      import: function(adapterId) { return __mintV2HostCall('guests.import', { adapterId: adapterId }); },
      select: function(guestId) { return __mintV2HostCall('guests.select', { guestId: guestId }); },
      remove: function(guestId) { return __mintV2HostCall('guests.remove', { guestId: guestId }); },
      invoke: function(guestId, method, input, operation) {
        return __mintV2HostCall('guests.invoke', { guestId: guestId, method: method, input: input, operation: operation || __mintV2Operation() });
      }
    }
  };

  // 补齐 CeruMusic SDK PluginContext / HostServices 声明、但 Flutter 宿主尚未
  // 接入的能力。缺失时若留 undefined，插件一调用就抛 "not a function"，且栈
  // 只指向插件 bundle 内的某一行，无法定位；统一返回 rejected Promise 后，
  // 插件的 .catch / 能力探测能正常工作，错误也会明确指出服务名。
  var __mintV2Unsupported = function (name) {
    return function () {
      return Promise.reject(new Error('当前宿主未实现: ' + name));
    };
  };
  var __mintV2ServiceMethods = {
    account: ['getSession', 'getProfile', 'openLogin'],
    player: ['getState', 'play', 'pause', 'next', 'previous', 'seek', 'setVolume', 'setMode'],
    queue: ['get', 'append', 'replace', 'remove', 'reorder'],
    favorites: ['contains', 'add', 'remove'],
    history: ['list'],
    downloads: ['list', 'create', 'pause', 'resume', 'cancel', 'retry', 'reveal'],
    clipboard: ['readText', 'writeText'],
    localMusic: ['list', 'scan', 'getTags', 'writeTags'],
    settings: ['get', 'update'],
    window: ['control'],
    hotkeys: ['register'],
    sharing: ['create', 'revoke', 'resolve'],
    rooms: ['getState', 'join', 'leave', 'requestTrack'],
    devices: ['list', 'select'],
    ai: ['generate'],
    tasks: ['schedule', 'cancel']
  };
  Object.keys(__mintV2ServiceMethods).forEach(function (service) {
    var existing = self[service];
    if (existing && typeof existing === 'object') {
      __mintV2ServiceMethods[service].forEach(function (method) {
        if (typeof existing[method] !== 'function') {
          existing[method] = __mintV2Unsupported(service + '.' + method);
        }
      });
      return;
    }
    var stub = {};
    __mintV2ServiceMethods[service].forEach(function (method) {
      stub[method] = __mintV2Unsupported(service + '.' + method);
    });
    self[service] = stub;
  });
  if (typeof self.app.openSettings !== 'function') {
    self.app.openSettings = __mintV2Unsupported('app.openSettings');
  }
  if (typeof self.app.openExternal !== 'function') {
    self.app.openExternal = __mintV2Unsupported('app.openExternal');
  }
  ['pickDirectory', 'saveText', 'writeText'].forEach(function (method) {
    if (typeof self.files[method] !== 'function') {
      self.files[method] = __mintV2Unsupported('files.' + method);
    }
  });
  // SurfaceContext 风格调用：兼容环境的 UI 入口会直接使用。
  if (typeof self.invoke !== 'function') {
    self.invoke = function (action, input) {
      return __mintV2HostCall('ui.invoke', {
        action: String(action || ''), input: input || {}
      });
    };
  }
  if (typeof self.subscribe !== 'function') {
    self.subscribe = function () { return { dispose: function () {} }; };
  }
  // Lodash 由宿主注入，与 v3 共用同一份实现。
  self.utils = self.utils || {};
  if (!self.utils.lodash || !Object.keys(self.utils.lodash).length) {
    self.utils.lodash = globalThis.__mintLodash || {};
  }
  // v2: ctx.modules.require(name) —— CeruMusic v2 sandbox 的受控模块入口。
  // 缺失时插件调用 `ctx.modules.require('@ceru/crypto')` 会抛
  // "cannot read property 'require' of undefined"，插件整个加载失败
  // （如 ceru.netease-account 用它做 RSA 加密登录）。
  if (!self.modules || typeof self.modules !== 'object') {
    self.modules = {
      require: function (name) { return __ceruRequire(name); }
    };
  }

  // 兼容环境 bootstrap 专用能力（Guest realm 里才会用到）
  self.scriptInfo = config.scriptInfo || {};
  self.guestId = config.guestId || '';
  self.guest = config.guest || null;
  self.expose = function(name, value) {
    if (['__proto__', 'constructor', 'prototype'].indexOf(name) >= 0) throw new Error('Unsafe global');
    globalThis[name] = value;
  };
  self.handle = function(handler) {
    __mintV2GuestHandler = handler;
    return { dispose: function() { __mintV2GuestHandler = null; } };
  };
  self.ready = function(info) {
    return __mintV2HostCall('guest.ready', info || {});
  };
  self.invokeHost = function(method, input) {
    return __mintV2HostCall('guest.invokeHost', { method: method, input: input || {} });
  };
  self.runGuest = function(globals) {
    return __mintV2HostCall('guest.runGuest', globals || {});
  };
  // 与 CeruMusic v2 sandbox 对齐：`require('ceru')` 返回当前上下文。
  globalThis.__ceruContext = self;
  return self;
}

var __mintV2GuestHandler = null;

function __mintV2Diag(message) {
  try { sendMessage('pluginLog', JSON.stringify({ level: 'error', message: '[V2Diag] ' + message })); } catch (e) {}
}

// QuickJS 的 error.stack 有时只有帧信息、没有消息首行，单看 stack 只知道
// "at <anonymous> (<eval>:N)"，无法判断是哪个方法 not a function。
function __mintV2SourceLine(stack) {
  try {
    var match = /<eval>:(\d+)/.exec(String(stack || ''));
    var source = globalThis.__mintV2PluginSource;
    if (!match || !source) return '';
    var lines = source.split('\n');
    var no = parseInt(match[1], 10);
    if (no < 1 || no > lines.length) return '';
    var parts = [];
    var start = Math.max(1, no - 5);
    var end = Math.min(lines.length, no + 5);
    for (var i = start; i <= end; i++) {
      parts.push((i === no ? '>>' : '  ') + i + ':' +
        lines[i - 1].trim().slice(0, 140));
    }
    return ' | line ' + no + '=' + lines[no - 1].slice(0, 240) +
      ' | around={' + parts.join(' ; ') + '}';
  } catch (e) { return ''; }
}

function __mintV2ErrorDetail(e) {
  if (!e) return String(e);
  var message = e.message || String(e);
  var rawStack = e.stack ? String(e.stack) : '';
  var stack = rawStack.replace(/\n/g, ' / ');
  return message + (stack ? ' | stack=' + stack : '') +
    __mintV2SourceLine(rawStack);
}

function __mintV2InvokeProvider(providerId, methodPath, argsJson, operationJson) {
  var implementation = __mintV2Providers[providerId];
  if (!implementation) throw new Error('Provider not registered: ' + providerId);
  var parts = methodPath.split('.');
  var fn = implementation;
  for (var i = 0; i < parts.length; i++) {
    fn = fn ? fn[parts[i]] : undefined;
  }
  if (typeof fn !== 'function') throw new Error('Provider method not found: ' + methodPath);
  var args = JSON.parse(argsJson || '[]');
  if (operationJson && operationJson !== 'null' && operationJson !== 'undefined') {
    args.push(__mintV2Operation(JSON.parse(operationJson)));
  }
  var result;
  try {
    result = fn.apply(implementation, args);
  } catch (e) {
    __mintV2Diag('同步异常 ' + providerId + '.' + methodPath +
      ' args=' + argsJson + ' err=' + __mintV2ErrorDetail(e));
    throw e;
  }
  if (result && typeof result.then === 'function') {
    return result['catch'](function (e) {
      __mintV2Diag('异步异常 ' + providerId + '.' + methodPath +
        ' args=' + argsJson + ' err=' + __mintV2ErrorDetail(e));
      throw e;
    });
  }
  return result;
}

function __mintV2InvokeAction(actionId, inputJson) {
  var handler = __mintV2Actions[actionId];
  if (typeof handler !== 'function') throw new Error('Action not registered: ' + actionId);
  return handler(JSON.parse(inputJson || '{}'), __mintV2Operation());
}

function __mintV2InvokeImporter(importerId, inputJson) {
  var importer = __mintV2Importers[importerId];
  if (!importer || typeof importer.getTracks !== 'function') {
    throw new Error('Playlist importer not registered: ' + importerId);
  }
  return importer.getTracks(JSON.parse(inputJson || '{}'), __mintV2Operation());
}

function __mintV2CallGuest(method, inputJson) {
  if (typeof __mintV2GuestHandler !== 'function') throw new Error('Guest handler not registered');
  return __mintV2GuestHandler(method, JSON.parse(inputJson || '{}'));
}
''';

  /// 每次 activation 前置：设置插件身份与 manifest。
  static String prepareActivation({
    required String pluginId,
    required Map<String, dynamic> manifest,
    Map<String, dynamic>? config,
    Map<String, dynamic>? scriptInfo,
    String? guestId,
  }) {
    // ignore: unnecessary_cast
    return '''
__mintV2PluginId = ${_jsString(pluginId)};
__mintV2Manifest = ${_jsLiteral(manifest)};
var __mintV2Ctx = __mintV2MakeCtx({
  manifest: __mintV2Manifest,
  config: ${_jsLiteral(config ?? const <String, dynamic>{})},
  scriptInfo: ${_jsLiteral(scriptInfo ?? const <String, dynamic>{})},
  guestId: ${_jsString(guestId ?? '')}
});
// 与 CeruMusic v2 sandbox 对齐：把当前上下文与受控 require 暴露为全局，
// 插件里 `require('@ceru/crypto')` 与 `ctx.modules.require(...)` 等价。
globalThis.__ceruContext = __mintV2Ctx;
globalThis.require = globalThis.__ceruRequire;
''';
  }

  static String _jsString(String value) {
    // 用 JSON 编码保证引号与转义正确
    return _jsonEncode(value);
  }

  static String _jsLiteral(Object? value) => _jsonEncode(value);

  static String _jsonEncode(Object? value) {
    // 通过 dart:convert，但这里保持静态方法无额外 import 依赖
    return _encode(value);
  }

  static String _encode(Object? value) {
    if (value == null) return 'null';
    if (value is String) {
      final buffer = StringBuffer('"');
      for (final rune in value.runes) {
        switch (rune) {
          case 0x22:
            buffer.write('\\"');
            break;
          case 0x5C:
            buffer.write('\\\\');
            break;
          case 0x0A:
            buffer.write('\\n');
            break;
          case 0x0D:
            buffer.write('\\r');
            break;
          case 0x09:
            buffer.write('\\t');
            break;
          default:
            if (rune < 0x20) {
              buffer.write('\\u${rune.toRadixString(16).padLeft(4, '0')}');
            } else {
              buffer.writeCharCode(rune);
            }
        }
      }
      buffer.write('"');
      return buffer.toString();
    }
    if (value is bool) return value ? 'true' : 'false';
    if (value is num) return value.toString();
    if (value is Map) {
      return '{${value.entries.map((e) => '${_encode(e.key.toString())}:${_encode(e.value)}').join(',')}}';
    }
    if (value is Iterable) {
      return '[${value.map(_encode).join(',')}]';
    }
    return _encode(value.toString());
  }
}
