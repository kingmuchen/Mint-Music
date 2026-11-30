import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:dio/dio.dart';

import '../../data/v3/v3_plugin_host.dart';
import '../../platform/plugin_local_server.dart';
import '../../platform/plugin_wasm_service.dart';

/// 在后台 Isolate 中运行的 v3 插件运行时。
///
/// CeruMusic 把插件放进 Node worker；QuickJS/WASM 没有 worker，这里用 Dart
/// Isolate 达到同样目的：Apple Music 这类需要持续 WASM 解密/软解码的插件
/// 在独立线程执行，UI Isolate 只保留低频控制，避免播放时掉帧。
class V3PluginIsolateRuntime {
  final String pluginId;
  final Map<String, dynamic> config;
  final SendPort mainPort;

  V3PluginHost? _host;
  final PluginWasmService _wasm = PluginWasmService();
  late final PluginLocalServer _localServer;
  int _streamSeq = 0;
  final Dio _http = Dio();
  StreamSubscription? _commandSub;

  V3PluginIsolateRuntime({
    required this.pluginId,
    required this.config,
    required this.mainPort,
  });

  static Future<void> entry(Map<String, dynamic> args) async {
    final sendPort = args['mainPort'] as SendPort;
    final receivePort = ReceivePort();
    sendPort.send(<String, dynamic>{
      'type': 'ready',
      'port': receivePort.sendPort,
    });

    final runtime = V3PluginIsolateRuntime(
      pluginId: args['pluginId'] as String,
      config: (args['config'] as Map?)?.cast<String, dynamic>() ?? const {},
      mainPort: sendPort,
    );
    try {
      await runtime._start(
        code: args['code'] as String,
        accounts: (args['accounts'] as List?) ?? const [],
      );
    } catch (e, st) {
      sendPort.send(<String, dynamic>{
        'type': 'faulted',
        'error': e.toString(),
        'stack': st.toString(),
      });
    }

    await for (final message in receivePort) {
      if (message is Map &&
          message['type']?.toString() == 'hostCallResult') {
        runtime.handleHostCallResult(message);
      } else {
        runtime._handleCommand(message);
      }
    }
  }

  Future<void> _start({
    required String code,
    required List accounts,
  }) async {
    _localServer = PluginLocalServer();
    PluginWasmService.enableIsolateMode();

    _host = await V3PluginHost.load(
      code: code,
      pluginId: pluginId,
      config: config,
      onHostCall: (method, data) => _handleHostCall(method, data),
    );
    _host!.engine.setSyncWasmHandler(_handleSyncWasm);

    // 先宣告激活，再异步补账号同步。旧实现 await 账号登录，而登录会走插件
    // 自身的 HTTP（聆澜卡密校验）；网络卡住时「激活」会被拖到转发层的 30s
    // 超时之后，用户第一次播放要白等半分钟（日志里 resolve 的 6.3s 中包含
    // 一次 30s 级别的强制超时）。插件自己在 activate 里已经用
    // `ctx.storage` 恢复了卡密，播放不依赖这次校验。
    mainPort.send(<String, dynamic>{
      'type': 'activated',
      'pluginId': pluginId,
      'providers': _host!.providerMethods,
    });
    unawaited(_applyAccounts(accounts));
  }

  Future<void> _applyAccounts(List accounts) async {
    final host = _host;
    if (host == null) return;
    for (final item in accounts) {
      if (item is! Map) continue;
      final accountId = item['id']?.toString() ?? '';
      final values = item['values'];
      if (accountId.isEmpty || values is! Map) continue;
      try {
        final loginResult = await host.loginAccount(
          accountId,
          Map<String, dynamic>.from(
            values.map((key, value) => MapEntry(key.toString(), value)),
          ),
        );
        print('[V3Isolate:${pluginId}] 账号同步: $accountId -> $loginResult');
      } catch (e) {
        print('[V3Isolate:${pluginId}] 账号同步失败: $accountId -> $e');
      }
    }
  }

  void _handleCommand(dynamic message) {
    if (message is! Map) return;
    final type = message['type']?.toString() ?? '';
    final requestId = message['requestId']?.toString() ?? '';
    switch (type) {
      case 'invokeProvider':
        _invokeProvider(requestId, message);
        break;
      case 'syncAccounts':
        _applyAccounts(
          (message['accounts'] as List?) ?? const [],
        ).then((_) {
          mainPort.send(<String, dynamic>{
            'type': 'result',
            'requestId': requestId,
            'value': true,
          });
        }).catchError((error) {
          mainPort.send(<String, dynamic>{
            'type': 'result',
            'requestId': requestId,
            'error': error.toString(),
          });
        });
        break;
      case 'shutdown':
        _shutdown();
        break;
      default:
        _replyError(requestId, '未知命令: $type');
    }
  }

