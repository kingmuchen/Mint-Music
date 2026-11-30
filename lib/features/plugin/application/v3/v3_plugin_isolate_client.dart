import 'dart:async';
import 'dart:isolate';

import 'v3_plugin_isolate_runtime.dart';

/// 主 Isolate 侧的后台插件运行时代理。
///
/// 让 Apple Music 这类依赖持续 WASM 解密的插件在独立线程运行，UI Isolate
/// 只做低频的 provider 调用与必须主线程的 host call 转发，避免播放掉帧。
class V3PluginIsolateClient {
  final String pluginId;
  Isolate? _isolate;
  SendPort? _isolatePort;
  ReceivePort? _mainPort;
  StreamSubscription? _subscription;

  final Map<String, Completer<Object?>> _pending = {};
  int _requestSeq = 0;
  bool _disposed = false;

  /// host call 中必须回到主线程执行的能力（持久化、UI、文件等）。
  final Future<Object?> Function(String method, Map<String, dynamic> data)?
      hostCallDelegate;

  V3PluginIsolateClient({
    required this.pluginId,
    this.hostCallDelegate,
  });

  bool get isRunning => _isolatePort != null && !_disposed;

  Future<void> start({
    required String code,
    required String pluginId,
    required Map<String, dynamic> config,
    required List<Map<String, dynamic>> accounts,
  }) async {
    await stop();
    _disposed = false;
    _mainPort = ReceivePort();
    final mainPort = _mainPort!;
    final completer = Completer<SendPort>();
    _subscription = mainPort.listen((message) => _handleMessage(message, completer));

    _isolate = await Isolate.spawn(
      V3PluginIsolateRuntime.entry,
      <String, dynamic>{
        'mainPort': mainPort.sendPort,
        'pluginId': pluginId,
        'code': code,
        'config': config,
        'accounts': accounts,
      },
      debugName: 'v3-plugin-$pluginId',
      onError: mainPort.sendPort,
      onExit: mainPort.sendPort,
    );

    await completer.future.timeout(
      const Duration(seconds: 60),
      onTimeout: () => throw TimeoutException('插件 Isolate 启动超时'),
    );
  }

  Future<String?> invokeProvider({
    required String provider,
    required String method,
    List<Object?> args = const [],
  }) async {
    final port = _isolatePort;
    if (port == null) throw StateError('插件 Isolate 未启动');
    final requestId = 'req-${_requestSeq++}';
    final completer = Completer<Object?>();
    _pending[requestId] = completer;
    port.send(<String, dynamic>{
      'type': 'invokeProvider',
      'requestId': requestId,
      'provider': provider,
      'method': method,
      'args': args,
    });
    final value = await completer.future.timeout(const Duration(seconds: 60));
    return value?.toString();
  }

  /// 主 isolate 账号状态变化后主动同步，确保 isolate 内 activeCard 可用。
  Future<void> syncAccounts(List<Map<String, dynamic>> accounts) async {
    final port = _isolatePort;
    if (port == null || !isRunning) return;
    final requestId = 'sync-${_requestSeq++}';
    final completer = Completer<Object?>();
    _pending[requestId] = completer;
    port.send(<String, dynamic>{
      'type': 'syncAccounts',
      'requestId': requestId,
      'accounts': accounts,
    });
    try {
      await completer.future.timeout(const Duration(seconds: 60));
    } finally {
      _pending.remove(requestId);
    }
  }

  void _handleMessage(dynamic message, Completer<SendPort> ready) {
    if (message is SendPort) {
      _isolatePort = message;
      if (!ready.isCompleted) ready.complete(message);
      return;
    }
    if (message is! Map) return;
    final type = message['type']?.toString() ?? '';
    switch (type) {
      case 'ready':
        final port = message['port'];
        if (port is SendPort) {
          _isolatePort = port;
          if (!ready.isCompleted) ready.complete(port);
        }
        break;
      case 'activated':
        if (!ready.isCompleted) ready.complete(_isolatePort!);
        break;
      case 'result':
        final requestId = message['requestId']?.toString() ?? '';
        final completer = _pending.remove(requestId);
        if (completer == null || completer.isCompleted) return;
        if (message['error'] != null) {
          completer.completeError(message['error'].toString());
        } else {
          completer.complete(message['value']);
        }
        break;
      case 'hostCall':
        _handleHostCall(message);
        break;
      case 'faulted':
        if (!ready.isCompleted) {
          ready.completeError(message['error']?.toString() ?? '插件 Isolate 故障');
        }
        break;
    }
  }

  Future<void> _handleHostCall(Map message) async {
    final port = _isolatePort;
    if (port == null) return;
    final requestId = message['requestId']?.toString() ?? '';
    final method = message['method']?.toString() ?? '';
    final data = (message['data'] as Map?)?.cast<String, dynamic>() ?? {};
    Object? value;
    Object? error;
    try {
      final delegate = hostCallDelegate;
      if (delegate != null) {
        value = await delegate(method, data);
      } else {
        value = {'error': '主 Isolate 未提供 host call 代理'};
      }
    } catch (e) {
      error = e.toString();
    }
    port.send(<String, dynamic>{
      'type': 'hostCallResult',
      'requestId': requestId,
      'value': value,
      'error': error,
    });
  }

  Future<void> stop() async {
    if (_disposed) return;
    _disposed = true;
    final port = _isolatePort;
    port?.send(<String, dynamic>{'type': 'shutdown'});
    for (final pending in _pending.values) {
      if (!pending.isCompleted) {
        pending.completeError(StateError('插件 Isolate 已停止'));
      }
    }
    _pending.clear();
    await _subscription?.cancel();
    _subscription = null;
    _isolatePort = null;
    _mainPort?.close();
    _mainPort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }
}
