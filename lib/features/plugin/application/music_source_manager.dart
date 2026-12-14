import 'dart:convert';
import '../../player/domain/models/song.dart';
import '../../player/domain/models/lyric_line.dart';
import '../../discover/domain/models/playlist.dart';
import '../../discover/domain/models/leaderboard.dart';
import '../domain/plugin_types.dart';
import '../data/plugin_service.dart';
import '../data/plugin_host.dart';
import '../data/v2/v2_plugin_host.dart';
import 'v2/v2_plugin_service.dart';
import '../data/v3/v3_plugin_host.dart';
import 'v3/v3_plugin_service.dart';
import 'v2/v2_song_adapter.dart';

class _CacheEntry<T> {
  final T data;
  final DateTime timestamp;
  final Duration ttl;

  _CacheEntry(this.data, this.ttl) : timestamp = DateTime.now();

  bool get isValid => DateTime.now().difference(timestamp) < ttl;
}

class MusicSourceManager {
  final PluginService _pluginService;

  final Map<String, _CacheEntry<List<Playlist>>> _hotPlaylistsCache = {};
  final Map<String, _CacheEntry<Playlist?>> _playlistDetailCache = {};
  /// 歌单歌曲数补全请求（同一歌单只发一次，Future 直接复用）。
  final Map<String, Future<int?>> _playlistCountRequests = {};
  final Map<String, _CacheEntry<List<String>>> _searchSuggestionsCache = {};
  final Map<String, _CacheEntry<List<Song>>> _searchPageCache = {};
  final Map<String, _CacheEntry<String?>> _coverCache = {};
  final Map<String, _CacheEntry<Map<String, List<Song>>>> _searchResultsCache =
      {};
  final Map<String, String> _chartTitleCache = {};

  int _suggestRequestId = 0;
  int _searchRequestId = 0;

  static const _hotPlaylistsTTL = Duration(minutes: 5);
  static const _playlistDetailTTL = Duration(minutes: 5);
  static const _searchSuggestionsTTL = Duration(hours: 1);
  static const _searchResultsTTL = Duration(minutes: 5);
  static const _maxConcurrentSources = 5;
  static const _perSourceTimeout = Duration(seconds: 4);

  // Bounded in-memory cache sizes. Old plugin results are cheap individually
  // but unbounded maps grow for the entire app session while browsing.
  static const _maxHotPlaylistsEntries = 24;
  static const _maxPlaylistDetailEntries = 120;
  static const _maxSuggestionEntries = 120;
  static const _maxSearchPageEntries = 120;
  static const _maxCoverEntries = 300;
  static const _maxSearchResultsEntries = 40;
  static const _maxChartTitleEntries = 64;

  /// Dart map literals are insertion ordered; removing and re-inserting a key
  /// moves it to the MRU end, giving every cache below LRU behaviour.
  T? _readLru<T>(Map<String, T> cache, String key) {
    final value = cache[key];
    if (value == null) return null;
    cache.remove(key);
    cache[key] = value;
    return value;
  }

  void _writeLru<T>(
    Map<String, T> cache,
    String key,
    T value,
    int maxEntries,
  ) {
    cache.remove(key);
    cache[key] = value;
    while (cache.length > maxEntries) {
      cache.remove(cache.keys.first);
    }
  }

  _CacheEntry<T>? _cacheEntry<T>(
    Map<String, _CacheEntry<T>> cache,
    String key,
  ) {
    final entry = _readLru(cache, key);
    if (entry == null) return null;
    if (!entry.isValid) {
      cache.remove(key);
      return null;
    }
    return entry;
  }

  void _cacheWrite<T>(
    Map<String, _CacheEntry<T>> cache,
    String key,
    T data,
    Duration ttl, {
    required int maxEntries,
  }) {
    final now = DateTime.now();
    for (final cachedKey in cache.keys.toList()) {
      final entry = cache[cachedKey];
      if (entry == null || now.difference(entry.timestamp) >= entry.ttl) {
        cache.remove(cachedKey);
      }
    }
    _writeLru(cache, key, _CacheEntry<T>(data, ttl), maxEntries);
  }

  void clearSearchCache() {
    _searchPageCache.clear();
    _coverCache.clear();
    _searchResultsCache.clear();
  }

  void clearAllCaches() {
    _hotPlaylistsCache.clear();
    _playlistDetailCache.clear();
    _playlistCountRequests.clear();
    _searchSuggestionsCache.clear();
    _searchPageCache.clear();
    _coverCache.clear();
    _searchResultsCache.clear();
    _chartTitleCache.clear();
  }

  static const Map<String, String> _sourceIdToName = {
    'wy': '网易云音乐',
    'kg': '酷狗音乐',
    'kw': '酷我音乐',
    'tx': 'QQ音乐',
    'mg': '咪咕音乐',
    'qs': '汽水音乐',
    'qsvip': '汽水VIP',
  };

  static const Map<String, String> _sourceNameToId = {
    '网易云音乐': 'wy',
    '酷狗音乐': 'kg',
    '酷我音乐': 'kw',
    'QQ音乐': 'tx',
    '咪咕音乐': 'mg',
    '汽水音乐': 'qs',
    '汽水VIP': 'qsvip',
  };