  Future<void> _invokeProvider(String requestId, Map message) async {
    final host = _host;
    if (host == null) {
      _replyError(requestId, '插件未激活');
      return;
    }
    final provider = message['provider']?.toString() ?? '';
    final method = message['method']?.toString() ?? '';
    // 必须保留 ResourceRef 的 Map 结构；插件通过 ref.id 构造播放请求，
    // toString 会让 songId 变成 undefined 并触发服务端 500。
    final args = message['args'] is List
        ? List<Object?>.from(message['args'] as List)
        : <Object?>[];
    try {
      final result = await host.invokeProvider(provider, method, args);
      mainPort.send(<String, dynamic>{
        'type': 'result',
        'requestId': requestId,
        'value': result,
      });
    } catch (e) {
      _replyError(requestId, e.toString());
    }
  }

  void _replyError(String requestId, String error) {
    mainPort.send(<String, dynamic>{
      'type': 'result',
      'requestId': requestId,
      'error': error,
    });
  }

  Future<void> _shutdown() async {
    _commandSub?.cancel();
    _wasm.dispose();
    _host?.engine.dispose();
    try {
      _localServer.dispose();
    } catch (_) {}
    Isolate.current.kill();
  }

  // 宿主调用：WASM / HTTP / 本地音频服务在 isolate 内完成；需要 UI 或
  // SharedPreferences 的调用通过 SendPort 转发并等待主 isolate 结果。
  Future<Object?> _handleHostCall(
    String method,
    Map<String, dynamic> data,
  ) async {
    final pluginId = this.pluginId;
    switch (method) {
      case 'wasm.instantiate':
        final name = data['name']?.toString() ?? '';
        final host = _host;
        if (host == null || name.isEmpty) {
          return {'error': {'code': 'INVALID', 'message': 'WASM 参数无效'}};
        }
        // 无损（librempeg）走的就是这里：编译 878KB 模块 + 建 32MB 实例。
        // 打点用于区分「闪退发生在本机 WASM 实例化」还是「之后的解码调用」。
        final clock = Stopwatch()..start();
        print('[V3Isolate:$pluginId] wasm.instantiate 开始: $name');
        try {
          final result = await _wasm.instantiate(host.artifact.code, name);
          print('[V3Isolate:$pluginId] wasm.instantiate 完成: $name '
              '${clock.elapsedMilliseconds}ms wasi=${result['wasi']} '
              'memory=${(result['memory'] as Map?)?['bytes']}');
          return result;
        } catch (e) {
          print('[V3Isolate:$pluginId] wasm.instantiate 失败: $name '
              '${clock.elapsedMilliseconds}ms $e');
          rethrow;
        }
      case 'server.serve':
        final serverId = data['id']?.toString() ?? '';
        if (serverId.isEmpty) {
          return {'error': {'code': 'INVALID_ID', 'message': '服务 ID 为空'}};
        }
        final key = '$pluginId:$serverId';
        // 音频体不在这里一次生成完：宿主按播放器的读取节奏分片拉取，
        // 断开时立即让插件 abort 解码器（详见 PluginLocalServer）。
        return _localServer.serve(
          key,
          (request) => _serveRequest(key, serverId, request),
          pullChunk: (token) => _pullServerChunk(token),
          abortStream: (token) => _abortServerStream(token),
        );
      case 'server.close':
        final id = data['id']?.toString() ?? '';
        if (id.isNotEmpty) _localServer.close('$pluginId:$id');
        return {'ok': true};
      case 'http.request':
        // HTTP 是异步 IO，不会阻塞 UI；转发回主 isolate 复用 V2PluginService
        // 已验证的完整实现（UA、重试、https 变体、错误体解析），彻底消除
        // 自写实现与插件协议不一致导致的 500。真正重活（WASM/JS 微任务）
        // 仍留在本 isolate。
        return _forwardToMain('http.request', data);
      case 'config.get':
        return config[data['key']?.toString()];
      case 'entries.invalidate':
        // 插件重新注册 Provider 后回填本 isolate 的注册表；只有本 isolate
        // 里的引擎才是真正在跑的实例，主 isolate 的同名宿主不同步。
        // 延到下一个事件循环再 evaluate：宿主调用发生在 JS 的 sendMessage
        // 回调栈里，直接 evaluate 会重入 QuickJS。
        unawaited(Future<void>.delayed(Duration.zero).then((_) async {
          try {
            await _host?.syncRegistrationsFromJs();
          } catch (e) {
            print('[V3Isolate:${pluginId}] entries.invalidate 回填注册表失败: $e');
          }
        }));
        return {'ok': true};
      case 'entries.selection':
        return {
          'selectedSource': null,
          'selectedProvider': null,
        };
      case 'capabilities.get':
      case 'capabilities.list':
      case 'app.getInfo':
        return _staticCapability(method, data);
      default:
        return _forwardToMain(method, data);
    }
  }

