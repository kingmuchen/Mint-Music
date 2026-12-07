import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_js/flutter_js.dart';
import 'package:pointycastle/export.dart' as pc;
import 'v2_prelude.dart';

/// Data emitted when a plugin sends a `pluginNotice` with type `update`
/// (i.e. the plugin itself detected an available update via
/// `lx.send('updateAlert', ...)`).

class JsEngineService {
  /// v2 制品体积可达 1MB+，激活耗时远超旧版 LX 脚本；允许调用方放宽
  /// QuickJS 的单次 evaluate 超时（默认仍保持旧版 5s）。
  final int quickJsTimeoutMilliseconds;

  JsEngineService({this.quickJsTimeoutMilliseconds = 5000});

  JavascriptRuntime? _runtime;
  late final Dio _dio;
  final Map<int, Timer> _timers = {};
  final Set<int> _activeTimerIds = <int>{};
  Timer? _microtaskPump;
  final Map<String, Completer<String?>> _pendingMethodResults = {};

  bool _initialized = false;
  bool _runtimeFaulted = false;
  bool _v2Injected = false;

  /// v2 宿主能力回调。由 V2PluginService 设置，负责鉴权并执行具体能力。
  Future<Object?> Function(String method, Map<String, dynamic> data)?
      _v2HostCallHandler;
  String Function(String json)? _syncWasmHandler;
  void Function(String kind, String id, Map<String, dynamic> extra)?
      _v2RegisterHandler;
  void Function(String kind, String id)? _v2UnregisterHandler;
  void Function(String token, int status, Map<String, dynamic> headers)?
      _v3ServerHeadersHandler;
  void Function(String token, String base64)? _v3ServerChunkHandler;

  static const String _apiVersion = '1.0.3';
  static const String _environment = 'nodejs';
  static const int _maxActiveTimers = 256;
  static const int _minTimerDelayMilliseconds = 1;
  static const int _maxTimerDelayMilliseconds = 24 * 60 * 60 * 1000;

  static int _resultVarSeq = 0;