  bool _isValidAudioUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  /// 判断 URL 是否为酷我不可播放地址（提示音或加密格式）。
  ///
  /// 玉宁熙等 LX 插件走 `nmobi.kuwo.cn` 车机端，正常情况下返回真实音频；
  /// 仅当响应中包含 `kw_promo` 等标记、或返回 `.mflac` / `.mgg` 加密封装
  /// 时才需要丢弃。不再因 host 是 `nmobi.kuwo.cn` 就全盘拒绝，避免误杀
  /// 可用的车机地址。
  bool _isKuwoPromptUrl(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('kw_promo')) return true;
    if (lower.contains('kuwo_promo')) return true;
    if (lower.contains('/promo/')) return true;
    if (lower.contains('permission_prompt')) return true;
    if (lower.contains('trial')) return true;
    final pathWithoutQuery = lower.split('?').first;
    if (pathWithoutQuery.endsWith('.mflac')) return true;
    if (pathWithoutQuery.endsWith('.mgg')) return true;
    return false;
  }

  late final V2PluginService _v2;
  late final V3PluginService _v3;

  MusicSourceManager(this._pluginService) {
    _v2 = _pluginService.v2;
    _v3 = _pluginService.v3;
  }

  void dispose() {}

  List<SourceInfo> getPluginSupportedSources() {
    final sources = <SourceInfo>[];
    final seenIds = <String>{};

    // v2 插件（含互斥停用的已安装插件 + LX 动态上报音源）优先。
    for (final provider in _v2.allProviderDescriptors) {
      if (provider.id.isEmpty || seenIds.contains(provider.id)) continue;
      seenIds.add(provider.id);
      sources.add(SourceInfo(id: provider.id, name: provider.name));
    }

    // v3 插件音源（Flutter 兼容子集，复用 v2 Provider 协议）。
    for (final host in _v3.hosts.values) {
      for (final providerId in host.supportedSources) {
        if (providerId.isEmpty || seenIds.contains(providerId)) continue;
        seenIds.add(providerId);
        sources.add(SourceInfo(id: providerId, name: _v3SourceName(host, providerId)));
      }
    }

    for (final host in _pluginService.enabledPlugins) {
      for (final source in host.sources) {
        String id;
        final knownId = _sourceNameToId[source.name];
        if (knownId != null) {
          id = knownId;
        } else {
          id = source.name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
          if (id.isEmpty) {
            id = 'src_${source.name.hashCode.toRadixString(36)}';
          }
        }

        if (!seenIds.contains(id)) {
          seenIds.add(id);
          sources.add(SourceInfo(id: id, name: source.name));
        }
      }
    }
    return sources;
  }

  List<SourceInfo> getSearchSupportedSources() {
    final sources = <SourceInfo>[];
    final seenIds = <String>{};

    for (final provider in _v2.allProviderDescriptors) {
      if (provider.id.isEmpty || seenIds.contains(provider.id)) continue;
      // 优先用运行时宿主精确判定；无宿主时用 manifest 的 protocol 声明兜底。
      final liveHost = _v2.getV2Provider(provider.id, null, 'tracks.search');
      final supports = liveHost != null ||
          provider.supportsProtocol('music.search@1');
      if (!supports) continue;
      seenIds.add(provider.id);
      sources.add(SourceInfo(id: provider.id, name: provider.name));
    }

    for (final host in _v3.hosts.values) {
      for (final providerId in host.supportedSources) {
        if (seenIds.contains(providerId) ||
            !host.supportsProvider(providerId, 'tracks.search')) {
          continue;
        }
        seenIds.add(providerId);
        sources.add(
          SourceInfo(id: providerId, name: _v3SourceName(host, providerId)),
        );
      }
    }

    for (final host in _pluginService.enabledPlugins) {
      for (final entry in host.sourceActions.entries) {
        final sourceId = entry.key;
        final actions = entry.value;

        if (actions
            .map((action) => action.toLowerCase())
            .any((action) => action == 'musicsearch' || action == 'search')) {
          final sourceName =
              _sourceIdToName[sourceId] ??
              host.sources
                  .firstWhere(
                    (s) => _sourceNameToId[s.name] == sourceId,
                    orElse: () =>
                        PluginSourceInfo(name: sourceId, qualities: []),
                  )
                  .name;

          if (!seenIds.contains(sourceId)) {
            seenIds.add(sourceId);
            sources.add(SourceInfo(id: sourceId, name: sourceName));
          }
        }
      }
    }

    return sources;
  }

  /// 音质列表完全来自插件声明；插件未声明时返回空列表。
  /// CeruMusic 的 `supportedSources[source].qualitys` 也是同样语义。
  /// 插件音源在清单里声明的展示名（设置页「音源选择」卡片保存音质时的 key）。
  ///
  /// 设置页把每源音质按展示名存进 sourceQuality：内置源用中文名，插件源用
  /// 插件清单里声明的名称。`am` 这类插件 id 不在内置映射表里，必须回查插件
  /// 清单，否则读取音质设置时会被当成「未配置」而退回全局音质。
  String? pluginSourceName(String sourceId) {
    for (final source in getPluginSupportedSources()) {
      if (source.id != sourceId) continue;
      if (source.name.isNotEmpty) return source.name;
    }
    return null;
  }

  /// 音质档位顺序，与 CeruMusic SDK 的 quality order 一致。
  static const List<String> qualityOrder = <String>[
    '128k',
    '192k',
    '320k',
    'flac',
    'flac24bit',
    'hires',
    'atmos',
    'master',
    '24bit',
  ];

  /// 请求音质不被支持时的降级选择（对齐 CeruMusic SDK `selectQuality`）：
  /// 优先请求值本身，其次「不高于请求值的最高档」，最后取最低档。
  /// 旧实现直接用 `supported.last`（最高档），用户选 320k 却可能被解析成
  /// hires，既无必要地慢，也会把不支持高品质的音源逼到解码失败。
  String pickSupportedQuality(List<String> supported, String requested) {
    if (supported.isEmpty) return requested;
    if (supported.contains(requested)) return requested;
    final index = qualityOrder.indexOf(requested);
    if (index > 0) {
      for (var i = index - 1; i >= 0; i--) {
        final candidate = qualityOrder[i];
        if (supported.contains(candidate)) return candidate;
      }
    }
    for (final candidate in qualityOrder) {
      if (supported.contains(candidate)) return candidate;
    }
    return supported.first;
  }

  List<String> getSupportedQualitiesForSourceId(String sourceId) {
    final v2Qualities = _getV2Qualities(sourceId);
    if (v2Qualities.isNotEmpty) return v2Qualities;

    // v3 插件同样在清单里声明音质（`provides.providers[].qualities`）。
    // 之前只有 v2 与旧版 LX 宿主有查询分支，v3 音源拿到的音质列表恒为空，
    // 全屏播放页的音质按钮因此整个不显示。
    final v3Qualities = _getV3Qualities(sourceId);
    if (v3Qualities.isNotEmpty) return v3Qualities;

    final host = _findPluginForSource(sourceId);
    if (host == null) return const <String>[];
    final pluginSourceId = _getSourceIdForHost(host, sourceId);
    if (pluginSourceId == null) return const <String>[];

    for (final source in host.sources) {
      final knownId = _sourceNameToId[source.name];
      final effectiveId =
          knownId ??
          source.name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (effectiveId == pluginSourceId) {
        return List<String>.from(source.qualities);
      }
    }
    return const <String>[];
  }

  /// 插件测试：返回指定插件宿主声明的音源与各源音质列表。
  ///
  /// 音源名规范化为标准平台 id（如"酷我音乐"→kw），未声明的源沿用插件
  /// 原名作为 id；音质列表只取插件声明，未声明时为空。
  List<PluginSourceSpec> getHostSourceSpecs(PluginHost host) {
    final specs = <PluginSourceSpec>[];
    final seenIds = <String>{};
    for (final source in host.sources) {
      final knownId = _sourceNameToId[source.name];
      final id = (knownId != null && knownId.isNotEmpty)
          ? knownId
          : source.name.trim();
      if (id.isEmpty || seenIds.contains(id)) continue;
      seenIds.add(id);
      final qualities = List<String>.from(source.qualities);
      specs.add(
        PluginSourceSpec(id: id, name: source.name, qualities: qualities),
      );
    }
    return specs;
  }

  /// 插件测试：优先通过指定插件宿主搜索。
  ///
  /// 与插件启用后的实际播放路径保持一致：插件自己的搜索结果携带完整
  /// LX 元数据（songmid/hash/songId 等），供后续 musicUrl 解析使用；
  /// 宿主不支持搜索或无结果时回退常规搜索（插件优先，再 v2 Provider）。
  Future<List<Song>> searchViaHost(
    PluginHost host,
    String query, {
    required String sourceId,
    int limit = 15,
  }) async {
    if (query.isEmpty) return [];

    final effectiveSourceId = _canonicalSourceId(sourceId);
    final pluginSourceId = _getSourceIdForHost(host, effectiveSourceId);
    // Some LX sources expose a usable search method but omit `musicSearch`
    // from their source action metadata. Keep the method-level check as a
    // compatibility fallback; sources that truly do not support search simply
    // return an empty result and continue to the normal fallback path.
    final canTryPluginSearch =
        pluginSourceId != null &&
        (host.supportsSearch(pluginSourceId) || host.hasMethod('search'));
    if (canTryPluginSearch) {
      try {
        final resultJson = await host.search(
          pluginSourceId,
          query,
          limit: limit,
        );
        if (resultJson != null && resultJson.isNotEmpty) {
          final results = _parsePluginSearchResult(
            resultJson,
            effectiveSourceId,
          );
          if (results.isNotEmpty) return results;
        }
      } catch (e) {
        print('[MusicSourceManager] searchViaHost search失败: $e');
      }

      try {
        final resultJson = await host.searchWithHandler(
          pluginSourceId,
          query,
          limit: limit,
        );
        if (resultJson != null && resultJson.isNotEmpty) {
          final results = _parsePluginSearchResult(
            resultJson,
            effectiveSourceId,
          );
          if (results.isNotEmpty) return results;
        }
      } catch (e) {
        print('[MusicSourceManager] searchViaHost searchWithHandler失败: $e');
      }
    }

    // 内置源已移除：插件自身搜索无结果时，再试 v2 Provider 搜索。
    final v2Results = await _searchViaV2(
      effectiveSourceId,
      query,
      page: 1,
      limit: limit,
    );
    if (v2Results.isNotEmpty) return v2Results;
    return const [];
  }

  /// 通过 v2 Provider 搜索指定音源，供插件测试获取参考曲目元数据。
  Future<List<Song>> searchViaProvider(
    String query, {
    required String sourceId,
    int page = 1,
    int limit = 15,
  }) async {
    if (query.isEmpty) return const [];
    final effectiveSourceId = _canonicalSourceId(sourceId);
    return _searchViaV2(effectiveSourceId, query, page: page, limit: limit);
  }

  PluginHost? _findPluginForSource(String sourceId) {
    final hosts = _findPluginHostsForSource(sourceId);
    return hosts.isEmpty ? null : hosts.first;
  }

  String _canonicalSourceId(String sourceId) {
    final normalized = sourceId.trim().toLowerCase();
    // 内置源已移除；标准平台 ID 仍然直接规范化。
    if (const ['wy', 'kg', 'kw', 'tx', 'mg', 'qs', 'qsvip'].contains(normalized)) {
      return normalized;
    }
    // 官方 ceru.* 插件的长 id（netease/kugou/...）归一到平台短 id。
    final aliased = V2PluginHost.canonicalSourceId(normalized);
    if (aliased != normalized) return aliased;

    for (final entry in _sourceNameToId.entries) {
      if (entry.key.toLowerCase() == normalized || entry.value == normalized) {
        return entry.value;
      }
    }

    for (final host in _pluginService.enabledPlugins) {
      for (final pluginSourceId in host.sourceActions.keys) {
        final pluginId = pluginSourceId.trim().toLowerCase();
        if (pluginId == normalized) return pluginSourceId;
        if (_sourceNameToId[pluginSourceId] == normalized) return normalized;
      }
    }

    return sourceId;
  }

  List<PluginHost> _findPluginHostsForSource(String sourceId) {
    final hosts = <PluginHost>[];
    for (final host in _pluginService.enabledPlugins) {
      if (_getSourceIdForHost(host, sourceId) != null) hosts.add(host);
    }
    return hosts;
  }

  String? _getSourceIdForHost(PluginHost host, String sourceId) {
    print('[MusicSourceManager] _getSourceIdForHost: 查找 sourceId=$sourceId');
    print(
      '[MusicSourceManager] sourceActions keys: ${host.sourceActions.keys.toList()}',
    );

    if (host.sourceActions.containsKey(sourceId)) {
      print('[MusicSourceManager] 直接匹配: $sourceId');
      return sourceId;
    }

    for (final entry in host.sourceActions.entries) {
      final pluginSourceId = entry.key;
      final knownId = _sourceNameToId[pluginSourceId];
      if (knownId == sourceId) {
        print('[MusicSourceManager] 通过名称映射匹配: $pluginSourceId -> $sourceId');
        return pluginSourceId;
      }

      final normalizedName = pluginSourceId.toLowerCase().replaceAll(
        RegExp(r'[^a-z0-9]'),
        '',
      );
      if (normalizedName == sourceId) {
        print(
          '[MusicSourceManager] 通过规范化匹配: $pluginSourceId -> $normalizedName',
        );
        return pluginSourceId;
      }
    }

    for (final source in host.sources) {
      final knownId = _sourceNameToId[source.name];
      if (knownId == sourceId) {
        print('[MusicSourceManager] 通过sources匹配: ${source.name} -> $sourceId');
        return sourceId;
      }
    }

    print('[MusicSourceManager] 未找到匹配');
    return null;
  }

  /// v3 插件在清单里声明的音源名称，缺失时退回 provider id。
  String _v3SourceName(V3PluginHost host, String providerId) {
    for (final decl in host.manifest.providerDecls) {
      if (decl['id']?.toString() != providerId) continue;
      final name = decl['name']?.toString();
      if (name != null && name.isNotEmpty) return name;
    }
    return providerId;
  }

  /// 对指定 source 调用 Provider 方法，返回所有候选插件的原始 JSON。
  ///
  /// 不能拿到第一个「非空字符串」就停：插件可能返回 `{"items":[]}`，
  /// 这时应继续尝试后面的实现，否则先安装的插件会遮蔽真正有数据的插件。
  Future<List<String>> _invokeV2ProviderRawCandidates(
    String sourceId,
    String method,
    List<Object?> args, {
    String? ownerId,
  }) async {
    final candidates = <String>[];

    // 账号歌单详情必须回到同一个插件，否则会丢失登录态。
    if (ownerId != null) {
      try {
        final raw = await _v2.invokeProvider(
          sourceId,
          method,
          args,
          ownerId: ownerId,
        );
        if (raw != null && raw.isNotEmpty) candidates.add(raw);
      } catch (e) {
        print('[MusicSourceManager] v2 $method 失败: $ownerId, $e');
      }
      for (final host in _orderedV3Hosts(sourceId)) {
        if (host.pluginId != ownerId) continue;
        final raws =
            await _invokeV3ProviderCandidates(host, sourceId, method, args);
        if (raws.isNotEmpty) candidates.add(raws.first);
      }
      return candidates;
    }

    for (final host in _v2.hostsFor(sourceId, method)) {
      if (!host.supportsProvider(sourceId, method)) continue;
      try {
        final raw = await host.invokeProvider(sourceId, method, args);
        if (raw != null && raw.isNotEmpty) candidates.add(raw);
      } catch (e) {
        print('[MusicSourceManager] v2 $method 失败: $sourceId, $e');
      }
    }
    // v3 插件复用同一 Provider 协议，v2 无实现时回退到 v3。
    // 用户在设置页选定的平台实现优先，其余按安装顺序兜底。
    for (final host in _orderedV3Hosts(sourceId)) {
      if (!host.supportsProvider(sourceId, method)) continue;
      candidates.addAll(
        await _invokeV3ProviderCandidates(host, sourceId, method, args),
      );
    }
    return candidates;
  }

  /// CeruMusic 的 `tracks.suggest` 传关键词字符串，部分旧插件只认
  /// `{query}` 对象；两种参数都尝试，字符串优先。
  Future<List<String>> _invokeV3ProviderCandidates(
    V3PluginHost host,
    String sourceId,
    String method,
    List<Object?> args,
  ) async {
    final argLists = <List<Object?>>[args];
    if (method == 'tracks.suggest' && args.isNotEmpty && args.first is Map) {
      argLists.insert(0, [(args.first as Map)['query']?.toString() ?? '']);
    }
    final candidates = <String>[];
    for (final argList in argLists) {
      try {
        final raw = await host.invokeProvider(sourceId, method, argList);
        if (raw != null && raw.isNotEmpty) candidates.add(raw);
      } catch (e) {
        print('[MusicSourceManager] v3 $method 失败: $sourceId, $e');
      }
    }
    return candidates;
  }

  /// 对指定 source 调用 Provider 方法（对齐 CeruMusic 的 invokeV2Provider）。
  Future<String?> _invokeV2ProviderForSource(
    String sourceId,
    String method,
    List<Object?> args, {
    String? ownerId,
  }) async {
    final candidates = await _invokeV2ProviderRawCandidates(
      sourceId,
      method,
      args,
      ownerId: ownerId,
    );
    return candidates.isEmpty ? null : candidates.first;
  }

  /// 听歌识曲：按 CeruMusic 走插件 `recognize` action，宿主不直连平台 API。
  Future<dynamic> recognizeWithPlugin(
    String sourceId, {
    required String fingerprint,
    required double duration,
  }) {
    return _invokeSourceActionAny(sourceId, 'recognize', {
      'source': sourceId,
      'fp': fingerprint,
      'duration': duration,
    });
  }

  /// 调用插件注册的 action（热门搜索、搜索建议等）。
  /// v2 没有实现时回退到 v3，两代插件共用同一批 action 名称。
  Future<dynamic> _invokeSourceActionAny(
    String sourceId,
    String action,
    Map<String, dynamic> input,
  ) async {
    final v2Result = await _v2.invokeSourceAction(sourceId, action, input);
    if (v2Result != null) return v2Result;
    // v3 插件可能注册 'search.hot' 或 'action:search.hot' 两种写法。
    final names = <String>[action];
    if (!action.startsWith('action:')) names.add('action:$action');
    for (final host in _v3.hostsFor(sourceId)) {
      final matched = names.where(host.actions.contains).toList();
      if (matched.isEmpty) continue;
      try {
        final raw = await host.invokeAction(matched.first, {
          ...input,
          'source': sourceId,
        });
        if (raw == null || raw.isEmpty) continue;
        // v3 action 返回 JSON 字符串，解析成结构再交给既有解析逻辑。
        try {
          return jsonDecode(raw);
        } catch (_) {
          return raw;
        }
      } catch (e) {
        print('[MusicSourceManager] v3 action $action 失败: $sourceId, $e');
      }
    }
    return null;
  }

  /// 判断 Provider 返回是否真的带数据，而不是一个合法的空分页。
  bool _mapHasPayload(Map<String, dynamic> map) {
    if (map.isEmpty) return false;
    for (final key in ['items', 'list', 'data', 'tags', 'hotWords', 'words']) {
      final value = map[key];
      if (value is List) return value.isNotEmpty;
      if (value is Map) return value.isNotEmpty;
    }
    return true;
  }

  /// 对指定 source 调用 Provider 方法并解析成 Map。
  Future<Map<String, dynamic>?> _invokeV2ProviderMap(
    String sourceId,
    String method,
    List<Object?> args, {
    String? ownerId,
  }) async {
    final raws = await _invokeV2ProviderRawCandidates(
      sourceId,
      method,
      args,
      ownerId: ownerId,
    );
    for (final raw in raws) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic> && _mapHasPayload(decoded)) {
          return decoded;
        }
        // v3 的 tracks.hotSearch / tracks.suggest 直接返回字符串数组。
        if (decoded is List &&
            decoded.isNotEmpty &&
            decoded.every((e) => e is String)) {
          return {'items': decoded};
        }
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 歌单/榜单类请求首次调用偶尔返回空（插件网络冷启动），
  /// 延迟 300ms 再试一次；CeruMusic 的 SDK 内部同样有 2~3 次重试。
  Future<Map<String, dynamic>?> _invokeV2ListMap(
    String sourceId,
    String method,
    List<Object?> args,
  ) async {
    final first = await _invokeV2ProviderMap(sourceId, method, args);
    if (first != null && first.isNotEmpty) return first;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    return _invokeV2ProviderMap(sourceId, method, args);
  }

  /// v3 插件按用户选定的平台实现优先排序，其余按安装顺序兜底。
  List<V3PluginHost> _orderedV3Hosts(String sourceId) {
    final hosts = _v3.hostsFor(sourceId).toList();
    final owner = _v3.providerOwner(sourceId);
    if (owner == null) return hosts;
    hosts.sort((a, b) {
      if (a.pluginId == owner) return -1;
      if (b.pluginId == owner) return 1;
      return 0;
    });
    return hosts;
  }

  /// 通过 v2 Provider 的 `tracks.search` 搜索。
  Future<List<Song>> _searchViaV2(
    String sourceId,
    String query, {
    required int page,
    required int limit,
  }) async {
    final searchRequest = {
      'query': query,
      'kinds': ['track'],
      'filters': <String, dynamic>{},
      if (page > 1) 'cursor': page.toString(),
      'limit': limit,
    };
    for (final host in _v2.hostsFor(sourceId, 'tracks.search')) {
      if (!host.supportsProvider(sourceId, 'tracks.search')) continue;
      try {
        final raw = await host.invokeProvider(
          sourceId,
          'tracks.search',
          [searchRequest],
        );
        final songs = V2SongAdapter.parseSearchPage(raw, sourceId);
        if (songs.isNotEmpty) {
          print('[MusicSourceManager] v2 Provider 搜索成功: $sourceId, ${songs.length} 首');
          return songs;
        }
      } catch (e) {
        print('[MusicSourceManager] v2 Provider 搜索失败: $sourceId, $e');
      }
    }
    // v3 插件复用同一 Provider 协议，v2 无实现时回退到 v3。
    for (final host in _orderedV3Hosts(sourceId)) {
      if (!host.supportsProvider(sourceId, 'tracks.search')) continue;
      try {
        final raw = await host.invokeProvider(
          sourceId,
          'tracks.search',
          [searchRequest],
        );
        final songs = V2SongAdapter.parseSearchPage(raw, sourceId);
        if (songs.isNotEmpty) {
          print('[MusicSourceManager] v3 Provider 搜索成功: $sourceId, ${songs.length} 首');
          return songs;
        }
      } catch (e) {
        print('[MusicSourceManager] v3 Provider 搜索失败: $sourceId, $e');
      }
    }
    return const <Song>[];
  }

  Future<List<Song>> search(
    String query, {
    String sourceId = 'wy',
    int page = 1,
    int limit = 30,
  }) async {
    if (query.isEmpty) return [];

    final effectiveSourceId = _canonicalSourceId(sourceId);
    final cacheKey = '$effectiveSourceId:$query:$page:$limit';
    final cached = _cacheEntry(_searchPageCache, cacheKey);
    if (cached != null) return cached.data;

    // v2 Provider 优先（洛雪兼容环境自身的 search 实现，不依赖 LX 子插件）。
    final v2Results = await _searchViaV2(
      effectiveSourceId,
      query,
      page: page,
      limit: limit,
    );
    if (v2Results.isNotEmpty) {
      _cacheWrite(
        _searchPageCache,
        cacheKey,
        v2Results,
        _searchResultsTTL,
        maxEntries: _maxSearchPageEntries,
      );
      return v2Results;
    }

    final hosts = _findPluginHostsForSource(effectiveSourceId);
    for (final host in hosts) {
      final pluginSourceId = _getSourceIdForHost(host, effectiveSourceId);
      if (pluginSourceId != null) {
        if (host.supportsSearch(pluginSourceId)) {
          try {
            print(
              '[MusicSourceManager] 尝试插件搜索: source=$sourceId, query=$query',
            );
            final resultJson = await host.search(
              pluginSourceId,
              query,
              page: page,
              limit: limit,
            );
            if (resultJson != null && resultJson.isNotEmpty) {
              print(
                '[MusicSourceManager] 插件搜索成功: source=$sourceId, 结果长度=${resultJson.length}',
              );
              final results = _parsePluginSearchResult(
                resultJson,
                effectiveSourceId,
              );
              if (results.isNotEmpty) {
                _cacheWrite(
                  _searchPageCache,
                  cacheKey,
                  results,
                  _searchResultsTTL,
                  maxEntries: _maxSearchPageEntries,
                );
                return results;
              }
            }
          } catch (e) {
            print(
              '[MusicSourceManager] Plugin search failed for $sourceId: $e',
            );
          }

          try {
            final resultJson = await host.searchWithHandler(
              pluginSourceId,
              query,
              page: page,
              limit: limit,
            );
            if (resultJson != null && resultJson.isNotEmpty) {
              print(
                '[MusicSourceManager] 插件searchWithHandler成功: source=$sourceId',
              );
              final results = _parsePluginSearchResult(
                resultJson,
                effectiveSourceId,
              );
              if (results.isNotEmpty) {
                _cacheWrite(
                  _searchPageCache,
                  cacheKey,
                  results,
                  _searchResultsTTL,
                  maxEntries: _maxSearchPageEntries,
                );
                return results;
              }
            }
          } catch (e) {
            print(
              '[MusicSourceManager] Plugin searchWithHandler failed for $sourceId: $e',
            );
          }
        }
      }
    }

    // 已移除内置 Dart 音源：完全走插件（v2 Provider 优先，其次旧版 LX 插件）。
    print('[MusicSourceManager] 没有找到可用的插件搜索源: $sourceId');
    return [];
  }

  Future<Map<String, List<Song>>> aggregateSearch(
    String query, {
    List<String>? sourceIds,
    int page = 1,
    int limit = 20,
  }) async {
    if (query.isEmpty) return {};

    final ids =
        sourceIds ?? getSearchSupportedSources().map((s) => s.id).toList();
    final cacheKey = 'all:${ids.join(",")}:$query:$page:$limit';
    final cached = _cacheEntry(_searchResultsCache, cacheKey);
    if (cached != null) {
      print('[MusicSourceManager] 搜索结果缓存命中: $cacheKey');
      return cached.data;
    }

    final requestId = ++_searchRequestId;

    final results = <String, List<Song>>{};
    final remainingIds = List<String>.from(ids);
    while (remainingIds.isNotEmpty) {
      if (requestId != _searchRequestId) {
        print('[MusicSourceManager] 搜索查询已变更，取消聚合搜索');
        return results;
      }

      final batch = remainingIds.take(_maxConcurrentSources).toList();
      remainingIds.removeRange(0, batch.length);

      final futures = batch.map((id) async {
        try {
          final songs = await search(
            query,
            sourceId: id,
            page: page,
            limit: limit,
          ).timeout(_perSourceTimeout);
          if (requestId == _searchRequestId) {
            results[id] = songs;
          }
        } catch (e) {
          print('[MusicSourceManager] 聚合搜索超时或失败: $id, $e');
          if (requestId == _searchRequestId) {
            results[id] = [];
          }
        }
      });

      await Future.wait(futures);
    }

    _cacheWrite(
      _searchResultsCache,
      cacheKey,
      results,
      _searchResultsTTL,
      maxEntries: _maxSearchResultsEntries,
    );
    return results;
  }

  Future<List<String>> getSearchSuggestions(
    String query, {
    String sourceId = 'wy',
  }) async {
    if (query.isEmpty) return [];

    final cacheKey = '$sourceId:$query';
    final cached = _cacheEntry(_searchSuggestionsCache, cacheKey);
    if (cached != null) {
      print('[MusicSourceManager] 搜索建议缓存命中: $cacheKey');
      return cached.data;
    }

    // CeruMusic：先试插件级 search.tips action（洛雪兼容环境与澜音 v3
    // 都只注册这个 action），v2 没有实现时继续回退到 v3。
    final tips = await _invokeSourceActionAny(
      sourceId,
      'search.tips',
      {'source': sourceId, 'query': query},
    );
    if (tips != null) {
      final suggestions = V2SongAdapter.parseStringList(tips);
      if (suggestions.isNotEmpty) {
        _cacheWrite(
          _searchSuggestionsCache,
          cacheKey,
          suggestions,
          _searchResultsTTL,
          maxEntries: _maxSuggestionEntries,
        );
        return suggestions;
      }
    }

    // 标准协议：tracks.suggest provider。CeruMusic 传关键词字符串，
    // 旧插件可能只认 {query}；两者都会由 _invokeV3ProviderCandidates 尝试。
    final suggestMap = await _invokeV2ProviderMap(sourceId, 'tracks.suggest', [
      query,
    ]) ??
        await _invokeV2ProviderMap(sourceId, 'tracks.suggest', [
          {'query': query},
        ]);
    if (suggestMap != null) {
      final suggestions = V2SongAdapter.parseStringList(suggestMap);
      if (suggestions.isNotEmpty) {
        _cacheWrite(
          _searchSuggestionsCache,
          cacheKey,
          suggestions,
          _searchResultsTTL,
          maxEntries: _maxSuggestionEntries,
        );
        return suggestions;
      }
    }

    final requestId = ++_suggestRequestId;

    final result = await _getSearchSuggestionsInternal(
      query,
      sourceId: sourceId,
      requestId: requestId,
    );
    _cacheWrite(
      _searchSuggestionsCache,
      cacheKey,
      result,
      _searchSuggestionsTTL,
      maxEntries: _maxSuggestionEntries,
    );
    return result;
  }

  Future<List<String>> _getSearchSuggestionsInternal(
    String query, {
    String sourceId = 'wy',
    int requestId = 0,
  }) async {
    if (sourceId == 'all') {
      final suggestions = <String>[];
      final seen = <String>{};

      void addSuggestion(String item) {
        final normalized = item.trim();
        if (normalized.isEmpty || seen.contains(normalized)) return;
        seen.add(normalized);
        suggestions.add(normalized);
      }

      final sources = getSearchSupportedSources()
          .where((s) => s.id != 'all')
          .toList();
      final futures = sources.map((source) async {
        if (requestId != _suggestRequestId) return;
        try {
          final sourceSuggestions = await _getSearchSuggestionsForSource(
            query,
            sourceId: source.id,
          );
          if (requestId != _suggestRequestId) return;
          for (final item in sourceSuggestions) {
            addSuggestion(item);
            if (suggestions.length >= 10) return;
          }
        } catch (_) {}
      });

      await Future.wait(futures);

      if (suggestions.isEmpty && requestId == _suggestRequestId) {
        try {
          final aggregated = await aggregateSearch(query, limit: 5);
          for (final songs in aggregated.values) {
            for (final song in songs) {
              addSuggestion('${song.title} - ${song.artist}');
              if (suggestions.length >= 10) break;
            }
            if (suggestions.length >= 10) break;
          }
        } catch (_) {}
      }

      return suggestions;
    }

    return _getSearchSuggestionsForSource(query, sourceId: sourceId);
  }

  Future<List<String>> _getSearchSuggestionsForSource(
    String query, {
    String sourceId = 'wy',
  }) async {
    final effectiveSourceId = _canonicalSourceId(sourceId);
    // 聚合模式会逐源进入这里，每个源都要按 CeruMusic 契约先试 search.tips。
    final tips = await _invokeSourceActionAny(
      effectiveSourceId,
      'search.tips',
      {'source': effectiveSourceId, 'query': query},
    );
    if (tips != null) {
      final suggestions = V2SongAdapter.parseStringList(tips);
      if (suggestions.isNotEmpty) return suggestions;
    }

    final hosts = _findPluginHostsForSource(effectiveSourceId);
    for (final host in hosts) {
      final pluginSourceId =
          _getSourceIdForHost(host, effectiveSourceId) ?? effectiveSourceId;
      try {
        final hasMethod = host.hasMethod('search');
        if (hasMethod) {
          final result = await host.search(
            pluginSourceId,
            query,
            page: 1,
            limit: 8,
          );
          if (result != null) {
            final songs = _parsePluginSearchResult(result, effectiveSourceId);
            final suggestions = songs
                .map((s) => '${s.title} - ${s.artist}')
                .where((s) => s.trim().isNotEmpty)
                .toList();
            if (suggestions.isNotEmpty) return suggestions;
          }
        }
      } catch (_) {}

      try {
        final result = await host.searchWithHandler(
          pluginSourceId,
          query,
          page: 1,
          limit: 8,
        );
        if (result != null && result.isNotEmpty) {
          final songs = _parsePluginSearchResult(result, effectiveSourceId);
          final suggestions = songs
              .map((s) => '${s.title} - ${s.artist}')
              .where((s) => s.trim().isNotEmpty)
              .toList();
          if (suggestions.isNotEmpty) return suggestions;
        }
      } catch (_) {}
    }

    // 内置源已移除；v2 search.tips 已在 getSearchSuggestions 里优先尝试。
    return [];
  }

  Future<List<String>> getHotSearchTags({String sourceId = 'wy'}) async {
    final v2Hot = await _invokeSourceActionAny(sourceId, 'search.hot', {});
    if (v2Hot != null) {
      final tags = V2SongAdapter.parseStringList(v2Hot);
      if (tags.isNotEmpty) return tags;
    }
    // v2 标准协议：tracks.hotSearch provider。
    final hotMap = await _invokeV2ProviderMap(sourceId, 'tracks.hotSearch', []);
    if (hotMap != null) {
      final tags = V2SongAdapter.parseStringList(hotMap);
      if (tags.isNotEmpty) return tags;
    }
    // 插件 search.hot 无结果时返回空，让 UI 反映真实状态。
    return const <String>[];
  }

  List<Song> _parsePluginSearchResult(String resultJson, String sourceId) {
    try {
      var decoded = jsonDecode(resultJson);

      if (decoded is String) {
        try {
          decoded = jsonDecode(decoded);
        } catch (_) {}
      }

      List<dynamic> findItems(dynamic value, int depth) {
        if (depth > 4 || value == null) return const [];
        if (value is String) {
          try {
            return findItems(jsonDecode(value), depth + 1);
          } catch (_) {
            return const [];
          }
        }
        if (value is List) return value;
        if (value is! Map) return const [];

        // Different LX/CeruMusic adapters wrap the same list under different
        // names. Read the common envelopes before treating the result as
        // unsupported. `list` remains first because it is the canonical form.
        for (final key in const [
          'list',
          'songs',
          'items',
          'records',
          'data',
          'result',
          'body',
        ]) {
          final nested = findItems(value[key], depth + 1);
          if (nested.isNotEmpty) return nested;
        }
        return const [];
      }

      final items = findItems(decoded, 0)
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      if (items.isNotEmpty) {
        return items.map((item) => _musicInfoToSong(item, sourceId)).toList();
      }

      print('[MusicSourceManager] 无法识别的搜索结果格式: ${decoded.runtimeType}');
      return [];
    } catch (e) {
      print('[MusicSourceManager] Failed to parse plugin search result: $e');
      return [];
    }
  }

  Song _musicInfoToSong(Map<String, dynamic> info, String sourceId) {
    String? songId;
    final pluginSongId = info['songId'] ?? info['songid'];
    if (info['songmid'] != null) {
      songId = info['songmid'].toString();
    } else if (info['hash'] != null) {
      songId = info['hash'].toString();
    } else if (info['id'] != null) {
      songId = info['id'].toString();
    } else if (info['songId'] != null) {
      songId = info['songId'].toString();
    }

    String? artist;
    if (info['singer'] != null) {
      artist = info['singer'].toString();
    } else if (info['artist'] != null) {
      if (info['artist'] is List) {
        artist = (info['artist'] as List).map((e) => e.toString()).join('/');
      } else {
        artist = info['artist'].toString();
      }
    } else if (info['artists'] != null) {
      if (info['artists'] is List) {
        artist = (info['artists'] as List)
            .map((e) {
              if (e is Map) return e['name']?.toString() ?? e.toString();
              return e.toString();
            })
            .join('/');
      } else {
        artist = info['artists'].toString();
      }
    }

    String? album;
    if (info['albumName'] != null) {
      album = info['albumName'].toString();
    } else if (info['album'] != null) {
      if (info['album'] is Map) {
        album = info['album']['name']?.toString();
      } else {
        album = info['album'].toString();
      }
    } else if (info['album_name'] != null) {
      album = info['album_name'].toString();
    }

    String? coverUrl;
    if (info['picUrl'] != null) {
      coverUrl = info['picUrl'].toString();
    } else if (info['pic'] != null) {
      coverUrl = info['pic'].toString();
    } else if (info['cover'] != null) {
      coverUrl = info['cover'].toString();
    } else if (info['img'] != null) {
      coverUrl = info['img'].toString();
    } else if (info['albumImg'] != null) {
      coverUrl = info['albumImg'].toString();
    } else if (info['album'] != null && info['album'] is Map) {
      final album = info['album'] as Map;
      if (album['picUrl'] != null) {
        coverUrl = album['picUrl'].toString();
      } else if (album['pic'] != null) {
        coverUrl = album['pic'].toString();
      }
    } else if (info['al'] != null && info['al'] is Map) {
      final al = info['al'] as Map;
      if (al['picUrl'] != null) {
        coverUrl = al['picUrl'].toString();
      }
    } else if (info['pic_id'] != null) {
      final picId = info['pic_id'].toString();
      if (sourceId == 'wy') {
        coverUrl = 'https://p3.music.126.net/$picId/${picId}_300x300.jpg';
      }
    } else if (info['img3'] != null) {
      coverUrl = info['img3'].toString();
      if (!coverUrl.startsWith('http')) {
        coverUrl = 'http://d.musicapp.migu.cn$coverUrl';
      }
    } else if (info['img2'] != null) {
      coverUrl = info['img2'].toString();
      if (!coverUrl.startsWith('http')) {
        coverUrl = 'http://d.musicapp.migu.cn$coverUrl';
      }
    } else if (info['img1'] != null) {
      coverUrl = info['img1'].toString();
      if (!coverUrl.startsWith('http')) {
        coverUrl = 'http://d.musicapp.migu.cn$coverUrl';
      }
    } else if (info['songmid'] != null && sourceId == 'kw') {
      final songmid = info['songmid'].toString();
      coverUrl =
          'http://artistpicserver.kuwo.cn/pic.web?corp=kuwo&type=rid_pic&pictype=500&size=500&rid=$songmid';
    }

    String? title;
    if (info['name'] != null) {
      title = info['name'].toString();
    } else if (info['songname'] != null) {
      title = info['songname'].toString();
    } else if (info['title'] != null) {
      title = info['title'].toString();
    } else if (info['songName'] != null) {
      title = info['songName'].toString();
    }

    final lxMeta = Map<String, dynamic>.from(info);
    lxMeta.addAll({
      'songmid': info['songmid']?.toString() ?? songId,
      'songId': pluginSongId,
      'songid': pluginSongId,
      'hash': info['hash']?.toString(),
      'albumName': album ?? '',
      'img': coverUrl,
      'name': title ?? '',
      'singer': artist ?? '',
      'source': sourceId,
    });

    return Song(
      id: songId ?? '${DateTime.now().millisecondsSinceEpoch}',
      title: title ?? '未知歌曲',
      artist: artist ?? '未知艺术家',
      album: album ?? '',
      coverUrl: coverUrl,
      source: sourceId,
      lyricUrl: sourceId == 'tx' ? pluginSongId?.toString() : null,
      duration: info['duration'] != null
          ? _parseDurationSeconds(info['duration'])
          : 0,
      hash: info['hash']?.toString(),
      lx: lxMeta,
    );
  }

  int _parseDurationSeconds(dynamic value) {
    if (value == null) return 0;
    if (value is num) return value.round();
    final text = value.toString();
    final direct = int.tryParse(text);
    if (direct != null) return direct;
    final parts = text.split(':').map((e) => int.tryParse(e) ?? 0).toList();
    if (parts.length == 2) return parts[0] * 60 + parts[1];
    if (parts.length == 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
    return 0;
  }

  Future<List<Song>> resolveSongUrls(List<Song> songs) async {
    // Remote LX URLs are short-lived and some plugins use one JS request
    // context. Keep explicit eager resolution sequential; normal playback
    // resolves only the current song.
    final resolved = <Song>[];
    for (final song in songs) {
      if (song.source == null ||
          song.source == 'local' ||
          song.sourceUrl != null) {
        resolved.add(song);
        continue;
      }

      try {
        final result = await getMusicUrlResult(song);
        resolved.add(
          result == null
              ? song.copyWith(sourceUrl: '')
              : _applyMusicUrlResult(song, result),
        );
      } catch (_) {
        resolved.add(song.copyWith(sourceUrl: ''));
      }
    }
    return resolved;
  }

  Future<Song> resolveSingleSongUrl(
    Song song, {
    Set<String> excludedUrls = const <String>{},
  }) async {
    if (song.source == null || song.source == 'local') return song;
    final result = await getMusicUrlResult(song, excludedUrls: excludedUrls);
    if (result != null && result.url.isNotEmpty) {
      return _applyMusicUrlResult(song, result);
    }
    return song;
  }

  Song _applyMusicUrlResult(Song song, PluginMusicUrlResult result) {
    return song.copyWith(
      sourceUrl: result.url,
      sourceHeaders: result.headers.isEmpty ? null : result.headers,
      sourceQuality: result.quality.isEmpty ? null : result.quality,
      clearSourceHeaders: result.headers.isEmpty,
      clearSourceQuality: result.quality.isEmpty,
    );
  }

  List<String> _qualityFallbackChain(
    String requested, {
    List<String>? supported,
  }) {
    const order = <String>[
      '128k',
      '192k',
      '320k',
      'flac',
      'flac24bit',
      'hires',
      'atmos',
      'master',
      '24bit',
    ];
    final allowed = supported == null || supported.isEmpty
        ? order.toSet()
        : supported.toSet();
    final result = <String>[];

    void add(String value) {
      if (allowed.contains(value) && !result.contains(value)) {
        result.add(value);
      }
    }

    add(requested);
    final index = order.indexOf(requested);
    if (index >= 0) {
      for (var i = index - 1; i >= 0; i--) {
        add(order[i]);
      }
    }
    if (index < 0) {
      add('320k');
      add('128k');
    }
    return result.isEmpty ? <String>[requested] : result;
  }

  List<String> _getPluginQualities(PluginHost host, String sourceId) {
    for (final source in host.sources) {
      final knownId = _sourceNameToId[source.name];
      final effectiveId =
          knownId ??
          source.name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (effectiveId == sourceId && source.qualities.isNotEmpty) {
        return source.qualities;
      }
    }
    return const <String>[];
  }

  Future<List<String>> getMusicUrlCandidates(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
  }) async {
    final results = await getMusicUrlResultCandidates(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
    );
    return results.map((result) => result.url).toList();
  }

  /// 解析一首歌在指定音质下的播放链接候选（与真实播放完全一致的路径）。
  ///
  /// 播放链接与搜索等元数据均由插件提供。
  /// [pluginHosts] 供插件测试传入被测宿主（隔离或共享），缺省时使用当前
  /// 已启用的插件宿主，保证测试结果与实际播放一致。
  Future<List<PluginMusicUrlResult>> getMusicUrlResultCandidates(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
    bool includeQualityFallbacks = false,
    List<PluginHost>? pluginHosts,
  }) async {
    final sourceId = song.source;
    if (sourceId == null) return const <PluginMusicUrlResult>[];

    final musicInfo = _buildPluginMusicInfo(song, sourceId);
    final results = <PluginMusicUrlResult>[];

    // An enabled LX plugin is the authoritative resolver because it receives
    // the provider-specific song metadata and requested quality. In
    // particular, Kuwo's legacy endpoint can return HTTP 200 for its
    // free-listening permission prompt instead of the requested song.
    final hosts = pluginHosts ?? _findPluginHostsForSource(sourceId);
    for (final host in hosts) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId == null) continue;

      final qualities = includeQualityFallbacks
          ? _qualityFallbackChain(
              quality,
              supported: _getPluginQualities(host, pluginSourceId),
            )
          : <String>[quality];
      for (final candidateQuality in qualities) {
        try {
          final result = await host.getMusicUrlResult(
            pluginSourceId,
            musicInfo,
            candidateQuality,
          );
          final url = result.url.trim();
          final normalized = PluginMusicUrlResult(
            url: url,
            quality: result.quality.isEmpty ? candidateQuality : result.quality,
            headers: result.headers,
          );
          print(
            '[MusicSourceManager] LX URL candidate: source=$sourceId '
            'requested=$quality quality=$candidateQuality '
            'resolved=${normalized.quality} host=${_urlHost(url)}',
          );
          // 拒绝酷我提示音 / 加密格式 URL
          if (sourceId == 'kw' && _isKuwoPromptUrl(url)) {
            print('[MusicSourceManager] 拒绝酷我无效 URL: $url');
            continue;
          }
          if (url.isNotEmpty &&
              _isValidAudioUrl(url) &&
              !excludedUrls.contains(url) &&
              !results.any((item) => item.url == url)) {
            results.add(normalized);
          }
        } catch (e) {
          print(
            '[MusicSourceManager] LX URL failed: '
            'source=$sourceId quality=$candidateQuality error=$e',
          );
        }
      }
    }

    // v2/v3 Provider: tracks.resolve（洛雪兼容环境会把请求转交选中的 LX Guest）。
    final v2Qualities = includeQualityFallbacks
        ? _qualityFallbackChain(quality, supported: _getV2Qualities(sourceId))
        : <String>[quality];
    // 两代运行时协议一致，v3 插件的 resolve 同样是 (resource, quality)。
    final resolvers = <(String, Future<String?> Function(List<Object?>))>[];
    for (final host in _v2.hostsFor(sourceId, 'tracks.resolve')) {
      if (!host.supportsProvider(sourceId, 'tracks.resolve')) continue;
      resolvers.add((
        host.pluginId,
        (args) => host.invokeProvider(sourceId, 'tracks.resolve', args),
      ));
    }
    for (final host in _v3.hostsFor(sourceId)) {
      if (!host.supportsProvider(sourceId, 'tracks.resolve')) continue;
      resolvers.add((
        host.pluginId,
        (args) => _v3.invokeProviderForPlugin(
          host.pluginId,
          sourceId,
          'tracks.resolve',
          args,
        ),
      ));
    }
    final resolveStopwatch = Stopwatch()..start();
    print('[MusicSourceManager] resolve 开始: source=$sourceId '
        'quality=$quality resolvers=${resolvers.length}');
    for (final resolver in resolvers) {
      for (final candidateQuality in v2Qualities) {
        try {
          final raw = await resolver.$2(
            V2SongAdapter.buildResolveArgs(song, candidateQuality),
          );
          print('[MusicSourceManager] resolve 返回: source=$sourceId '
              'plugin=${resolver.$1} quality=$candidateQuality '
              'elapsed=${resolveStopwatch.elapsedMilliseconds}ms '
              'raw=${raw?.substring(0, raw.length > 240 ? 240 : raw.length)}');
          final resolved =
              V2SongAdapter.toMusicUrlResult(raw, candidateQuality);
          if (resolved == null) continue;
          final url = resolved.url.trim();
          if (sourceId == 'kw' && _isKuwoPromptUrl(url)) continue;
          if (url.isNotEmpty &&
              _isValidAudioUrl(url) &&
              !excludedUrls.contains(url) &&
              !results.any((item) => item.url == url)) {
            results.add(resolved);
          }
        } catch (e) {
          print('[MusicSourceManager] resolve 失败: '
              'source=$sourceId plugin=${resolver.$1} '
              'quality=$candidateQuality error=$e');
        }
      }
    }

    return results;
  }

  /// 该 source 是否由插件提供解析能力。
  ///
  /// 插件式音源（例如 Apple Music）需要先下载并整理音频分片再返回本地
  /// URL，比常规 CDN 直链慢得多，播放控制器据此放宽 URL 解析超时。
  bool hasResolvePlugin(String sourceId) {
    if (_v2.hostsFor(sourceId, 'tracks.resolve').any(
          (host) => host.supportsProvider(sourceId, 'tracks.resolve'),
        )) {
      return true;
    }
    return _v3.hostsFor(sourceId).any(
          (host) => host.supportsProvider(sourceId, 'tracks.resolve'),
        );
  }

  List<String> _getV2Qualities(String sourceId) {
    // CeruMusic 只展示当前 playback 实现声明的音质；兼容环境会用选中
    // Guest 上报的 qualities 覆盖父 manifest，不能对多个插件取并集。
    final host = _v2.qualityHostFor(sourceId);
    if (host == null) return const <String>[];
    return _v2.effectiveQualities(host.pluginId, sourceId);
  }

  /// v3 插件清单声明的音质列表（`provides.providers[].qualities`）。
  ///
  /// 按用户选定的平台实现优先排序，与实际解析地址的插件保持一致；取第一个
  /// 声明了音质的实现，不对多个插件取并集（与 CeruMusic 语义相同）。
  List<String> _getV3Qualities(String sourceId) {
    for (final host in _orderedV3Hosts(sourceId)) {
      // 兼容环境的父清单列的是「可能支持」的音质；选中洛雪 Guest 后必须
      // 改用 Guest 上报的音质（例如念心音源只有 128k/320k/flac）。
      final qualities = _v3.effectiveQualities(host.pluginId, sourceId);
      if (qualities.isNotEmpty) return qualities;
    }
    return const <String>[];
  }

  /// Quality order used after the current quality is rejected by the real
  /// audio player. The initial URL lookup intentionally does not use this.
  List<String> getMusicQualityFallbacks(Song song, String requested) {
    final sourceId = song.source;
    if (sourceId == null || sourceId == 'local') return <String>[requested];

    final host = _findPluginForSource(sourceId);
    final pluginSourceId = host == null
        ? null
        : _getSourceIdForHost(host, sourceId);
    final supported = host == null || pluginSourceId == null
        ? _getV3Qualities(sourceId)
        : _getPluginQualities(host, pluginSourceId);
    return _qualityFallbackChain(requested, supported: supported);
  }

  String _urlHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return 'invalid';
    return uri.host;
  }

  Future<PluginMusicUrlResult?> getMusicUrlResult(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
  }) async {
    final candidates = await getMusicUrlResultCandidates(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
    );
    return candidates.isEmpty ? null : candidates.first;
  }

  Future<String?> getMusicUrl(
    Song song, {
    String quality = '320k',
    Set<String> excludedUrls = const <String>{},
  }) async {
    final candidates = await getMusicUrlCandidates(
      song,
      quality: quality,
      excludedUrls: excludedUrls,
    );
    return candidates.isEmpty ? null : candidates.first;
  }

  String _stripSourcePrefix(String songId, String sourceId) {
    final prefix = '${sourceId}_';
    if (songId.startsWith(prefix)) {
      return songId.substring(prefix.length);
    }
    return songId;
  }

  MusicInfoForPlugin _buildPluginMusicInfo(Song song, String sourceId) {
    final cleanId = _stripSourcePrefix(song.id, sourceId);
    final lx = song.lx ?? const <String, dynamic>{};

    dynamic read(List<String> keys) {
      for (final key in keys) {
        final value = lx[key];
        if (value != null && value.toString().isNotEmpty) return value;
      }
      return null;
    }

    String? readString(List<String> keys) {
      final value = read(keys);
      return value == null ? null : value.toString();
    }

    Map<String, dynamic>? readMap(String key) {
      final value = lx[key];
      return value is Map ? Map<String, dynamic>.from(value) : null;
    }

    List<dynamic>? readList(String key) {
      final value = lx[key];
      return value is List ? List<dynamic>.from(value) : null;
    }

    final songId =
        read(['songId', 'songid', 'copyrightId']) ??
        (sourceId == 'tx' ? song.lyricUrl : null);
    final songmid = readString(['songmid', 'mid']) ?? cleanId;
    final interval = readString(['interval']) ?? _formatInterval(song.duration);

    return MusicInfoForPlugin(
      songmid: songmid,
      songId: songId,
      hash: readString(['hash']) ?? song.hash ?? cleanId,
      name: readString(['name', 'songName', 'title']) ?? song.title,
      singer: readString(['singer', 'artist']) ?? song.artist,
      albumName: readString(['albumName', 'album_name']) ?? song.album,
      albumId: read(['albumId', 'albumid']),
      albumMid: read(['albumMid', 'albummid']),
      strMediaMid: read(['strMediaMid']),
      copyrightId: read(['copyrightId']),
      source: sourceId,
      interval: interval,
      img: readString(['img', 'pic', 'picUrl', 'cover']) ?? song.coverUrl,
      lrc: song.lrc,
      lrcUrl: readString(['lrcUrl']),
      mrcUrl: readString(['mrcUrl']),
      trcUrl: readString(['trcUrl']),
      types: readList('types'),
      typeMap: readMap('_types'),
      typeUrl: readMap('typeUrl') ?? <String, dynamic>{},
    );
  }

  String _formatInterval(int durationSeconds) {
    if (durationSeconds <= 0) return '';
    final minutes = durationSeconds ~/ 60;
    final seconds = durationSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  Future<String?> getLyric(Song song) async {
    final sourceId = song.source;
    if (sourceId == null) {
      print('[MusicSourceManager] getLyric: source is null');
      return null;
    }

    print(
      '[MusicSourceManager] getLyric: source=$sourceId, songId=${song.id}, title=${song.title}',
    );

    // 插件歌词：v2/v3 Provider tracks.lyrics（兼容环境自身的歌词实现）。
    try {
      final raw = await _invokeV2ProviderForSource(sourceId, 'tracks.lyrics', [
        V2SongAdapter.buildLyricTrackRef(song, sourceId: sourceId),
      ]);
      final result = V2SongAdapter.parseLyrics(raw);
      if (result != null && _hasLyric(result)) {
        return result.lrc ?? result.crlyric;
      }
    } catch (e) {
      print('[MusicSourceManager] getLyric 插件失败: $sourceId, $e');
    }

    // 对齐 CeruMusic：插件优先（旧版 LX 插件）
    final host = _findPluginForSource(sourceId);
    if (host != null) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        final musicInfo = _buildPluginMusicInfo(song, sourceId);
        try {
          print('[MusicSourceManager] getLyric: calling plugin getLyric');
          final result = await host.getLyric(pluginSourceId, musicInfo);
          print(
            '[MusicSourceManager] getLyric: plugin result: ${result != null ? "has ${result.length} chars" : "null"}',
          );
          if (result != null && result.isNotEmpty) {
            return result;
          }
        } catch (e) {
          print('[MusicSourceManager] getLyric: plugin error: $e');
        }
      }
    }

    print('[MusicSourceManager] getLyric: 插件均无歌词，source=$sourceId');
    return null;
  }

  /// 歌词完全由插件提供（v2/v3 Provider 优先，其次旧版 LX 插件）。
  /// 无可用插件或插件失败时返回 null，由 UI 显示「暂无歌词」。
  Future<LyricResult?> getLyricResult(Song song) async {
    final sourceId = song.source;
    if (sourceId == null) return null;

    // 插件歌词接口偶尔会长时间挂着，给固定超时避免拖住播放器。
    final result = await _ignoreLyricError(
      _fetchLyricFromPlugins(song).timeout(
        const Duration(seconds: 10),
        onTimeout: () => null,
      ),
      sourceId,
      '插件',
    );
    if (result != null && _hasLyric(result)) return result;
    return null;
  }

  /// 插件侧的歌词：v2/v3 Provider `tracks.lyrics` 优先，其次旧插件 getLyricResult。
  Future<LyricResult?> _fetchLyricFromPlugins(Song song) async {
    final sourceId = song.source;
    if (sourceId == null) return null;

    // v2/v3 Provider: tracks.lyrics（兼容环境自身的歌词实现）。
    try {
      final raw = await _invokeV2ProviderForSource(sourceId, 'tracks.lyrics', [
        V2SongAdapter.buildLyricTrackRef(song, sourceId: sourceId),
      ]);
      final result = V2SongAdapter.parseLyrics(raw);
      if (result != null && _hasLyric(result)) return result;
    } catch (e) {
      print('[MusicSourceManager] 插件 lyrics 失败: $sourceId, $e');
    }

    // 旧插件（LX 音源）自带的歌词实现。
    final host = _findPluginForSource(sourceId);
    if (host != null) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        final musicInfo = _buildPluginMusicInfo(song, sourceId);
        try {
          final result = await host.getLyricResult(pluginSourceId, musicInfo);
          if (_hasLyric(result)) return result;
        } catch (e) {
          print('[MusicSourceManager] getLyricResult: plugin error: $e');
        }
      }
    }

    return null;
  }

  Future<LyricResult?> _ignoreLyricError(
    Future<LyricResult?> future,
    String sourceId,
    String label,
  ) async {
    try {
      return await future;
    } catch (e) {
      print('[MusicSourceManager] $label 歌词失败: $sourceId, $e');
      return null;
    }
  }

  bool _hasLyric(LyricResult? result) {
    return (result?.lrc?.trim().isNotEmpty ?? false) ||
        (result?.crlyric?.trim().isNotEmpty ?? false);
  }

  /// Promotes a Kuwo search thumbnail to its original-artwork CDN variant.
  ///
  /// This is synchronous so playback can display the sharp cover immediately,
  /// rather than waiting until audio URL resolution has completed.
  String? getHighResolutionCoverUrl(Song song) {
    if (song.source != 'kw') return null;
    final raw = song.coverUrl?.trim() ?? '';
    if (raw.isEmpty) return null;
    final match = RegExp(r'/(albumcover|starheads)/(\d+)/').firstMatch(raw);
    if (match == null) return null;
    if (match.group(2) == '1500') return raw;
    return raw.replaceFirstMapped(
      RegExp(r'/(albumcover|starheads)/\d+/'),
      (match) => '/${match.group(1)}/1500/',
    );
  }

  Future<String?> getPic(
    Song song, {
    Set<String> excludedUrls = const <String>{},
    bool bypassCache = false,
  }) async {
    final sourceId = song.source;
    if (sourceId == null) return null;

    final cacheKey = '$sourceId:${song.id}';
    final cached = _cacheEntry(_coverCache, cacheKey);
    if (!bypassCache &&
        cached != null &&
        (cached.data == null || !excludedUrls.contains(cached.data))) {
      return cached.data;
    }

    String? result;

    // v2 对齐 CeruMusic：优先向插件要「新鲜」封面链接。
    // 1) artwork.get action（歌曲封面，返回纯字符串 URL）
    final musicInfo = _buildPluginMusicInfo(song, sourceId);
    String? pluginCover;
    for (final v2Host in _v2.hostsFor(sourceId)) {
      if (!v2Host.supportedSources.contains(sourceId)) continue;
      if (!v2Host.actions.contains('artwork.get')) continue;
      try {
        final raw = await v2Host.invokeAction('artwork.get', {
          'source': sourceId,
          'song': musicInfo,
        });
        final cover = V2SongAdapter.parseArtwork(raw);
        if (cover != null && cover.isNotEmpty) {
          pluginCover = cover;
          break;
        }
      } catch (e) {
        print('[MusicSourceManager] v2 artwork.get 失败: $sourceId, $e');
      }
    }
    // v3 插件同样可能声明 artwork.get（洛雪兼容环境的酷我/QQ 歌单里
    // 歌曲不带 img，只能由插件按 songmid 现场取封面）。
    if (pluginCover == null || pluginCover.isEmpty) {
      for (final v3Host in _orderedV3Hosts(sourceId)) {
        if (!v3Host.actions.contains('artwork.get')) continue;
        try {
          final raw = await v3Host.invokeAction('artwork.get', {
            'source': sourceId,
            'song': musicInfo,
          });
          final cover = V2SongAdapter.parseArtwork(raw);
          if (cover != null && cover.isNotEmpty) {
            pluginCover = cover;
            break;
          }
        } catch (e) {
          print('[MusicSourceManager] v3 artwork.get 失败: $sourceId, $e');
        }
      }
    }
    if (pluginCover != null &&
        pluginCover.isNotEmpty &&
        !excludedUrls.contains(pluginCover)) {
      _cacheWrite(
        _coverCache,
        cacheKey,
        pluginCover,
        _searchResultsTTL,
        maxEntries: _maxCoverEntries,
      );
      return pluginCover;
    }

    // 2) tracks.artwork provider（v2 标准协议：直接向插件要封面）
    //    澜音/洛雪兼容环境提供的是 artwork.get action，官方 ceru.* 插件
    //    则提供 tracks.artwork provider，两条路都要走。
    final trackRef = V2SongAdapter.buildTrackRef(song, sourceId: sourceId);
    try {
      final raw = await _invokeV2ProviderForSource(sourceId, 'tracks.artwork', [
        trackRef,
      ]);
      final artwork = V2SongAdapter.parseArtwork(raw);
      if (artwork != null &&
          artwork.isNotEmpty &&
          !excludedUrls.contains(artwork)) {
        _cacheWrite(
          _coverCache,
          cacheKey,
          artwork,
          _searchResultsTTL,
          maxEntries: _maxCoverEntries,
        );
        return artwork;
      }
    } catch (e) {
      print('[MusicSourceManager] tracks.artwork 失败: $sourceId, $e');
    }

    // 3) tracks.artworkHires provider（把宿主已有 URL 升级为大图）
    final existing = song.coverUrl?.trim() ?? '';
    if (existing.isNotEmpty) {
      try {
        final raw = await _invokeV2ProviderForSource(
          sourceId,
          'tracks.artworkHires',
          [
            trackRef,
            {'song': _buildPluginMusicInfo(song, sourceId),
             'artworkUrl': existing, 'targetSize': 800},
          ],
        );
        final hires = V2SongAdapter.parseArtwork(raw);
        if (hires != null &&
            hires.isNotEmpty &&
            !excludedUrls.contains(hires)) {
          _cacheWrite(
            _coverCache,
            cacheKey,
            hires,
            _searchResultsTTL,
            maxEntries: _maxCoverEntries,
          );
          return hires;
        }
      } catch (e) {
        print('[MusicSourceManager] artworkHires 失败: $sourceId, $e');
      }
    }

    // 旧版 LX 插件封面
    final host = _findPluginForSource(sourceId);
    if (host != null) {
      final pluginSourceId = _getSourceIdForHost(host, sourceId);
      if (pluginSourceId != null) {
        final musicInfo = _buildPluginMusicInfo(song, sourceId);
        try {
          result = await host.getPic(pluginSourceId, musicInfo);
          if (result != null &&
              result.isNotEmpty &&
              !excludedUrls.contains(result)) {
            _cacheWrite(
              _coverCache,
              cacheKey,
              result,
              _searchResultsTTL,
              maxEntries: _maxCoverEntries,
            );
            return result;
          }
        } catch (_) {}
      }
    }

    // 最后退回歌曲自带的 coverUrl
    if (existing.isNotEmpty && !excludedUrls.contains(existing)) {
      _cacheWrite(
        _coverCache,
        cacheKey,
        existing,
        _searchResultsTTL,
        maxEntries: _maxCoverEntries,
      );
      return existing;
    }

    // 取不到时不做负缓存：插件可能随后才激活，或网络抖动后恢复，
    // 缓存 null 会让列表在整个 TTL 内一直显示占位图。
    return null;
  }

  Future<List<Playlist>> getHotPlaylists({String sourceId = 'wy'}) async {
    final cached = _cacheEntry(_hotPlaylistsCache, sourceId);
    if (cached != null) return cached.data;

    // CeruMusic: playlists.list with a 'hot' category ResourceRef + page cursor.
    final ref = <String, dynamic>{
      'providerId': sourceId,
      'kind': 'playlist-category',
      'id': 'hot',
      'data': <String, dynamic>{'sortId': 'hot', 'limit': 30},
    };
    final map = await _invokeV2ListMap(sourceId, 'playlists.list', [ref, '1']);
    if (map != null) {
      final playlists = V2SongAdapter.parsePlaylists(map, sourceId);
      if (playlists.isNotEmpty) {
        _cacheWrite(
          _hotPlaylistsCache,
          sourceId,
          playlists,
          _hotPlaylistsTTL,
          maxEntries: _maxHotPlaylistsEntries,
        );
        return playlists;
      }
    }
    return const [];
  }

  Future<List<PlaylistTagGroup>> getPlaylistTags({
    String sourceId = 'wy',
  }) async {
    // CeruMusic: playlists.categories (no args).
    final map = await _invokeV2ProviderMap(sourceId, 'playlists.categories', []);
    if (map != null) {
      final groups = V2SongAdapter.parseCategories(map, sourceId);
      if (groups.isNotEmpty) return groups;
    }
    return const [];
  }

  Future<List<PlaylistTag>> getHotPlaylistTags({String sourceId = 'wy'}) async {
    final map = await _invokeV2ProviderMap(sourceId, 'playlists.categories', []);
    if (map != null) {
      final tags = V2SongAdapter.parseHotCategories(map, sourceId);
      if (tags.isNotEmpty) return tags;
    }
    return const [];
  }

  Future<List<Playlist>> getCategoryPlaylists({
    required String sortId,
    required String tagId,
    required int page,
    required int limit,
    String sourceId = 'wy',
  }) async {
    // CeruMusic: playlists.list with ResourceRef {kind:'playlist-category', id:tagId||'hot'}.
    final ref = <String, dynamic>{
      'providerId': sourceId,
      'kind': 'playlist-category',
      'id': tagId.isEmpty ? 'hot' : tagId,
      'data': <String, dynamic>{'sortId': sortId, 'limit': limit},
    };
    final map = await _invokeV2ListMap(
      sourceId,
      'playlists.list',
      [ref, page.toString()],
    );
    if (map != null) {
      final parsed = V2SongAdapter.parsePlaylists(map, sourceId);
      if (parsed.isNotEmpty) return parsed;
    }
    return const [];
  }

  Future<List<Leaderboard>> getLeaderboards({String sourceId = 'wy'}) async {
    // CeruMusic: charts.list (no args).
    final map = await _invokeV2ListMap(sourceId, 'charts.list', []);
    if (map != null) {
      final boards = V2SongAdapter.parseCharts(map, sourceId);
      if (boards.isNotEmpty) return boards;
    }
    return const [];
  }

  Future<Playlist?> getPlaylistDetail(
    String playlistId, {
    String sourceId = 'wy',
    String? ownerId,
  }) async {
    final cached = _cacheEntry(_playlistDetailCache, playlistId);
    if (cached != null) return cached.data;

    String actualSourceId = sourceId;
    // 歌单 id 形如 `<sourceId>_xxx`，第三方插件（如 bili）的 id 也要识别，
    // 不能只看预定义短 ID，否则详情请求会被错误路由到默认音源。
    final prefixes = <String>{
      'wy',
      'kg',
      'kw',
      'tx',
      'mg',
      'qs',
      ...getPluginSupportedSources().map((source) => source.id),
    }.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final prefix in prefixes) {
      if (playlistId.startsWith('${prefix}_')) {
        actualSourceId = prefix;
        break;
      }
    }
    final rawId = playlistId.contains('_')
        ? playlistId.substring(playlistId.indexOf('_') + 1)
        : playlistId;

    // CeruMusic: playlists.get with {kind:'playlist', id} + cursor.
    final ref = <String, dynamic>{
      'providerId': actualSourceId,
      'kind': 'playlist',
      'id': rawId,
    };
    final map = await _invokeV2ProviderMap(
      actualSourceId,
      'playlists.get',
      [ref, '1'],
      ownerId: ownerId,
    );
    if (map != null) {
      final songs = V2SongAdapter.parseTrackItems(jsonEncode(map), actualSourceId);
      final info = map['playlist'];
      if (songs.isNotEmpty && info is Map) {
        final name = map['name']?.toString() ?? '';
        final result = Playlist(
          id: playlistId,
          title: name.isNotEmpty ? name : (info['name']?.toString() ?? ''),
          description: info['description']?.toString() ?? '',
          coverUrl: V2SongAdapter.normalizeArtworkUrl(
            info['artworkUrl']?.toString(),
          ),
          songCount: (info['trackCount'] as num?)?.toInt() ?? songs.length,
          songs: songs,
          author: info['author']?.toString(),
          source: actualSourceId,
        );
        _cacheWrite(
          _playlistDetailCache,
          playlistId,
          result,
          _playlistDetailTTL,
          maxEntries: _maxPlaylistDetailEntries,
        );
        return result;
      }
    }

    // 排行榜的 id 不是歌单 id（只有网易云的榜单 id 恰好也是歌单 id），
    // playlists.get 取不到时改走 charts.getTracks，
    // 否则酷狗/酷我/QQ/咪咕的榜单点进去都是「歌单未找到」。
    final chart = await getLeaderboardDetail(
      playlistId,
      sourceId: actualSourceId,
    );
    if (chart != null) {
      _cacheWrite(
        _playlistDetailCache,
        playlistId,
        chart,
        _playlistDetailTTL,
        maxEntries: _maxPlaylistDetailEntries,
      );
      return chart;
    }
    return null;
  }

  /// 歌单歌曲数补全。
  ///
  /// 酷狗、咪咕的「歌单广场 / 分类」列表接口本身不返回歌曲数（酷狗恒为 0，
  /// 咪咕干脆没这个字段），插件拿不到 → 歌单卡片只能显示「0 首歌曲」。
  /// 这里在卡片真的需要时，向插件的 `playlists.get` 要一次详情，
  /// 响应里的 `totalEstimate` 就是准确的歌曲总数。
  Future<int?> getPlaylistSongCount(
    String playlistId, {
    String sourceId = 'wy',
  }) {
    final key = '$sourceId|$playlistId';
    final pending = _playlistCountRequests[key];
    if (pending != null) return pending;

    late final Future<int?> tracked;
    tracked = (() async {
      final rawId = playlistId.startsWith('${sourceId}_')
          ? playlistId.substring(sourceId.length + 1)
          : (playlistId.contains('_')
              ? playlistId.substring(playlistId.indexOf('_') + 1)
              : playlistId);
      final map = await _invokeV2ProviderMap(sourceId, 'playlists.get', [
        <String, dynamic>{
          'providerId': sourceId,
          'kind': 'playlist',
          'id': rawId,
        },
        '1',
      ]);
      if (map == null) return null;
      final total = (map['totalEstimate'] as num?)?.toInt();
      if (total != null && total > 0) return total;
      final info = map['playlist'];
      if (info is Map) {
        final count = (info['trackCount'] as num?)?.toInt();
        if (count != null && count > 0) return count;
      }
      final songs = V2SongAdapter.parseTrackItems(jsonEncode(map), sourceId);
      return songs.isEmpty ? null : songs.length;
    })().whenComplete(() {
      if (identical(_playlistCountRequests[key], tracked)) {
        _playlistCountRequests.remove(key);
      }
    });
    _playlistCountRequests[key] = tracked;
    return tracked;
  }

  Future<Playlist?> getLeaderboardDetail(
    String boardId, {
    int page = 1,
    String sourceId = 'wy',
  }) async {
    final rawBoardId = boardId.startsWith('${sourceId}_')
        ? boardId.substring(sourceId.length + 1)
        : boardId;

    // CeruMusic: charts.getTracks with {kind:'chart', id} + cursor.
    final ref = <String, dynamic>{
      'providerId': sourceId,
      'kind': 'chart',
      'id': rawBoardId,
    };
    final map = await _invokeV2ProviderMap(
      sourceId,
      'charts.getTracks',
      [ref, page.toString()],
    );
    if (map != null) {
      final songs = V2SongAdapter.parseTrackItems(jsonEncode(map), sourceId);
      if (songs.isNotEmpty) {
        final rawName = map['name']?.toString() ?? '';
        // charts.getTracks 不返回榜单名（只有 items/nextCursor/totalEstimate），
        // 这里回查一次 charts.list 把榜单名补上，否则详情页标题会变成裸 id。
        final title = rawName.isNotEmpty
            ? rawName
            : (await _chartTitle(rawBoardId, sourceId) ?? rawBoardId);
        return Playlist(
          id: boardId,
          title: title,
          description: '',
          songCount: songs.length,
          songs: songs,
          source: sourceId,
        );
      }
    }
    return null;
  }

  /// 榜单 id → 榜单名。
  Future<String?> _chartTitle(String boardId, String sourceId) async {
    final key = '$sourceId|$boardId';
    final cached = _readLru(_chartTitleCache, key);
    if (cached != null) return cached;
    final map = await _invokeV2ProviderMap(sourceId, 'charts.list', []);
    if (map == null) return null;
    for (final board in V2SongAdapter.parseCharts(map, sourceId)) {
      final rawId = board.id.startsWith('${sourceId}_')
          ? board.id.substring(sourceId.length + 1)
          : board.id;
      _writeLru(
        _chartTitleCache,
        '$sourceId|$rawId',
        board.name,
        _maxChartTitleEntries,
      );
    }
    return _chartTitleCache[key];
  }

  /// 搜索歌单：走 v2/v3 插件的 playlists.search provider。
  /// 聚合模式（sourceId == 'all'）请求所有支持该能力的 source，去重返回。
  Future<List<Playlist>> searchPlaylists(
    String query, {
    String sourceId = 'all',
    int limit = 30,
  }) async {
    if (query.isEmpty) return const [];

    final sources = sourceId == 'all'
        ? <String>{
            ..._v2.hosts
                .expand((h) => h.supportedSources)
                .map(V2PluginHost.canonicalSourceId),
            ..._v3.hosts.values
                .expand((h) => h.supportedSources)
                .map(V2PluginHost.canonicalSourceId),
          }
        : <String>{sourceId};
    final results = <Playlist>[];
    final seenIds = <String>{};

    for (final source in sources) {
      final map = await _invokeV2ProviderMap(source, 'playlists.search', [
        {
          'query': query,
          'kinds': ['playlist'],
          'filters': <String, dynamic>{},
          'limit': limit,
        }
      ]);
      if (map == null) continue;
      for (final playlist in V2SongAdapter.parsePlaylists(map, source)) {
        if (!seenIds.contains(playlist.id)) {
          seenIds.add(playlist.id);
          results.add(playlist);
        }
      }
    }
    return results.take(limit).toList();
  }

  List<SourceInfo> getDiscoverSupportedSources() {
    // 内置源已移除；发现页音源完全由插件（v2/v1）声明。
    return getPluginSupportedSources();
  }
}
