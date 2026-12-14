import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/v3/v3_plugin_service.dart';
import 'package:mintmusic/features/plugin/data/v2/plugin_artifact_reader.dart';
import 'package:mintmusic/features/plugin/data/v3/v3_artifact_reader.dart';
import 'package:mintmusic/features/plugin/data/v3/v3_plugin_host.dart';
import 'package:mintmusic/features/plugin/domain/v3/v3_models.dart';
import 'package:mintmusic/features/plugin/platform/js_engine_service.dart';
import 'package:mintmusic/features/plugin/platform/v2_prelude.dart';
import 'package:mintmusic/features/plugin/platform/plugin_wasm_service.dart';
import 'package:mintmusic/features/plugin/platform/v3_lodash.dart';
import 'package:mintmusic/features/plugin/platform/v3_prelude.dart';
import 'package:mintmusic/features/settings/application/settings_providers.dart';
import 'package:mintmusic/features/settings/domain/models/plugin_info.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String v3Sample = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.catalog",
  name: "测试曲库",
  version: "1.0.0",
  engines: { hostApi: "^3.0.0", logicRuntime: "ceru-js@1" },
  entry: {
    logic: { module: "logic.main" },
    views: [{ id: "catalog-page", kind: "web", module: "view.catalog", title: "曲库" }]
  },
  provides: {
    providers: [{ id: "catalog", name: "测试曲库", qualities: ["128k","320k"], protocols: ["music.search@1"] }],
    actions: [{ id: "catalog.search", title: "搜索" }]
  },
  uses: {
    permissions: [{ key: "catalog-http", name: "network.request", reason: "查询曲库", optional: true }]
  },
  ui: {
    pages: [{ id: "catalog-page", title: "曲库", view: "catalog-page", mount: "sidebar" }]
  }
};
exports.activate = function(ctx) {};
''';

void main() {
  group('V3ArtifactReader', () {
    test('statically reads a v3 manifest without executing plugin code', () {
      final artifact = V3ArtifactReader.readRequired(v3Sample);
      expect(artifact.manifest.isValidV3, isTrue);
      expect(artifact.manifest.id, 'test.catalog');
      expect(artifact.manifest.providerIds, ['catalog']);
      expect(artifact.manifest.viewDecls.single['kind'], 'web');
      expect(
        artifact.manifest.permissionDecls.single['name'],
        'network.request',
      );
    });

    test('reads provides.accounts declarations', () {
      const sample = r'''
exports.manifest = {
  manifestVersion: 3, id: "account.test", name: "账号测试", version: "1",
  provides: { accounts: [{ id: "am-card", title: "Apple Music 卡密", loginMethods: ["form"] }] }
};
exports.activate = function() {};
''';
      final artifact = V3ArtifactReader.readRequired(sample);
      expect(artifact.manifest.accountDecls.single['id'], 'am-card');
      expect(artifact.manifest.accountDecls.single['title'], 'Apple Music 卡密');
    });

    test('rejects v2 manifests', () {
      const v2 = '''
exports.manifest = { manifestVersion: 2, id: "legacy", name: "旧插件", version: "1" };
exports.activate = function() {};
''';
      expect(
        () => V3ArtifactReader.readRequired(v2),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects sources without a manifest', () {
      expect(
        () =>
            V3ArtifactReader.readRequired('module.exports = { sources: {} };'),
        throwsA(isA<FormatException>()),
      );
    });

    test('sniffs version and rejects duplicate declarations', () {
      expect(V3ArtifactReader.sniffManifestVersion(v3Sample), 3);
      expect(
        V3ArtifactReader.sniffManifestVersion(
          'exports.manifest = { manifestVersion: 2, manifestVersion: 3 };',
        ),
        isNull,
      );
      expect(V3ArtifactReader.sniffManifestVersion('var x = 1;'), isNull);
    });

    test('sniffs v3 inside CeruMusic static-header container', () {
      const staticHeader = '/* @ceru-plugin-v2\n'
          '{"manifestVersion":3,"id":"test.static","name":"静态头","version":"1.0.0"}\n'
          '@end-ceru-plugin */\n'
          'exports.activate=function(){};';
      expect(V3ArtifactReader.sniffManifestVersion(staticHeader), 3);
      final artifact = V3ArtifactReader.readRequired(staticHeader);
      expect(artifact.manifest.id, 'test.static');
      expect(artifact.manifest.isValidV3, isTrue);
    });

    test(
      'sniffs version when manifest has non-literal values and decoy text',
      () {
        const complex = r'''