  Future<void> init() async {
    if (_initialized) return;

    final httpClient = HttpClient()
      ..badCertificateCallback = (_, _, _) => true;
    _dio = Dio()
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => httpClient,
      )
      ..options = BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 15),
      );

    // flutter_js 的 QuickJS 默认 JS 栈上限仅 1MB（jsSetMaxStackSize），大型
    // 洛雪插件（如 YNX-Pro/玉宁熙 系列）体积大、混淆深，加载/初始化时容易
    // 超出栈上限抛出 "InternalError: stack overflow"。
    //
    // 注意：不要把这个上限设得过大。QuickJS 只有在 C 栈用量超过该上限时才
    // 抛出可捕获的 JS "stack overflow"，而 evaluate 运行在 Dart 线程上，
    // 线程的原生栈一般只有 1MB 左右（Android 引擎线程更小）。若 JS 上限大于
    // 原生栈（例如 8MB），一旦插件递归较深会先撑爆原生栈导致进程段错误闪退，
    // 而不是抛可捕获的 JS 异常。这里恢复 flutter_js 的默认 1MB：512KB 会让
    // 大型混淆插件在正常解析阶段过早失败。真正的保护由插件加载的分阶段执行、
    // void completion value 和上层超时共同提供；不要盲目提高到 8MB 以上。
    //
    // 另外 getJavascriptRuntime 只在 Android 分支读取 extraArgs['stackSize']，
    // Windows/Linux 分支会忽略该参数，所以 FFI 平台直接构造 QuickJsRuntime2
    // 统一指定安全栈上限；iOS/macOS 走 JavascriptCore，无 JS 栈上限概念。
    if (Platform.isAndroid || Platform.isWindows || Platform.isLinux) {
      _runtime = QuickJsRuntime2(
        stackSize: 1024 * 1024,
        timeout: quickJsTimeoutMilliseconds,
      );
    } else {
      _runtime = getJavascriptRuntime();
    }
    _runtime!.onMessage('httpRequest', _handleHttpRequest);
    _runtime!.onMessage('pluginNotice', _handlePluginNotice);
    _runtime!.onMessage('pluginLog', _handlePluginLog);
    _runtime!.onMessage('cryptoRequest', _handleCryptoRequest);
    _runtime!.onMessage('lxZlib', _handleZlibRequest);
    _runtime!.onMessage('timerRequest', _handleTimerRequest);
    _runtime!.onMessage('timerCancel', _handleTimerCancel);
    _runtime!.onMessage('v2HostCall', _handleV2HostCall);
    _runtime!.onMessage('v2Register', _handleV2Register);
    _runtime!.onMessage('v2Unregister', _handleV2Unregister);
    // 同步加密桥：flutter_js 的 sendMessage 会把 Dart 回调返回值同步回传 JS。
    // 插件的 RSA(encSecKey)/zlib(unzipSync) 都是同步 API，旧异步桥返回 Promise 导致失败。
    _runtime!.onMessage('syncCrypto', _handleSyncCrypto);
    _runtime!.onMessage('syncWasm', _handleSyncWasm);
    _runtime!.onMessage('v3ServerHeaders', _handleV3ServerHeaders);
    _runtime!.onMessage('v3ServerChunk', _handleV3ServerChunk);
    _runtime!.onMessage('pluginResult', _handlePluginResult);

    _initialized = true;
    // QuickJS 微任务由 demand-driven pump 推进：只有存在待返回结果的方法
    // 调用时才启动 8ms 节拍，空闲时不注册任何 Timer。
    _runtimeFaulted = false;

    print('[JsEngine] 初始化完成');
  }

  JavascriptRuntime get runtime {
    if (!_initialized || _runtime == null) {
      throw StateError('JsEngineService not initialized. Call init() first.');
    }
    return _runtime!;
  }

  JsEvalResult evaluate(String code) {
    if (_runtimeFaulted) {
      return JsEvalResult(
        '插件 JS 运行时已被隔离（此前执行超时或被中断）',
        StateError('JavaScript runtime is faulted'),
        isError: true,
      );
    }
    try {
      final result = runtime.evaluate(code);
      if (_isHardExecutionFailure(result)) {
        _markRuntimeFaulted();
      }
      return result;
    } on StackOverflowError catch (e) {
      // flutter_js 把超大插件 JS 对象桥接为 Dart 值（_jsToDart）或释放
      // JS 引用（JSRef.freeRecursive）时可能耗尽 Dart 调用栈。
      // StackOverflowError 是 Error 而非 Exception：若不拦截，它会一路
      // 冒泡到页面 catch 后以原始 "Stack Overflow" 文本展示，用户完全
      // 看不懂。这里统一转为带说明的错误结果，让上层可读地提示用户。
      _markRuntimeFaulted();
      return JsEvalResult('插件脚本过大，JS 引擎栈溢出', e, isError: true);
    }
  }

  bool get isRuntimeHealthy => _initialized && !_runtimeFaulted;

  bool _isHardExecutionFailure(JsEvalResult result) {
    if (!result.isError) return false;
    final message = result.stringResult.toLowerCase();
    return message.contains('interrupted') ||
        message.contains('timeout') ||
        message.contains('timed out') ||
        message.contains('execution limit') ||
        message.contains('out of memory') ||
        message.contains('memory limit');
  }

  void _executePendingJob() {
    if (_runtimeFaulted) return;
    // 一次泵只处理有限个微任务，避免长时间占用 UI isolate。统一节拍会
    // 在下一个 8ms 周期继续，既保证进展又不阻塞渲染帧。
    for (var i = 0; i < 40; i++) {
      final hasMore = runtime.executePendingJob();
      if (hasMore == 0) break;
    }
  }

  void executePendingJob() {
    _executePendingJob();
  }

  /// One-shot, demand-driven microtask pump. Idle engines register no Timer at
  /// all; concurrent method calls share a single 8ms cadence.
  void _scheduleMicrotaskPump() {
    if (!isRuntimeHealthy || _pendingMethodResults.isEmpty) return;
    if (_microtaskPump != null) return;
    _microtaskPump = Timer(const Duration(milliseconds: 8), () {
      _microtaskPump = null;
      if (!isRuntimeHealthy || _pendingMethodResults.isEmpty) return;
      _executePendingJob();
      _scheduleMicrotaskPump();
    });
  }

  Map<String, dynamic> _parseArgs(dynamic args) {
    if (args is Map<String, dynamic>) {
      return args;
    }
    if (args is Map) {
      return Map<String, dynamic>.from(args);
    }
    if (args is String) {
      try {
        return jsonDecode(args) as Map<String, dynamic>;
      } catch (e) {
        print(
          '[JsEngine] _parseArgs jsonDecode失败: $e, input: ${args.length > 200 ? args.substring(0, 200) : args}',
        );
        rethrow;
      }
    }
    print('[JsEngine] _parseArgs 未知类型: ${args.runtimeType}, value: $args');
    throw ArgumentError('Cannot parse args of type ${args.runtimeType}');
  }

  JsEvalResult injectCeruMusicApi() {
    final apiCode =
        '''
var __pendingRequests = {};
var __pendingCryptoRequests = {};
var __pendingZlibRequests = {};
var __requestIdCounter = 0;
var __cryptoRequestIdCounter = 0;
var __zlibRequestIdCounter = 0;
var __timerIdCounter = 0;
var __mintTimerCallbacks = {};
var __mintActiveTimerCount = 0;

// flutter_js 的部分平台（Windows quickjs_c_bridge.dll、部分 Android .so）
// 暴露了原生 setTimeout/setInterval 宿主函数，但这些函数一旦被调用就会直接
// 段错误崩溃整个进程（不是可捕获的 JS 异常，try/catch 拦不住）。玉宁熙等
// 插件在加载时顶层调用 setTimeout 触发版本检查，正是闪退的根因。
// Timer callbacks are dispatched by Dart's event loop through timerRequest.
// This avoids the unsafe native timer entrypoints exposed by some flutter_js
// builds while preserving the semantics expected by LX/CeruMusic plugins.
var __mintRuntimeGlobal = null;
try { __mintRuntimeGlobal = Function('return this')(); } catch(e) {}
var __mintScheduleTimer = function(callback, delay, repeat, callbackArgs) {
  if (typeof callback !== 'function') throw new TypeError('callback must be a function');
  if (__mintActiveTimerCount >= 256) {
    if (typeof console !== 'undefined' && console.error) console.error('Too many active timers');
    return 0;
  }
  var timerId = ++__timerIdCounter;
  __mintTimerCallbacks[timerId] = {
    callback: callback,
    repeat: !!repeat,
    args: callbackArgs || []
  };
  __mintActiveTimerCount++;
  try {
    sendMessage('timerRequest', JSON.stringify({
      timerId: timerId,
      delay: Number(delay) || 0,
      repeat: !!repeat
    }));
  } catch(e) {
    delete __mintTimerCallbacks[timerId];
    __mintActiveTimerCount--;
    throw e;
  }
  return timerId;
};
var __mintCancelTimer = function(timerId) {
  if (__mintTimerCallbacks[timerId]) {
    delete __mintTimerCallbacks[timerId];
    if (__mintActiveTimerCount > 0) __mintActiveTimerCount--;
  }
  try { sendMessage('timerCancel', JSON.stringify({ timerId: Number(timerId) || 0 })); } catch(e) {}
};
var __mintFireTimer = function(timerId) {
  var entry = __mintTimerCallbacks[timerId];
  if (!entry || typeof entry.callback !== 'function') return false;
  if (!entry.repeat) {
    delete __mintTimerCallbacks[timerId];
    if (__mintActiveTimerCount > 0) __mintActiveTimerCount--;
  }
  try {
    entry.callback.apply(null, entry.args || []);
  } catch(e) {
    try { console.error('[MintMusic timer] ' + ((e && e.stack) || e)); } catch(_) {}
  }
  return true;
};
var __mintSafeSetTimeout = function(callback, delay) {
  return __mintScheduleTimer(
    callback,
    delay,
    false,
    Array.prototype.slice.call(arguments, 2)
  );
};
var __mintSafeClearTimeout = function(timerId) { __mintCancelTimer(timerId); };
var __mintSafeSetInterval = function(callback, delay) {
  return __mintScheduleTimer(
    callback,
    delay,
    true,
    Array.prototype.slice.call(arguments, 2)
  );
};
var __mintSafeClearInterval = function(timerId) { __mintCancelTimer(timerId); };
try {
  if (__mintRuntimeGlobal) {
    __mintRuntimeGlobal.setTimeout = __mintSafeSetTimeout;
    __mintRuntimeGlobal.clearTimeout = __mintSafeClearTimeout;
    __mintRuntimeGlobal.setInterval = __mintSafeSetInterval;
    __mintRuntimeGlobal.clearInterval = __mintSafeClearInterval;
  }
} catch(e) {}
var setTimeout = __mintSafeSetTimeout;
var clearTimeout = __mintSafeClearTimeout;
var setInterval = __mintSafeSetInterval;
var clearInterval = __mintSafeClearInterval;

if (typeof Buffer === 'undefined') {
  // Node Buffer 语义垫片（真机 QuickJS 里没有 Node Buffer）。
  //
  // 踩过的坑（都会直接导致「酷狗/QQ 歌词乱码或取不到」）：
  //   1. toString(encoding) 必须按 encoding 解码，默认 utf-8；
  //      否则中文歌词会变成 "239,187,191,..." 这种逗号串。
  //   2. slice/subarray 必须返回「仍然是 Buffer」的对象。
  //      数组默认的 slice 返回普通数组，toString 会退化成逗号串，
  //      插件里 Buffer.from(x,'base64').subarray(4) 这类写法就拿不到字节。
  //   3. from() 要能吃 Uint8Array / ArrayBuffer，
  //      否则字节数组会被当成空 Buffer（解密结果全空）。
  function __makeBuffer(arr) {
    if (!Array.isArray(arr)) arr = [];
    arr.__mintIsBuffer = true;
    arr.toString = function(encoding) {
      var enc = encoding ? String(encoding).toLowerCase() : '';
      if (enc === 'base64') return __bytesToBase64(arr);
      if (enc === 'base64url') return __bytesToBase64Url(arr);
      if (enc === 'hex') return __bytesToHex(arr);
      if (enc === 'latin1' || enc === 'binary') return __bytesToLatin1(arr);
      if (enc === 'ascii') return __bytesToAscii(arr);
      return __bytesToString(arr);
    };
    // slice / subarray 保持 Buffer 语义（Node 返回的也是 Buffer）。
    var cut = function(begin, end) {
      return __makeBuffer(Array.prototype.slice.call(arr, begin, end));
    };
    arr.slice = cut;
    arr.subarray = cut;
    return arr;
  }
  var Buffer = {
    alloc: function(size, fill) {
      var arr = [];
      var value = typeof fill === 'number' ? (fill & 0xFF) : 0;
      for (var i = 0; i < size; i++) arr.push(value);
      return __makeBuffer(arr);
    },
    from: function(data, encoding) {
      if (typeof data === 'string') {
        var enc = encoding ? String(encoding).toLowerCase() : '';
        if (enc === 'base64' || enc === 'base64url') {
          return __makeBuffer(__base64ToBytes(data));
        }
        if (enc === 'hex') {
          return __makeBuffer(__hexToBytes(data));
        }
        if (enc === 'latin1' || enc === 'binary') {
          return __makeBuffer(__latin1ToBytes(data));
        }
        return __makeBuffer(__stringToBytes(data));
      }
      if (data instanceof Uint8Array) {
        return __makeBuffer(Array.prototype.slice.call(data));
      }
      if (typeof ArrayBuffer !== 'undefined' && data instanceof ArrayBuffer) {
        return __makeBuffer(Array.prototype.slice.call(new Uint8Array(data)));
      }
      if (Array.isArray(data)) return __makeBuffer(Array.prototype.slice.call(data));
      return __makeBuffer([]);
    },
    isBuffer: function(obj) {
      if (!obj || typeof obj !== 'object') return false;
      if (obj.__mintIsBuffer === true) return true;
      return Array.isArray(obj);
    },
    concat: function(list, totalLength) {
      var result = [];
      for (var i = 0; i < list.length; i++) {
        var piece = list[i];
        if (piece == null) continue;
        if (Array.isArray(piece)) {
          result = result.concat(piece);
        } else if (piece instanceof Uint8Array) {
          result = result.concat(Array.prototype.slice.call(piece));
        }
      }
      if (typeof totalLength === 'number' && totalLength >= 0 && totalLength < result.length) {
        result = result.slice(0, totalLength);
      }
      return __makeBuffer(result);
    },
    byteLength: function(str, encoding) {
      if (typeof str !== 'string') return str ? str.length : 0;
      var enc = encoding ? String(encoding).toLowerCase() : '';
      if (enc === 'base64' || enc === 'base64url') return __base64ToBytes(str).length;
      if (enc === 'hex') return Math.floor(str.length / 2);
      return __stringToBytes(str).length;
    },
    prototype: {
      toString: function(encoding) {
        var enc = encoding ? String(encoding).toLowerCase() : '';
        if (enc === 'base64') return __bytesToBase64(this);
        if (enc === 'base64url') return __bytesToBase64Url(this);
        if (enc === 'hex') return __bytesToHex(this);
        if (enc === 'latin1' || enc === 'binary') return __bytesToLatin1(this);
        return __bytesToString(this);
      }
    }
  };
}

function __wrapBytes(arr) {
  if (typeof __makeBuffer === 'function') return __makeBuffer(arr);
  return Array.isArray(arr) ? arr : [];
}

if (typeof console === 'undefined') {
  var console = {
    log: function() { try { sendMessage('pluginLog', JSON.stringify({ level: 'log', message: Array.prototype.slice.call(arguments).join(' ') })); } catch(e) {} },
    warn: function() { try { sendMessage('pluginLog', JSON.stringify({ level: 'warn', message: Array.prototype.slice.call(arguments).join(' ') })); } catch(e) {} },
    error: function() { try { sendMessage('pluginLog', JSON.stringify({ level: 'error', message: Array.prototype.slice.call(arguments).join(' ') })); } catch(e) {} },
    info: function() { try { sendMessage('pluginLog', JSON.stringify({ level: 'info', message: Array.prototype.slice.call(arguments).join(' ') })); } catch(e) {} }
  };
}

var cerumusic = {
  env: '$_environment',
  version: '$_apiVersion',
  utils: {
    buffer: {
      from: function(data, encoding) {
        return Buffer.from(data, encoding);
      },
      bufToString: function(buffer, encoding) {
        return Buffer.from(buffer).toString(encoding);
      }
    },
    crypto: {
      aesEncrypt: function(data, mode, key, iv) {
        return __aesEncrypt(data, mode, key, iv);
      },
      md5: function(str) {
        return __md5Hash(str);
      },
      randomBytes: function(size) {
        return __randomBytes(size);
      },
      rsaEncrypt: function(data, key) {
        return __rsaEncrypt(data, key);
      }
    },
    zlib: {
      inflate: function(buf) {
        return __zlibRequest('inflate', buf);
      },
      deflate: function(data) {
        return __zlibRequest('deflate', data);
      }
    }
  },
  request: function(url, options, callback) {
    if (typeof options === 'function') {
      callback = options;
      options = { method: 'GET' };
    }
    options = options || { method: 'GET' };

    var requestId = ++__requestIdCounter;

    var promise = new Promise(function(resolve, reject) {
      __pendingRequests[requestId] = { resolve: resolve, reject: reject };

      try {
        var payload = JSON.stringify({
          requestId: requestId,
          url: url,
          options: options
        });
        sendMessage('httpRequest', payload);
      } catch(e) {
        delete __pendingRequests[requestId];
        reject(e);
      }
    });

    if (typeof callback === 'function') {
      promise.then(function(result) {
        callback.call(this, null, result);
      }, function(err) {
        callback.call(this, err, null);
      });
      return undefined;
    }

    return promise;
  },
  NoticeCenter: function(type, data) {
    try {
      var payload = JSON.stringify({ type: type, data: data });
      console.log('[CeruMusic] NoticeCenter type=' + type + ', payload_len=' + payload.length);
      sendMessage('pluginNotice', payload);
      console.log('[CeruMusic] NoticeCenter sendMessage done');
    } catch(e) {
      console.log('[CeruMusic] NoticeCenter error: ' + e);
    }
  }
};

function __resolveHttpRequest(requestId, success, resultJson) {
  var pending = __pendingRequests[requestId];
  if (pending) {
    delete __pendingRequests[requestId];
    if (success) {
      try {
        pending.resolve(JSON.parse(resultJson));
      } catch(e) {
        pending.resolve(resultJson);
      }
    } else {
      pending.reject(new Error(resultJson));
    }
  }
}

function __resolveCryptoRequest(requestId, result) {
  var pending = __pendingCryptoRequests[requestId];
  if (pending) {
    delete __pendingCryptoRequests[requestId];
    pending.resolve(result);
  }
}

function __resolveZlibRequest(requestId, success, result) {
  var pending = __pendingZlibRequests[requestId];
  if (pending) {
    delete __pendingZlibRequests[requestId];
    if (success) pending.resolve(__wrapBytes(__base64ToBytes(result)));
    else pending.reject(new Error(result));
  }
}

function __stringToBytes(str) {
  var arr = [];
  for (var i = 0; i < str.length; i++) {
    var code = str.charCodeAt(i);
    if (code < 0x80) {
      arr.push(code);
    } else if (code < 0x800) {
      arr.push(0xC0 | (code >> 6));
      arr.push(0x80 | (code & 0x3F));
    } else if (code < 0xD800 || code >= 0xE000) {
      arr.push(0xE0 | (code >> 12));
      arr.push(0x80 | ((code >> 6) & 0x3F));
      arr.push(0x80 | (code & 0x3F));
    } else {
      i++;
      code = 0x10000 + (((code & 0x3FF) << 10) | (str.charCodeAt(i) & 0x3FF));
      arr.push(0xF0 | (code >> 18));
      arr.push(0x80 | ((code >> 12) & 0x3F));
      arr.push(0x80 | ((code >> 6) & 0x3F));
      arr.push(0x80 | (code & 0x3F));
    }
  }
  return arr;
}

function __bytesToString(bytes) {
  if (!Array.isArray(bytes)) return String(bytes);
  var result = '';
  var i = 0;
  while (i < bytes.length) {
    var byte1 = bytes[i++] & 0xFF;
    if (byte1 < 0x80) {
      result += String.fromCharCode(byte1);
    } else if (byte1 < 0xE0) {
      var byte2 = bytes[i++] & 0x3F;
      result += String.fromCharCode(((byte1 & 0x1F) << 6) | byte2);
    } else if (byte1 < 0xF0) {
      var byte2 = bytes[i++] & 0x3F;
      var byte3 = bytes[i++] & 0x3F;
      result += String.fromCharCode(((byte1 & 0x0F) << 12) | (byte2 << 6) | byte3);
    } else {
      var byte2 = bytes[i++] & 0x3F;
      var byte3 = bytes[i++] & 0x3F;
      var byte4 = bytes[i++] & 0x3F;
      var code = ((byte1 & 0x07) << 18) | (byte2 << 12) | (byte3 << 6) | byte4;
      code -= 0x10000;
      result += String.fromCharCode(0xD800 + (code >> 10), 0xDC00 + (code & 0x3FF));
    }
  }
  return result;
}

function __bytesToLatin1(bytes) {
  if (!Array.isArray(bytes)) return String(bytes);
  var out = '';
  for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i] & 0xFF);
  return out;
}

function __bytesToAscii(bytes) {
  if (!Array.isArray(bytes)) return String(bytes);
  var out = '';
  for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i] & 0x7F);
  return out;
}

function __latin1ToBytes(str) {
  var out = [];
  for (var i = 0; i < str.length; i++) out.push(str.charCodeAt(i) & 0xFF);
  return out;
}

function __bytesToBase64Url(bytes) {
  var b64 = __bytesToBase64(bytes);
  var out = '';
  for (var i = 0; i < b64.length; i++) {
    var ch = b64.charAt(i);
    if (ch === '=') break;
    out += ch === '+' ? '-' : (ch === '/' ? '_' : ch);
  }
  return out;
}

function __base64ToBytes(base64) {
  var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var lookup = {};
  for (var i = 0; i < chars.length; i++) lookup[chars[i]] = i;
  // base64url（'-' / '_'）也要能解。
  var input = String(base64).replace(/-/g, '+').replace(/_/g, '/');
  var bytes = [];
  var len = input.length;
  for (var i = 0; i < len; i += 4) {
    var a = lookup[input[i]] || 0;
    var b = lookup[input[i+1]] || 0;
    var c = lookup[input[i+2]] || 0;
    var d = lookup[input[i+3]] || 0;
    bytes.push((a << 2) | (b >> 4));
    if (input[i+2] !== '=') bytes.push(((b & 0xF) << 4) | (c >> 2));
    if (input[i+3] !== '=') bytes.push(((c & 0x3) << 6) | d);
  }
  return bytes;
}

function __bytesToBase64(bytes) {
  var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var result = '';
  for (var i = 0; i < bytes.length; i += 3) {
    var a = bytes[i] & 0xFF;
    var b = i + 1 < bytes.length ? bytes[i+1] & 0xFF : 0;
    var c = i + 2 < bytes.length ? bytes[i+2] & 0xFF : 0;
    result += chars[a >> 2];
    result += chars[((a & 0x3) << 4) | (b >> 4)];
    result += i + 1 < bytes.length ? chars[((b & 0xF) << 2) | (c >> 6)] : '=';
    result += i + 2 < bytes.length ? chars[c & 0x3F] : '=';
  }
  return result;
}

function __hexToBytes(hex) {
  var bytes = [];
  for (var i = 0; i < hex.length; i += 2) {
    bytes.push(parseInt(hex.substr(i, 2), 16));
  }
  return bytes;
}

function __bytesToHex(bytes) {
  return bytes.map(function(b) {
    return (b & 0xFF).toString(16).padStart(2, '0');
  }).join('');
}

function __valueToBytes(value) {
  if (value == null) return [];
  if (Array.isArray(value)) return value;
  if (typeof Buffer !== 'undefined' && Buffer.isBuffer && Buffer.isBuffer(value)) {
    return Array.prototype.slice.call(value);
  }
  if (typeof value === 'string') return __stringToBytes(value);
  if (typeof value === 'number') return __stringToBytes(String(value));
  try {
    return __stringToBytes(JSON.stringify(value));
  } catch(e) {
    return __stringToBytes(String(value));
  }
}

function __md5Hash(str) {
  function rotateLeft(lValue, iShiftBits) { return (lValue << iShiftBits) | (lValue >>> (32 - iShiftBits)); }
  function addUnsigned(lX, lY) {
    var lX4, lY4, lX8, lY8, lResult;
    lX8 = (lX & 0x80000000); lY8 = (lY & 0x80000000);
    lX4 = (lX & 0x40000000); lY4 = (lY & 0x40000000);
    lResult = (lX & 0x3fffffff) + (lY & 0x3fffffff);
    if (lX4 & lY4) return (lResult ^ 0x80000000 ^ lX8 ^ lY8);
    if (lX4 | lY4) {
      if (lResult & 0x40000000) return (lResult ^ 0xc0000000 ^ lX8 ^ lY8);
      return (lResult ^ 0x40000000 ^ lX8 ^ lY8);
    }
    return (lResult ^ lX8 ^ lY8);
  }
  function f(x, y, z) { return (x & y) | ((~x) & z); }
  function g(x, y, z) { return (x & z) | (y & (~z)); }
  function h(x, y, z) { return (x ^ y ^ z); }
  function i(x, y, z) { return (y ^ (x | (~z))); }
  function ff(a, b, c, d, x, s, ac) { a = addUnsigned(a, addUnsigned(addUnsigned(f(b, c, d), x), ac)); return addUnsigned(rotateLeft(a, s), b); }
  function gg(a, b, c, d, x, s, ac) { a = addUnsigned(a, addUnsigned(addUnsigned(g(b, c, d), x), ac)); return addUnsigned(rotateLeft(a, s), b); }
  function hh(a, b, c, d, x, s, ac) { a = addUnsigned(a, addUnsigned(addUnsigned(h(b, c, d), x), ac)); return addUnsigned(rotateLeft(a, s), b); }
  function ii(a, b, c, d, x, s, ac) { a = addUnsigned(a, addUnsigned(addUnsigned(i(b, c, d), x), ac)); return addUnsigned(rotateLeft(a, s), b); }
  function convertToWordArray(input) {
    var lWordCount;
    var lMessageLength = input.length;
    var lNumberOfWordsTemp1 = lMessageLength + 8;
    var lNumberOfWordsTemp2 = (lNumberOfWordsTemp1 - (lNumberOfWordsTemp1 % 64)) / 64;
    var lNumberOfWords = (lNumberOfWordsTemp2 + 1) * 16;
    var lWordArray = new Array(lNumberOfWords - 1);
    var lBytePosition = 0;
    var lByteCount = 0;
    while (lByteCount < lMessageLength) {
      lWordCount = (lByteCount - (lByteCount % 4)) / 4;
      lBytePosition = (lByteCount % 4) * 8;
      lWordArray[lWordCount] = (lWordArray[lWordCount] | (input.charCodeAt(lByteCount) << lBytePosition));
      lByteCount++;
    }
    lWordCount = (lByteCount - (lByteCount % 4)) / 4;
    lBytePosition = (lByteCount % 4) * 8;
    lWordArray[lWordCount] = lWordArray[lWordCount] | (0x80 << lBytePosition);
    lWordArray[lNumberOfWords - 2] = lMessageLength << 3;
    lWordArray[lNumberOfWords - 1] = lMessageLength >>> 29;
    return lWordArray;
  }
  function wordToHex(lValue) {
    var wordToHexValue = '', wordToHexValueTemp = '', lByte, lCount;
    for (lCount = 0; lCount <= 3; lCount++) {
      lByte = (lValue >>> (lCount * 8)) & 255;
      wordToHexValueTemp = '0' + lByte.toString(16);
      wordToHexValue = wordToHexValue + wordToHexValueTemp.substr(wordToHexValueTemp.length - 2, 2);
    }
    return wordToHexValue;
  }
  function utf8Encode(input) {
    input = String(input).replace(/\\r\\n/g, '\\n');
    var output = '';
    for (var n = 0; n < input.length; n++) {
      var c = input.charCodeAt(n);
      if (c < 128) output += String.fromCharCode(c);
      else if ((c > 127) && (c < 2048)) {
        output += String.fromCharCode((c >> 6) | 192);
        output += String.fromCharCode((c & 63) | 128);
      } else {
        output += String.fromCharCode((c >> 12) | 224);
        output += String.fromCharCode(((c >> 6) & 63) | 128);
        output += String.fromCharCode((c & 63) | 128);
      }
    }
    return output;
  }
  var x = [];
  var k, AA, BB, CC, DD, a, b, c, d;
  var S11 = 7, S12 = 12, S13 = 17, S14 = 22;
  var S21 = 5, S22 = 9, S23 = 14, S24 = 20;
  var S31 = 4, S32 = 11, S33 = 16, S34 = 23;
  var S41 = 6, S42 = 10, S43 = 15, S44 = 21;
  str = utf8Encode(str);
  x = convertToWordArray(str);
  a = 0x67452301; b = 0xefcdab89; c = 0x98badcfe; d = 0x10325476;
  for (k = 0; k < x.length; k += 16) {
    AA = a; BB = b; CC = c; DD = d;
    a = ff(a, b, c, d, x[k + 0], S11, 0xd76aa478); d = ff(d, a, b, c, x[k + 1], S12, 0xe8c7b756);
    c = ff(c, d, a, b, x[k + 2], S13, 0x242070db); b = ff(b, c, d, a, x[k + 3], S14, 0xc1bdceee);
    a = ff(a, b, c, d, x[k + 4], S11, 0xf57c0faf); d = ff(d, a, b, c, x[k + 5], S12, 0x4787c62a);
    c = ff(c, d, a, b, x[k + 6], S13, 0xa8304613); b = ff(b, c, d, a, x[k + 7], S14, 0xfd469501);
    a = ff(a, b, c, d, x[k + 8], S11, 0x698098d8); d = ff(d, a, b, c, x[k + 9], S12, 0x8b44f7af);
    c = ff(c, d, a, b, x[k + 10], S13, 0xffff5bb1); b = ff(b, c, d, a, x[k + 11], S14, 0x895cd7be);
    a = ff(a, b, c, d, x[k + 12], S11, 0x6b901122); d = ff(d, a, b, c, x[k + 13], S12, 0xfd987193);
    c = ff(c, d, a, b, x[k + 14], S13, 0xa679438e); b = ff(b, c, d, a, x[k + 15], S14, 0x49b40821);
    a = gg(a, b, c, d, x[k + 1], S21, 0xf61e2562); d = gg(d, a, b, c, x[k + 6], S22, 0xc040b340);
    c = gg(c, d, a, b, x[k + 11], S23, 0x265e5a51); b = gg(b, c, d, a, x[k + 0], S24, 0xe9b6c7aa);
    a = gg(a, b, c, d, x[k + 5], S21, 0xd62f105d); d = gg(d, a, b, c, x[k + 10], S22, 0x02441453);
    c = gg(c, d, a, b, x[k + 15], S23, 0xd8a1e681); b = gg(b, c, d, a, x[k + 4], S24, 0xe7d3fbc8);
    a = gg(a, b, c, d, x[k + 9], S21, 0x21e1cde6); d = gg(d, a, b, c, x[k + 14], S22, 0xc33707d6);
    c = gg(c, d, a, b, x[k + 3], S23, 0xf4d50d87); b = gg(b, c, d, a, x[k + 8], S24, 0x455a14ed);
    a = gg(a, b, c, d, x[k + 13], S21, 0xa9e3e905); d = gg(d, a, b, c, x[k + 2], S22, 0xfcefa3f8);
    c = gg(c, d, a, b, x[k + 7], S23, 0x676f02d9); b = gg(b, c, d, a, x[k + 12], S24, 0x8d2a4c8a);
    a = hh(a, b, c, d, x[k + 5], S31, 0xfffa3942); d = hh(d, a, b, c, x[k + 8], S32, 0x8771f681);
    c = hh(c, d, a, b, x[k + 11], S33, 0x6d9d6122); b = hh(b, c, d, a, x[k + 14], S34, 0xfde5380c);
    a = hh(a, b, c, d, x[k + 1], S31, 0xa4beea44); d = hh(d, a, b, c, x[k + 4], S32, 0x4bdecfa9);
    c = hh(c, d, a, b, x[k + 7], S33, 0xf6bb4b60); b = hh(b, c, d, a, x[k + 10], S34, 0xbebfbc70);
    a = hh(a, b, c, d, x[k + 13], S31, 0x289b7ec6); d = hh(d, a, b, c, x[k + 0], S32, 0xeaa127fa);
    c = hh(c, d, a, b, x[k + 3], S33, 0xd4ef3085); b = hh(b, c, d, a, x[k + 6], S34, 0x04881d05);
    a = hh(a, b, c, d, x[k + 9], S31, 0xd9d4d039); d = hh(d, a, b, c, x[k + 12], S32, 0xe6db99e5);
    c = hh(c, d, a, b, x[k + 15], S33, 0x1fa27cf8); b = hh(b, c, d, a, x[k + 2], S34, 0xc4ac5665);
    a = ii(a, b, c, d, x[k + 0], S41, 0xf4292244); d = ii(d, a, b, c, x[k + 7], S42, 0x432aff97);
    c = ii(c, d, a, b, x[k + 14], S43, 0xab9423a7); b = ii(b, c, d, a, x[k + 5], S44, 0xfc93a039);
    a = ii(a, b, c, d, x[k + 12], S41, 0x655b59c3); d = ii(d, a, b, c, x[k + 3], S42, 0x8f0ccc92);
    c = ii(c, d, a, b, x[k + 10], S43, 0xffeff47d); b = ii(b, c, d, a, x[k + 1], S44, 0x85845dd1);
    a = ii(a, b, c, d, x[k + 8], S41, 0x6fa87e4f); d = ii(d, a, b, c, x[k + 15], S42, 0xfe2ce6e0);
    c = ii(c, d, a, b, x[k + 6], S43, 0xa3014314); b = ii(b, c, d, a, x[k + 13], S44, 0x4e0811a1);
    a = ii(a, b, c, d, x[k + 4], S41, 0xf7537e82); d = ii(d, a, b, c, x[k + 11], S42, 0xbd3af235);
    c = ii(c, d, a, b, x[k + 2], S43, 0x2ad7d2bb); b = ii(b, c, d, a, x[k + 9], S44, 0xeb86d391);
    a = addUnsigned(a, AA); b = addUnsigned(b, BB); c = addUnsigned(c, CC); d = addUnsigned(d, DD);
  }
  return (wordToHex(a) + wordToHex(b) + wordToHex(c) + wordToHex(d)).toLowerCase();
}

function __aesEncrypt(data, mode, key, iv) {
  var requestId = ++__cryptoRequestIdCounter;
  var dataBytes = __valueToBytes(data);
  var keyBytes = __valueToBytes(key);
  var ivBytes = iv ? __valueToBytes(iv) : [];

  return new Promise(function(resolve) {
    __pendingCryptoRequests[requestId] = {
      resolve: function(result) {
        resolve(__wrapBytes(__base64ToBytes(result)));
      }
    };
    sendMessage('cryptoRequest', JSON.stringify({
      requestId: requestId,
      algorithm: 'aesEncrypt',
      mode: mode,
      data: __bytesToBase64(dataBytes),
      key: __bytesToBase64(keyBytes),
      iv: __bytesToBase64(ivBytes)
    }));
  });
}

function __randomBytes(size) {
  var arr = [];
  for (var i = 0; i < size; i++) {
    arr.push(Math.floor(Math.random() * 256));
  }
  return __wrapBytes(arr);
}

function __rsaEncrypt(data, key) {
  var requestId = ++__cryptoRequestIdCounter;
  var dataBytes = __valueToBytes(data);

  return new Promise(function(resolve) {
    __pendingCryptoRequests[requestId] = {
      resolve: function(result) {
        resolve(__wrapBytes(__base64ToBytes(result)));
      }
    };
    sendMessage('cryptoRequest', JSON.stringify({
      requestId: requestId,
      algorithm: 'rsaEncrypt',
      data: __bytesToBase64(dataBytes),
      key: key
    }));
  });
}

function __zlibRequest(action, data) {
  var requestId = ++__zlibRequestIdCounter;
  var dataBytes = __valueToBytes(data);

  return new Promise(function(resolve, reject) {
    __pendingZlibRequests[requestId] = { resolve: resolve, reject: reject };
    try {
      sendMessage('lxZlib', JSON.stringify({
        requestId: requestId,
        action: action,
        data: __bytesToBase64(dataBytes)
      }));
    } catch(e) {
      delete __pendingZlibRequests[requestId];
      reject(e);
    }
  });
}
''';

    // Install the bridge exactly once. Returning the evaluation result lets the
    // host report an initialization error without evaluating this large API
    // block a second time.
    return evaluate(apiCode);
  }

  void _handleHttpRequest(dynamic args) {
    try {
      print('[JsEngine] _handleHttpRequest 收到参数类型: ${args.runtimeType}');
      final data = _parseArgs(args);
      final requestId = data['requestId'];
      final url = data['url'] as String;
      final options = data['options'] is Map
          ? Map<String, dynamic>.from(data['options'] as Map)
          : <String, dynamic>{};

      final int reqId;
      if (requestId is int) {
        reqId = requestId;
      } else if (requestId is String) {
        reqId = int.tryParse(requestId) ?? 0;
      } else {
        reqId = 0;
      }

      print('[JsEngine] HTTP请求: $url (requestId: $reqId)');
      _executeHttpRequest(reqId, url, options).catchError((error, stackTrace) {
        print('[JsEngine] _executeHttpRequest异步错误: $error');
        print('[JsEngine] StackTrace: $stackTrace');
        try {
          final errorJson = jsonEncode({
            'body': jsonEncode({
              'error': 'AsyncError',
              'message': error.toString(),
            }),
            'statusCode': 500,
            'headers': <String, String>{},
          });
          _resolveRequest(reqId, true, errorJson);
        } catch (_) {}
      });
    } catch (e, stackTrace) {
      print('[JsEngine] Error handling HTTP request: $e');
      print('[JsEngine] StackTrace: $stackTrace');
    }
  }

  void _handleCryptoRequest(dynamic args) {
    try {
      final data = _parseArgs(args);
      final requestId = data['requestId'];
      final algorithm = data['algorithm'] as String;

      final int reqId;
      if (requestId is int) {
        reqId = requestId;
      } else if (requestId is String) {
        reqId = int.tryParse(requestId) ?? 0;
      } else {
        reqId = 0;
      }

      _executeCryptoRequest(reqId, algorithm, data);
    } catch (e) {
      print('[JsEngine] Error handling crypto request: $e');
    }
  }

  void _handleZlibRequest(dynamic args) {
    try {
      final data = _parseArgs(args);
      final requestId = data['requestId'];
      final action = data['action'] as String? ?? 'inflate';

      final int reqId;
      if (requestId is int) {
        reqId = requestId;
      } else if (requestId is String) {
        reqId = int.tryParse(requestId) ?? 0;
      } else {
        reqId = 0;
      }

      _executeZlibRequest(reqId, action, data['data']?.toString() ?? '');
    } catch (e) {
      print('[JsEngine] Error handling zlib request: $e');
    }
  }

  Future<void> _executeCryptoRequest(
    int requestId,
    String algorithm,
    Map<String, dynamic> data,
  ) async {
    try {
      dynamic result;

      switch (algorithm) {
        case 'md5':
          final input = data['data'] as String;
          final bytes = utf8.encode(input);
          final digest = md5.convert(bytes);
          result = digest.toString();
          break;

        case 'aesEncrypt':
          final mode = data['mode'] as String? ?? 'aes-128-cbc';
          final keyBytes = _decodeBase64Bytes(data['key']?.toString());
          final ivBytes = _decodeBase64Bytes(data['iv']?.toString());
          final plainBytes = _decodeBase64Bytes(data['data']?.toString());

          result = base64Encode(
            _aesEncryptBytes(plainBytes, mode, keyBytes, ivBytes),
          );
          break;

        case 'rsaEncrypt':
          final plainBytes = _decodeBase64Bytes(data['data']?.toString());
          final publicKey = data['key']?.toString() ?? '';
          result = base64Encode(_rsaEncryptNoPadding(plainBytes, publicKey));
          break;

        default:
          result = data['data'];
      }

      final resultStr = result is String ? result : jsonEncode(result);
      _resolveCryptoResult(requestId, resultStr);
    } catch (e) {
      print('[JsEngine] Crypto request error: $e');
      _resolveCryptoResult(requestId, data['data']?.toString() ?? '');
    }
  }

  List<int> _aesEncryptBytes(
    List<int> plainBytes,
    String mode,
    List<int> keyBytes,
    List<int> ivBytes,
  ) {
    final normalizedKey = _normalizeAesKey(keyBytes);
    final normalizedIv = _normalizeAesIv(ivBytes);
    final keyParam = pc.KeyParameter(Uint8List.fromList(normalizedKey));
    final lowerMode = mode.toLowerCase();
    final useEcb = lowerMode.contains('ecb');
    final blockCipher = useEcb
        ? pc.ECBBlockCipher(pc.AESEngine())
        : pc.CBCBlockCipher(pc.AESEngine());
    final cipher = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), blockCipher);
    final pc.CipherParameters cipherParams = useEcb
        ? keyParam
        : pc.ParametersWithIV<pc.KeyParameter>(
            keyParam,
            Uint8List.fromList(normalizedIv),
          );

    cipher.init(
      true,
      pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
        cipherParams,
        null,
      ),
    );

    return cipher.process(Uint8List.fromList(plainBytes));
  }

  List<int> _rsaEncryptNoPadding(List<int> plainBytes, String publicKeyPem) {
    if (publicKeyPem.trim().isEmpty) return plainBytes;
    try {
      final publicKey = _parseRsaPublicKey(publicKeyPem);
      final modulus = publicKey.modulus!;
      final exponent = publicKey.exponent!;
      final keyLength = (modulus.bitLength + 7) >> 3;
      final padded = Uint8List(keyLength);
      final input = plainBytes.length > keyLength
          ? plainBytes.sublist(plainBytes.length - keyLength)
          : plainBytes;
      padded.setRange(keyLength - input.length, keyLength, input);

      final encrypted = _bytesToBigInt(padded).modPow(exponent, modulus);
      return _bigIntToBytes(encrypted, keyLength);
    } catch (e) {
      print('[JsEngine] RSA encrypt fallback: $e');
      return plainBytes;
    }
  }

  pc.RSAPublicKey _parseRsaPublicKey(String publicKeyPem) {
    final body = publicKeyPem
        .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
        .replaceAll(RegExp(r'-----END [^-]+-----'), '')
        .replaceAll(RegExp(r'\s+'), '');
    final der = base64Decode(body);
    final reader = _DerReader(der);
    final top = reader.readSequence();

    if (top.peekTag() == 0x02) {
      final modulus = top.readInteger();
      final exponent = top.readInteger();
      return pc.RSAPublicKey(modulus, exponent);
    }

    top.readSequence();
    final bitString = top.readBitString();
    final rsa = _DerReader(bitString).readSequence();
    final modulus = rsa.readInteger();
    final exponent = rsa.readInteger();
    return pc.RSAPublicKey(modulus, exponent);
  }

  List<int> _normalizeAesKey(List<int> keyBytes) {
    final targetLength = keyBytes.length <= 16
        ? 16
        : keyBytes.length <= 24
        ? 24
        : 32;
    final normalized = Uint8List(targetLength);
    normalized.setRange(
      0,
      keyBytes.length > targetLength ? targetLength : keyBytes.length,
      keyBytes,
    );
    return normalized;
  }

  List<int> _normalizeAesIv(List<int> ivBytes) {
    final normalized = Uint8List(16);
    normalized.setRange(0, ivBytes.length > 16 ? 16 : ivBytes.length, ivBytes);
    return normalized;
  }

  List<int> _decodeBase64Bytes(String? value) {
    if (value == null || value.isEmpty) return const [];
    try {
      return base64Decode(value);
    } catch (_) {
      return utf8.encode(value);
    }
  }

  BigInt _bytesToBigInt(List<int> bytes) {
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) + BigInt.from(byte & 0xff);
    }
    return result;
  }

  List<int> _bigIntToBytes(BigInt value, int length) {
    final bytes = Uint8List(length);
    var current = value;
    for (var i = length - 1; i >= 0; i--) {
      bytes[i] = (current & BigInt.from(0xff)).toInt();
      current = current >> 8;
    }
    return bytes;
  }

  Future<void> _executeZlibRequest(
    int requestId,
    String action,
    String base64Data,
  ) async {
    try {
      final input = _decodeBase64Bytes(base64Data);
      final output = action == 'deflate'
          ? ZLibEncoder().encode(input)
          : ZLibDecoder().decodeBytes(input);
      _resolveZlibResult(requestId, true, base64Encode(output));
    } catch (e) {
      print('[JsEngine] Zlib request error: $e');
      _resolveZlibResult(requestId, false, e.toString());
    }
  }

  void _resolveCryptoResult(int requestId, String result) {
    try {
      final escaped = result
          .replaceAll('\\', '\\\\')
          .replaceAll("'", "\\'")
          .replaceAll('\n', '\\n')
          .replaceAll('\r', '\\r');
      evaluate("__resolveCryptoRequest($requestId, '$escaped')");
      _executePendingJob();
    } catch (e) {
      print('[JsEngine] Error resolving crypto request $requestId: $e');
    }
  }

  void _resolveZlibResult(int requestId, bool success, String result) {
    try {
      final escaped = result
          .replaceAll('\\', '\\\\')
          .replaceAll("'", "\\'")
          .replaceAll('\n', '\\n')
          .replaceAll('\r', '\\r');
      evaluate("__resolveZlibRequest($requestId, $success, '$escaped')");
      _executePendingJob();
    } catch (e) {
      print('[JsEngine] Error resolving zlib request $requestId: $e');
    }
  }

  Future<void> _executeHttpRequest(
    int requestId,
    String url,
    Map<String, dynamic> options,
  ) async {
    try {
      final method = (options['method'] as String?)?.toUpperCase() ?? 'GET';
      final headers = <String, String>{};
      if (options['headers'] is Map) {
        (options['headers'] as Map).forEach((k, v) {
          headers[k.toString()] = v.toString();
        });
      }
      // 对齐 CeruMusic：插件未显式声明 UA 时补上浏览器 UA，否则酷狗/网易/
      // 咪咕/汽水等接口会返回 connection reset、400/411 或非 JSON 数据。
      if (!headers.keys.any((k) => k.toLowerCase() == 'user-agent')) {
        headers['User-Agent'] =
            'Mozilla/5.0 (Linux; Android 6.0; Nexus 5 Build/MRA58N) '
            'AppleWebKit/537.36 (KHTML, like Gecko) '
            'Chrome/139.0.0.0 Mobile Safari/537.36';
      }
      // 压缩交给 HttpClient.autoCompress 处理，避免 deflate 响应被当作文本。
      headers.removeWhere((k, _) => k.toLowerCase() == 'accept-encoding');

      final timeout = (options['timeout'] as int?) ?? 10000;

      Object? bodyData = options['body'];
      if (options['form'] is Map && bodyData == null) {
        final form = Map<String, dynamic>.from(options['form'] as Map);
        bodyData = Uri(
          queryParameters: form.map(
            (key, value) => MapEntry(key, value?.toString() ?? ''),
          ),
        ).query;
        headers.putIfAbsent(
          'Content-Type',
          () => 'application/x-www-form-urlencoded;charset=UTF-8',
        );
      }
      if (bodyData is Map || bodyData is List) {
        final contentType = headers.entries
            .firstWhere(
              (entry) => entry.key.toLowerCase() == 'content-type',
              orElse: () => const MapEntry('', ''),
            )
            .value
            .toLowerCase();
        bodyData = contentType.contains('application/x-www-form-urlencoded')
            ? Uri(
                queryParameters: Map<String, dynamic>.from(
                  bodyData as Map,
                ).map((key, value) => MapEntry(key, value?.toString() ?? '')),
              ).query
            : jsonEncode(bodyData);
      }

      print('[JsEngine] 发起HTTP请求: $method $url');

      final response = await _dio.request(
        url,
        options: Options(
          method: method,
          headers: headers.isNotEmpty ? headers : null,
          responseType: ResponseType.bytes,
          followRedirects: options['follow_redirects'] != false,
          maxRedirects:
              (options['follow_max'] as int?) ??
              (options['maxRedirects'] as int?) ??
              5,
          receiveDataWhenStatusError: true,
          validateStatus: (_) => true,
          sendTimeout: Duration(milliseconds: timeout),
          receiveTimeout: Duration(milliseconds: timeout),
        ),
        data: bodyData,
      );

      final bodyBytes = response.data is List<int>
          ? List<int>.from(response.data as List<int>)
          : utf8.encode(response.data?.toString() ?? '');
      final bodyText = utf8.decode(bodyBytes, allowMalformed: true);
      final responseBody = _parseResponseBody(bodyText);
      final resultJson = jsonEncode({
        'body': responseBody is String
            ? responseBody
            : jsonEncode(responseBody),
        'statusCode': response.statusCode ?? 200,
        'headers': response.headers.map.map(
          (k, v) => MapEntry(k, v.join(', ')),
        ),
        'bodyBase64': base64Encode(bodyBytes),
      });

      print('[JsEngine] HTTP请求成功: ${response.statusCode} $url');
      _resolveRequest(requestId, true, resultJson);
    } catch (e) {
      // 明文 http 请求在运营商网络 / 公共 WiFi 下常被直接阻断（连接超时），
      // 或被劫持成运营商提示页。GET 是幂等的，失败后自动回退到 https 再试一次
      // （酷狗歌词、咪咕评论等插件仍写的是 http:// 的旧端点）。
      final method = (options['method'] as String?)?.toUpperCase() ?? 'GET';
      if (method == 'GET' && url.startsWith('http://')) {
        final httpsUrl = 'https://${url.substring(7)}';
        print('[JsEngine] HTTP请求失败，回退 https 重试: $httpsUrl');
        // 内层无论成功失败都会给该 requestId 一个结果，这里不再重复处理。
        await _executeHttpRequest(requestId, httpsUrl, options);
        return;
      }
      final isTimeout =
          e is DioException &&
          (e.type == DioExceptionType.connectionTimeout ||
              e.type == DioExceptionType.receiveTimeout);
      final resultJson = jsonEncode({
        'body': jsonEncode({
          'error': isTimeout ? 'TimeoutError' : 'RequestError',
          'message': e.toString(),
        }),
        'statusCode': isTimeout ? 408 : 500,
        'headers': <String, String>{},
      });
      print('[JsEngine] HTTP请求失败: $url - $e');
      _resolveRequest(requestId, true, resultJson);
    }
  }

  dynamic _parseResponseBody(dynamic data) {
    if (data == null) return null;
    if (data is String) {
      try {
        return jsonDecode(data);
      } catch (_) {
        return data;
      }
    }
    return data;
  }

  void _resolveRequest(int requestId, bool success, String resultJson) {
    try {
      print(
        '[JsEngine] _resolveRequest: requestId=$requestId, success=$success, resultJson长度=${resultJson.length}',
      );
      final escapedJson = _escapeForJsString(resultJson);
      final jsCode =
          "__resolveHttpRequest($requestId, $success, '$escapedJson')";
      print('[JsEngine] 执行JS代码长度: ${jsCode.length}');
      final evalResult = evaluate(jsCode);
      print('[JsEngine] evaluate结果: ${evalResult.stringResult}');
      _executePendingJob();
      print('[JsEngine] 已解析请求 $requestId, _executePendingJob()已调用');
    } catch (e, stackTrace) {
      print('[JsEngine] Error resolving request $requestId: $e');
      print('[JsEngine] StackTrace: $stackTrace');
      try {
        final errorJson = jsonEncode({
          'body': jsonEncode({
            'error': 'ResolveError',
            'message': e.toString(),
          }),
          'statusCode': 500,
          'headers': <String, String>{},
        });
        final escapedErrorJson = _escapeForJsString(errorJson);
        evaluate("__resolveHttpRequest($requestId, true, '$escapedErrorJson')");
        _executePendingJob();
      } catch (_) {}
    }
  }

  String _escapeForJsString(String input) {
    return input
        .replaceAll('\\', '\\\\')
        .replaceAll("'", "\\'")
        .replaceAll('\n', '\\n')
        .replaceAll('\r', '\\r')
        .replaceAll('\t', '\\t')
        .replaceAll('\$', '\\\$');
  }

  /// Broadcast stream of plugin notices (e.g. update alerts).
  final _pluginNoticeController =
      StreamController<Map<String, dynamic>>.broadcast();

  /// Stream of plugin notices emitted by loaded plugins.
  Stream<Map<String, dynamic>> get pluginNoticeStream =>
      _pluginNoticeController.stream;

  void _handlePluginNotice(dynamic args) {
    try {
      final data = _parseArgs(args);
      final type = data['type']?.toString() ?? '';
      final noticeData = data['data'];
      print('[PluginNotice] type=$type, data=$noticeData');
      // Propagate update notices so the UI layer can react.
      if (type == 'update' && noticeData != null) {
        print('[PluginNotice] Emitting update notice to stream');
        _pluginNoticeController.add(data);
      }
    } catch (e) {
      print('[JsEngine] Error handling plugin notice: $e');
    }
  }

  void _handlePluginLog(dynamic args) {
    try {
      final data = _parseArgs(args);
      print('[PluginLog] [${data['level']}] ${data['message']}');
    } catch (e) {
      print('[JsEngine] Plugin log: $args');
    }
  }

  // ---------------------------------------------------------------------------
  // v2 插件运行时桥
  // ---------------------------------------------------------------------------

  void setV2Handlers({
    Future<Object?> Function(String method, Map<String, dynamic> data)? onHostCall,
    void Function(String kind, String id, Map<String, dynamic> extra)? onRegister,
    void Function(String kind, String id)? onUnregister,
  }) {
    _v2HostCallHandler = onHostCall;
    _v2RegisterHandler = onRegister;
    _v2UnregisterHandler = onUnregister;
  }

  /// 注入 v2 前导脚本。必须在执行 v2 插件代码之前调用一次。
  JsEvalResult injectV2Runtime() {
    if (_v2Injected) {
      return JsEvalResult('already injected', null);
    }
    // v2 前导复用了旧版注入的 Buffer / console / 安全定时器 / crypto 桥。
    final legacy = injectCeruMusicApi();
    if (legacy.isError) return legacy;
    final result = evaluate(V2Prelude.bootstrap());
    if (!result.isError) {
      _v2Injected = true;
    }
    return result;
  }

  void _handleV2Register(dynamic args) {
    try {
      final data = _parseArgs(args);
      _v2RegisterHandler?.call(
        data['kind']?.toString() ?? '',
        data['id']?.toString() ?? '',
        data['extra'] is Map
            ? Map<String, dynamic>.from(data['extra'])
            : <String, dynamic>{},
      );
    } catch (e) {
      print('[JsEngine] v2Register 解析失败: $e');
    }
  }

  void _handleV2Unregister(dynamic args) {
    try {
      final data = _parseArgs(args);
      _v2UnregisterHandler?.call(
        data['kind']?.toString() ?? '',
        data['id']?.toString() ?? '',
      );
    } catch (e) {
      print('[JsEngine] v2Unregister 解析失败: $e');
    }
  }

  /// 同步加密桥：JS 调 sendMessage('syncCrypto', json)，Dart 同步返回字符串。
  /// 用于插件里必须是同步语义的 API（RSA encSecKey 等）。
  String _handleSyncCrypto(dynamic args) {
    try {
      final data = _parseArgs(args);
      final action = data['action']?.toString() ?? '';
      if (action == 'rsaEncrypt') {
        final plain = _decodeBase64Bytes(data['data']?.toString() ?? '');
        final key = data['key']?.toString() ?? '';
        final enc = _rsaEncryptNoPadding(plain, key);
        return base64Encode(enc);
      }
      if (action == 'aesEncrypt') {
        final mode = data['mode']?.toString() ?? 'aes-128-ecb';
        final plain = _decodeBase64Bytes(data['data']?.toString() ?? '');
        final key = _decodeBase64Bytes(data['key']?.toString() ?? '');
        final iv = _decodeBase64Bytes(data['iv']?.toString() ?? '');
        return base64Encode(_aesEncryptBytes(plain, mode, key, iv));
      }
      if (action == 'inflate' || action == 'deflate') {
        final input = _decodeBase64Bytes(data['data']?.toString() ?? '');
        final out = action == 'deflate'
            ? ZLibEncoder().encode(input)
            : ZLibDecoder().decodeBytes(input);
        return base64Encode(out);
      }
      return '';
    } catch (e) {
      print('[JsEngine] syncCrypto error: $e');
      return '';
    }
  }

  /// 由 v3 插件服务注入 WASM 同步桥。
  void setSyncWasmHandler(String Function(String json)? handler) {
    _syncWasmHandler = handler;
  }

  void setV3ServerStreamHandlers({
    void Function(String token, int status, Map<String, dynamic> headers)?
        onHeaders,
    void Function(String token, String base64)? onChunk,
  }) {
    _v3ServerHeadersHandler = onHeaders;
    _v3ServerChunkHandler = onChunk;
  }

  void _handleV3ServerHeaders(dynamic args) {
    final data = _parseArgs(args);
    final handler = _v3ServerHeadersHandler;
    if (handler == null) return;
    // 状态码必须一起透出：插件用 206 + Content-Range 表达 Range 分段响应，
    // 宿主丢掉状态码时播放器会把 Range 请求当成 200 全量响应，拖动进度后
    // 解码出错位数据 —— 表现为「跳转后没有声音」。
    handler(
      data['token']?.toString() ?? '',
      (data['status'] as num?)?.toInt() ?? 200,
      (data['headers'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
  }

  void _handleV3ServerChunk(dynamic args) {
    final data = _parseArgs(args);
    final handler = _v3ServerChunkHandler;
    if (handler == null) return;
    handler(data['token']?.toString() ?? '', data['data']?.toString() ?? '');
  }

  /// JS 侧 Promise 完成后用 sendMessage 主动通知，取代 UI 侧忙轮询。
  void _handlePluginResult(dynamic args) {
    final data = _parseArgs(args);
    final id = data['id']?.toString() ?? '';
    final completer = _pendingMethodResults.remove(id);
    if (completer == null || completer.isCompleted) return;
    final status = data['status']?.toString() ?? '';
    final value = data['value']?.toString() ?? '';
    if (status == 'rejected') {
      completer.completeError(Exception(value));
    } else {
      completer.complete(value);
    }
  }

  /// JS 调 sendMessage('syncWasm', json)，Dart 同步返回 JSON 字符串。
  /// WASM 导出函数是同步 API，不能走 Promise 形式的 v2HostCall。
  String _handleSyncWasm(dynamic args) {
    try {
      final handler = _syncWasmHandler;
      if (handler == null) {
        return jsonEncode(<String, dynamic>{
          'error': '宿主未配置 WASM 同步桥',
        });
      }
      return handler(jsonEncode(_parseArgs(args)));
    } catch (e) {
      return jsonEncode(<String, dynamic>{'error': e.toString()});
    }
  }

  void _handleV2HostCall(dynamic args) {
    try {
      final data = _parseArgs(args);
      final id = data['id']?.toString() ?? '';
      final method = data['method']?.toString() ?? '';
      final payload = data['data'] is Map
          ? Map<String, dynamic>.from(data['data'])
          : <String, dynamic>{};
      final handler = _v2HostCallHandler;
      if (handler == null) {
        deliverV2HostResult(id, false, {'message': '宿主尚未接入 v2 能力桥'});
        return;
      }
      handler(method, payload).then((value) {
        deliverV2HostResult(id, true, value);
      }).catchError((error) {
        deliverV2HostResult(
          id,
          false,
          {'message': error?.toString() ?? '未知错误'},
        );
      });
    } catch (e) {
      print('[JsEngine] v2HostCall 解析失败: $e');
    }
  }

  /// 把异步宿主调用的结果投回 JS Promise。使用 Timer 避免在 sendMessage
  /// 回调里重入 evaluate（部分 flutter_js 平台对此敏感）。
  void deliverV2HostResult(String id, bool ok, Object? value) {
    if (_runtimeFaulted) return;
    Timer.run(() {
      if (_runtimeFaulted) return;
      final encoded = _encodeForJs(value);
      evaluate('__mintV2HostResult(${_quoteJs(id)}, $ok, $encoded)');
      _executePendingJob();
    });
  }

  String _quoteJs(String value) {
    final buffer = StringBuffer('"');
    for (final codeUnit in value.codeUnits) {
      if (codeUnit == 0x22) {
        buffer.write('\\"');
      } else if (codeUnit == 0x5C) {
        buffer.write('\\\\');
      } else if (codeUnit == 0x0A) {
        buffer.write('\\n');
      } else {
        buffer.writeCharCode(codeUnit);
      }
    }
    buffer.write('"');
    return buffer.toString();
  }

  String _encodeForJs(Object? value) {
    if (value == null) return 'null';
    if (value is String) return _quoteJs(value);
    if (value is bool) return value.toString();
    if (value is num) return value.toString();
    if (value is Map || value is Iterable) {
      try {
        return jsonEncode(value);
      } catch (_) {
        return 'null';
      }
    }
    return _quoteJs(value.toString());
  }

  Future<String?> callPluginMethod(
    String methodExpression, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final resultId =
        '__pmr_${DateTime.now().millisecondsSinceEpoch}_${_resultVarSeq++}';
    final completer = Completer<String?>();
    _pendingMethodResults[resultId] = completer;

    // Promise 完成时由 JS 主动 sendMessage 通知宿主，Dart 侧不再反复
    // evaluate 轮询状态。多个并发调用共享同一个 8ms 微任务泵，UI 线程
    // 的占用从 O(并发数) 降到 O(1)。
    final wrappedCode =
        '''
(function () {
  var __id = ${jsonEncode(resultId)};
  function __done(status, value) {
    try {
      sendMessage('pluginResult', JSON.stringify({
        id: __id, status: status, value: value
      }));
    } catch (e) {}
  }
  try {
    var __p = $methodExpression;
    if (__p && typeof __p === 'object' && typeof __p.then === 'function') {
      __p.then(function (result) {
        var value;
        try { value = result != null ? JSON.stringify(result) : 'null'; }
        catch (e) { value = String(result); }
        __done('resolved', value);
      }, function (error) {
        __done('rejected', (error && error.message) ? error.message : String(error));
      });
    } else {
      var value;
      try { value = __p != null ? JSON.stringify(__p) : 'null'; }
      catch (e) { value = __p != null ? String(__p) : 'null'; }
      __done('resolved', value);
    }
  } catch (e) {
    __done('rejected', (e && e.message) ? e.message : String(e));
  }
})();
''';

    try {
      final wrappedEvalResult = evaluate(wrappedCode);
      if (wrappedEvalResult.isError) {
        throw Exception(wrappedEvalResult.stringResult);
      }
      // 同步 resolve 的情况需要立刻泵一次微任务，让 sendMessage 触发；
      // 异步 Promise 链则由按需泵继续推进。
      _executePendingJob();
      _scheduleMicrotaskPump();

      final resolved = await completer.future.timeout(timeout);
      final value = resolved ?? '';
      if (value == 'null' || value == 'undefined' || value.isEmpty) {
        return null;
      }

      if (value.startsWith('"') && value.endsWith('"')) {
        try {
          final decoded = jsonDecode(value);
          if (decoded is String) return decoded;
          if (decoded is List || decoded is Map) return jsonEncode(decoded);
        } catch (_) {}
      }

      try {
        jsonDecode(value);
        return value;
      } catch (_) {
        return value;
      }
    } on TimeoutException {
      print('[JsEngine] callPluginMethod: 超时 ($timeout) $resultId');
      throw TimeoutException('Plugin method timed out after $timeout');
    } catch (e) {
      print('[JsEngine] Error calling plugin method: $e');
      rethrow;
    } finally {
      _pendingMethodResults.remove(resultId);
    }
  }

  void _handleTimerRequest(dynamic args) {
    try {
      final data = _parseArgs(args);
      final timerId = _readTimerId(data['timerId']);
      if (timerId == null || timerId <= 0) return;

      final repeat =
          data['repeat'] == true || data['repeat']?.toString() == 'true';
      final requestedDelay = data['delay'] is num
          ? (data['delay'] as num).round()
          : int.tryParse(data['delay']?.toString() ?? '') ?? 0;
      final delay = requestedDelay
          .clamp(_minTimerDelayMilliseconds, _maxTimerDelayMilliseconds)
          .toInt();

      _timers.remove(timerId)?.cancel();
      _activeTimerIds.remove(timerId);
      if (_activeTimerIds.length >= _maxActiveTimers) {
        print('[JsEngine] 忽略定时器 $timerId: 已达到 $_maxActiveTimers 个上限');
        return;
      }

      _activeTimerIds.add(timerId);
      final duration = Duration(milliseconds: delay);
      final timer = repeat
          ? Timer.periodic(duration, (_) => _fireTimer(timerId, repeat: true))
          : Timer(duration, () => _fireTimer(timerId, repeat: false));
      _timers[timerId] = timer;
    } catch (e) {
      print('[JsEngine] 定时器创建失败: $e');
    }
  }

  void _handleTimerCancel(dynamic args) {
    try {
      final data = _parseArgs(args);
      final timerId = _readTimerId(data['timerId']);
      if (timerId == null) return;
      _timers.remove(timerId)?.cancel();
      _activeTimerIds.remove(timerId);
    } catch (e) {
      print('[JsEngine] 定时器取消失败: $e');
    }
  }

  int? _readTimerId(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  void _fireTimer(int timerId, {required bool repeat}) {
    if (!_activeTimerIds.contains(timerId) || _runtimeFaulted) return;
    if (!repeat) {
      _timers.remove(timerId);
      _activeTimerIds.remove(timerId);
    }
    try {
      final result = evaluate('__mintFireTimer($timerId)');
      if (result.isError) {
        print('[JsEngine] 定时器回调失败: ${result.stringResult}');
      }
      _executePendingJob();
    } catch (e) {
      print('[JsEngine] 定时器回调异常: $e');
    }
  }

  void _markRuntimeFaulted() {
    if (_runtimeFaulted) return;
    _runtimeFaulted = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _activeTimerIds.clear();
  }

  void dispose() {
    _microtaskPump?.cancel();
    _microtaskPump = null;
    for (final pending in _pendingMethodResults.values) {
      if (!pending.isCompleted) {
        pending.completeError(StateError('JS 引擎已释放'));
      }
    }
    _pendingMethodResults.clear();
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _activeTimerIds.clear();
    _pluginNoticeController.close();
    _runtime?.dispose();
    _runtime = null;
    _initialized = false;
    _runtimeFaulted = false;
  }
}

class _DerReader {
  _DerReader(List<int> bytes) : _bytes = Uint8List.fromList(bytes);

  final Uint8List _bytes;
  int _offset = 0;

  int peekTag() {
    if (_offset >= _bytes.length) return -1;
    return _bytes[_offset];
  }

  _DerReader readSequence() {
    _expectTag(0x30);
    final length = _readLength();
    return _DerReader(_readBytes(length));
  }

  BigInt readInteger() {
    _expectTag(0x02);
    final length = _readLength();
    return _bytesToBigInt(_readBytes(length));
  }

  List<int> readBitString() {
    _expectTag(0x03);
    final length = _readLength();
    final bytes = _readBytes(length);
    if (bytes.isEmpty) return const [];
    return bytes.sublist(1);
  }

  void _expectTag(int tag) {
    if (_offset >= _bytes.length || _bytes[_offset] != tag) {
      final actual = _offset >= _bytes.length ? -1 : _bytes[_offset];
      throw FormatException('Unexpected DER tag: $actual, expected: $tag');
    }
    _offset++;
  }

  int _readLength() {
    if (_offset >= _bytes.length) {
      throw const FormatException('Invalid DER length');
    }
    final first = _bytes[_offset++];
    if ((first & 0x80) == 0) return first;
    final count = first & 0x7f;
    var length = 0;
    for (var i = 0; i < count; i++) {
      if (_offset >= _bytes.length) {
        throw const FormatException('Invalid DER long length');
      }
      length = (length << 8) | _bytes[_offset++];
    }
    return length;
  }

  List<int> _readBytes(int length) {
    if (_offset + length > _bytes.length) {
      throw const FormatException('DER length exceeds buffer');
    }
    final result = _bytes.sublist(_offset, _offset + length);
    _offset += length;
    return result;
  }

  BigInt _bytesToBigInt(List<int> bytes) {
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) + BigInt.from(byte & 0xff);
    }
    return result;
  }
}