  Future<Object?> _httpRequest(Map<String, dynamic> data) async {
    final url = data['url']?.toString() ?? '';
    if (url.isEmpty) return {'error': 'URL 为空'};
    // 兼容 {url, options:{...}} 与平铺 {url, method, headers, body}。
    final options = data['options'] is Map
        ? Map<String, dynamic>.from(data['options'] as Map)
        : data;
    final method = options['method']?.toString().toUpperCase() ?? 'GET';
    final responseType = options['responseType']?.toString().toLowerCase() ?? '';
    final wantsBinary = const {
      'arraybuffer', 'bytearray', 'binary', 'bytes'
    }.contains(responseType);

    final effectiveHeaders = <String, dynamic>{};
    if (options['headers'] is Map) {
      (options['headers'] as Map).forEach((key, value) {
        effectiveHeaders[key.toString()] = value;
      });
    }
    if (!effectiveHeaders.keys.any(
      (k) => k.toLowerCase() == 'user-agent',
    )) {
      effectiveHeaders['User-Agent'] =
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/118.0 Mobile Safari/537.36';
    }
    effectiveHeaders.removeWhere(
      (k, _) => k.toLowerCase() == 'accept-encoding',
    );

    Object? body = options['body'];
    if (body is Map && method != 'GET' && !effectiveHeaders.keys.any(
      (k) => k.toLowerCase() == 'content-type',
    )) {
      effectiveHeaders['Content-Type'] = 'application/x-www-form-urlencoded';
      body = Uri(queryParameters: body.map(
        (k, v) => MapEntry(k.toString(), v.toString()),
      )).query;
    }

    try {
      final response = await _http.request<dynamic>(
        url,
        data: body,
        options: Options(
          method: method,
          headers: effectiveHeaders,
          responseType: wantsBinary ? ResponseType.bytes : ResponseType.plain,
          validateStatus: (_) => true,
        ),
      );
      dynamic parsedBody;
      if (wantsBinary) {
        // Dio 的 ResponseType.bytes 已经是 Uint8List，直接编码即可；
        // 复制成装箱的 List<int> 会让 512KB 分片额外吃 4MB 内存，并让
        // Apple Music 的首帧明显变慢。
        final raw = response.data;
        final bytes = raw is List<int>
            ? raw
            : utf8.encode(raw?.toString() ?? '');
        parsedBody = base64Encode(bytes);
      } else {
        final rawText = response.data?.toString() ?? '';
        parsedBody = rawText;
        try {
          parsedBody = jsonDecode(rawText);
        } catch (_) {}
      }
      // 必须与主 isolate 的 V2PluginService._executeHttp 返回结构一致：
      // JS prelude 读取 status/headers/body/bodyEncoding。
      return {
        'status': response.statusCode ?? 0,
        'headers': response.headers.map.map(
          (key, values) => MapEntry(key, values.join(', ')),
        ),
        'body': parsedBody,
        if (wantsBinary) 'bodyEncoding': 'base64',
      };
    } catch (e) {
      return {'error': e.toString()};
    }
  }

  Object? _staticCapability(String method, Map<String, dynamic> data) {
    switch (method) {
      case 'app.getInfo':
        return {
          'name': 'MintMusic',
          'runtime': 'ceru-v3-compatible-isolate',
          'supportedViews': const ['web'],
        };
      case 'capabilities.get':
        return {'available': true, 'name': data['name']?.toString() ?? ''};
      case 'capabilities.list':
        return {
          'app': {'available': true},
          'http': {'available': true},
          'storage': {'available': true},
          'player': {'available': false},
          'library': {'available': false},
        };
      default:
        return null;
    }
  }

