import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/js_literal_parser.dart';
import 'package:mintmusic/features/plugin/data/v2/plugin_artifact_reader.dart';
import 'package:mintmusic/features/plugin/domain/v2/v2_models.dart';

void main() {
  group('JsLiteralParser', () {
    test('parses nested object with quotes, comments and trailing commas', () {
      const src = '''
      {
        // 头部声明
        "id": "ceru.lx-environment",
        manifestVersion: 2,
        name: '洛雪兼容环境',
        engines: { hostApi: "^2.0.0", logicRuntime: "ceru-js@1", },
        permissions: [
          { key: "network", name: "network.request", reason: "含 } 的说明", optional: false, },
        ],
        guestPolicy: { maxDepth: 1, allowNativeCode: false, },
      }
      ''';
      final map = JsLiteralParser.parseObject(src);
      expect(map['id'], 'ceru.lx-environment');
      expect(map['manifestVersion'], 2);
      expect(map['name'], '洛雪兼容环境');
      expect(map['engines']['hostApi'], '^2.0.0');
      expect(map['permissions'][0]['reason'], '含 } 的说明');
      expect(map['guestPolicy']['maxDepth'], 1);
    });
  });

  group('PluginArtifactReader', () {
    const sample = '''
exports.manifest = {
  manifestVersion: 2,
  id: "ceru.lx-environment",
  name: "洛雪兼容环境",
  version: "1.2.3",
  engines: { hostApi: "^2.0.0", logicRuntime: "ceru-js@1" },
  modules: {
    logic: { entry: "logic.main" },
    share: { entry: "share.resolve", guestAdapterId: "lx", guestGlobals: ["lx"] }
  },
  contributes: {
    providers: [
      { id: "wy", name: "网易云音乐", qualities: ["128k","320k"], protocols: ["music.resolve@1"] }
    ],
    guestAdapters: [
      { id: "lx", title: "洛雪插件（LX）", format: "lx", compatibilityProfile: "lx-desktop@1",
        bootstrap: "guest.lx", runtime: "ceru-js@1", projectableProtocols: ["music.resolve@1"] }
    ]
  },
  guestPolicy: { maxDepth: 1, allowedCapabilities: ["network.request"], networkScopeMode: "per-guest-user-approved" }
};
exports.activate = function() {};
''';

    test('reads v2 manifest statically and reports compat environment', () {
      final artifact = PluginArtifactReader.readRequired(sample);
      final manifest = artifact.manifest;
      expect(manifest.isValidV2, isTrue);
      expect(manifest.id, 'ceru.lx-environment');
      expect(manifest.version, '1.2.3');
      expect(manifest.contributes.isCompatEnvironment, isTrue);
      expect(manifest.contributes.providers.single.id, 'wy');
      expect(manifest.contributes.guestAdapters.single.bootstrap, 'guest.lx');
      expect(manifest.guestPolicy.networkScopeMode, 'per-guest-user-approved');
      expect(manifest.modules.share?.guestGlobals, ['lx']);
    });

    test('rejects non-v2 source', () {
      expect(
        () => PluginArtifactReader.readRequired(
            'module.exports = { pluginInfo: {}, sources: {}, musicUrl: function(){} }'),
        throwsA(isA<FormatException>()),
      );
    });

    test('detects raw LX script', () {
      expect(
        PluginArtifactReader.looksLikeLxScript(
            'const { EVENT_NAMES } = globalThis.lx; lx.on("request", fn);'),
        isTrue,
      );
    });

    test('parses the real 洛雪兼容环境 1.2.3 plugin if present', () {
      // 该文件位于用户下载目录，仅在本机开发时存在；CI 上跳过。
      final file = File(r'C:\Users\wujuntao\Downloads\洛雪兼容环境1.2.3 (1).js');
      if (!file.existsSync()) return;
      final artifact = PluginArtifactReader.readRequired(file.readAsStringSync());
      expect(artifact.manifest.id, 'ceru.lx-environment');
      expect(artifact.manifest.version, '1.2.3');
      expect(artifact.manifest.contributes.guestAdapters.single.id, 'lx');
      expect(artifact.manifest.contributes.guestAdapters.single.bootstrap,
          'guest.lx');
      expect(artifact.manifest.contributes.providers.map((p) => p.id),
          containsAll(['tx', 'wy', 'kg', 'kw', 'mg']));
    }, skip: !Platform.isWindows);

    test('parses real 哔哩哔哩音源 playlistSections if present', () {
      final file = File(r'C:\Users\wujuntao\Downloads\plugin.js');
      if (!file.existsSync()) return;
      final artifact = PluginArtifactReader.readRequired(file.readAsStringSync());
      expect(artifact.manifest.id, 'ceru.bilibili');
      expect(
        artifact.manifest.contributes.playlistSections.map((e) => e.title),
        contains('B站收藏夹'),
      );
      final surface = artifact.manifest.modules.surfaces
          .where((s) => s.id == 'bili-library')
          .single;
      expect(surface.entry, 'playlist.personal.render');
    }, skip: !Platform.isWindows);

    test('parses real 网易云账号 playlistSections if present', () {
      final file = File(
        r'D:\软件\下载\CeruMusic-Plugin-Template-main\plugins\v2\ceru.netease-account\plugin.js',
      );
      if (!file.existsSync()) return;
      final artifact = PluginArtifactReader.readRequired(file.readAsStringSync());
      expect(artifact.manifest.id, 'ceru.netease-account');
      expect(
        artifact.manifest.contributes.playlistSections.map((e) => e.title),
        contains('网易云歌单'),
      );
      expect(
        artifact.manifest.contributes.accountItems.single.action,
        'account.summary',
      );
      final surface = artifact.manifest.modules.surfaces
          .where((s) => s.id == 'library')
          .single;
      expect(surface.entry, 'render.library');
    }, skip: !Platform.isWindows);
  });
}
