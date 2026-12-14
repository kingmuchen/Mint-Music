import 'dart:convert';

/// v3 逻辑运行时的 JS 前导。
///
/// 复用 v2 前导提供的 Buffer/URL/crypto/http 与 `__mintV2Ctx` 注册机制，
/// 在其上叠加 v3 契约：`definePlugin`、`ctx.config/storage/capabilities`
/// 以及 `ctx.hooks` 的安全空实现。Electron 专有能力（component/native
/// 视图、本机服务、完全信任进程）不提供执行桥，插件会收到明确错误。
class V3Prelude {
  /// v3 `ctx.config` 访问器的独立实现，抽出成常量以便单测直接用 Node 执行。
  ///
  /// 与 CeruMusic v3 一致：`get()` 无参返回整份配置，带 key 返回单项，
  /// 全部返回 Promise。
  static const String configAccessorSource = r'''
(function () {
  return function (v3Config, hostCall) {
    return {
      get: function (key, fallback) {
        if (key === undefined || key === null) {
          return Promise.resolve(v3Config);
        }
        var value = v3Config[key];
        return Promise.resolve(value === undefined ? fallback : value);
      },
      has: function (key) {
        return Promise.resolve(
          Object.prototype.hasOwnProperty.call(v3Config, key)
        );
      },
      set: function (key, value) {
        return hostCall('config.set', { key: key, value: value });
      }
    };
  };
})()
''';