  Future<Object?> _forwardToMain(String method, Map<String, dynamic> data) async {
    print('[V3Isolate:${pluginId}] 转发 hostCall: $method');
    final requestId = 'hc-${_requestSeq++}';
    final completer = Completer<Object?>();
    _pendingHostCalls[requestId] = completer;
    mainPort.send(<String, dynamic>{
      'type': 'hostCall',
      'requestId': requestId,
      'pluginId': pluginId,
      'method': method,
      'data': data,
    });
    try {
      return await completer.future.timeout(const Duration(seconds: 30));
    } catch (_) {
      return {'error': '主 Isolate 响应超时: $method'};
    } finally {
      _pendingHostCalls.remove(requestId);
    }
  }

  final Map<String, Completer<Object?>> _pendingHostCalls = {};
  int _requestSeq = 0;

  void handleHostCallResult(Map message) {
    final requestId = message['requestId']?.toString() ?? '';
    final completer = _pendingHostCalls.remove(requestId);
    if (completer == null || completer.isCompleted) return;
    if (message['error'] != null) {
      completer.completeError(message['error'].toString());
    } else {
      completer.complete(message['value']);
    }
  }

  // ---- WASM / 本地服务流式回调 ----

  String _handleSyncWasm(String json) {
    try {
      final data = jsonDecode(json) as Map<String, dynamic>;
      final action = data['action']?.toString() ?? '';
      final id = data['id']?.toString() ?? '';
      switch (action) {
        case 'createInstance':
          // JS 侧 new WebAssembly.Instance(module) 传的是 moduleId（见
          // v3_prelude 的 WebAssembly.Instance），不是实例 id。主 isolate
          // 一直用 moduleId；这里必须与它一致，否则 ALAC 解码器第二次
          // 实例化会拿到空 moduleId 并抛错，导致音频流中断。
          return jsonEncode(_wasm.createInstanceFromModule(
            data['moduleId']?.toString() ?? '',
          ));
        case 'call':
          final args = (data['args'] as List?)?.cast<Object?>() ?? const [];
          return jsonEncode(_wasm.call(id, data['name']?.toString() ?? '', args));
        case 'readMemory':
          return jsonEncode(_wasm.readMemory(id));
        case 'readRanges':
          return jsonEncode(_wasm.readRanges(
            id,
            (data['ranges'] as List?) ?? const <dynamic>[],
          ));
        case 'writeMemory':
          _wasm.writeMemory(id, data['data']?.toString() ?? '');
          return '{"ok":true}';
        case 'writeMemoryRanges':
          _wasm.writeMemoryRanges(
            id,
            (data['ranges'] as List?) ?? const <dynamic>[],
          );
          return '{"ok":true}';
        case 'growMemory':
          return jsonEncode(_wasm.growMemory(
            id,
            (data['pages'] as num?)?.toInt() ?? 0,
          ));
        default:
          return jsonEncode({'error': '未知 WASM 操作: $action'});
      }
    } catch (e) {
      return jsonEncode({'error': e.toString()});
    }
  }

  // ---- 本地音频服务的「拉取式」流式接口 ----

  /// 把一次播放器请求交给插件 handler：此时只返回状态码与响应头，
  /// 音频体留给 [PluginLocalServer] 按需调用 [_pullServerChunk]。
  Future<Map<String, dynamic>> _serveRequest(
    String serverKey,
    String serverId,
    Map<String, dynamic> request,
  ) async {
    final host = _host;
    final token = 'stream-$serverKey-${_streamSeq++}';
    if (host == null) {
      return <String, dynamic>{'status': 500, 'headers': const {}, 'body': ''};
    }
    final raw = await host.engine.callPluginMethod(
      '__mintV3ServerHandle(${jsonEncode(serverId)}, '
      '${jsonEncode(jsonEncode(request))}, ${jsonEncode(token)})',
      timeout: const Duration(seconds: 120),
    );
    final result = PluginLocalServer.decodeResult(raw);
    if (result['stream'] == true) result['streamToken'] = token;
    return result;
  }

  /// 取一片音频。返回 null 表示结束，空字符串表示插件产出了空分片。
  Future<String?> _pullServerChunk(String token) async {
    final host = _host;
    if (host == null) return null;
    final raw = await host.engine.callPluginMethod(
      '__mintV3ServerRead(${jsonEncode(token)})',
      timeout: const Duration(seconds: 120),
    );
    return PluginLocalServer.decodeChunk(raw);
  }

  void _abortServerStream(String token) {
    try {
      _host?.engine.evaluate(
        '__mintV3ServerAbort(${jsonEncode(token)}); true',
      );
    } catch (_) {}
  }
}
