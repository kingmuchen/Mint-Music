import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_plugin_service.dart';
import 'package:mintmusic/features/plugin/domain/v2/v2_models.dart';
import 'package:mintmusic/features/plugin/data/v2/plugin_artifact_reader.dart';
import 'package:mintmusic/features/plugin/data/v2/v2_plugin_host.dart';
import 'package:mintmusic/features/plugin/platform/js_engine_service.dart';
import 'package:mintmusic/features/settings/domain/models/plugin_info.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 同一平台常被多个插件覆盖：「洛雪兼容环境」提供 wy/kg/kw/tx/mg/qs 六个平台，
/// 官方单平台音源只提供 netease/kugou/... 一个。
///
/// 路由时按「最近安装优先」，用户刚装上的官方音源能立刻接管对应平台，
/// 而不必先卸载兼容环境。
String _artifact(String providerId) {
  return '''
exports.manifest = {
  manifestVersion: 2,
  id: 'ceru.$providerId',
  name: '$providerId',
  version: '2.0.0',
  contributes: {
    providers: [{
      id: '$providerId',
      name: '$providerId',
      protocols: ['music.search@1']
    }]
  }
};
''';
}

V2PluginHost _host(String pluginId, String providerId) {
  final artifact = PluginArtifactReader.readRequired(_artifact(providerId));
  return V2PluginHost(
    engine: JsEngineService(),
    pluginId: pluginId,
    artifact: artifact,
  );
}

const String _compatArtifact = '''
exports.manifest = {
  manifestVersion: 2,
  id: 'local.lx-compat',
  name: '洛雪兼容环境',
  version: '1.0.0',
  contributes: {
    providers: [{
      id: 'wy',
      name: '网易云音乐',
      qualities: ['128k', '320k', 'flac', 'hires'],
      protocols: ['music.search@1', 'music.resolve@1']
    }],
    guestAdapters: [{
      id: 'lx',
      title: '洛雪插件（LX）',
      format: 'lx',
      compatibilityProfile: 'lx-desktop@1',
      bootstrap: 'guest.lx',
      runtime: 'ceru-js@1'
    }]
  }
};
''';

PluginInfo _info(String id) => PluginInfo(
      id: id,
      name: id,
      version: '1.0.0',
      author: '',
      installTime: DateTime(2026, 1, 1),
      format: PluginFormat.v2,
      manifestId: id,
    );

void main() {
  group('v2 宿主优先级', () {
    test('最近安装的插件排在前面', () {
      final compat = _host('local.linglan-source', 'wy');
      final official = _host('ceru.netease', 'netease');

      final ordered = V2PluginService.sortHostsByInstallOrder(
        [compat, official],
        [_info('local.linglan-source'), _info('ceru.netease')],
      );

      expect(ordered.map((h) => h.pluginId).toList(),
          ['ceru.netease', 'local.linglan-source']);
    });

    test('安装顺序反过来时结果也反过来', () {
      final compat = _host('local.linglan-source', 'wy');
      final official = _host('ceru.netease', 'netease');

      final ordered = V2PluginService.sortHostsByInstallOrder(
        [compat, official],
        [_info('ceru.netease'), _info('local.linglan-source')],
      );

      expect(ordered.map((h) => h.pluginId).toList(),
          ['local.linglan-source', 'ceru.netease']);
    });

    test('未在安装表中的宿主排在最后', () {
      final known = _host('ceru.netease', 'netease');
      final unknown = _host('ceru.unknown', 'netease');

      final ordered = V2PluginService.sortHostsByInstallOrder(
        [unknown, known],
        [_info('ceru.netease')],
      );

      expect(ordered.map((h) => h.pluginId).toList(),
          ['ceru.netease', 'ceru.unknown']);
    });

    test('平台实现选择覆盖安装顺序，能力选择再覆盖平台选择', () async {
      SharedPreferences.setMockInitialValues({});
      final service = V2PluginService();
      final first = _host('ceru.netease', 'netease');
      final second = _host('local.linglan-source', 'wy');
      service.initializeForTest(
        hosts: [first, second],
        installed: [_info('ceru.netease'), _info('local.linglan-source')],
      );

      expect(service.getV2Provider('wy', null, 'tracks.search')?.pluginId,
          'local.linglan-source');
      await service.selectProviderOwner('wy', 'ceru.netease');
      expect(service.getV2Provider('wy', null, 'tracks.search')?.pluginId,
          'ceru.netease');
      await service.selectCapabilityOwner('wy', 'tracks.search',
          'local.linglan-source');
      expect(service.getV2Provider('wy', null, 'tracks.search')?.pluginId,
          'local.linglan-source');
      expect(service.hostsFor('wy', 'tracks.search').first.pluginId,
          'local.linglan-source');
      service.dispose();
    });

    test('兼容环境音质来自选中 Guest 而不是父 manifest', () async {
      SharedPreferences.setMockInitialValues({});
      final service = V2PluginService();
      final compat = V2PluginHost(
        engine: JsEngineService(),
        pluginId: 'local.lx-compat',
        artifact: PluginArtifactReader.readRequired(_compatArtifact),
      );
      service.initializeForTest(
        hosts: [compat],
        installed: [_info('local.lx-compat')],
        guestInfos: {
          'local.lx-compat': [
            GuestInfo(
              id: 'guest-1',
              adapterId: 'lx',
              name: '念心音源',
              version: '1.0.0',
              state: GuestState.ready,
              selected: true,
              providers: const [
                ProviderDescriptor(
                  id: 'wy',
                  name: '网易云音乐',
                  qualities: ['128k', '320k', 'flac'],
                  protocols: ['music.search@1'],
                ),
              ],
            ),
          ],
        },
      );

      await service.selectProviderOwner('wy', 'local.lx-compat');
      expect(service.qualityHostFor('wy')?.pluginId, 'local.lx-compat');
      expect(service.effectiveQualities('local.lx-compat', 'wy'),
          ['128k', '320k', 'flac']);
      service.dispose();
    });
  });
}