  static String prepareActivation({
    required String pluginId,
    required Map<String, dynamic> manifest,
    Map<String, dynamic>? config,
  }) {
    return '''
var __mintV3ConfigAccessor = $configAccessorSource;
__mintV2PluginId = ${_encode(pluginId)};
__mintV2Manifest = ${_encode(manifest)};
var __mintV2Ctx = __mintV2MakeCtx({
  manifest: __mintV2Manifest,
  config: ${_encode(config ?? const <String, dynamic>{})}
});
(function () {
  var ctx = __mintV2Ctx;
  var cfg = ${_encode(config ?? const <String, dynamic>{})};
  var v3Config = (cfg && typeof cfg === 'object' && cfg.config && typeof cfg.config === 'object') ? cfg.config : cfg;

  // v3: ctx.config.get<T>() 无参时返回整份配置（清单默认配置与用户配置合并），
  // 带 key 时返回单项；与 CeruMusic 一样是异步接口，返回 Promise。
  ctx.config = __mintV3ConfigAccessor(v3Config, __mintV2HostCall);

  // v3: 按插件隔离的持久状态，宿主负责限流与落盘。
  ctx.storage = {
    get: function (key) { return __mintV2HostCall('storage.get', { key: key }); },
    set: function (key, value) { return __mintV2HostCall('storage.set', { key: key, value: value }); },
    delete: function (key) { return __mintV2HostCall('storage.delete', { key: key }); }
  };

  // v3: 插件自身身份，官方示例会读 ctx.plugin.id 组装引用。
  ctx.plugin = {
    id: __mintV2PluginId,
    name: __mintV2Manifest.name,
    version: __mintV2Manifest.version,
    manifest: __mintV2Manifest
  };

  // v3: Lodash 纯函数集合，由宿主注入的兼容层提供。
  ctx.utils = ctx.utils || {};
  if (!ctx.utils.lodash || !Object.keys(ctx.utils.lodash).length) {
    ctx.utils.lodash = globalThis.__mintLodash || {};
  }

  ctx.ui = ctx.ui || {};
  ctx.ui.notify = function (input) { return __mintV2HostCall('ui.notify', input || {}); };
  ctx.ui.progress = ctx.ui.progress || {
    start: function () { return { update: function () {}, done: function () {} }; }
  };

  // v3: 能力探测。宿主未实现的接口返回 available=false，插件应自行降级。
  ctx.capabilities = {
    get: function (name) {
      return __mintV2HostCall('capabilities.get', { name: name });
    },
    list: function () { return __mintV2HostCall('capabilities.list', {}); }
  };

  ctx.app = ctx.app || {};
  if (typeof ctx.app.getInfo !== 'function') {
    ctx.app.getInfo = function () { return __mintV2HostCall('app.getInfo', {}); };
  }

  // v3 Hook 在 Flutter 宿主为安全空实现：允许插件注册，但不参与宿主操作链。
  var v3Hooks = {};
  ctx.hooks = {
    on: function (name, handler) {
      var list = v3Hooks[name] || (v3Hooks[name] = []);
      list.push(handler);
      return {
        dispose: function () {
          var index = list.indexOf(handler);
          if (index >= 0) list.splice(index, 1);
        }
      };
    },
    emit: function (name, input) {
      var list = v3Hooks[name] || [];
      return Promise.resolve(list.map(function (handler) {
        try { return handler(input, function (next) { return Promise.resolve(next); }); }
        catch (e) { return Promise.resolve(null); }
      }));
    }
  };

  // v3 契约里未在 Flutter 宿主实现的能力：统一返回 rejected Promise，
  // 插件收到明确错误后可以降级，而不会因为「不是函数」直接崩溃。
  var unsupported = function (name) {
    return function () {
      return Promise.reject(new Error('当前宿主未实现: ' + name));
    };
  };

  // v3: 宿主协议信息（纯数据）。
  ctx.host = {
    apiVersion: '3.0.0',
    mode: 'production',
    libraries: {
      lodash: '3.0.1',
      icons: '3.0.1',
      assets: '3.0.1'
    }
  };

  // v3: 宿主图标，无需插件内嵌图片。
  var v3Icons = {};
  ctx.icons = {
    get: function (name) { return { kind: 'host', name: String(name || '') }; },
    register: function (id, impl) {
      v3Icons[id] = impl;
      return { dispose: function () { delete v3Icons[id]; } };
    }
  };

  // v3: 运行时模块。lodash 由宿主注入的兼容层提供。
  ctx.modules = {
    require: function (name) {
      var key = String(name || '');
      if (key === 'lodash') return globalThis.__mintLodash || {};
      if (key === '@ceru/tools') return { lodash: globalThis.__mintLodash || {} };
      if (typeof globalThis.__ceruRequire === 'function') {
        try { return globalThis.__ceruRequire(key); } catch (e) {}
      }
      throw new Error('宿主未提供模块: ' + key);
    }
  };

  // v3: 播放失败上报。宿主按 ResolveResult 约定返回失败结构。
  ctx.playback = {
    failure: function (error) {
      return {
        ok: false,
        error: {
          code: (error && error.code) || 'INTERNAL',
          message: (error && error.message) || '播放失败',
          retryable: !!(error && error.retryable)
        }
      };
    }
  };

  // v3: 生命周期回调。宿主记录注册并在释放时通知。
  var v3Disposers = [];
  ctx.lifecycle = {
    onDispose: function (handler) {
      if (typeof handler === 'function') v3Disposers.push(handler);
      return { dispose: function () {
        var i = v3Disposers.indexOf(handler);
        if (i >= 0) v3Disposers.splice(i, 1);
      } };
    },
    onUpdate: function () { return { dispose: function () {} }; },
    onIdle: function () { return { dispose: function () {} }; },
    onQuit: function () { return { dispose: function () {} }; }
  };

  // v3: 权限查询。宿主按清单声明 + 用户授权返回 granted/denied。
  ctx.permissions = {
    getGranted: function () { return __mintV2HostCall('permissions.getGranted', {}); },
    query: function (input) { return __mintV2HostCall('permissions.query', input || {}); },
    request: function (input) { return __mintV2HostCall('permissions.request', input || {}); },
    requestGroup: function (input) { return __mintV2HostCall('permissions.requestGroup', input || {}); }
  };

  // v3: 通知与对话框。
  ctx.ui = ctx.ui || {};
  ctx.ui.notify = function (input) { return __mintV2HostCall('ui.notify', input || {}); };
  ctx.ui.toast = function (message) {
    var payload = (message && typeof message === 'object')
      ? message
      : { message: String(message || '') };
    return __mintV2HostCall('ui.notify', payload);
  };
  ctx.ui.progress = ctx.ui.progress || {
    start: function () { return { update: function () {}, done: function () {} }; }
  };
  ctx.ui.dialogs = ctx.ui.dialogs || {
    open: unsupported('ui.dialogs.open'),
    confirm: unsupported('ui.dialogs.confirm'),
    alert: unsupported('ui.dialogs.alert')
  };
  ctx.ui.pages = ctx.ui.pages || {
    open: unsupported('ui.pages.open'),
    close: unsupported('ui.pages.close')
  };
  ctx.ui.views = ctx.ui.views || { setState: unsupported('ui.views.setState') };
  ctx.ui.playlistImport = ctx.ui.playlistImport || {
    open: function (input) {
      return __mintV2HostCall('ui.playlistImport.open', input || {});
    }
  };

  // v3 AccountProvider：插件注册账号实现，宿主负责展示登录表单并持久化凭据。
  ctx.accounts = ctx.accounts || {};
  ctx.accounts.register = function (id, impl) {
    if (!id || !impl || typeof impl.login !== 'function') {
      return Promise.reject(new Error('accounts.register: 无效的账号实现'));
    }
    var registry = globalThis.__mintV3Accounts ||
      (globalThis.__mintV3Accounts = {});
    registry[String(id)] = impl;
    return Promise.resolve({ ok: true });
  };
  if (typeof ctx.accounts.current !== 'function') {
    ctx.accounts.current = unsupported('accounts.current');
  }
  if (typeof ctx.accounts.reportExpired !== 'function') {
    ctx.accounts.reportExpired = unsupported('accounts.reportExpired');
  }
  // 宿主收集完表单后调用：把值直接交给插件的 login 实现。
  globalThis.__mintV3AccountLogin = function (id, values, operation) {
    var impl = (globalThis.__mintV3Accounts || {})[String(id)];
    if (!impl || typeof impl.login !== 'function') {
      return Promise.reject(new Error('账号未注册: ' + id));
    }
    // 兼容旧调用方可能传入 JSON 字符串的情况；插件的 form() 必须收到对象。
    var formValues = values;
    if (typeof formValues === 'string') {
      try { formValues = JSON.parse(formValues); } catch (e) { formValues = {}; }
    }
    var op = operation;
    if (typeof op === 'string') {
      try { op = JSON.parse(op); } catch (e) { op = {}; }
    }
    var request = {
      method: 'form',
      auth: {
        form: function () { return Promise.resolve(formValues || {}); }
      }
    };
    return impl.login(request, __mintV2Operation(op || {}));
  };
  ctx.account = ctx.account || {
    getSession: unsupported('account.getSession'),
    getProfile: unsupported('account.getProfile'),
    openLogin: unsupported('account.openLogin')
  };
  ctx.services = ctx.services || {
    register: unsupported('services.register'),
    use: unsupported('services.use')
  };

  // v3 Guest（子插件）能力：与 v2 兼容环境的 ctx.guests 契约一致，
  // 对齐 CeruMusic 的 guest-adapter 运行时。
  // - list()    返回裸数组（GuestInfo[]），插件会 guests.find(g => g.selected)
  // - import()  由宿主弹出文件选择器导入洛雪脚本
  // - invoke()  只允许 musicUrl：Guest 是隔离 realm，仅负责播放地址解析
  ctx.guests = ctx.guests || {};
  ctx.guests.list = function () {
    return __mintV2HostCall('guests.list', {}).then(function (list) {
      return Array.isArray(list) ? list : [];
    });
  };
  ctx.guests.import = function (adapterId) {
    return __mintV2HostCall('guests.import', {
      adapterId: String(adapterId || '')
    });
  };
  ctx.guests.select = function (guestId) {
    return __mintV2HostCall('guests.select', {
      guestId: String(guestId || '')
    });
  };
  ctx.guests.remove = function (guestId) {
    return __mintV2HostCall('guests.remove', {
      guestId: String(guestId || '')
    });
  };
  ctx.guests.invoke = function (guestId, method, input, operation) {
    return __mintV2HostCall('guests.invoke', {
      guestId: String(guestId || ''),
      method: String(method || ''),
      input: input || {},
      operation: operation || __mintV2Operation()
    });
  };
  // 分享解析用：当前选中的 Guest 信息与在 Guest realm 里执行分享脚本。
  ctx.guest = ctx.guest || null;
  ctx.runGuest = ctx.runGuest || function (globals) {
    return __mintV2HostCall('guest.runGuest', globals || {});
  };
  // QuickJS 没有 Web 标准 Headers/Response/ReadableStream，媒体插件的本地
  // 音频服务会用到它们，这里提供最小可用实现。
  if (typeof globalThis.crypto === 'undefined' ||
      typeof globalThis.crypto.randomUUID !== 'function') {
    globalThis.crypto = globalThis.crypto || {};
    globalThis.crypto.randomUUID = function () {
      return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function (c) {
        var r = Math.random() * 16 | 0;
        return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16);
      });
    };
  }
  if (typeof globalThis.Headers === 'undefined') {
    globalThis.Headers = function Headers(init) {
      var map = {};
      function put(key, value) {
        map[String(key).toLowerCase()] = String(value);
      }
      if (init) {
        if (typeof init.forEach === 'function') {
          init.forEach(function (value, key) { put(key, value); });
        } else {
          Object.keys(init).forEach(function (key) { put(key, init[key]); });
        }
      }
      this.get = function (key) {
        var found = map[String(key).toLowerCase()];
        return found === undefined ? null : found;
      };
      this.set = put;
      this.has = function (key) {
        return map[String(key).toLowerCase()] !== undefined;
      };
      this.forEach = function (fn) {
        Object.keys(map).forEach(function (key) { fn(map[key], key); });
      };
    };
  }
  if (typeof globalThis.Response === 'undefined') {
    globalThis.Response = function Response(body, init) {
      init = init || {};
      this.status = init.status || 200;
      this.ok = this.status >= 200 && this.status < 300;
      this.headers = new Headers(init.headers || {});
      this._body = body;
    };
  }
  if (typeof globalThis.ReadableStream === 'undefined') {
    globalThis.ReadableStream = function ReadableStream(source) {
      var queue = [];
      var waiting = [];
      var closed = false;
      var failure = null;
      var pulling = false;
      var controller = {
        enqueue: function (chunk) {
          if (closed) return;
          if (waiting.length) waiting.shift()({ done: false, value: chunk });
          else queue.push(chunk);
        },
        close: function () {
          if (closed) return;
          closed = true;
          while (waiting.length) {
            waiting.shift()({ done: true, value: undefined });
          }
        },
        error: function (reason) {
          failure = reason;
          controller.close();
        }
      };
      function pump() {
        if (pulling || closed) return;
        pulling = true;
        Promise.resolve()
          .then(function () {
            return closed ? undefined : source.pull(controller);
          })
          ['catch'](function (reason) { controller.error(reason); })
          .then(function () {
            pulling = false;
            // enqueue 可能已经唤醒了上一次 read，但那时 pull 尚未返回，
            // 新等待者会被 pulling 挡住。这里补一次唤醒，避免流读取死锁。
            if (!closed && !queue.length && waiting.length) pump();
          });
      }
      this._read = function () {
        if (queue.length) {
          return Promise.resolve({ done: false, value: queue.shift() });
        }
        if (failure) return Promise.reject(failure);
        if (closed) return Promise.resolve({ done: true, value: undefined });
        return new Promise(function (resolve) {
          waiting.push(resolve);
          pump();
        });
      };
      // 播放器断开连接（拖动进度、切歌、退出）时必须能主动停掉数据源：
      // 插件里的 cancel 会 abort AbortController 并让 async generator 走
      // finally（关闭 ALAC 解码器、释放模板），否则上一次解码会一直跑到
      // 整首歌结束，既占满单线程 JS 又吃掉大量内存。
      this._cancel = function (reason) {
        var wasClosed = closed;
        closed = true;
        while (waiting.length) {
          waiting.shift()({ done: true, value: undefined });
        }
        queue.length = 0;
        if (wasClosed) return;
        try {
          if (source && typeof source.cancel === 'function') source.cancel(reason);
        } catch (e) {}
      };
    };
  }

  var __mintV3ServerHandlers = {};
  var __mintV3ServerSeq = 0;
  ctx.server = ctx.server || {
    start: unsupported('server.start'),
    stop: unsupported('server.stop')
  };
  // 插件通过 serve(handler, options) 起本地 HTTP 服务提供解密后的音频。
  ctx.server.serve = function (handler, options) {
    if (typeof handler !== 'function') {
      return Promise.reject(new Error('server.serve: 需要 handler 函数'));
    }
    var id = 'srv-' + (++__mintV3ServerSeq);
    __mintV3ServerHandlers[id] = handler;
    return __mintV2HostCall('server.serve', {
      id: id,
      options: options || {}
    }).then(function (result) {
      return {
        url: result && result.url,
        port: result && result.port,
        close: function () {
          delete __mintV3ServerHandlers[id];
          return __mintV2HostCall('server.close', { id: id });
        }
      };
    });
  };
  // 宿主 HTTP 服务收到请求后调用：把请求交给插件 handler，
  // 再把 Response（含 ReadableStream）序列化为 JSON 返回。
  //
  // 音频响应改由宿主「按需拉取」：这里只回状态码/响应头，分片由宿主每次
  // 调 __mintV3ServerRead 拿一片。这样播放器读多少就解码多少（背压），
  // 拖动进度时宿主一旦停止拉取就调用 __mintV3ServerAbort 立即停止解码。
  // 旧实现是无节制地推完整个文件：单线程 JS 被占满、内存随文件大小暴涨，
  // 高品质曲目（hires/ALAC 展开成 WAV 上百 MB）会直接 OOM 闪退。
  var __mintV3StreamStates = {};
  function __mintV3ChunkBytes(chunk) {
    if (chunk instanceof Uint8Array) return chunk;
    if (typeof chunk === 'string') return new TextEncoder().encode(chunk);
    if (chunk !== null && chunk !== undefined) return new Uint8Array(chunk);
    return null;
  }
  globalThis.__mintV3ServerRead = function (token) {
    var state = __mintV3StreamStates[token];
    if (!state) return Promise.resolve({ done: true });
    return Promise.resolve()
      .then(function () { return state.body._read(); })
      .then(function (part) {
        if (!part || part.done) {
          delete __mintV3StreamStates[token];
          return { done: true };
        }
        var bytes = __mintV3ChunkBytes(part.value);
        if (!bytes || !bytes.length) return { done: false, data: '' };
        return { done: false, data: __bytesToBase64Local(bytes) };
      })
      ['catch'](function (error) {
        delete __mintV3StreamStates[token];
        return {
          done: true,
          error: String(error && error.message ? error.message : error)
        };
      });
  };
  globalThis.__mintV3ServerAbort = function (token) {
    var state = __mintV3StreamStates[token];
    delete __mintV3StreamStates[token];
    if (state && state.body && typeof state.body._cancel === 'function') {
      try { state.body._cancel('client disconnected'); } catch (e) {}
    }
    return true;
  };
  globalThis.__mintV3ServerHandle = function (id, requestJson, streamToken) {
    var handler = __mintV3ServerHandlers[id];
    if (typeof handler !== 'function') {
      return Promise.resolve(JSON.stringify({
        status: 404, headers: {}, body: ''
      }));
    }
    var incoming = JSON.parse(requestJson || '{}');
    var request = {
      url: String(incoming.url || ''),
      method: String(incoming.method || 'GET'),
      headers: new Headers(incoming.headers || {}),
      signal: new AbortController().signal
    };
    // 非流式响应（HEAD、404/416、普通字符串 body）一次性收集成 base64。
    function collectBody(body) {
      var chunks = [];
      function push(chunk) {
        var bytes = __mintV3ChunkBytes(chunk);
        if (bytes) chunks.push(bytes);
      }
      function done() {
        var total = 0;
        chunks.forEach(function (chunk) { total += chunk.length; });
        var merged = new Uint8Array(total);
        var offset = 0;
        chunks.forEach(function (chunk) {
          merged.set(chunk, offset);
          offset += chunk.length;
        });
        return __bytesToBase64Local(merged);
      }
      if (body === null || body === undefined) return Promise.resolve('');
      if (typeof body._read === 'function') {
        return (function step() {
          return body._read().then(function (part) {
            if (part.done) return done();
            push(part.value);
            return step();
          });
        })();
      }
      push(body);
      return Promise.resolve(done());
    }
    return Promise.resolve()
      .then(function () { return handler(request); })
      .then(function (response) {
        if (!response) {
          return JSON.stringify({ status: 500, headers: {}, body: '' });
        }
        var headers = {};
        if (response.headers && typeof response.headers.forEach === 'function') {
          response.headers.forEach(function (value, key) {
            headers[key] = value;
          });
        }
        var status = response.status || 200;
        var body = response._body !== undefined ? response._body : response.body;
        if (streamToken && body && typeof body._read === 'function') {
          __mintV3StreamStates[streamToken] = { body: body };
          return JSON.stringify({
            status: status,
            headers: headers,
            body: '',
            stream: true
          });
        }
        return collectBody(body).then(function (encoded) {
          return JSON.stringify({
            status: status,
            headers: headers,
            body: encoded
          });
        });
      })
      ['catch'](function (error) {
        if (streamToken) delete __mintV3StreamStates[streamToken];
        return JSON.stringify({
          status: 500,
          headers: {},
          error: String(error && error.message ? error.message : error)
        });
      });
  };
  // 媒体插件会在 activate 时注册音频转换（如 Apple Music 的可拖动进度）。
  // 这里保留注册以免插件收到 rejected Promise 后产生 unhandled rejection；
  // 真正的流转换仍需宿主接入，返回值明确标注 supported=false。
  ctx.streams = ctx.streams || {};
  ctx.streams.registerTransform = function (id, impl) {
    var registry = globalThis.__mintV3StreamTransforms ||
      (globalThis.__mintV3StreamTransforms = {});
    registry[String(id)] = impl;
    return Promise.resolve({ ok: true, supported: false });
  };
  ctx.sockets = ctx.sockets || {
    connect: unsupported('sockets.connect'),
    send: unsupported('sockets.send'),
    disconnect: unsupported('sockets.disconnect')
  };
  // QuickJS 没有 WebAssembly；用宿主 wasm_run 执行插件内嵌模块，并在这里
  // 伪装成 WebAssembly.Instance，使插件原有 `new WebAssembly.Instance(module)`
  // 与 `api.memory.buffer` 写法继续可用。
  function __mintWasmSync(action) {
    var raw = sendMessage('syncWasm', JSON.stringify(action));
    if (typeof raw !== 'string' || !raw) return {};
    try { return JSON.parse(raw); } catch (e) { return {}; }
  }
  // 不能再扫描 33MB 内存：QuickJS 里一次千万次循环会堵住 UI 线程十几秒。
  // 改为给 WASM buffer 打标记，包装 typed-array 构造器，精确记录插件读写的
  // 字节区间，宿主只同步这些小区间。
  var __mintWasmRegistries = {};
  function __mintWasmRegistry(id) {
    return __mintWasmRegistries[id] ||
      (__mintWasmRegistries[id] = { writes: [], watched: [] });
  }
  function __mintMergeRange(list, offset, length) {
    if (!(length > 0)) return;
    offset = offset | 0;
    var end = offset + length;
    for (var i = 0; i < list.length; i++) {
      var r = list[i];
      if (offset <= r.offset + r.length && r.offset <= end) {
        var from = Math.min(r.offset, offset);
        var to = Math.max(r.offset + r.length, end);
        list[i] = { offset: from, length: to - from };
        return;
      }
    }
    if (list.length < 128) list.push({ offset: offset, length: length });
  }
  function __mintTagWasmBuffer(buffer, id) {
    try { buffer.__mintWasmBufferId = id; } catch (e) {}
    return buffer;
  }
  function __mintWasmPull(id, buffer, offset, length) {
    if (!(length > 0)) return;
    var raw = __mintWasmSync({
      action: 'readRanges', id: id,
      ranges: [{ offset: offset, length: length }]
    });
    if (!raw || !raw.ranges) return;
    var view = new __mintNativeU8(buffer);
    for (var i = 0; i < raw.ranges.length; i++) {
      var bytes = __mintBase64ToBytesLocal(raw.ranges[i].data || '');
      var at = raw.ranges[i].offset | 0;
      if (at + bytes.length <= view.length) view.set(bytes, at);
    }
  }
  var __mintNativeU8 = globalThis.__mintNativeUint8Array;
  if (!__mintNativeU8) {
    __mintNativeU8 = globalThis.Uint8Array;
    globalThis.__mintNativeUint8Array = __mintNativeU8;
    if (!globalThis.__mintWasmTypedArraysWrapped) {
      globalThis.__mintWasmTypedArraysWrapped = true;
      var typedNames = [
        'Uint8Array', 'Int8Array', 'Uint16Array', 'Int16Array',
        'Uint32Array', 'Int32Array', 'Float32Array', 'Float64Array'
      ];
      for (var t = 0; t < typedNames.length; t++) {
        (function (name) {
          var Native = globalThis[name];
          if (typeof Native !== 'function') return;
          function Wrapped() {
            var a = arguments;
            var arr;
            if (a.length === 0) arr = new Native();
            else if (a.length === 1) arr = new Native(a[0]);
            else if (a.length === 2) arr = new Native(a[0], a[1]);
            else arr = new Native(a[0], a[1], a[2]);
            var id = a[0] && a[0].__mintWasmBufferId;
            if (id) {
              var base = a[1] | 0;
              var size = arr.byteLength || 0;
              var registry = __mintWasmRegistry(id);
              __mintMergeRange(registry.watched, base, size);
              // 插件常在 WASM 调用之后才构造读取视图（dec_out_ptr 等），
              // 构造时先拉一次宿主最新字节，之后 .slice()/.set() 才正确。
              __mintWasmPull(id, a[0], base, size);
              var nativeSet = arr.set;
              arr.set = function (source, srcOffset) {
                nativeSet.call(arr, source, srcOffset);
                var n = source && source.byteLength
                  ? source.byteLength
                  : (source && source.length ? source.length : 0);
                __mintMergeRange(
                  __mintWasmRegistry(id).writes,
                  base, Math.min(size, n || size)
                );
              };
            }
            return arr;
          }
          Wrapped.prototype = Native.prototype;
          try { Object.setPrototypeOf(Wrapped, Native); } catch (e) {}
          globalThis[name] = Wrapped;
        })(typedNames[t]);
      }
    }
  }
  function __mintWasmMakeInstance(id, exportMetas, wasiInitialized) {
    var exports = {};
    var memoryObj = null;
    var registry = __mintWasmRegistry(id);

    function flushWrites() {
      if (!memoryObj || !registry.writes.length) return;
      var ranges = [];
      for (var i = 0; i < registry.writes.length; i++) {
        var r = registry.writes[i];
        ranges.push({
          offset: r.offset,
          data: __bytesToBase64Local(
            new __mintNativeU8(memoryObj.buffer, r.offset, r.length)
          )
        });
      }
      registry.writes = [];
      var raw = __mintWasmSync({
        action: 'writeMemoryRanges', id: id, ranges: ranges
      });
      if (raw.error) throw new Error(String(raw.error));
    }
    function syncFromHost(raw) {
      if (!memoryObj || !raw) return;
      // WASM grow 保留旧内容，只追加零页；不需要回传整块 33MB 内存。
      if (raw.memoryGrew) {
        var next = new ArrayBuffer(raw.memoryGrew.bytes || 0);
        new __mintNativeU8(next).set(new __mintNativeU8(memoryObj.buffer));
        __mintTagWasmBuffer(next, id);
        memoryObj.buffer = next;
      }
      var ranges = raw.ranges;
      if (!ranges) return;
      var view = new __mintNativeU8(memoryObj.buffer);
      for (var i = 0; i < ranges.length; i++) {
        var bytes = __mintBase64ToBytesLocal(ranges[i].data || '');
        var offset = ranges[i].offset | 0;
        if (offset + bytes.length > view.length) continue;
        view.set(bytes, offset);
      }
    }

    for (var i = 0; i < exportMetas.length; i++) {
      var meta = exportMetas[i];
      if (meta.kind === 'memory') {
        var buffer = __mintTagWasmBuffer(
          new ArrayBuffer(meta.bytes || 0), id
        );
        memoryObj = {
          buffer: buffer,
          grow: function (delta) {
            var raw = __mintWasmSync({
              action: 'growMemory', id: id, pages: delta
            });
            if (raw.error) throw new Error(String(raw.error));
            var next = new ArrayBuffer(raw.bytes || 0);
            new __mintNativeU8(next).set(new __mintNativeU8(memoryObj.buffer));
            __mintTagWasmBuffer(next, id);
            memoryObj.buffer = next;
            return raw.pages;
          }
        };
        exports[meta.name] = memoryObj;
        continue;
      }
      if (meta.kind === 'function') {
        if (wasiInitialized && (meta.name === '_initialize' || meta.name === '_start')) {
          // CeruMusic 用真实 WebAssembly + 插件自带的 wasi 导入，初始化只能
          // 由插件调用一次。宿主这里是 wasm_run 构建的 WASI 实例，它在实例
          // 构造时已经自动执行过 _start/_initialize（wasm_run._Instance 构造
          // 函数）。wasi-libc 的初始化会重跑全部构造函数、重放数据段并重置
          // 分配器状态，librempeg（无损/ALAC 解码器）的堆指针因此失效，
          // 表现为「播放无损/高清臻音时闪退」。这里把插件的重复调用变成空操作。
          exports[meta.name] = function () { return 0; };
          continue;
        }
        (function (name) {
          exports[name] = function () {
            var args = Array.prototype.slice.call(arguments);
            flushWrites();
            var raw = __mintWasmSync({
              action: 'call', id: id, name: name, args: args
            });
            syncFromHost(raw);
            if (raw.error) throw new Error(String(raw.error));
            return raw.result;
          };
        })(meta.name);
      }
    }
    return { exports: exports };
  }
  function __mintWasmExportsWithMemory(exportsMeta, memoryInfo) {
    return (exportsMeta || []).map(function (meta) {
      if (meta.kind === 'memory' && !meta.bytes && memoryInfo) {
        return {
          name: meta.name,
          kind: meta.kind,
          bytes: memoryInfo.bytes || 0
        };
      }
      return meta;
    });
  }
  globalThis.WebAssembly = globalThis.WebAssembly || {};
  // WASI 模块（librempeg 的 ALAC 软解码器）复用同一个实例：
  // moduleId -> JS 实例。
  //
  // librempeg.wasm 的线性内存初始就是 32MB，而 wasm_run 无法从 JS 侧得知
  // 实例什么时候不再被引用（QuickJS 没有 FinalizationRegistry）。插件每次
  // 开始一段音频流都会 `new WebAssembly.Instance(module)` 建解码器，若每次
  // 都新建原生实例，内存会随拖动进度 / 切换音质线性增长，最终被系统杀掉
  // （「切换无损音质闪退」）。librempeg 是句柄式 API（dec_open/dec_close），
  // 共用同一实例与同一块线性内存是安全的。
  var __mintWasmSharedInstances = {};
  if (typeof globalThis.WebAssembly.Instance !== 'function') {
    globalThis.WebAssembly.Instance = function (module) {
      if (!module || !module.__mintWasmModuleId) {
        throw new Error('不支持的 WASM module');
      }
      var moduleId = module.__mintWasmModuleId;
      var shared = __mintWasmSharedInstances[moduleId];
      if (shared) return shared;
      var raw = __mintWasmSync({
        action: 'createInstance',
        moduleId: moduleId
      });
      if (raw.error) throw new Error(String(raw.error));
      var made = __mintWasmMakeInstance(
        raw.id,
        __mintWasmExportsWithMemory(raw.exports, raw.memory),
        raw.wasi === true
      );
      if (raw.wasi === true) __mintWasmSharedInstances[moduleId] = made;
      return made;
    };
  }
  ctx.wasm = ctx.wasm || {
    instantiate: function (name, imports) {
      return __mintV2HostCall('wasm.instantiate', {
        name: String(name)
      }).then(function (result) {
        if (!result || result.error) {
          throw new Error(
            (result && result.error && result.error.message) ||
            'wasm.instantiate 失败'
          );
        }
        var exportsMeta = __mintWasmExportsWithMemory(
          result.exports, result.memory
        );
        var module = {
          __mintWasmModuleId: result.moduleId,
          __mintWasmExports: exportsMeta
        };
        var instance = __mintWasmMakeInstance(
          result.id, exportsMeta, result.wasi === true
        );
        // 记进复用表：插件随后用 `new WebAssembly.Instance(module)` 建解码器
        // 时直接拿到这一个实例，不再额外申请 32MB 线性内存。
        if (result.wasi === true) {
          __mintWasmSharedInstances[result.moduleId] = instance;
        }
        return { module: module, instance: instance };
      });
    }
  };
  ctx.crypto = ctx.crypto || { encrypt: unsupported('crypto.encrypt'), decrypt: unsupported('crypto.decrypt') };

  // v3: 宿主条目可见性/选择状态。
  // CeruMusic 里 entries.invalidate() 用于通知宿主重新评估插件声明的可见性
  // 与 Provider 注册（洛雪兼容环境切换洛雪音源后会重新注册 Provider 并
  // 调用它）。宿主必须真的实现：返回 rejected Promise 会让插件的
  // `await ctx.entries.invalidate()` 抛错，表现为「加载异常: 当前宿主未实现:
  // entries.invalidate」，整个插件无法激活。
  ctx.entries = ctx.entries || {
    invalidate: function () { return __mintV2HostCall('entries.invalidate', {}); },
    selection: function () { return __mintV2HostCall('entries.selection', {}); }
  };
  ctx.credentials = ctx.credentials || { get: unsupported('credentials.get') };
  ctx.router = ctx.router || {
    push: unsupported('router.push'),
    replace: unsupported('router.replace'),
    back: unsupported('router.back'),
    current: unsupported('router.current'),
    listen: unsupported('router.listen')
  };
  ctx.plugins = ctx.plugins || {
    list: unsupported('plugins.list'),
    use: unsupported('plugins.use'),
    on: unsupported('plugins.on')
  };
  if (!ctx.lyricConverters) {
    ctx.lyricConverters = {
      register: function (id, impl) {
        var registry = globalThis.__mintV3LyricConverters ||
          (globalThis.__mintV3LyricConverters = {});
        registry[id] = impl;
        return { dispose: function () { delete registry[id]; } };
      }
    };
  }

  // v3: 聚合音源 API。宿主暂未提供跨插件聚合能力，这里保留可调用形状。
  ctx.music = ctx.music || {
    sources: function () { return __mintV2HostCall('music.sources', {}); },
    search: function (source, request, options) {
      return __mintV2HostCall('music.search', {
        source: String(source || ''),
        request: request || {},
        options: options || {}
      });
    },
    suggest: function (source, query) {
      return __mintV2HostCall('music.suggest', {
        source: String(source || ''),
        query: String(query || '')
      });
    },
    hotSearch: function (source) {
      return __mintV2HostCall('music.hotSearch', { source: String(source || '') });
    },
    play: unsupported('music.play'),
    enqueue: unsupported('music.enqueue'),
    tracks: {
      resolve: unsupported('music.tracks.resolve'),
      lyrics: unsupported('music.tracks.lyrics'),
      artwork: unsupported('music.tracks.artwork')
    },
    playlists: {
      search: unsupported('music.playlists.search'),
      categories: unsupported('music.playlists.categories'),
      list: unsupported('music.playlists.list'),
      get: unsupported('music.playlists.get')
    },
    charts: {
      list: unsupported('music.charts.list'),
      getTracks: unsupported('music.charts.getTracks')
    }
  };

  // definePlugin(factory)：v3 SDK 的逻辑入口。
  globalThis.definePlugin = function (factory) {
    if (typeof factory !== 'function') throw new Error('definePlugin 需要函数参数');
    return factory(ctx);
  };
  globalThis.__mintV3Ctx = ctx;
  // Provider/Action 调用协议与 v2 一致，复用同一注册表。
  globalThis.__mintV3InvokeProvider = function () {
    return __mintV2InvokeProvider.apply(null, arguments);
  };
  globalThis.__mintV3InvokeAction = function () {
    return __mintV2InvokeAction.apply(null, arguments);
  };
})();
''';
  }

  /// 等待 activate 完成（v3 与 v2 同容器签名）。
  static const String activateExpression = r'''
(function() {
  try {
    var activate = (typeof exports !== 'undefined' && typeof exports.activate === 'function')
      ? exports.activate
      : (typeof module !== 'undefined' && module.exports && typeof module.exports.activate === 'function'
          ? module.exports.activate : null);
    if (!activate) return Promise.reject(new Error('插件未导出 activate'));
    return Promise.resolve(activate(__mintV3Ctx)).then(function(){ return true; });
  } catch (e) { return Promise.reject(e); }
})()
''';

  static String _encode(Object? value) => jsonEncode(value);
}
