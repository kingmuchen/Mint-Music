import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/music_source_manager.dart';
import 'package:mintmusic/features/plugin/application/v3/v3_plugin_service.dart';
import 'package:mintmusic/features/player/domain/models/song.dart';
import 'package:mintmusic/features/plugin/data/plugin_service.dart';
import 'package:mintmusic/features/plugin/domain/v2/v2_models.dart';
import 'package:mintmusic/features/plugin/data/v3/v3_artifact_reader.dart';
import 'package:mintmusic/features/plugin/data/v3/v3_plugin_host.dart';
import 'package:mintmusic/features/plugin/platform/js_engine_service.dart';
import 'package:mintmusic/features/plugin/platform/plugin_local_server.dart';
import 'package:mintmusic/features/plugin/platform/v2_prelude.dart';
import 'package:mintmusic/features/plugin/platform/v3_prelude.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v3 插件清单：声明了音质列表，用于验证播放页音质按钮的数据来源。
const String v3QualitiesSample = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.qualities",
  name: "音质测试",
  version: "1.0.0",
  engines: { hostApi: "^3.0.0", logicRuntime: "ceru-js@1" },
  entry: { logic: { module: "logic.main" } },
  provides: {
    providers: [{
      id: "am",
      name: "Apple Music",
      qualities: ["128k", "320k", "flac", "flac24bit", "hires"],
      protocols: ["music.search@1", "music.resolve@1"]
    }]
  }
};
exports.activate = function(ctx) {};
''';

/// 洛雪兼容环境风格的 v3 清单：父清单写入全部音质，真实能力由 Guest 上报。
const String v3LxCompatSample = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.lx-compat",
  name: "洛雪兼容环境",
  version: "3.0.6",
  engines: { hostApi: "^3.0.0", logicRuntime: "ceru-js@1" },
  entry: { logic: { module: "logic.main" } },
  provides: {
    guestAdapters: [{
      id: "lx",
      title: "洛雪插件（LX）",
      format: "lx",
      extensions: ["js"],
      compatibilityProfile: "lx-desktop@1",
      bootstrap: "guest.lx",
      runtime: "ceru-js@1",
      projectableProtocols: ["music.resolve@1"]
    }],
    providers: [{
      id: "wy",
      name: "网易云音乐",
      qualities: ["128k", "320k", "flac", "flac24bit", "hires", "atmos", "master"],
      protocols: ["music.search@1", "music.resolve@1"]
    }]
  }
};
exports.activate = function(ctx) {};
''';

class _FakeV3Host extends V3PluginHost {
  final List<String> fakeSources;
  final Set<String> fakeActions;
  final Set<String> fakeMethods;
  final Map<String, String> fakeActionResults;
  final Map<String, String> fakeProviderResults;

  _FakeV3Host({
    required super.engine,
    required super.pluginId,
    required super.artifact,
    this.fakeSources = const [],
    this.fakeActions = const {},
    this.fakeMethods = const {},
    this.fakeActionResults = const {},
    this.fakeProviderResults = const {},
  });

  @override
  List<String> get supportedSources => fakeSources;

  @override
  Set<String> get actions => fakeActions;

  @override
  bool supportsProvider(String providerId, String method) =>
      fakeMethods.contains('$providerId:$method') ||
      fakeMethods.contains(method);

  @override
  Future<String?> invokeProvider(
    String providerId,
    String methodPath,
    List<Object?> args, {
    Map<String, dynamic>? operation,
  }) async {
    return fakeProviderResults['$providerId:$methodPath'];
  }

  @override
  Future<String?> invokeAction(
    String actionId,
    Map<String, dynamic> input, {
    Map<String, dynamic>? operation,
  }) async {
    return fakeActionResults[actionId];
  }
}

