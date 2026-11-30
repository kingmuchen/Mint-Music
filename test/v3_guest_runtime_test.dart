import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/guest_store.dart';
import 'package:mintmusic/features/plugin/data/v3/v3_plugin_host.dart';
import 'package:mintmusic/features/plugin/platform/v2_prelude.dart';

/// 仿照洛雪兼容环境 v3 制品（`洛雪兼容环境-3.0.6-v3.js`）的结构：
/// bootstrap 以 `const GuestLxModule = /* @ceru-self-contained */ async function`
/// 的词法绑定形式存在，并通过 `exports.modules` 暴露模块表。
const String _lxGuestBundle = r'''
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
      extensions: ["js"],
      compatibilityProfile: "lx-desktop@1",
      bootstrap: "guest.lx",
      runtime: "ceru-js@1",
      projectableProtocols: ["music.resolve@1"]
    }]
  }
};
exports.activate = function(ctx) {};

const GuestLxModule = /* @ceru-self-contained */ async function GuestLxModule(ctx) {
  "use strict";
  let initialized = false;
  let handler = null;
  let providers = [];
  ctx.handle(async (method, input) => {
    if (!initialized || !handler) throw new Error("洛雪音源尚未初始化");
    if (method !== "musicUrl") throw new Error("LX 子插件仅用于播放解析");
    const provider = providers.find((p) => p.id === input.source);
    if (!provider || !provider.qualities.includes(String(input.quality))) {
      throw new Error("洛雪音源不支持此平台或音质");
    }
    const result = await handler({
      source: input.source,
      action: "musicUrl",
      info: { type: input.quality, musicInfo: input.musicInfo }
    });
    if (typeof result !== "string" || !/^https?:\/\//i.test(result)) {
      throw new Error("洛雪音源未返回 HTTP 播放地址");
    }
    return result;
  });
  ctx.expose("lx", Object.freeze({
    version: "1.0.0",
    apiVersion: "1.0.0",
    currentScriptInfo: Object.freeze({ ...ctx.scriptInfo }),
    EVENT_NAMES: { request: "request", inited: "inited" },
    on(event, callback) {
      if (event !== "request" || typeof callback !== "function") {
        throw new Error("LX 只支持 request 事件处理器");
      }
      handler = callback;
    },
    async send(event, data) {
      if (event === "inited") {
        if (initialized) return;
        if (!handler || !data || !data.sources) {
          throw new Error("洛雪音源初始化信息不完整");
        }
        providers = Object.entries(data.sources)
          .filter(([id, source]) => ["tx", "wy", "kg", "kw", "mg", "qs"].includes(id)
            && Array.isArray(source.actions) && source.actions.includes("musicUrl"))
          .map(([id, source]) => ({
            id,
            name: String(source.name || id),
            qualities: [...new Set((source.qualitys || []).map(String))],
            protocols: ["music.resolve@1"]
          }));
        if (!providers.length || providers.some((p) => !p.qualities.length)) {
          throw new Error("洛雪音源没有支持的在线平台或音质");
        }
        initialized = true;
        ctx.ready({ providers });
      }
    }
  }));
  return true;
};

const modules = { "guest.lx": GuestLxModule };
exports.modules = modules;
''';

