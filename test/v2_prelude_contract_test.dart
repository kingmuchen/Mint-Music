import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_plugin_service.dart';
import 'package:mintmusic/features/plugin/platform/v2_prelude.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;

  setUp(() async {
    final node = await Process.run('node', ['--version']);
    if (node.exitCode != 0) markTestSkipped('当前环境没有 node，跳过 JS 契约校验');
    dir = await Directory.systemTemp.createTemp('mintmusic-v2-contract');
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

  test('exposes full v2 PluginContext surface with safe fallbacks', () async {
    final out = await runNode('''
globalThis.sendMessage = function () {};
globalThis.__mintLodash = { trim: function (s) { return String(s).trim(); } };
${V2Prelude.bootstrap()}
var ctx = __mintV2MakeCtx({
  manifest: { id: 'test.plugin', name: 'T', version: '1' },
  config: { apiKey: 'secret' }
});
var namespaces = ['plugin','host','app','capabilities','events','config','storage',
  'log','utils','effects','http','request','playback','permissions','ui',
  'lyricConverters','files','library','playlistImporters','actions','providers',
  'guests','invoke','subscribe','account','player','queue','favorites','history',
  'downloads','clipboard','localMusic','settings','window','hotkeys','sharing',
  'rooms','devices','ai','tasks'];
var missing = namespaces.filter(function (k) { return ctx[k] === undefined; });
var methods = {
  'config.get': ['config','get'],
  'config.has': ['config','has'],
  'config.set': ['config','set'],
  'utils.lodash.trim': ['utils','lodash','trim'],
  'guests.list': ['guests','list'],
  'guests.invoke': ['guests','invoke'],
  'providers.register': ['providers','register'],
  'actions.register': ['actions','register'],
  'permissions.query': ['permissions','query'],
  'ui.toast': ['ui','toast'],
  'ui.playlistImport.open': ['ui','playlistImport','open'],
  'app.openSettings': ['app','openSettings'],
  'files.pickDirectory': ['files','pickDirectory'],
  'account.getSession': ['account','getSession'],
  'player.play': ['player','play'],
  'queue.append': ['queue','append'],
  'favorites.add': ['favorites','add'],
  'history.list': ['history','list'],
  'downloads.create': ['downloads','create'],
  'clipboard.writeText': ['clipboard','writeText'],
  'localMusic.scan': ['localMusic','scan'],
  'settings.get': ['settings','get'],
  'window.control': ['window','control'],
  'hotkeys.register': ['hotkeys','register'],
  'sharing.create': ['sharing','create'],
  'rooms.join': ['rooms','join'],
  'devices.list': ['devices','list'],
  'ai.generate': ['ai','generate'],
  'tasks.schedule': ['tasks','schedule']
};
var bad = [];
Object.keys(methods).forEach(function (name) {
  var target = ctx;
  var parts = methods[name];
  for (var i = 0; i < parts.length; i++) {
    if (target === undefined || target === null) { bad.push(name + ':missing'); return; }
    target = target[parts[i]];
  }
  if (typeof target !== 'function') bad.push(name + ':' + typeof target);
});
// 未接入的能力必须返回 rejected Promise，不能是 undefined 调用点。
ctx.player.play().then(function(){
  bad.push('player.play:resolved');
}, function(e){
  if (!/未实现/.test(e.message)) bad.push('player.play:wrong-error');
});
setTimeout(function(){
  console.log(JSON.stringify({ missing: missing, bad: bad }));
}, 10);
''');
    final result = out as Map<String, dynamic>;
    expect(result['missing'], isEmpty, reason: 'v2 ctx 缺少命名空间');
    expect(result['bad'], isEmpty, reason: 'v2 ctx 有非函数成员');
  });

  test('http.request rejects host errors so plugins see a readable reason',
      () async {
    final out = await runNode('''
globalThis.sendMessage = function (type, payload) {
  if (type !== 'v2HostCall') return;
  var call = JSON.parse(payload);
  globalThis.__mintV2HostResult(call.id, true, {
    error: { code: 'PERMISSION_DENIED', message: 'denied' }
  });
};
${V2Prelude.bootstrap()}
globalThis.__mintV2HostResult = __mintV2HostResult;
var ctx = __mintV2MakeCtx({ manifest: { id: 'demo' }, config: {} });
// CeruMusic 的宿主在权限/网络失败时直接抛错，Promise 会 reject。
// 若把错误当成正常响应返回，插件会继续解析空 body：
// JSON.parse('') 在 QuickJS 里抛 "unexpected end of input"。
ctx.http.request({ url: 'https://example.com/search' }).then(function (r) {
  console.log(JSON.stringify({ resolved: true, status: r && r.status }));
}, function (e) {
  console.log(JSON.stringify({
    resolved: false,
    message: e && e.message,
    code: e && e.code
  }));
});
''');
    final result = out as Map<String, dynamic>;
    expect(result['resolved'], isFalse,
        reason: '宿主报错时必须 reject，不能把错误当正常响应返回');
    expect(result['message'], 'denied');
    expect(result['code'], 'PERMISSION_DENIED');
  });

  test('http.request restores ArrayBuffer for binary responseType', () async {
    final out = await runNode('''
globalThis.sendMessage = function (type, payload) {
  if (type !== 'v2HostCall') return;
  var call = JSON.parse(payload);
  globalThis.__mintV2HostResult(call.id, true, {
    status: 206,
    headers: { 'content-range': 'bytes 0-3/8' },
    body: 'AAECAw==',
    bodyEncoding: 'base64'
  });
};
${V2Prelude.bootstrap()}
globalThis.__mintV2HostResult = __mintV2HostResult;
var ctx = __mintV2MakeCtx({ manifest: { id: 'demo' }, config: {} });
ctx.http.request({
  url: 'https://cdn.example/audio',
  responseType: 'arraybuffer',
  headers: { Range: 'bytes=0-3' }
}).then(function (r) {
  console.log(JSON.stringify({
    isArrayBuffer: r.body instanceof ArrayBuffer,
    bytes: Array.from(new Uint8Array(r.body)),
    status: r.status
  }));
});
''');
    final result = out as Map<String, dynamic>;
    expect(result['isArrayBuffer'], isTrue);
    expect(result['bytes'], [0, 1, 2, 3]);
    expect(result['status'], 206);
  });

  test('@ceru/http module normalizes responses before plugin redirect logic',
      () async {
    final out = await runNode('''
globalThis.sendMessage = function (type, payload) {
  if (type !== 'v2HostCall') return;
  var call = JSON.parse(payload);
  globalThis.__mintV2HostResult(call.id, true, {
    status: 302,
    headers: { location: 'https://example.com/next' },
    body: ''
  });
};
${V2Prelude.bootstrap()}
globalThis.__mintV2HostResult = __mintV2HostResult;
var client = __ceruRequire('@ceru/http').create();
client.request('https://example.com/search', {
  headers: { 'x-test': '1' }, body: '', timeoutMs: 1000, operation: {}
}).then(function (r) {
  console.log(JSON.stringify({
    status: r.status,
    location: r.headers.location,
    hasData: r.data !== undefined
  }));
});
''');
    final result = out as Map<String, dynamic>;
    expect(result['status'], 302);
    expect(result['location'], 'https://example.com/next');
    expect(result['hasData'], isTrue);
  });

  test('http get/post results expose headers without changing JSON shape',
      () async {
    final out = await runNode('''
globalThis.sendMessage = function () {};
${V2Prelude.bootstrap()}
var r = __mintV2WrapHttpData({
  status: 302,
  headers: { location: 'https://example.com/redirect' },
  data: { code: 0, data: [{ title: 'song' }] }
});
console.log(JSON.stringify({
  location: r.headers.location,
  status: r.status,
  code: r.code,
  nested: r.data[0].title,
  json: JSON.stringify(r)
}));
''');
    final result = out as Map<String, dynamic>;
    expect(result['location'], 'https://example.com/redirect');
    expect(result['status'], 302);
    expect(result['code'], 0);
    expect(result['nested'], 'song');
    expect(result['json'], '{"code":0,"data":[{"title":"song"}]}');
  });

  test('providers can call operation.signal.throwIfAborted()', () async {
    // 真机崩溃路径：插件每个 provider 开头都调用 throwIfAborted()，
    // 宿主通过 JSON 传进来的 signal 是裸对象，QuickJS 又没有该标准方法。
    final out = await runNode('''
globalThis.sendMessage = function () {};
${V2Prelude.bootstrap()}
var ctx = __mintV2MakeCtx({ manifest: { id: 'demo' }, config: {} });
ctx.providers.register('demo', {
  tracks: {
    search: function (request, operation) {
      operation.signal.throwIfAborted();
      return Promise.resolve({ items: [{ title: request.query }] });
    }
  }
});
var op = { id: 'op-1', deadlineAt: 1, signal: { aborted: false } };
__mintV2InvokeProvider(
  'demo', 'tracks.search',
  JSON.stringify([{ query: '薛之谦', kinds: ['track'], filters: {}, limit: 30 }]),
  JSON.stringify(op)
).then(function (r) {
  console.log(JSON.stringify({ result: r, error: null }));
}, function (e) {
  console.log(JSON.stringify({ result: null, error: e.message || String(e) }));
});
''');
    final result = out as Map<String, dynamic>;
    expect(result['error'], isNull);
    expect((result['result'] as Map<String, dynamic>)['items'], [
      {'title': '薛之谦'}
    ]);
  });

  test('aborted operation signal throws AbortError', () async {
    final out = await runNode('''
globalThis.sendMessage = function () {};
${V2Prelude.bootstrap()}
var op = __mintV2Operation({ signal: { aborted: true, reason: 'cancel' } });
var name = '';
try { op.signal.throwIfAborted(); } catch (e) { name = e.name; }
console.log(JSON.stringify({ name: name, aborted: op.signal.aborted }));
''');
    final result = out as Map<String, dynamic>;
    expect(result['name'], 'AbortError');
    expect(result['aborted'], isTrue);
  });

  test('diagnostics map <eval>:N back to the plugin source line', () async {
    final out = await runNode('''
globalThis.sendMessage = function () {};
${V2Prelude.bootstrap()}
globalThis.__mintV2PluginSource = 'var a = 1;\\nvar b = 2;\\nundefinedFn();\\nvar d = 4;';
var detail = __mintV2ErrorDetail({
  message: 'not a function',
  stack: '    at <anonymous> (<eval>:3)'
});
console.log(JSON.stringify({ detail: detail }));
''');
    final detail = (out as Map<String, dynamic>)['detail'] as String;
    expect(detail, contains('line 3=undefinedFn();'));
  });

  test('config.get() resolves effective flat config', () async {
    final out = await runNode('''
globalThis.sendMessage = function () {};
globalThis.__mintLodash = { trim: function (s) { return String(s).trim(); } };
${V2Prelude.bootstrap()}
var ctx = __mintV2MakeCtx({
  manifest: { id: 'test.plugin', version: '1' },
  config: { apiKey: 'secret', nested: { n: 1 } }
});
Promise.all([
  ctx.config.get(),
  ctx.config.get('apiKey'),
  ctx.config.get('missing', 'fallback'),
  ctx.config.has('apiKey'),
  ctx.config.has('nope')
]).then(function (r) { console.log(JSON.stringify(r)); });
''');
    final result = out as List<dynamic>;
    expect(result[0], {'apiKey': 'secret', 'nested': {'n': 1}});
    expect(result[1], 'secret');
    expect(result[2], 'fallback');
    expect(result[3], isTrue);
    expect(result[4], isFalse);
  });

  test('binary http responses are encoded for the JS ArrayBuffer bridge',
      () async {
    SharedPreferences.setMockInitialValues({});
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.statusCode = 206;
      request.response.headers.add('Content-Range', 'bytes 0-3/8');
      request.response.add(<int>[0, 1, 2, 3]);
      await request.response.close();
    });
    addTearDown(() async {
      await server.close(force: true);
    });

    final service = V2PluginService();
    service.permissionRequester = (_, __, ___) async => true;
    addTearDown(service.dispose);

    final result = await service.handleHostCall(
      'test.plugin',
      'http.request',
      {
        'url': 'http://127.0.0.1:${server.port}/audio',
        'method': 'GET',
        'responseType': 'arraybuffer',
        'headers': {'Range': 'bytes=0-3'},
      },
    ) as Map<String, dynamic>;

    expect(result['status'], 206);
    expect(result['bodyEncoding'], 'base64');
    expect(base64Decode(result['body'] as String), <int>[0, 1, 2, 3]);
    expect((result['headers'] as Map<String, dynamic>)['content-range'],
        'bytes 0-3/8');
  });

  test('local base64 codec matches Node Buffer for CDN range payloads',
      () async {
    // base64 编解码是音频分片/WASM PCM 的热路径，改成定长实现后必须与
    // Node 的 canonical 编码逐字节一致（含 padding、base64url 与空输入）。
    final out = await runNode('''
globalThis.sendMessage = function () {};
${V2Prelude.bootstrap()}
function roundTrip(size) {
  var bytes = new Uint8Array(size);
  for (var i = 0; i < size; i++) bytes[i] = (i * 37 + 11) & 255;
  var encoded = __bytesToBase64Local(bytes);
  var expected = Buffer.from(bytes).toString('base64');
  if (encoded !== expected) return 'encode@' + size;
  var decoded = __mintBase64ToBytesLocal(encoded);
  if (decoded.length !== size) return 'length@' + size;
  for (var j = 0; j < size; j++) {
    if (decoded[j] !== bytes[j]) return 'byte@' + size + ':' + j;
  }
  if (__mintBase64ToArrayBuffer(encoded).byteLength !== size) return 'buffer@' + size;
  return '';
}
var failure = '';
for (var size = 0; size <= 1024 && !failure; size++) failure = roundTrip(size);
var urlSafe = __mintBase64ToBytesLocal('a-_b');
var sample = __bytesToBase64Local(new Uint8Array([251, 255, 190]));
console.log(JSON.stringify({
  failure: failure || null,
  urlSafe: Array.prototype.slice.call(urlSafe),
  sample: sample,
  sampleNode: Buffer.from([251, 255, 190]).toString('base64'),
  empty: __bytesToBase64Local(new Uint8Array(0))
}));
''');
    expect(out['failure'], isNull, reason: out.toString());
    expect(out['urlSafe'], <int>[107, 239, 219]);
    expect(out['sample'], out['sampleNode']);
    expect(out['empty'], '');
  });
}