exports.manifest = {
  // manifestVersion: 2 是注释里的诱饵
  manifestVersion: 3,
  id: "test.complex",
  name: "说明中写着 manifestVersion: 2 的插件",
  version: "1.0.0",
  entry: { logic: { module: "main" } },
  config: { when: computedValue() }
};
exports.activate = function() {};
''';
        expect(V3ArtifactReader.sniffManifestVersion(complex), 3);
      },
    );

    test('v2 tryRead returns null for v3 instead of throwing', () {
      expect(PluginArtifactReader.tryRead(v3Sample), isNull);
    });

    test('ignores nested manifestVersion fields', () {
      const nested = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.nested",
  config: { manifestVersion: 2 },
  ui: { pages: [{ manifestVersion: 99 }] }
};
''';
      expect(V3ArtifactReader.sniffManifestVersion(nested), 3);
    });

    test('sniffs static header with CRLF line endings', () {
      const crlf = '/* @ceru-plugin-v2\r\n'
          '{"manifestVersion":3,"id":"test.crlf","name":"CRLF","version":"1"}\r\n'
          '@end-ceru-plugin */\r\n'
          'exports.activate=function(){};';
      expect(V3ArtifactReader.sniffManifestVersion(crlf), 3);
    });
  });

  group('V3Descriptor', () {
    test('maps v3 manifest fields into router-friendly descriptors', () {
      final manifest = V3ArtifactReader.readRequired(v3Sample).manifest;
      final descriptor = V3Descriptor.fromManifest('test.catalog', manifest);
      expect(descriptor.pluginId, 'test.catalog');
      expect(descriptor.providers, ['catalog']);
      expect(descriptor.actions, ['catalog.search']);
      expect(descriptor.pages, ['catalog-page']);
      expect(descriptor.views, ['catalog-page']);
      expect(descriptor.permissions.single.key, 'catalog-http');
    });
  });

  group('V3Prelude', () {
    final activation = V3Prelude.prepareActivation(
      pluginId: 'test.plugin',
      manifest: {'manifestVersion': 3, 'id': 'test.plugin'},
      config: {'apiKey': 'secret'},
    );

    test('leaks no Dart syntax into the generated JavaScript', () {
      final dartTypeAssertion = RegExp(
        r'\b(is|as)\s+(Map|List|String|Object|num|int|double|bool)\b',
      );
      expect(dartTypeAssertion.hasMatch(activation), isFalse);
      expect(dartTypeAssertion.hasMatch(V3Prelude.activateExpression), isFalse);
    });

    test('is syntactically valid JavaScript', () async {
      final node = await Process.run('node', ['--version']);
      if (node.exitCode != 0) {
        markTestSkipped('当前环境没有 node，跳过 JS 语法校验');
        return;
      }
      final dir = await Directory.systemTemp.createTemp('mintmusic-v3-js');
      addTearDown(() => dir.delete(recursive: true));
      for (final entry in {
        'prelude': activation,
        'activate': V3Prelude.activateExpression,
      }.entries) {
        final file = File('${dir.path}/${entry.key}.js');
        await file.writeAsString(entry.value);
        final check = await Process.run('node', ['--check', file.path]);
        expect(
          check.stderr.toString().trim(),
          isEmpty,
          reason: '${entry.key}.js 不是合法的 JavaScript',
        );
      }
    });

    test('reads embedded base64 wasm resources from plugin source', () {
      const code = 'const resources = {"temari.wasm":'
          '{"type":"base64","value":"AGFzbQ=="}};';
      expect(PluginWasmService.extractResource(code, 'temari.wasm'), <int>[
        0,
        0x61,
        0x73,
        0x6d,
      ]);
      expect(
        () => PluginWasmService.extractResource(code, 'missing.wasm'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('v3 host contract', () {
    late Directory dir;

    final activation = V3Prelude.prepareActivation(
      pluginId: 'test.plugin',
      manifest: {'manifestVersion': 3, 'id': 'test.plugin'},
      config: {'apiKey': 'secret'},
    );

    setUp(() async {
      final node = await Process.run('node', ['--version']);
      if (node.exitCode != 0) {
        markTestSkipped('当前环境没有 node，跳过 JS 行为校验');
      }
      dir = await Directory.systemTemp.createTemp('mintmusic-v3-node');
    });

    tearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    Future<dynamic> runNode(String script) async {
      final file = File('${dir.path}/script.js');
      await file.writeAsString(script);
      final result = await Process.run('node', [file.path]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final out = result.stdout.toString().trim();
      return out.isEmpty ? null : jsonDecode(out);
    }

    test('config.get() without a key resolves the whole config', () async {
      final out = await runNode('''
var accessorFactory = ${V3Prelude.configAccessorSource};
var accessor = accessorFactory(
  { apiKey: 'secret', displayName: 'Demo' },
  function () { return Promise.resolve({ ok: true }); }
);
Promise.all([
  accessor.get(),
  accessor.get('apiKey'),
  accessor.get('missing', 'fallback'),
  accessor.has('apiKey'),
  accessor.has('nope')
]).then(function (r) { console.log(JSON.stringify(r)); });
''');
      final result = out as List<dynamic>;
      expect(result[0], {'apiKey': 'secret', 'displayName': 'Demo'});
      expect(result[1], 'secret');
      expect(result[2], 'fallback');
      expect(result[3], isTrue);
      expect(result[4], isFalse);
    });

    test(
      'lodash compatibility layer matches common lodash behaviour',
      () async {
        final out = await runNode('''
${V3Lodash.source}
var _ = globalThis.__mintLodash;
console.log(JSON.stringify({
  trim: _.trim('  a  '),
  lower: _.lowerCase('AbC'),
  camel: _.camelCase('hello world'),
  uniq: _.uniq([1, 1, 2]),
  chunk: _.chunk([1, 2, 3], 2),
  pick: _.pick({ a: 1, b: 2 }, ['a']),
  groups: Object.keys(_.groupBy([1, 2, 3, 4], function (n) {
    return n % 2 === 0 ? 'even' : 'odd';
  })),
  padded: _.padStart('7', 3, '0'),
  sorted: _.sortBy([3, 1, 2], function (n) { return n; }),
  isEmpty: _.isEmpty([]),
  merged: _.merge({ a: 1 }, { b: 2 })
}));
''');
        final result = out as Map<String, dynamic>;
        expect(result['trim'], 'a');
        expect(result['lower'], 'abc');
        expect(result['camel'], 'helloWorld');
        expect(result['uniq'], [1, 2]);
        expect(result['chunk'], [
          [1, 2],
          [3],
        ]);
        expect(result['pick'], {'a': 1});
        expect(result['groups'], ['odd', 'even']);
        expect(result['padded'], '007');
        expect(result['sorted'], [1, 2, 3]);
        expect(result['isEmpty'], isTrue);
        expect(result['merged'], {'a': 1, 'b': 2});
      },
    );
    test('exposes the full v3 PluginContext surface', () async {
      final out = await runNode('''
globalThis.__mintV2MakeCtx = function (cfg) {
  return {
    manifest: cfg.manifest,
    log: { info: function(){}, warn: function(){}, error: function(){} },
    http: { request: function(){ return Promise.resolve({}); },
             create: function(){ return { request: function(){ return Promise.resolve({}); } }; } },
    providers: { register: function(){} },
    actions: { register: function(){} },
    storage: { get: function(){ return Promise.resolve(null); } },
    permissions: { query: function(){ return Promise.resolve({ status: 'denied' }); } },
    capabilities: { get: function(){ return Promise.resolve({ available: false }); } },
    config: { get: function(){ return Promise.resolve({}); } },
    ui: { notify: function(){} },
    effects: { add: function(){} },
    utils: { lodash: {} },
    playlistImporters: { register: function(){} },
    lyricConverters: { register: function(){} },
    files: {},
    library: { playlists: {} },
    guests: {},
    events: { on: function(){} }
  };
};
globalThis.__mintV2HostCall = function () { return Promise.resolve({}); };
globalThis.__mintV2InvokeProvider = function () {};
globalThis.__mintV2InvokeAction = function () {};
globalThis.__mintLodash = { trim: function (s) { return s; } };

${activation}

var ctx = globalThis.__mintV3Ctx;
var namespaces = ['host','icons','modules','permissions','entries','credentials',
  'router','lifecycle','plugins','music','playback','sockets','wasm','crypto',
  'accounts','services','server','streams','ui','config','storage','utils',
  'providers','actions','plugin','capabilities','app','hooks'];
var missing = namespaces.filter(function (k) { return ctx[k] === undefined; });
var methods = {
  'modules.require': ['modules','require'],
  'permissions.query': ['permissions','query'],
  'permissions.getGranted': ['permissions','getGranted'],
  'ui.toast': ['ui','toast'],
  'ui.notify': ['ui','notify'],
  'ui.playlistImport.open': ['ui','playlistImport','open'],
  'music.search': ['music','search'],
  'music.sources': ['music','sources'],
  'music.tracks.resolve': ['music','tracks','resolve'],
  'playback.failure': ['playback','failure'],
  'icons.get': ['icons','get'],
  'icons.register': ['icons','register'],
  'entries.invalidate': ['entries','invalidate'],
  'credentials.get': ['credentials','get'],
  'router.push': ['router','push'],
  'lifecycle.onDispose': ['lifecycle','onDispose'],
  'plugins.list': ['plugins','list'],
  'accounts.current': ['accounts','current'],
  'services.register': ['services','register'],
  'server.start': ['server','start'],
  'streams.registerTransform': ['streams','registerTransform'],
  'sockets.connect': ['sockets','connect'],
  'wasm.instantiate': ['wasm','instantiate'],
  'crypto.encrypt': ['crypto','encrypt'],
  'config.get': ['config','get'],
  'config.set': ['config','set'],
  'storage.get': ['storage','get'],
  'hooks.on': ['hooks','on'],
  'providers.register': ['providers','register'],
  'actions.register': ['actions','register'],
  'app.getInfo': ['app','getInfo']
};
var bad = [];
Object.keys(methods).forEach(function (name) {
  var path = methods[name];
  var target = ctx;
  for (var i = 0; i < path.length; i++) {
    if (target === undefined || target === null) { bad.push(name + ':missing'); return; }
    target = target[path[i]];
  }
  if (typeof target !== 'function') bad.push(name + ':' + typeof target);
});
console.log(JSON.stringify({
  missing: missing,
  badMethods: bad,
  hasDefinePlugin: typeof globalThis.definePlugin === 'function',
  pluginId: ctx.plugin && ctx.plugin.id,
  hostApiVersion: ctx.host && ctx.host.apiVersion,
  lodashIsObject: !!(ctx.utils && ctx.utils.lodash && typeof ctx.utils.lodash.trim === 'function')
}));
''');
      final result = out as Map<String, dynamic>;
      expect(result['missing'], isEmpty, reason: 'ctx 缺少 v3 命名空间');
      expect(result['badMethods'], isEmpty, reason: 'ctx 存在非函数成员');
      expect(result['hasDefinePlugin'], isTrue);
      expect(result['pluginId'], 'test.plugin');
      expect(result['hostApiVersion'], '3.0.0');
      expect(result['lodashIsObject'], isTrue);
    });

    test('registers v3 account providers and completes form login', () async {
      await File(
        '${dir.path}/bootstrap.js',
      ).writeAsString(V2Prelude.bootstrap());
      await File('${dir.path}/activation.js').writeAsString(activation);
      final script = File('${dir.path}/account_probe.js');
      await script.writeAsString(r'''
globalThis.sendMessage = function () {};
var fs = require('fs');
var path = require('path');
eval(fs.readFileSync(path.join(__dirname, 'bootstrap.js'), 'utf8'));
eval(fs.readFileSync(path.join(__dirname, 'activation.js'), 'utf8'));

var ctx = globalThis.__mintV3Ctx;
var registered = null;
ctx.accounts.register('am-card', {
  login: function (request, operation) {
    return request.auth.form({
      fields: [{ key: 'card', label: '卡密', type: 'password' }]
    }).then(function (values) {
      registered = {
        method: request.method,
        card: values.card,
        hasSignal: !!(operation && operation.signal &&
          typeof operation.signal.throwIfAborted === 'function')
      };
      return { credential: values.card };
    });
  }
}).then(function () {
  return __mintV3AccountLogin('am-card', { card: 'MY-CARD-123' }, { id: 'op-1' });
}).then(function (result) {
  console.log(JSON.stringify({ registered: registered, result: result }));
}).catch(function (e) {
  console.log(JSON.stringify({ error: e.message || String(e) }));
});
''');
      final run = await Process.run(
        'node',
        [script.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final out =
          jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
      expect(out['error'], isNull);
      final registered = out['registered'] as Map<String, dynamic>;
      expect(registered['method'], 'form');
      expect(registered['card'], 'MY-CARD-123');
      expect(registered['hasSignal'], isTrue);
      expect(
        (out['result'] as Map<String, dynamic>)['credential'],
        'MY-CARD-123',
      );
    });

    test(
      'account login passes form values as JS objects, not JSON strings',
      () async {
        final expr = V3PluginHost.accountLoginExpression(
          'am-card',
          {'card': 'MY-CARD-123'},
          {'id': 'op-1'},
        );
        final script = File('${dir.path}/login_expression_probe.js');
        await script.writeAsString('''
globalThis.__mintV3AccountLogin = function (id, values, operation) {
  console.log(JSON.stringify({
    id: id,
    valueType: typeof values,
    card: values && values.card,
    operationType: typeof operation,
    operationId: operation && operation.id
  }));
};
$expr
''');
        final run = await Process.run(
          'node',
          [script.path],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(run.exitCode, 0, reason: run.stderr.toString());
        final out =
            jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
        expect(out['id'], 'am-card');
        expect(out['valueType'], 'object');
        expect(out['card'], 'MY-CARD-123');
        expect(out['operationType'], 'object');
        expect(out['operationId'], 'op-1');
      },
    );

    test(
      'dispatches v3 provider methods with the documented argument shapes',
      () async {
        // v3 Provider 协议与 v2 有出入：tracks.suggest 收字符串、
        // tracks.hotSearch / playlists.categories / charts.list 只收 operation、
        // tracks.resolve 收 (resource, quality, operation)。
        // 宿主派发错位会让插件拿到 undefined 再调用，表现为 "not a function"。
        await File(
          '${dir.path}/bootstrap.js',
        ).writeAsString(V2Prelude.bootstrap());
        await File('${dir.path}/activation.js').writeAsString(activation);

        final script = File('${dir.path}/probe.js');
        await script.writeAsString(r'''
globalThis.sendMessage = function () {};
var recorded = [];
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));

var ctx = globalThis.__mintV3Ctx;
ctx.providers.register('demo', {
  tracks: {
    search: function (request, operation) {
      recorded.push({ method: 'tracks.search', args: [request, operation] });
      return Promise.resolve({ items: [] });
    },
    suggest: function (query, operation) {
      recorded.push({ method: 'tracks.suggest', args: [query, operation] });
      return Promise.resolve([]);
    },
    hotSearch: function (operation) {
      recorded.push({ method: 'tracks.hotSearch', args: [operation] });
      return Promise.resolve([]);
    },
    resolve: function (resource, quality, operation) {
      recorded.push({
        method: 'tracks.resolve',
        args: [resource, quality, operation]
      });
      return Promise.resolve({ ok: true, url: 'https://example.com/a.mp3' });
    }
  },
  playlists: {
    categories: function (operation) {
      recorded.push({ method: 'playlists.categories', args: [operation] });
      return Promise.resolve({ items: [] });
    }
  },
  charts: {
    list: function (operation) {
      recorded.push({ method: 'charts.list', args: [operation] });
      return Promise.resolve({ items: [] });
    }
  }
});

var op = { id: 'op-1', deadlineAt: 1, signal: { aborted: false } };
function invoke(method, args) {
  return globalThis.__mintV3InvokeProvider(
    'demo', method, JSON.stringify(args), JSON.stringify(op));
}

invoke('tracks.search', [
  { query: 'jay', kinds: ['track'], filters: {}, limit: 30 }
])
  .then(function () { return invoke('tracks.suggest', ['jay']); })
  .then(function () { return invoke('tracks.hotSearch', []); })
  .then(function () {
    return invoke('tracks.resolve', [
      { providerId: 'demo', kind: 'track', id: '1' }, '320k'
    ]);
  })
  .then(function () { return invoke('playlists.categories', []); })
  .then(function () { return invoke('charts.list', []); })
  .then(function () { console.log(JSON.stringify(recorded)); })
  .catch(function (e) { console.log('ERROR:' + (e && (e.stack || e.message))); });
''');
        final result = await Process.run(
          'node',
          [script.path],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        final out = result.stdout.toString().trim();
        expect(out, isNot(startsWith('ERROR:')), reason: out);

        final recorded =
            (jsonDecode(out) as List<dynamic>).cast<Map<String, dynamic>>();
        List<dynamic> byMethod(String name) =>
            recorded.firstWhere((entry) => entry['method'] == name)['args']
                as List<dynamic>;

        final search = byMethod('tracks.search');
        expect(search[0], {
          'query': 'jay',
          'kinds': ['track'],
          'filters': <String, dynamic>{},
          'limit': 30,
        });
        expect(search[1], isA<Map<String, dynamic>>());

        // suggest 必须是字符串，不是 {query} 对象
        final suggest = byMethod('tracks.suggest');
        expect(suggest[0], 'jay');
        expect(suggest[1], isA<Map<String, dynamic>>());

        // hotSearch / categories / charts 只接收 operation
        expect(byMethod('tracks.hotSearch').length, 1);
        expect(byMethod('playlists.categories').length, 1);
        expect(byMethod('charts.list').length, 1);

        // resolve 收 (resource, quality, operation)
        final resolveArgs = byMethod('tracks.resolve');
        expect(resolveArgs.length, 3);
        expect((resolveArgs[0] as Map<String, dynamic>)['id'], '1');
        expect(resolveArgs[1], '320k');
        expect(resolveArgs[2], isA<Map<String, dynamic>>());
      },
    );

    test(
      'server.serve drains ReadableStream bodies without deadlocking',
      () async {
        await File(
          '${dir.path}/bootstrap.js',
        ).writeAsString(V2Prelude.bootstrap());
        await File('${dir.path}/activation.js').writeAsString(activation);

        final script = File('${dir.path}/server_probe.js');
        await script.writeAsString(r'''
globalThis.sendMessage = function (type, payload) {
  if (type !== 'v2HostCall') return;
  var call = JSON.parse(payload);
  var value = call.method === 'server.serve'
    ? { url: 'http://127.0.0.1:45678', port: 45678 }
    : { ok: true };
  globalThis.__mintV2HostResult(call.id, true, value);
};
delete globalThis.Headers;
delete globalThis.Response;
delete globalThis.ReadableStream;
try {
  Object.defineProperty(globalThis, 'crypto', {
    value: undefined, configurable: true, writable: true
  });
} catch (e) {}
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));

var ctx = globalThis.__mintV3Ctx;
var hasRandomUUID = typeof crypto.randomUUID === 'function';
ctx.server.serve(function (request) {
  var reads = 0;
  var body = new ReadableStream({
    pull: function (controller) {
      reads++;
      controller.enqueue(new Uint8Array([reads]));
      if (reads === 2) controller.close();
    }
  });
  return new Response(body, {
    status: 206,
    headers: new Headers({ 'Content-Type': 'audio/mp4' })
  });
}, {}).then(function (server) {
  return __mintV3ServerHandle('srv-1', JSON.stringify({
    url: server.url + '/audio/a.m4a', method: 'GET', headers: { range: 'bytes=0-1' }
  })).then(function (raw) {
    return { server: server, result: JSON.parse(raw) };
  });
}).then(function (out) {
  console.log(JSON.stringify({
    hasRandomUUID: hasRandomUUID,
    url: out.server.url,
    status: out.result.status,
    headers: out.result.headers,
    body: out.result.body
  }));
}).catch(function (e) {
  console.log(JSON.stringify({ error: e.message || String(e) }));
});
''');
        final run = await Process.run(
          'node',
          [script.path],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(run.exitCode, 0, reason: run.stderr.toString());
        final out =
            jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
        expect(out['error'], isNull, reason: out.toString());
        expect(out['hasRandomUUID'], isTrue);
        expect(out['url'], 'http://127.0.0.1:45678');
        expect(out['status'], 206);
        expect(
          (out['headers'] as Map<String, dynamic>)['content-type'],
          'audio/mp4',
        );
        expect(out['body'], 'AQI=');
      },
    );

    test(
      'server.serve streams bodies on demand and aborts on disconnect',
      () async {
        await File(
          '${dir.path}/bootstrap.js',
        ).writeAsString(V2Prelude.bootstrap());
        await File('${dir.path}/activation.js').writeAsString(activation);

        final script = File('${dir.path}/server_stream_probe.js');
        await script.writeAsString(r'''
globalThis.sendMessage = function (type, payload) {
  if (type !== 'v2HostCall') return;
  var call = JSON.parse(payload);
  var value = call.method === 'server.serve'
    ? { url: 'http://127.0.0.1:45678', port: 45678 }
    : { ok: true };
  globalThis.__mintV2HostResult(call.id, true, value);
};
delete globalThis.Headers;
delete globalThis.Response;
delete globalThis.ReadableStream;
try {
  Object.defineProperty(globalThis, 'crypto', {
    value: undefined, configurable: true, writable: true
  });
} catch (e) {}
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));

var cancelled = 0;
var ctx = globalThis.__mintV3Ctx;
ctx.server.serve(function (request) {
  var reads = 0;
  var body = new ReadableStream({
    pull: function (controller) {
      reads++;
      controller.enqueue(new Uint8Array([reads]));
      if (reads === 2) controller.close();
    },
    cancel: function () { cancelled++; }
  });
  return new Response(body, {
    status: 206,
    headers: new Headers({ 'Content-Type': 'audio/mp4' })
  });
}, {}).then(function () {
  return __mintV3ServerHandle('srv-1', JSON.stringify({
    url: 'http://127.0.0.1:45678/audio/a.m4a',
    method: 'GET',
    headers: { range: 'bytes=0-1' }
  }), 'token-a');
}).then(function (raw) {
  var head = JSON.parse(raw);
  return __mintV3ServerRead('token-a').then(function (first) {
    return __mintV3ServerRead('token-a').then(function (second) {
      return __mintV3ServerRead('token-a').then(function (third) {
        return { head: head, first: first, second: second, third: third };
      });
    });
  });
}).then(function (out) {
  // 中途断开：拉一片后 abort，之后必须立刻结束并触发插件 cancel。
  return __mintV3ServerHandle('srv-1', JSON.stringify({
    url: 'http://127.0.0.1:45678/audio/b.m4a',
    method: 'GET',
    headers: {}
  }), 'token-b').then(function () {
    return __mintV3ServerRead('token-b');
  }).then(function () {
    __mintV3ServerAbort('token-b');
    return __mintV3ServerRead('token-b');
  }).then(function (afterAbort) {
    console.log(JSON.stringify({
      head: out.head,
      first: out.first,
      second: out.second,
      third: out.third,
      afterAbort: afterAbort,
      cancelled: cancelled
    }));
  });
}).catch(function (e) {
  console.log(JSON.stringify({ error: e.message || String(e) }));
});
''');
        final run = await Process.run(
          'node',
          [script.path],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(run.exitCode, 0, reason: run.stderr.toString());
        final out =
            jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
        expect(out['error'], isNull, reason: out.toString());
        // 响应头先返回，音频体留待宿主逐片拉取。
        final head = out['head'] as Map<String, dynamic>;
        expect(head['status'], 206);
        expect(head['stream'], isTrue);
        expect(head['body'], '');
        expect(
          (head['headers'] as Map<String, dynamic>)['content-type'],
          'audio/mp4',
        );
        expect(out['first'], {'done': false, 'data': 'AQ=='});
        expect(out['second'], {'done': false, 'data': 'Ag=='});
        expect(out['third'], {'done': true});
        // abort 后读取立即结束，且插件的 cancel 被调用（停止解码）。
        expect(out['afterAbort'], {'done': true});
        expect(out['cancelled'], 1);
      },
    );

    test(
      'wasm.instantiate exposes host exports and WebAssembly.Instance',
      () async {
        await File(
          '${dir.path}/bootstrap.js',
        ).writeAsString(V2Prelude.bootstrap());
        await File('${dir.path}/activation.js').writeAsString(activation);
        final script = File('${dir.path}/wasm_probe.js');
        await script.writeAsString(r'''
globalThis.sendMessage = function (type, payload) {
  if (type === 'v2HostCall') {
    var call = JSON.parse(payload);
    globalThis.__mintV2HostResult(call.id, true, {
      id: 'wasm-test',
      moduleId: 'wasm-module-test',
      exports: [
        { name: 'memory', kind: 'memory' },
        { name: 'add', kind: 'function' }
      ],
      memory: { bytes: 4 }
    });
    return;
  }
  if (type === 'syncWasm') {
    var action = JSON.parse(payload);
    if (action.action === 'createInstance') {
      return JSON.stringify({
        id: 'wasm-test-2',
        moduleId: 'wasm-module-test',
        exports: [
          { name: 'memory', kind: 'memory' },
          { name: 'add', kind: 'function' }
        ],
        memory: { bytes: 4 }
      });
    }
    if (action.action === 'call') return JSON.stringify({ result: 7 });
    if (action.action === 'readRanges') {
      return JSON.stringify({
        ranges: [{ offset: 0, data: 'CQ==' }]
      });
    }
    if (action.action === 'writeMemoryRanges') return '{"ok":true}';
  }
  return '';
};
var nativeWebAssembly = globalThis.WebAssembly;
globalThis.WebAssembly = Object.create(nativeWebAssembly);
globalThis.WebAssembly.Instance = undefined;
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));
var polyfilledInstance = globalThis.WebAssembly.Instance;
globalThis.WebAssembly = nativeWebAssembly;

var ctx = globalThis.__mintV3Ctx;
ctx.wasm.instantiate('demo.wasm', {}).then(function (result) {
  var fromExports = result.instance.exports.add(1, 2);
  var fromInstance = new polyfilledInstance(result.module).exports.add(3, 4);
  var memory = Array.from(new Uint8Array(result.instance.exports.memory.buffer));
  console.log(JSON.stringify({
    hasInstance: typeof polyfilledInstance === 'function',
    fromExports: fromExports,
    fromInstance: fromInstance,
    memory: memory
  }));
}).catch(function (e) {
  console.log(JSON.stringify({ error: e.stack || String(e) }));
});
''');
        final run = await Process.run(
          'node',
          [script.path],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(run.exitCode, 0, reason: run.stderr.toString());
        final out =
            jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
        expect(out['error'], isNull, reason: out.toString());
        expect(out['hasInstance'], isTrue);
        expect(out['fromExports'], 7);
        expect(out['fromInstance'], 7);
        expect(out['memory'], [9, 0, 0, 0]);
      },
    );

    test('wasi modules skip the guest-side _initialize replay', () async {
      await File(
        '${dir.path}/bootstrap.js',
      ).writeAsString(V2Prelude.bootstrap());
      await File('${dir.path}/activation.js').writeAsString(activation);
      final script = File('${dir.path}/wasm_wasi_probe.js');
      await script.writeAsString(r'''
var calls = [];
var createInstances = 0;
globalThis.sendMessage = function (type, payload) {
  if (type === 'v2HostCall') {
    var call = JSON.parse(payload);
    var isWasi = call.data && call.data.name === 'librempeg.wasm';
    globalThis.__mintV2HostResult(call.id, true, {
      id: isWasi ? 'wasm-wasi' : 'wasm-plain',
      moduleId: isWasi ? 'module-wasi' : 'module-plain',
      wasi: isWasi,
      exports: [
        { name: 'memory', kind: 'memory' },
        { name: '_initialize', kind: 'function' },
        { name: '_start', kind: 'function' },
        { name: 'dec_open', kind: 'function' }
      ],
      memory: { bytes: 4 }
    });
    return;
  }
  if (type === 'syncWasm') {
    var action = JSON.parse(payload);
    if (action.action === 'createInstance') {
      createInstances++;
      return JSON.stringify({
        id: 'wasm-wasi-2',
        moduleId: 'module-wasi',
        wasi: true,
        exports: [
          { name: 'memory', kind: 'memory' },
          { name: '_initialize', kind: 'function' },
          { name: 'dec_open', kind: 'function' }
        ],
        memory: { bytes: 4 }
      });
    }
    if (action.action === 'call') {
      calls.push(action.name);
      return JSON.stringify({ result: 1 });
    }
    if (action.action === 'writeMemoryRanges') return '{"ok":true}';
  }
  return '';
};
var nativeWebAssembly = globalThis.WebAssembly;
globalThis.WebAssembly = Object.create(nativeWebAssembly);
globalThis.WebAssembly.Instance = undefined;
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));
var polyfilledInstance = globalThis.WebAssembly.Instance;
globalThis.WebAssembly = nativeWebAssembly;

var ctx = globalThis.__mintV3Ctx;
ctx.wasm.instantiate('librempeg.wasm', {}).then(function (wasi) {
  return ctx.wasm.instantiate('plain.wasm', {}).then(function (plain) {
    // wasi-libc 的初始化已由宿主在构建实例时执行，插件重复调用必须变成空操作。
    wasi.instance.exports._initialize();
    wasi.instance.exports._start();
    var afterWasiInit = calls.slice();
    // 非 WASI 模块仍需把 _initialize 转交宿主执行。
    plain.instance.exports._initialize();
    var afterPlainInit = calls.slice();
    // new WebAssembly.Instance 走同步 createInstance，同样按 wasi 转发。
    var second = new polyfilledInstance(wasi.module);
    second.exports._initialize();
    var afterSecondInit = calls.slice();
    wasi.instance.exports.dec_open(1);
    console.log(JSON.stringify({
      afterWasiInit: afterWasiInit,
      afterPlainInit: afterPlainInit,
      afterSecondInit: afterSecondInit,
      finalCalls: calls,
      createInstances: createInstances,
      sharedInstance: second === wasi.instance
    }));
  });
}).catch(function (e) {
  console.log(JSON.stringify({ error: e.stack || String(e) }));
});
''');
      final run = await Process.run(
        'node',
        [script.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final out =
          jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
      expect(out['error'], isNull, reason: out.toString());
      expect(out['afterWasiInit'], isEmpty);
      expect(out['afterPlainInit'], ['_initialize']);
      expect(out['afterSecondInit'], ['_initialize']);
      expect(out['finalCalls'], ['_initialize', 'dec_open']);
      // WASI 实例必须被复用：librempeg 的线性内存初始就有 32MB，
      // 每次播放都新建实例会随拖动/切音质线性泄漏内存直至闪退。
      expect(out['createInstances'], 0);
      expect(out['sharedInstance'], isTrue);
    });

    test('wasm call mirrors host memory growth into the JS buffer', () async {
      await File(
        '${dir.path}/bootstrap.js',
      ).writeAsString(V2Prelude.bootstrap());
      await File('${dir.path}/activation.js').writeAsString(activation);
      final script = File('${dir.path}/wasm_growth_probe.js');
      await script.writeAsString(r'''
globalThis.sendMessage = function (type, payload) {
  if (type === 'v2HostCall') {
    var call = JSON.parse(payload);
    globalThis.__mintV2HostResult(call.id, true, {
      id: 'wasm-grow',
      moduleId: 'wasm-grow-module',
      exports: [
        { name: 'memory', kind: 'memory' },
        { name: 'dec_open', kind: 'function' }
      ],
      memory: { bytes: 4 }
    });
    return;
  }
  if (type === 'syncWasm') {
    var action = JSON.parse(payload);
    if (action.action === 'call') {
      return JSON.stringify({
        result: 4,
        memoryGrew: { bytes: 8, pages: 1 }
      });
    }
    if (action.action === 'readRanges') {
      var data = [0, 0, 0, 0, 42, 0, 0, 0];
      return JSON.stringify({
        ranges: [{
          offset: 0,
          data: Buffer.from(data).toString('base64')
        }]
      });
    }
    if (action.action === 'writeMemoryRanges') return '{"ok":true}';
  }
  return '';
};
var nativeWebAssembly = globalThis.WebAssembly;
globalThis.WebAssembly = Object.create(nativeWebAssembly);
globalThis.WebAssembly.Instance = undefined;
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));
var ctx = globalThis.__mintV3Ctx;
ctx.wasm.instantiate('grow.wasm', {}).then(function (result) {
  result.instance.exports.dec_open();
  var buffer = result.instance.exports.memory.buffer;
  console.log(JSON.stringify({
    bytes: buffer.byteLength,
    at4: new Uint8Array(buffer)[4]
  }));
}).catch(function (e) {
  console.log(JSON.stringify({ error: String(e && e.stack ? e.stack : e) }));
});
''');
      final run = await Process.run(
        'node',
        [script.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final out =
          jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
      expect(out['error'], isNull, reason: out.toString());
      expect(out['bytes'], 8);
      expect(out['at4'], 42);
    });

    test('wasm typed-array writes are flushed as exact ranges', () async {
      await File(
        '${dir.path}/bootstrap.js',
      ).writeAsString(V2Prelude.bootstrap());
      await File('${dir.path}/activation.js').writeAsString(activation);
      final script = File('${dir.path}/wasm_write_probe.js');
      await script.writeAsString(r'''
globalThis.__mintWrites = null;
globalThis.sendMessage = function (type, payload) {
  if (type === 'v2HostCall') {
    var call = JSON.parse(payload);
    globalThis.__mintV2HostResult(call.id, true, {
      id: 'wasm-write',
      moduleId: 'wasm-write-module',
      exports: [
        { name: 'memory', kind: 'memory' },
        { name: 'dec_packet', kind: 'function' }
      ],
      memory: { bytes: 8 }
    });
    return;
  }
  if (type === 'syncWasm') {
    var action = JSON.parse(payload);
    if (action.action === 'writeMemoryRanges') {
      globalThis.__mintWrites = action.ranges;
      return '{"ok":true}';
    }
    if (action.action === 'call') return JSON.stringify({ result: 0 });
    if (action.action === 'readRanges') return '{"ranges":[]}';
  }
  return '';
};
var nativeWebAssembly = globalThis.WebAssembly;
globalThis.WebAssembly = Object.create(nativeWebAssembly);
globalThis.WebAssembly.Instance = undefined;
var fs = require('fs');
eval(fs.readFileSync(__dirname + '/bootstrap.js', 'utf8'));
globalThis.__mintV2HostResult = __mintV2HostResult;
eval(fs.readFileSync(__dirname + '/activation.js', 'utf8'));
var ctx = globalThis.__mintV3Ctx;
ctx.wasm.instantiate('write.wasm', {}).then(function (result) {
  var buffer = result.instance.exports.memory.buffer;
  new Uint8Array(buffer, 2, 3).set([7, 8, 9]);
  result.instance.exports.dec_packet();
  console.log(JSON.stringify({ writes: globalThis.__mintWrites }));
}).catch(function (e) {
  console.log(JSON.stringify({ error: String(e && e.stack ? e.stack : e) }));
});
''');
      final run = await Process.run(
        'node',
        [script.path],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final out =
          jsonDecode(run.stdout.toString().trim()) as Map<String, dynamic>;
      expect(out['error'], isNull, reason: out.toString());
      final writes = out['writes'] as List<dynamic>;
      expect(writes, hasLength(1));
      expect((writes.first as Map<String, dynamic>)['offset'], 2);
      expect((writes.first as Map<String, dynamic>)['data'], 'BwgJ');
    });
  });

  group('lyric romanization setting', () {
    test('defaults to off, matching CeruMusic v3 显示音译', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(lyricShowRomanProvider), isFalse);
    });
  });

  group('V3PluginService first install', () {
    test(
      'loadPlugins returns a mutable list so install can replace records',
      () {
        SharedPreferences.setMockInitialValues({});
        final service = V3PluginService();
        addTearDown(service.dispose);
        return service.loadPlugins().then((plugins) {
          // 首次安装时列表为空，安装流程会对其执行 removeWhere。
          expect(() => plugins.removeWhere((_) => true), returnsNormally);
        });
      },
    );

    test('install persists the plugin record', () async {
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('mintmusic-v3-test');
      addTearDown(() => dir.delete(recursive: true));
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => dir.path);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final service = V3PluginService();
      addTearDown(service.dispose);
      final info = await service.install(code: v3Sample);
      expect(info.format, 'v3');
      expect(info.manifestId, 'test.catalog');
      final stored = await service.loadPlugins();
      expect(stored.map((p) => p.manifestId), contains('test.catalog'));
    });
  });

  group('v3 兼容环境安装后的格式列表', () {
    const lxCompatBundle = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "ceru.lx-environment",
  name: "洛雪兼容环境",
  version: "3.0.6",
  engines: { hostApi: "^3.0.0", logicRuntime: "ceru-js@1" },
  entry: { logic: { module: "logic.main" } },
  guestPolicy: { maxDepth: 1, allowedCapabilities: ["network.request"] },
  provides: {
    guestAdapters: [{
      id: "lx", title: "洛雪插件（LX）", format: "lx",
      extensions: ["js"], compatibilityProfile: "lx-desktop@1",
      bootstrap: "guest.lx", runtime: "ceru-js@1",
      projectableProtocols: ["music.resolve@1"]
    }]
  }
};
exports.activate = function(ctx) {};
exports.modules = {
  "guest.lx": async function GuestLxModule(ctx) {
    ctx.expose("lx", { send: function() {} });
    ctx.handle(function() { return null; });
  }
};
''';

    test('install 后 loadPlugins 保留 guestAdapters 且处于启用态', () async {
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('mintmusic-v3-lx');
      addTearDown(() => dir.delete(recursive: true));
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => dir.path);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final service = V3PluginService();
      addTearDown(service.dispose);
      await service.install(code: lxCompatBundle);

      final stored = await service.loadPlugins();
      final plugin = stored.singleWhere(
        (p) => p.manifestId == 'ceru.lx-environment',
      );
      expect(plugin.format, PluginFormat.v3);
      expect(plugin.isEnabled, isTrue);
      expect(plugin.isCompatEnvironment, isTrue);
      expect(plugin.guestAdapters.single.id, 'lx');
      // 「添加插件」下拉用它构造选项 value = manifestId:adapterId
      expect(
        '${plugin.manifestId ?? plugin.id}:${plugin.guestAdapters.single.id}',
        'ceru.lx-environment:lx',
      );

      // 旧安装记录没有 guestAdapters 时，下拉会静态读取磁盘制品清单，
      // 不依赖 JS 宿主是否成功激活。
      final storedCode = await File(plugin.filePath!).readAsString();
      final staticManifest = V3ArtifactReader.tryRead(storedCode);
      expect(staticManifest, isNotNull);
      expect(staticManifest!.manifest.toGuestAdapters().single.id, 'lx');
    });
  });

  group('v3 兼容环境 Guest 声明', () {
    const lxEnvironment = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "ceru.lx-environment",
  name: "洛雪兼容环境",
  version: "3.0.6",
  guestPolicy: {
    maxDepth: 1,
    allowedCapabilities: ["network.request", "network.private"],
    networkScopeMode: "per-guest-user-approved",
    allowNativeCode: false,
    allowRemoteCodeExecution: false
  },
  entry: { logic: { module: "logic.main" } },
  provides: {
    guestAdapters: [{
      id: "lx",
      title: "洛雪插件（LX）",
      format: "lx",
      badge: { label: "LX", backgroundColor: "#16875d", textColor: "#ffffff" },
      extensions: ["js"],
      compatibilityProfile: "lx-desktop@1",
      bootstrap: "guest.lx",
      runtime: "ceru-js@1",
      projectableProtocols: ["music.resolve@1"]
    }]
  }
};
exports.activate = function(ctx) {};
''';

    test(
      'reads provides.guestAdapters into the shared guest adapter model',
      () {
        final artifact = V3ArtifactReader.readRequired(lxEnvironment);
        final adapters = artifact.manifest.toGuestAdapters();
        expect(adapters.length, 1);
        expect(adapters.single.id, 'lx');
        expect(adapters.single.title, '洛雪插件（LX）');
        expect(adapters.single.format, 'lx');
        expect(adapters.single.bootstrap, 'guest.lx');
        expect(adapters.single.extensions, ['js']);
        expect(adapters.single.compatibilityProfile, 'lx-desktop@1');
        expect(adapters.single.badge?.label, 'LX');
      },
    );

    test('reads the top-level guestPolicy declaration', () {
      final artifact = V3ArtifactReader.readRequired(lxEnvironment);
      final policy = artifact.manifest.toGuestPolicy();
      expect(policy, isNotNull);
      expect(policy!.maxDepth, 1);
      expect(policy.allowedCapabilities, contains('network.request'));
      expect(policy.allowNativeCode, isFalse);
      expect(policy.allowRemoteCodeExecution, isFalse);
    });

    test('a v3 compat environment is recognized as a compat environment', () {
      final artifact = V3ArtifactReader.readRequired(lxEnvironment);
      final info = PluginInfo(
        id: artifact.manifest.id,
        name: artifact.manifest.name,
        version: artifact.manifest.version,
        author: '',
        installTime: DateTime.now(),
        format: PluginFormat.v3,
        manifestId: artifact.manifest.id,
        guestAdapters: artifact.manifest.toGuestAdapters(),
        guestPolicy: artifact.manifest.toGuestPolicy(),
      );
      expect(info.isV3, isTrue);
      expect(info.isCompatEnvironment, isTrue);
    });

    test('v3 prelude exposes ctx.guests with the CeruMusic contract', () {
      final source = V3Prelude.prepareActivation(
        pluginId: 'ceru.lx-environment',
        manifest: const {'id': 'ceru.lx-environment', 'name': '洛雪兼容环境'},
        config: const {},
      );
      expect(source, contains('ctx.guests.list'));
      expect(source, contains('ctx.guests.import'));
      expect(source, contains('ctx.guests.select'));
      expect(source, contains('ctx.guests.remove'));
      expect(source, contains('ctx.guests.invoke'));
      expect(source, contains('guests.list'));
      expect(source, contains('guests.invoke'));
    });
  });

  group('v3 兼容环境 Provider 可见性刷新', () {
    const aggregateSample = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.aggregate",
  name: "聚合环境",
  version: "3.1.1",
  provides: {
    providers: [
      { id: "wy", name: "网易云音乐", when: { predicate: "lx.provider.visibility" } },
      { id: "mix", name: "聚合", when: { predicate: "lx.provider.visibility" } },
      { id: "flat", name: "无谓词音源" }
    ]
  }
};
exports.activate = function(ctx) {};
''';

    test('Guest 变化后调用 when.predicate，聚合音源才有 fanOut 目标', () async {
      // 洛雪兼容环境的聚合搜索读取插件内部的 enabledSources，只有
      // `lx.provider.visibility` 被调用时才会重新读取 ctx.guests.list()。
      // 宿主漏掉这一步时聚合搜索恒为 0 条。
      final artifact = V3ArtifactReader.readRequired(aggregateSample);
      final host = _RecordingV3Host(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
        actions: {'lx.provider.visibility'},
      );
      final service = V3PluginService();
      addTearDown(service.dispose);
      service.initializeForTest(hosts: {artifact.manifest.id: host});

      await service.refreshProviderVisibility(artifact.manifest.id);

      // 同一 predicate 只触发一次；没有 when 的音源不参与评估。
      expect(host.invoked, ['lx.provider.visibility:wy']);
    });

    test('插件未注册该 predicate 时不发送调用', () async {
      final artifact = V3ArtifactReader.readRequired(aggregateSample);
      final host = _RecordingV3Host(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
      );
      final service = V3PluginService();
      addTearDown(service.dispose);
      service.initializeForTest(hosts: {artifact.manifest.id: host});

      await service.refreshProviderVisibility(artifact.manifest.id);

      expect(host.invoked, isEmpty);
    });
  });

  group('v3 歌单导入贡献点', () {
    const importSample = r'''
exports.manifest = {
  manifestVersion: 3,
  id: "test.import",
  name: "导入测试",
  version: "1.0.0",
  provides: {
    actions: [{ id: "playlist.import.open", title: "打开歌单导入" }],
    importers: [
      { id: "import.tx", title: "QQ音乐", providerId: "tx" }
    ]
  },
  ui: {
    menus: [{
      id: "playlist-import",
      slot: "playlist.import",
      title: "从平台歌单导入",
      description: "选择平台，粘贴歌单链接",
      commandId: "playlist.import.open"
    }],
    homeSections: [{ id: "other", title: "其他" }]
  }
};
exports.activate = function(ctx) {};
''';

    test('ui.menus 聚合为歌单导入菜单，provides.importers 作为导入来源', () {
      final artifact = V3ArtifactReader.readRequired(importSample);
      final host = _RecordingV3Host(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
        actions: {'playlist.import.open'},
      );
      final service = V3PluginService();
      addTearDown(service.dispose);
      service.initializeForTest(hosts: {artifact.manifest.id: host});

      final menus = service.playlistImportMenus;
      expect(menus, hasLength(1));
      expect(menus.single.pluginId, 'test.import');
      expect(menus.single.pluginName, '导入测试');
      expect(menus.single.title, '从平台歌单导入');
      expect(menus.single.commandId, 'playlist.import.open');

      final importers = service.playlistImportersFor('test.import');
      expect(importers, hasLength(1));
      expect(importers.single.id, 'import.tx');
      expect(importers.single.title, 'QQ音乐');
    });

    test('点击菜单会调用 commandId 对应的 action', () async {
      final artifact = V3ArtifactReader.readRequired(importSample);
      final host = _RecordingV3Host(
        engine: JsEngineService(),
        pluginId: artifact.manifest.id,
        artifact: artifact,
        actions: {'playlist.import.open'},
      );
      final service = V3PluginService();
      addTearDown(service.dispose);
      service.initializeForTest(hosts: {artifact.manifest.id: host});

      await service.invokePlaylistImportMenu('test.import', 'playlist-import');

      expect(host.invoked, ['playlist.import.open:null']);
    });
  });
}

class _RecordingV3Host extends V3PluginHost {
  _RecordingV3Host({
    required super.engine,
    required super.pluginId,
    required super.artifact,
    this.actions = const <String>{},
  });

  @override
  final Set<String> actions;

  final List<String> invoked = <String>[];

  @override
  Future<String?> invokeAction(
    String actionId,
    Map<String, dynamic> input, {
    Map<String, dynamic>? operation,
  }) async {
    invoked.add('$actionId:${input['providerId']}');
    return 'true';
  }
}