/// 在 Node 里复刻宿主与 Guest realm 的交互：
/// 注入 v2 前导 → 加载 v3 制品 → 用宿主同款表达式取出 bootstrap →
/// 写入固定槽位 → 激活 → 模拟洛雪脚本 send('inited') → 调用 musicUrl handler。
const String _harness = r'''
const fs = require('fs');
const vm = require('vm');

const [preludePath, bundlePath, preparePath, extractPath, activatePath] =
  process.argv.slice(2);
const read = (p) => fs.readFileSync(p, 'utf8');

const prelude = read(preludePath);
const bundle = read(bundlePath);
const prepare = read(preparePath);
const extractExpr = read(extractPath);
const activateExpr = read(activatePath);

const hostCalls = [];
const sandbox = {
  console, setTimeout, clearTimeout, setInterval, clearInterval,
  TextEncoder, TextDecoder, URL, URLSearchParams, Promise, Buffer, process,
  crypto: require('crypto'),
  exports: {}, module: { exports: {} },
  sendMessage: (kind, payload) => {
    if (kind !== 'v2HostCall') return;
    const msg = JSON.parse(payload);
    hostCalls.push(msg);
    const respond = (value) => vm.runInContext(
      `__mintV2HostResult(${JSON.stringify(msg.id)}, true, ${JSON.stringify(value)})`,
      sandbox);
    respond({ ok: true });
  },
};
sandbox.module.exports = sandbox.exports;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);

(async () => {
  vm.runInContext(prelude, sandbox, { filename: 'v2_prelude.js' });
  vm.runInContext(bundle, sandbox, { filename: 'bundle.js' });

  // 1) 宿主同款表达式：优先 exports.modules[entry]，回退全局 GuestLxModule
  const bootstrapSource = vm.runInContext(extractExpr, sandbox);
  if (typeof bootstrapSource !== 'string' || !bootstrapSource) {
    throw new Error('未能从 v3 制品取出 guest.lx bootstrap');
  }

  // 2) 宿主把 bootstrap 写进固定槽位（词法绑定取不到全局属性）
  vm.runInContext(
    'globalThis.__mintGuestBootstrap = ' + bootstrapSource + ';', sandbox);

  // 3) Guest realm 上下文
  vm.runInContext(prepare, sandbox, { filename: 'prepare.js' });
  await vm.runInContext(activateExpr, sandbox);

  const exposed = vm.runInContext(
    'typeof globalThis.lx !== "undefined" && typeof globalThis.lx.send === "function"',
    sandbox);
  if (!exposed) throw new Error('bootstrap 未 expose("lx")');

  const scriptInfo = vm.runInContext(
    'JSON.stringify(globalThis.__ceruContext.scriptInfo || {})', sandbox);

  // 4) 模拟洛雪脚本本体：先 on('request')，再 send('inited')
  vm.runInContext(`
    globalThis.lx.on('request', async (payload) => {
      if (payload.action === 'musicUrl') return 'https://example.com/audio.mp3';
      return '';
    });
  `, sandbox);
  await vm.runInContext(`globalThis.lx.send('inited', {
    sources: {
      tx: { name: 'QQ音乐', actions: ['musicUrl'], qualitys: ['128k', '320k'] },
      wy: { name: '网易云音乐', actions: ['musicUrl'], qualitys: ['128k'] },
      ks: { name: '酷狗音乐', actions: ['search'] }
    }
  })`, sandbox);
  await new Promise((r) => setTimeout(r, 20));

  const readyCall = hostCalls.find((c) => c.method === 'guest.ready');
  if (!readyCall) throw new Error('ctx.ready 未被调用');
  const providers = (readyCall.data && readyCall.data.providers) || [];

  // 5) musicUrl handler 必须能返回播放地址
  const url = await vm.runInContext(
    `__mintV2CallGuest('musicUrl', JSON.stringify({
       source: 'tx', quality: '320k', musicInfo: { songmid: 'x' } }))`,
    sandbox);

  console.log(JSON.stringify({
    ok: true,
    providers: providers.map((p) => p.id),
    providerQualities: providers.map((p) => p.qualities),
    protocols: providers.map((p) => p.protocols),
    url,
    scriptInfo: JSON.parse(scriptInfo),
    hostCalls: hostCalls.map((c) => c.method),
  }));
})().catch((e) => {
  console.error('FAILED:', e && e.stack ? e.stack : e);
  process.exit(1);
});
''';

