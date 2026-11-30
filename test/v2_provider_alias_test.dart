import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/plugin_artifact_reader.dart';
import 'package:mintmusic/features/plugin/data/v2/v2_plugin_host.dart';
import 'package:mintmusic/features/plugin/platform/js_engine_service.dart';

/// 官方 ceru.* 插件用长 provider id（netease/kugou/kuwo/qq/migu/qishui），
/// 宿主统一用短 id（wy/kg/kw/tx/mg/qs）。这里锁定两者的映射规则，
/// 避免「官方插件装上了但一个平台都调不通」。
///
/// 该测试只走静态 manifest 解析 + 注册表回填，不需要 QuickJS 原生库。
String _artifact({
  required String providerId,
  List<String> protocols = const [
    'music.search@1',
    'music.resolve@1',
    'music.lyrics@1',
    'music.charts@1',
    'music.playlists@1',
  ],
}) {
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
      protocols: [${protocols.map((p) => "'$p'").join(', ')}]
    }]
  }
};
''';
}

V2PluginHost _host(
  String code, {
  Map<String, List<String>> registered = const {},
}) {
  final artifact = PluginArtifactReader.readRequired(code);
  final host = V2PluginHost(
    engine: JsEngineService(),
    pluginId: 'test.plugin',
    artifact: artifact,
  );
  registered.forEach((id, methods) {
    host.onRegister('provider', id, {'methods': methods});
  });
  return host;
}

void main() {
  group('v2 provider id 别名', () {
    test('官方长 id 能被解析成宿主短 id', () {
      final host = _host(_artifact(providerId: 'netease'));
      expect(host.resolveProviderId('wy'), 'netease');
      expect(host.supportsProvider('wy', 'tracks.search'), isTrue);
      expect(host.supportsProvider('wy', 'charts.list'), isTrue);
    });

    test('澜音短 id 插件不受影响', () {
      final host = _host(
        _artifact(providerId: 'wy'),
        registered: {
          'wy': ['tracks.search', 'tracks.resolve', 'charts.list'],
        },
      );
      expect(host.resolveProviderId('wy'), 'wy');
      expect(host.supportsProvider('wy', 'tracks.search'), isTrue);
    });

    test('六个平台别名一一对应', () {
      const expected = {
        'wy': 'netease',
        'kg': 'kugou',
        'kw': 'kuwo',
        'tx': 'qq',
        'mg': 'migu',
        'qs': 'qishui',
      };
      expected.forEach((shortId, longId) {
        final host = _host(_artifact(providerId: longId));
        expect(host.resolveProviderId(shortId), longId,
            reason: '$shortId 应解析到 $longId');
      });
    });

    test('插件没提供该平台时返回 null', () {
      final host = _host(_artifact(providerId: 'netease'));
      expect(host.resolveProviderId('kg'), isNull);
      expect(host.supportsProvider('kg', 'tracks.search'), isFalse);
    });

    test('运行时注册优先于 manifest 声明', () {
      final host = _host(
        _artifact(providerId: 'netease'),
        registered: {
          'netease': ['tracks.search'],
        },
      );
      expect(host.resolveProviderId('wy'), 'netease');
    });

    test('运行时方法表存在时，manifest 声明不再放宽支持判断', () {
      // manifest 声明了 music.search@1，但运行时并没有 tracks.suggest，
      // 此时不能判定为「支持」，否则调用会抛 Provider method not found。
      final host = _host(
        _artifact(providerId: 'netease'),
        registered: {
          'netease': ['tracks.search', 'tracks.resolve'],
        },
      );
      expect(host.supportsProvider('wy', 'tracks.search'), isTrue);
      expect(host.supportsProvider('wy', 'tracks.suggest'), isFalse);
      expect(host.supportsProvider('wy', 'tracks.hotSearch'), isFalse);
      expect(host.supportsProvider('wy', 'tracks.artwork'), isFalse);
    });

    test('长 id 归一到平台短 id，避免来源列表重复', () {
      expect(V2PluginHost.canonicalSourceId('netease'), 'wy');
      expect(V2PluginHost.canonicalSourceId('kugou'), 'kg');
      expect(V2PluginHost.canonicalSourceId('kuwo'), 'kw');
      expect(V2PluginHost.canonicalSourceId('qq'), 'tx');
      expect(V2PluginHost.canonicalSourceId('migu'), 'mg');
      expect(V2PluginHost.canonicalSourceId('qishui'), 'qs');
      // 已经是短 id 的保持原样
      expect(V2PluginHost.canonicalSourceId('wy'), 'wy');
      expect(V2PluginHost.canonicalSourceId('wy'), 'wy');
    });
  });
}
