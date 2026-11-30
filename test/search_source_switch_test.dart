import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/discover/application/search_providers.dart';
import 'package:mintmusic/features/plugin/application/plugin_providers.dart';
import 'package:mintmusic/features/plugin/domain/plugin_types.dart';

const _pluginSources = <SourceInfo>[
  SourceInfo(id: 'wy', name: '网易云音乐'),
  SourceInfo(id: 'tx', name: 'QQ音乐'),
  SourceInfo(id: 'mix', name: '聚合'),
];

void main() {
  test('搜索切换列表只包含插件提供的音源，不再插入「聚合搜索」', () {
    final container = ProviderContainer(
      overrides: [
        pluginInitializedProvider.overrideWith((ref) async {}),
        searchSupportedSourcesProvider.overrideWithValue(_pluginSources),
      ],
    );
    addTearDown(container.dispose);

    final sources = container.read(allAvailableSourcesProvider);
    expect(sources.map((source) => source.id), ['wy', 'tx', 'mix']);
    expect(sources.any((source) => source.id == 'all'), isFalse);
  });
}