void main() {
  late Directory dir;

  setUp(() async {
    final node = await Process.run('node', ['--version']);
    if (node.exitCode != 0) {
      markTestSkipped('当前环境没有 node，跳过 JS 契约校验');
    }
    dir = await Directory.systemTemp.createTemp('mintmusic-v3-guest');
  });

  tearDown(() async {
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  Future<Map<String, dynamic>> runGuestRealm() async {
    Future<void> write(String name, String content) async {
      await File('${dir.path}/$name').writeAsString(content);
    }

    await write('prelude.js', V2Prelude.bootstrap());
    await write('bundle.js', _lxGuestBundle);
    await write('prepare.js', V2Prelude.prepareActivation(
      pluginId: 'ceru.lx-environment',
      manifest: const {
        'id': 'ceru.lx-environment',
        'name': '洛雪兼容环境',
        'version': '3.0.6',
      },
      config: const {},
      scriptInfo: const {'id': 'guest-1', 'name': '测试音源', 'version': '1.0.0'},
      guestId: 'guest-1',
    ));
    await write('extract.js', V3PluginHost.bootstrapExtractionExpression('guest.lx'));
    await write('activate.js', GuestStore.bootstrapActivationExpression('guest.lx'));
    await write('harness.js', _harness);

    final result = await Process.run(
      'node',
      [
        '${dir.path}/harness.js',
        '${dir.path}/prelude.js',
        '${dir.path}/bundle.js',
        '${dir.path}/prepare.js',
        '${dir.path}/extract.js',
        '${dir.path}/activate.js',
      ],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final out = result.stdout.toString().trim();
    expect(out, isNotEmpty, reason: result.stderr.toString());
    return jsonDecode(out) as Map<String, dynamic>;
  }

  group('v3 兼容环境 Guest 运行时契约', () {
    test('guest.lx bootstrap 在 Guest realm 里完成 expose/handle/ready', () async {
      final out = await runGuestRealm();

      // ctx.ready 上报的 providers：只保留声明了 musicUrl 的平台
      expect(out['providers'], ['tx', 'wy']);
      expect(out['providerQualities'], [
        ['128k', '320k'],
        ['128k'],
      ]);
      // provider 描述符结构与 v2 ProviderDescriptor 一致（qualities/protocols）
      expect(out['protocols'], [
        ['music.resolve@1'],
        ['music.resolve@1'],
      ]);
      // musicUrl handler 返回播放地址
      expect(out['url'], 'https://example.com/audio.mp3');
      // bootstrap 只通过 guest.ready 与宿主通信
      expect(out['hostCalls'], contains('guest.ready'));
      // ctx.scriptInfo 携带当前洛雪音源信息
      final scriptInfo = out['scriptInfo'] as Map<String, dynamic>;
      expect(scriptInfo['name'], '测试音源');
      expect(scriptInfo['id'], 'guest-1');
    });

    test('bootstrap 取值优先使用 exports.modules，兼容全局 GuestLxModule', () {
      final expr = V3PluginHost.bootstrapExtractionExpression('guest.lx');
      expect(expr, contains("exports.modules[\"guest.lx\"]"));
      expect(expr, contains('GuestLxModule'));
    });

    test('Guest 激活表达式优先使用固定槽位 __mintGuestBootstrap', () {
      final expr = GuestStore.bootstrapActivationExpression('guest.lx');
      expect(expr, contains('__mintGuestBootstrap'));
      expect(expr, contains('exports.modules[\"guest.lx\"]'));
    });

    test('prepareActivation 会注入 scriptInfo 与 guestId', () {
      final source = V2Prelude.prepareActivation(
        pluginId: 'ceru.lx-environment',
        manifest: const {'id': 'ceru.lx-environment'},
        config: const {},
        scriptInfo: const {'name': '测试音源'},
        guestId: 'guest-1',
      );
      expect(source, contains('scriptInfo'));
      expect(source, contains('guestId'));
      expect(source, contains('测试音源'));
      expect(source, contains('guest-1'));
    });
  });
}
