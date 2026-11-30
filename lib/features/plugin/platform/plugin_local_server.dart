import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// CeruMusic v3 `ctx.server.serve()` 的本机实现。
///
/// 插件把解密后的音频包装成一个 JS handler，宿主把它暴露成仅本机可访问的
/// HTTP 服务；播放器按普通 http 音源读取，从而支持 Range/拖动进度。
///
/// 音频体采用「播放器读多少就产多少」的拉取模型：
/// - 插件先只给出状态码与响应头，随后由宿主分片调用 [pullChunk]；
/// - 每写出一片都等待 [HttpResponse.flush] 完成，把 socket 背压传递给
///   解码侧，内存占用被限制在一个分片量级；
/// - 播放器断开（拖动进度 / 切歌 / 退出）时立刻停止拉取并调用 [abortStream]，
///   让插件销毁解码器。旧实现一次性推完整个文件：单线程 JS 被占满、内存
///   随文件大小线性增长，高品质曲目会 OOM 闪退，拖动进度还要排在旧解码
///   任务后面等好几秒。
class PluginLocalServer {
  final Map<String, HttpServer> _servers = {};

  Future<Map<String, dynamic>> serve(
    String id,
    Future<Map<String, dynamic>> Function(Map<String, dynamic> request)
        handler, {
    Future<String?> Function(String token)? pullChunk,
    void Function(String token)? abortStream,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _servers[id] = server;
    server.listen(
      (request) => _handleRequest(
        request,
        server.port,
        handler,
        pullChunk,
        abortStream,
      ),
      cancelOnError: false,
    );
    return <String, dynamic>{
      'url': 'http://127.0.0.1:${server.port}',
      'port': server.port,
    };
  }

  Future<void> _handleRequest(
    HttpRequest request,
    int port,
    Future<Map<String, dynamic>> Function(Map<String, dynamic> request)
        handler,
    Future<String?> Function(String token)? pullChunk,
    void Function(String token)? abortStream,
  ) async {
    final response = request.response;
    String? streamToken;
    try {
      final builder = BytesBuilder(copy: false);
      await request.forEach(builder.add);
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        headers[name] = values.join(', ');
      });
      final result = await handler(<String, dynamic>{
        'url': 'http://127.0.0.1:$port${request.uri}',
        'method': request.method,
        'headers': headers,
        'body': base64Encode(builder.takeBytes()),
      });
      applyStatus(response, result);
      applyHeaders(response, result['headers']);
      final token = result['streamToken']?.toString() ?? '';
      if (token.isNotEmpty && result['stream'] == true) {
        streamToken = token;
        // 响应头必须在解码第一片之前发给播放器，否则 ExoPlayer 会等超时。
        await response.flush();
        await _pumpStream(response, token, pullChunk);
        return;
      }
      final body = result['body']?.toString() ?? '';
      if (body.isNotEmpty) response.add(base64Decode(body));
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    } finally {
      // 正常读完时插件已清掉该 token，这里的调用是空操作；异常中断时它负责
      // 让插件 abort 解码器（ALAC 等）并释放内存。
      if (streamToken != null) {
        try {
          abortStream?.call(streamToken);
        } catch (_) {}
      }
    }
  }

  Future<void> _pumpStream(
    HttpResponse response,
    String token,
    Future<String?> Function(String token)? pullChunk,
  ) async {
    if (pullChunk == null) {
      try {
        await response.close();
      } catch (_) {}
      return;
    }
    var connected = true;
    var idle = 0;
    final clock = Stopwatch()..start();
    var firstChunkAt = -1;
    var totalBytes = 0;
    while (connected) {
      String? chunk;
      try {
        chunk = await pullChunk(token);
      } catch (_) {
        break;
      }
      if (chunk == null) break;
      if (chunk.isEmpty) {
        // 插件可能产出空分片；限制空转次数，避免异常插件占住连接。
        if (++idle > 64) break;
        continue;
      }
      idle = 0;
      try {
        final bytes = base64Decode(chunk);
        if (firstChunkAt < 0) {
          firstChunkAt = clock.elapsedMilliseconds;
          // 首帧耗时打点：区分「插件侧取流/解码慢」与「宿主写出慢」。
          print('[PluginLocalServer] 首个分片就绪: '
              '${firstChunkAt}ms ${bytes.length}B');
        }
        totalBytes += bytes.length;
        response.add(bytes);
        // flush 完成意味着播放器已把这一片从 socket 读走（或进入内核缓冲），
        // 是这里唯一的背压信号。
        await response.flush();
      } catch (_) {
        connected = false;
      }
    }
    print('[PluginLocalServer] 音频流结束: ${clock.elapsedMilliseconds}ms '
        '${totalBytes}B 首片=${firstChunkAt}ms');
    try {
      await response.close();
    } catch (_) {}
  }

  void close(String id) {
    _servers.remove(id)?.close(force: true);
  }

  /// 解析插件 `__mintV3ServerRead` 的返回值：`{done, data}`。
  /// 返回 null 代表流结束，空字符串代表这一片没有内容。
  static String? decodeChunk(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        if (decoded['done'] == true) return null;
        final data = decoded['data']?.toString() ?? '';
        return data.isEmpty ? '' : data;
      }
    } catch (_) {}
    return null;
  }

  /// 解析插件 `__mintV3ServerHandle` 的返回值：`{status, headers, body, stream}`。
  static Map<String, dynamic> decodeResult(String? raw) {
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return <String, dynamic>{'status': 500, 'headers': const {}, 'body': ''};
  }

  static void applyStatus(HttpResponse response, Map<String, dynamic> result) {
    try {
      response.statusCode = (result['status'] as num?)?.toInt() ?? 200;
    } catch (_) {
      // 响应头已发出时忽略，状态码无法再改。
    }
  }

  /// 一次性写入状态码与响应头（测试与旧调用方沿用此签名）。
  static void applyStreamHeaders(
    HttpResponse response,
    int status,
    Map<String, dynamic> headers,
  ) {
    try {
      response.statusCode = status;
    } catch (_) {}
    applyHeaders(response, headers);
  }

  /// 把插件声明的响应头写入 dart:io 的 [HttpResponse]。
  ///
  /// 插件自己声明 `Content-Type`/`Content-Length`/`Content-Range`
  /// （Apple Music 用 206 + `Content-Range` 表达 Range 分段响应）。宿主必须
  /// 原样转发：丢掉状态码时播放器把 Range 请求当成 200 全量响应，拿到的是
  /// 从偏移处开始的字节却被当成文件开头，拖动进度后解码出错位数据 ——
  /// 表现为「歌词正常、歌曲没声音」。
  ///
  /// `Content-Length` 走 dart:io 的 contentLength 属性（直接 add 会被忽略），
  /// `Transfer-Encoding`/`Connection` 属于逐跳首部，必须丢弃，否则与
  /// `Content-Length` 冲突。
  static void applyHeaders(HttpResponse response, Object? headers) {
    if (headers is! Map) return;
    headers.forEach((key, value) {
      final name = key.toString().toLowerCase();
      if (name == 'content-length') {
        final length = int.tryParse(value.toString());
        if (length != null && length >= 0) {
          try {
            response.headers.contentLength = length;
          } catch (_) {}
        }
        return;
      }
      if (name == 'transfer-encoding' || name == 'connection') return;
      try {
        response.headers.set(name, value.toString());
      } catch (_) {}
    });
  }

  /// 关闭某个插件持有的全部本地服务，避免热重载/配置更新后端口泄漏。
  void closePlugin(String pluginId) {
    final prefix = '$pluginId:';
    for (final id in _servers.keys.where((key) => key.startsWith(prefix)).toList()) {
      close(id);
    }
  }

  void dispose() {
    for (final server in _servers.values) {
      server.close(force: true);
    }
    _servers.clear();
  }
}