void main() {
  group('v2 受控模块入口 ctx.modules', () {
    late Directory dir;

    setUp(() async {
      final node = await Process.run('node', ['--version']);
      if (node.exitCode != 0) {
        markTestSkipped('当前环境没有 node，跳过 JS 契约校验');
      }
      dir = await Directory.systemTemp.createTemp('mintmusic-v2-modules');
    });

    tearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    Future<dynamic> runNode(String script) async {
      final file = File('${dir.path}/script.js');
      await file.writeAsString(script);
      final result = await Process.run(
        'node',
        [file.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final out = result.stdout.toString().trim();
      return out.isEmpty ? null : jsonDecode(out);
    }

    test('ctx.modules.require 提供宿主内建模块', () async {
      final out = await runNode('''
globalThis.sendMessage = function () {};
globalThis.__mintLodash = { trim: function (s) { return String(s).trim(); } };
${V2Prelude.bootstrap()}
var ctx = __mintV2MakeCtx({
  manifest: { id: 'test.plugin', name: 'T', version: '1' },
  config: {}
});
var crypto = ctx.modules.require('@ceru/crypto');
var self = ctx.modules.require('ceru');
var lodash = ctx.modules.require('lodash');
var unknown = '';
try {
  ctx.modules.require('@ceru/not-provided');
} catch (e) {
  unknown = e.message || String(e);
}
console.log(JSON.stringify({
  hasModules: typeof ctx.modules === 'object' && ctx.modules !== null,
  hasRequire: typeof ctx.modules.require === 'function',
  cryptoMethods: [
    typeof crypto.createHash,
    typeof crypto.createCipheriv,
    typeof crypto.randomBytes,
    typeof crypto.publicEncrypt
  ],
  selfIsCtx: self === ctx,
  lodashIsHost: lodash === globalThis.__mintLodash,
  unknown: unknown
}));
''');
      final result = out as Map<String, dynamic>;
      expect(result['hasModules'], isTrue);
      expect(result['hasRequire'], isTrue);
      expect(
        result['cryptoMethods'],
        everyElement('function'),
        reason: '@ceru/crypto 必须提供 createHash/createCipheriv/randomBytes/publicEncrypt',
      );
      expect(result['selfIsCtx'], isTrue);
      expect(result['lodashIsHost'], isTrue);
      expect(result['unknown'], contains('Module is not provided by this Host'));
    });

    test('prepareActivation 暴露全局 require', () async {
      final out = await runNode('''
globalThis.sendMessage = function () {};
globalThis.__mintLodash = {};
${V2Prelude.bootstrap()}
${V2Prelude.prepareActivation(
  pluginId: 'test.plugin',
  manifest: const {'manifestVersion': 2, 'id': 'test.plugin'},
  config: const {},
)}
var ok = false;
try {
  ok = typeof globalThis.require === 'function' &&
    typeof globalThis.require('@ceru/crypto').createHash === 'function';
} catch (e) {
  ok = false;
}
console.log(JSON.stringify({
  requireIsFunction: typeof globalThis.require === 'function',
  contextExposed: !!globalThis.__ceruContext,
  cryptoReachable: ok
}));
''');
      final result = out as Map<String, dynamic>;
      expect(result['requireIsFunction'], isTrue);
      expect(result['contextExposed'], isTrue);
      expect(result['cryptoReachable'], isTrue);
    });
  });

  group('v3 entries 宿主能力', () {
    late Directory dir;

    final activation = V3Prelude.prepareActivation(
      pluginId: 'test.plugin',
      manifest: const {'manifestVersion': 3, 'id': 'test.plugin'},
      config: const {},
    );

    setUp(() async {
      final node = await Process.run('node', ['--version']);
      if (node.exitCode != 0) {
        markTestSkipped('当前环境没有 node，跳过 JS 契约校验');
      }
      dir = await Directory.systemTemp.createTemp('mintmusic-v3-entries');
    });

    tearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    Future<dynamic> runNode(String script) async {
      await File('${dir.path}/bootstrap.js').writeAsString(V2Prelude.bootstrap());
      await File('${dir.path}/activation.js').writeAsString(activation);
      final file = File('${dir.path}/script.js');
      await file.writeAsString(script);
      final result = await Process.run(
        'node',
        [file.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final out = result.stdout.toString().trim();
      return out.isEmpty ? null : jsonDecode(out);
    }

    test('ctx.entries.invalidate() resolve 而不是 reject', () async {
      final out = await runNode('''
globalThis.__mintHostCalls = [];
globalThis.sendMessage = function (type, payload) {
  if (type !== 'v2HostCall') return;
  var call = JSON.parse(payload);
  globalThis.__mintHostCalls.push(call.method);
  globalThis.__mintV2HostResult(call.id, true, { ok: true });
};
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));

var ctx = globalThis.__mintV3Ctx;
ctx.entries.invalidate().then(function (value) {
  console.log(JSON.stringify({
    resolved: true,
    value: value,
    calls: globalThis.__mintHostCalls
  }));
}).catch(function (e) {
  console.log(JSON.stringify({ resolved: false, error: e.message || String(e) }));
});
''');
      final result = out as Map<String, dynamic>;
      expect(result['resolved'], isTrue,
          reason: 'entries.invalidate 必须 resolve：reject 会让插件加载失败');
      expect(result['calls'], contains('entries.invalidate'));
    });

    test('V3PluginService 处理 entries.invalidate 与 entries.selection', () async {
      SharedPreferences.setMockInitialValues({});
      final service = V3PluginService();
      addTearDown(service.dispose);

      final invalidated =
          await service.handleHostCall('any.plugin', 'entries.invalidate', {});
      expect(invalidated, {'ok': true});

      final selection =
          await service.handleHostCall('any.plugin', 'entries.selection', {});
      expect(selection, isA<Map<String, dynamic>>());
      expect((selection as Map<String, dynamic>)['selectedSource'], isNull);
      expect(selection['selectedProvider'], isNull);
    });
  });

  group('v3 插件音质声明', () {
    test('V3PluginHost.qualitiesFor 返回清单声明的音质', () {
      final artifact = V3ArtifactReader.readRequired(v3QualitiesSample);
      final host = V3PluginHost(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
      );
      expect(
        host.qualitiesFor('am'),
        ['128k', '320k', 'flac', 'flac24bit', 'hires'],
        reason: 'v3 清单的 provides.providers[].qualities 必须可读',
      );
      expect(host.qualitiesFor('unknown'), isEmpty);
    });

    test('MusicSourceManager 返回 v3 插件声明的音质列表', () async {
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('mintmusic-v3-quality');
      addTearDown(() => dir.delete(recursive: true));
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => dir.path);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final pluginService = PluginService();
      addTearDown(pluginService.dispose);
      await pluginService.v3.install(code: v3QualitiesSample);

      final errors = pluginService.v3.activationErrors;
      if (errors.isNotEmpty) {
        // Windows 测试环境没有 QuickJS 原生库，无法真正激活插件。
        markTestSkipped('当前环境缺少 QuickJS 运行时：${errors.values.join()}');
        return;
      }

      final manager = MusicSourceManager(pluginService);
      expect(
        manager.getSupportedQualitiesForSourceId('am'),
        ['128k', '320k', 'flac', 'flac24bit', 'hires'],
        reason: 'v3 插件声明的音质必须能驱动播放页的音质按钮',
      );
    });

    test('getPic 会调用 v3 插件注册的 artwork.get（酷我歌单无 img 场景）', () async {
      SharedPreferences.setMockInitialValues({});
      const code = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.kw-artwork",
  name: "酷我封面",
  version: "1.0.0",
  engines: { hostApi: "^3.0.0", logicRuntime: "ceru-js@1" },
  entry: { logic: { module: "logic.main" } },
  provides: {
    providers: [{
      id: "kw",
      name: "酷我音乐",
      qualities: ["128k"],
      protocols: ["music.search@1"]
    }],
    actions: [{ id: "artwork.get", title: "歌曲封面" }]
  }
};
exports.activate = function(ctx) {
  ctx.actions.register('artwork.get', function(input) {
    var song = (input && input.song) || {};
    var id = song.songmid || song.id || '';
    return id ? 'https://cover.test/' + input.source + '/' + id + '.jpg' : '';
  });
};
''';
      V3PluginHost host;
      try {
        host = await V3PluginHost.load(
          code: code,
          pluginId: 'test.kw-artwork',
        );
      } catch (e) {
        // Windows 测试环境没有 QuickJS 原生库，无法真正激活插件。
        markTestSkipped('当前环境缺少 QuickJS 运行时：$e');
        return;
      }
      addTearDown(host.engine.dispose);
      expect(
        host.actions.contains('artwork.get'),
        isTrue,
        reason: 'v3 插件通过 ctx.actions.register 注册的封面能力必须被宿主识别',
      );

      final pluginService = PluginService();
      addTearDown(pluginService.dispose);
      pluginService.v3.initializeForTest(hosts: {host.pluginId: host});

      final manager = MusicSourceManager(pluginService);
      // 酷我歌单详情（digest8 分支）不返回封面，歌曲只有 songmid。
      final song = Song(
        id: 'kw_228908',
        title: '测试歌曲',
        artist: '测试歌手',
        album: '测试专辑',
        duration: 200,
        source: 'kw',
        lx: const <String, dynamic>{'songmid': '228908'},
      );
      expect(
        await manager.getPic(song),
        'https://cover.test/kw/228908.jpg',
        reason: '没有自带封面时必须向 v3 插件要封面，否则列表与播放页只剩占位图',
      );
    });

    test('v3 兼容环境选中洛雪音源后只上报 Guest 声明的音质', () async {
      SharedPreferences.setMockInitialValues({});
      final artifact = V3ArtifactReader.readRequired(v3LxCompatSample);
      final host = V3PluginHost(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
      );
      addTearDown(host.engine.dispose);

      final pluginService = PluginService();
      addTearDown(pluginService.dispose);
      pluginService.v3.initializeForTest(
        hosts: {host.pluginId: host},
        guestInfos: {
          host.pluginId: [
            GuestInfo(
              id: 'guest-1',
              adapterId: 'lx',
              name: '念心音源',
              version: '1.0.1',
              state: GuestState.ready,
              selected: true,
              providers: const [
                ProviderDescriptor(
                  id: 'wy',
                  name: '网易云音乐',
                  qualities: ['128k', '320k', 'flac'],
                  protocols: ['music.resolve@1'],
                ),
              ],
            ),
          ],
        },
      );

      final manager = MusicSourceManager(pluginService);
      expect(
        manager.getSupportedQualitiesForSourceId('wy'),
        ['128k', '320k', 'flac'],
        reason: '音质按钮、设置页和下载弹窗都必须只显示当前洛雪音源的能力',
      );
      expect(
        pluginService.v3.effectiveQualities(host.pluginId, 'wy'),
        ['128k', '320k', 'flac'],
      );
    });
  });

  group('v3 插件数据路由', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('搜索建议使用 v3 search.tips action', () async {
      final artifact = V3ArtifactReader.readRequired(v3LxCompatSample);
      final host = _FakeV3Host(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
        fakeSources: const ['wy'],
        fakeActions: const {'search.tips'},
        fakeActionResults: {
          'search.tips': jsonEncode(['周杰伦 晴天', '周杰伦 七里香']),
        },
      );
      addTearDown(host.engine.dispose);
      final pluginService = PluginService();
      addTearDown(pluginService.dispose);
      pluginService.v3.initializeForTest(hosts: {host.pluginId: host});

      final manager = MusicSourceManager(pluginService);
      expect(
        await manager.getSearchSuggestions('周杰伦', sourceId: 'wy'),
        ['周杰伦 晴天', '周杰伦 七里香'],
        reason: '洛雪兼容环境/澜音 v3 只注册 search.tips，不提供 tracks.suggest',
      );
    });

    test('第一个 v3 插件返回空分页时继续尝试后续插件', () async {
      final artifact = V3ArtifactReader.readRequired(v3LxCompatSample);
      final emptyHost = _FakeV3Host(
        engine: JsEngineService(),
        pluginId: 'test.empty-provider',
        artifact: artifact,
        fakeSources: const ['wy'],
        fakeMethods: const {'wy:tracks.search'},
        fakeProviderResults: {'wy:tracks.search': jsonEncode({'items': []})},
      );
      final dataHost = _FakeV3Host(
        engine: JsEngineService(),
        pluginId: 'test.data-provider',
        artifact: artifact,
        fakeSources: const ['wy'],
        fakeMethods: const {'wy:tracks.search'},
        fakeProviderResults: {
          'wy:tracks.search': jsonEncode({
            'items': [
              {
                'ref': {'id': 'song-1', 'providerId': 'wy'},
                'title': '晴天',
                'subtitle': '周杰伦',
                'metadata': {'artists': ['周杰伦']},
              },
            ],
          }),
        },
      );
      addTearDown(emptyHost.engine.dispose);
      addTearDown(dataHost.engine.dispose);
      final pluginService = PluginService();
      addTearDown(pluginService.dispose);
      pluginService.v3.initializeForTest(
        hosts: {
          emptyHost.pluginId: emptyHost,
          dataHost.pluginId: dataHost,
        },
      );

      final manager = MusicSourceManager(pluginService);
      final songs = await manager.search('晴天', sourceId: 'wy');
      expect(songs.map((s) => s.title), ['晴天']);
    });

    test('聚合歌单搜索覆盖 v3 插件声明的音源', () async {
      final artifact = V3ArtifactReader.readRequired(v3LxCompatSample);
      final host = _FakeV3Host(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
        fakeSources: const ['wy'],
        fakeMethods: const {'wy:playlists.search'},
        fakeProviderResults: {
          'wy:playlists.search': jsonEncode({
            'items': [
              {
                'ref': {'id': 'pl-1', 'providerId': 'wy'},
                'title': '测试歌单',
                'playlist': {'trackCount': 3},
              },
            ],
          }),
        },
      );
      addTearDown(host.engine.dispose);
      final pluginService = PluginService();
      addTearDown(pluginService.dispose);
      pluginService.v3.initializeForTest(hosts: {host.pluginId: host});

      final manager = MusicSourceManager(pluginService);
      final playlists = await manager.searchPlaylists('测试');
      expect(playlists.map((p) => p.title), ['测试歌单']);
    });
  });

  group('v3 插件权限授权', () {
    test('激活期清单声明的 network 权限在宿主注册前即可用', () async {
      final service = V3PluginService();
      addTearDown(service.dispose);
      service.initializeForTest(
        hosts: const {},
        activationPermissions: {
          'local.linglan-source': const [
            V2Permission(
              key: 'network',
              name: 'network.request',
              reason: '搜索音乐、读取歌单和歌词',
            ),
            V2Permission(
              key: 'private',
              name: 'network.private',
              reason: '私网访问',
              optional: true,
            ),
          ],
        },
      );

      expect(
        await service.handleHostCall(
          'local.linglan-source',
          'permissions.query',
          {'key': 'network'},
        ),
        {'status': 'granted'},
      );
      expect(
        await service.handleHostCall(
          'local.linglan-source',
          'permissions.query',
          {'key': 'network.request'},
        ),
        {'status': 'granted'},
      );
      expect(
        await service.handleHostCall(
          'local.linglan-source',
          'permissions.query',
          {'key': 'network.private'},
        ),
        {'status': 'denied'},
        reason: '私网访问不应随公网声明一起放行',
      );
    });
  });

  group('本地音频服务的 Range 响应', () {
    test('applyStreamHeaders 保留状态码与 Content-Range', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final full = List<int>.generate(1000, (i) => i % 256);

      server.listen((request) async {
        final response = request.response;
        PluginLocalServer.applyStreamHeaders(response, 206, {
          'Content-Type': 'audio/mp4',
          'Content-Length': '600',
          'Content-Range': 'bytes 400-999/1000',
          'Accept-Ranges': 'bytes',
        });
        response.flush().catchError((_) {});
        response.add(full.sublist(400, 1000));
        await response.close();
      });

      // flutter_test 会拦截 HttpClient，这里用裸 Socket 发真实 HTTP 请求。
      final socket = await Socket.connect('127.0.0.1', server.port);
      addTearDown(() => socket.destroy());
      socket.write('GET /audio/a.m4a HTTP/1.1\r\n'
          'Host: 127.0.0.1:${server.port}\r\n'
          'Range: bytes=400-\r\n'
          'Connection: close\r\n\r\n');
      await socket.flush();
      final raw = <int>[];
      await socket.forEach((chunk) => raw.addAll(chunk));
      var split = -1;
      for (var i = 0; i + 3 < raw.length; i++) {
        if (raw[i] == 13 &&
            raw[i + 1] == 10 &&
            raw[i + 2] == 13 &&
            raw[i + 3] == 10) {
          split = i;
          break;
        }
      }
      expect(split, greaterThan(0), reason: '必须收到完整的 HTTP 响应头');
      final head = utf8.decode(raw.sublist(0, split), allowMalformed: true);
      final body = raw.sublist(split + 4);

      expect(head, startsWith('HTTP/1.1 206'));
      expect(head.toLowerCase(), contains('content-range: bytes 400-999/1000'));
      expect(head.toLowerCase(), contains('content-length: 600'));
      expect(body.length, 600);
      expect(body.first, full[400]);
    });
  });
}
