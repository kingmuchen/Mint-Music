import 'dart:convert';

import '../../../player/domain/models/lyric_line.dart';
import '../../../player/domain/models/song.dart';
import '../../../discover/domain/models/playlist.dart';
import '../../../discover/domain/models/leaderboard.dart';
import '../../data/v2/js_literal_parser.dart';
import '../../domain/plugin_types.dart';
import '../../domain/v2/v2_models.dart';

/// v2 标准数据 ↔ MintMusic 现有数据模型的转换层。
///
/// 把 CeruMusic v2 的 `TrackItem` / `ResolveResult` / `CrLyric` 映射到
/// 项目现有的 [Song] / [PluginMusicUrlResult] / [LyricResult]，这样上层
/// 播放器、歌词页、歌单页无需感知插件协议版本。
class V2SongAdapter {
  /// 由 Song 构造 v2 ResourceRef。
  ///
  /// 优先复用搜索时写入的 pluginResource；旧数据则从 lx 元数据推导。
  static Map<String, dynamic> buildTrackRef(
    Song song, {
    required String sourceId,
  }) {
    final existing = song.pluginResource;
    if (existing != null && existing['providerId'] == sourceId) {
      final merged = Map<String, dynamic>.from(existing);
      merged.putIfAbsent('query', () => song.title);
      merged.putIfAbsent('request', () => <String, dynamic>{
        'query': song.title,
        'source': sourceId,
        'id': merged['id'],
      });
      if (merged['data'] is Map) {
        final data = Map<String, dynamic>.from(merged['data'] as Map);
        data.putIfAbsent('query', () => song.title);
        merged['data'] = data;
      }
      return merged;
    }
    final lx = song.lx ?? const <String, dynamic>{};

    // 旧版本缓存数据里的 Song.id 形如 `tx_xxx` / `kg_<hash>`，且没有 lx 元数据。
    // 直接把它当 songmid 传给 LX 音源会得到 `id=tx_xxx` 的错误地址（服务端
    // 返回 302 Location: None，just_audio 随后抛 "No host specified in URI None"）。
    // 这里统一去掉来源前缀；酷狗用 hash 作为标识，其余平台用 songmid。
    String _clean(dynamic value) {
      final text = value?.toString() ?? '';
      if (text.isEmpty) return '';
      final prefix = '${sourceId}_';
      return text.startsWith(prefix) ? text.substring(prefix.length) : text;
    }

    final rawId = _clean(lx['songmid']).isNotEmpty
        ? _clean(lx['songmid'])
        : _clean(lx['hash']).isNotEmpty
            ? _clean(lx['hash'])
            : _clean(song.id);
    final isKugou = sourceId == 'kg';
    final songmid = isKugou ? '' : rawId;
    final hash = isKugou ? rawId : (_clean(lx['hash']).isNotEmpty ? _clean(lx['hash']) : null);

    final ref = <String, dynamic>{
      'providerId': sourceId,
      'kind': 'track',
      'id': rawId,
      if (song.pluginResource?['pluginId'] != null)
        'pluginId': song.pluginResource!['pluginId'],
      'scope': 'provider',
      // 部分 v2 音源（如澜音）在 resolve 时会读取 request.query / data.query。
      // 这些是额外字段，标准 v2 Provider 会忽略，不会影响洛雪兼容环境。
      'query': song.title,
      'request': <String, dynamic>{
        'query': song.title,
        'source': sourceId,
        'id': rawId,
      },
      'data': {
        'query': song.title,
        'song': <String, dynamic>{
          'songmid': songmid,
          'hash': hash,
          'songId': lx['songId'] ?? lx['songid'],
          'copyrightId': sourceId == 'mg' ? rawId : lx['copyrightId'],
          'name': song.title,
          'singer': song.artist,
          'albumName': song.album,
          'source': sourceId,
          'interval': song.duration > 0 ? _durationToInterval(song.duration * 1000) : '',
          'img': song.coverUrl,
          'types': lx['types'] is List
              ? List<dynamic>.from(lx['types'])
              : <dynamic>[
                  if (song.sourceQuality != null) song.sourceQuality!,
                ],
          '_types': lx['_types'] is Map ? lx['_types'] : <String, dynamic>{},
          'typeUrl': lx['typeUrl'] is Map ? lx['typeUrl'] : <String, dynamic>{},
        },
      },
    };
    return ref;
  }

  /// `tracks.lyrics` 专用的 ResourceRef。
  ///
  /// 对齐 CeruMusic `musicSdk/service.ts` 的 getLyric：正常路径只传 ref，
  /// **不传 `data.song`**。聆澜 v2 插件的 `tracks.lyrics` 会把
  /// `resource.data` 原样透传给 `lyrics.get`，其内部 `track()` 一旦看到
  /// `data.song` 就优先使用，从而丢弃插件 `tracks` 缓存里搜索时保存的
  /// 完整平台歌曲对象（含各平台歌词接口真正需要的字段）。
  /// 结果：tx 因所需字段恰好在我们裁剪后的对象里而正常，kw/wy/kg/mg/qs
  /// 全部因字段缺失而失败（如酷我报「暂无歌词或歌词接口暂不可用」）。
  /// CeruMusic 不传 data，插件走缓存，因此各平台歌词都正常。
  static Map<String, dynamic> buildLyricTrackRef(
    Song song, {
    required String sourceId,
  }) {
    final ref = buildTrackRef(song, sourceId: sourceId);
    if (sourceId == 'kg') {
      // 酷狗是唯一强依赖「歌名」的歌词平台：
      //   lyrics.kugou.com/search?keyword=<歌名>&hash=<hash>&timelength=<毫秒>
      // 插件在自身缓存未命中时构造的 song 里 name 为空、timelength 为 0，
      // 酷狗接口就匹配不到歌词（表现为「酷狗有歌无词」）。
      // 所以酷狗这里保留 data.song，并补齐 hash / 歌名 / 时长，
      // 让插件无论走缓存还是走 data 都能拿到完整信息。
      final data = ref['data'];
      if (data is Map) {
        final songMap = Map<String, dynamic>.from(
          (data['song'] as Map?)?.cast<String, dynamic>() ??
              const <String, dynamic>{},
        );
        songMap['hash'] = (songMap['hash'] ?? song.hash ?? ref['id'])?.toString();
        songMap['name'] = (songMap['name'] ?? song.title)?.toString();
        songMap['singer'] = (songMap['singer'] ?? song.artist)?.toString();
        if (song.duration > 0) {
          // 酷狗接口的 timelength 是毫秒；插件优先读 _interval，其次读 interval。
          songMap['_interval'] = song.duration * 1000;
          songMap['interval'] = _durationToInterval(song.duration * 1000);
        }
        data['song'] = songMap;
      }
      ref.remove('query');
      ref.remove('request');
      return ref;
    }
    ref.remove('data');
    ref.remove('query');
    ref.remove('request');
    return ref;
  }

  /// 秒 → "分:秒"。入参单位是**毫秒**（Song.duration 是秒，调用处需自行换算）。
  static String _durationToInterval(int milliseconds) {
    final total = milliseconds ~/ 1000;
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// 调用 tracks.resolve 时的参数：ResourceRef + quality。
  static List<Object?> buildResolveArgs(Song song, String quality) {
    final sourceId = song.source ?? 'wy';
    return [
      buildTrackRef(song, sourceId: sourceId),
      quality,
    ];
  }

  /// 解析 tracks.resolve 的返回值。
  static V2ResolveResult parseResolveResult(String? raw) {
    if (raw == null || raw.isEmpty) {
      return const V2ResolveResult(ok: false);
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is String) {
        return V2ResolveResult(ok: decoded.isNotEmpty, url: decoded);
      }
      if (decoded is Map<String, dynamic>) {
        return V2ResolveResult.fromJson(decoded);
      }
    } catch (_) {
      if (raw.startsWith('http://') || raw.startsWith('https://')) {
        return V2ResolveResult(ok: true, url: raw);
      }
    }
    return const V2ResolveResult(ok: false);
  }

  static PluginMusicUrlResult? toMusicUrlResult(
    String? raw,
    String fallbackQuality,
  ) {
    final resolved = parseResolveResult(raw);
    if (!resolved.ok || resolved.url == null || resolved.url!.isEmpty) {
      return null;
    }
    return PluginMusicUrlResult(
      url: resolved.url!,
      quality: fallbackQuality,
      headers: resolved.headers,
    );
  }

  /// 解析 tracks.search 的分页结果。
  static List<Song> parseSearchPage(String? raw, String sourceId) {
    if (raw == null || raw.isEmpty) return [];
    Map<String, dynamic>? page;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) page = decoded;
    } catch (_) {
      return [];
    }
    if (page == null) return [];
    final items = page['items'];
    if (items is! List) return [];

    final songs = <Song>[];
    for (final entry in items) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final ref = item['ref'] is Map
          ? Map<String, dynamic>.from(item['ref'])
          : <String, dynamic>{};
      final metadata = item['metadata'] is Map
          ? Map<String, dynamic>.from(item['metadata'])
          : <String, dynamic>{};
      final id = ref['id']?.toString() ??
          metadata['id']?.toString() ??
          item['id']?.toString();
      if (id == null || id.isEmpty) continue;

      final providerId = ref['providerId']?.toString() ?? sourceId;
      final qualities = (metadata['qualities'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const <String>[];
      final artists = (metadata['artists'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const <String>[];
      final albumMap = metadata['album'] is Map
          ? Map<String, dynamic>.from(metadata['album'])
          : <String, dynamic>{};
      final durationMs = (metadata['durationMs'] as num?)?.toInt() ?? 0;

      final resource = <String, dynamic>{
        'providerId': providerId,
        'kind': ref['kind']?.toString() ?? 'track',
        'id': id,
        if (ref['pluginId'] != null) 'pluginId': ref['pluginId'].toString(),
        if (ref['scope'] != null) 'scope': ref['scope'].toString(),
        'data': {
          'song': {
            'songmid': id,
            'hash': metadata['hash'],
            'name': item['title'],
            'singer': item['subtitle'] ?? artists.join('、'),
            'albumName': albumMap['title'],
            'albumId': albumMap['id'],
            'source': providerId,
            'img': metadata['artworkUrl'],
            'types': qualities,
            // 时长必须带上：酷狗歌词接口的 timelength 就是歌曲时长，
            // 缺了它歌词接口匹配不到歌曲（表现为「有歌无词」）。
            // LX 约定 interval 是 "分:秒"，_interval 是毫秒。
            'interval': durationMs > 0 ? _durationToInterval(durationMs) : '',
            '_interval': durationMs,
          },
        },
      };

      songs.add(
        Song(
          id: '${providerId}_$id',
          title: item['title']?.toString() ?? '',
          artist: item['subtitle']?.toString() ??
              artists.join('、'),
          album: albumMap['title']?.toString() ?? '',
          // Song.duration 约定为秒；v2 的 durationMs 是毫秒，必须 /1000。
          // 否则 299000ms 会被 displayDuration 当成 299000 秒 → "4983:20"。
          duration: durationMs ~/ 1000,
          coverUrl: normalizeArtworkUrl(metadata['artworkUrl']?.toString()),
          source: providerId,
          hash: metadata['hash']?.toString(),
          pluginResource: resource,
          lx: <String, dynamic>{
            'songmid': id,
            'hash': metadata['hash'],
            'types': qualities,
            'source': providerId,
            'interval': durationMs > 0 ? _durationToInterval(durationMs) : '',
            '_interval': durationMs,
          },
        ),
      );
    }
    return songs;
  }

  /// 解析 tracks.lyrics 的返回值。
  static LyricResult? parseLyrics(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final document = decoded;
      final plainText = document['plainText']?.toString();
      final lines = document['lines'] is List
          ? (document['lines'] as List).length
          : 0;
      if ((plainText == null || plainText.isEmpty) && lines == 0) return null;
      return LyricResult(
        // v2 的 crlyric 是结构化文档；保留 JSON 交给现有逐字歌词解析链。
        crlyric: lines > 0 ? jsonEncode(document) : null,
        lrc: plainText,
      );
    } catch (_) {
      return LyricResult(lrc: raw);
    }
  }

  /// 解析 v2 `playlist.list` / `playlist.detail` 返回的分页歌单。
  static List<Playlist> parsePlaylists(Map<String, dynamic> page, String source) {
    final items = page['items'];
    if (items is! List) return const [];
    final result = <Playlist>[];
    for (final entry in items) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final ref = item['ref'] is Map
          ? Map<String, dynamic>.from(item['ref'])
          : <String, dynamic>{};
      final data = item['playlist'] is Map
          ? Map<String, dynamic>.from(item['playlist'])
          : <String, dynamic>{};
      final metadata = item['metadata'] is Map
          ? Map<String, dynamic>.from(item['metadata'])
          : <String, dynamic>{};
      final id = ref['id']?.toString() ?? metadata['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final provider = ref['providerId']?.toString() ?? source;
      result.add(
        Playlist(
          id: '${provider}_$id',
          title: item['title']?.toString() ?? '',
          description: (data['description'] ?? metadata['description'] ?? '')
              .toString(),
          coverUrl: normalizeArtworkUrl(
            (data['artworkUrl'] ?? metadata['artworkUrl'])?.toString(),
          ),
          songCount: _readTrackCount(data, metadata),
          playCount: data['playCount']?.toString(),
          author: (data['author'] ?? item['subtitle'])?.toString(),
          source: provider,
        ),
      );
    }
    return result;
  }

  /// 歌单歌曲数。
  ///
  /// 各平台/各插件用的字段名并不统一：网易云、QQ、酷我、汽水给的是
  /// `trackCount`，酷狗给 `song_count`，咪咕给 `musicNum`，还有插件直接
  /// 叫 `songCount`/`count`/`total`。只认 `trackCount` 会让酷狗、咪咕的
  /// 歌单卡片恒显示「0 首歌曲」。
  static int _readTrackCount(
    Map<String, dynamic> data,
    Map<String, dynamic> metadata,
  ) {
    const keys = <String>[
      'trackCount',
      'songCount',
      'song_count',
      'songcount',
      'songNum',
      'musicNum',
      'count',
      'total',
    ];
    for (final source in [data, metadata]) {
      for (final key in keys) {
        final value = source[key];
        if (value is num) {
          final count = value.toInt();
          if (count > 0) return count;
        } else if (value is String) {
          final count = int.tryParse(value.trim());
          if (count != null && count > 0) return count;
        }
      }
    }
    return 0;
  }

  /// 规范化封面 URL。
  ///
  /// 网易云的分类歌单封面会带一长串链式图片参数：
  ///   `?imageView=1&thumbnail=800y800&enlarge=1|...|imageView=1&thumbnail=140y140`
  /// 末尾那一段会把图缩到 140x140，网格里显示就是糊的；链式参数本身也容易
  /// 被 CDN 判为非法（404）。统一改成标准的 `?param=1024y1024` 取大图。
  static String? normalizeArtworkUrl(String? url) {
    if (url == null) return null;
    final trimmed = url.trim();
    if (trimmed.isEmpty) return trimmed;
    if (!trimmed.contains('music.126.net')) return trimmed;
    final queryIndex = trimmed.indexOf('?');
    final base =
        queryIndex < 0 ? trimmed : trimmed.substring(0, queryIndex);
    return '$base?param=1024y1024';
  }

  /// 解析 v2 `playlists.categories` 返回的标签项。
  ///
  /// CeruMusic 的实体形状：`{items:[{ref:{id},title,extensions:{group,hot}}]}`。
  static List<PlaylistTagGroup> parseCategories(
      Map<String, dynamic> result, String source) {
    final items = result['items'];
    if (items is! List) return const [];
    final groups = <String, List<PlaylistTag>>{};
    for (final entry in items) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final ref = item['ref'] is Map
          ? Map<String, dynamic>.from(item['ref'] as Map)
          : <String, dynamic>{};
      final id = ref['id']?.toString() ?? '';
      final name = item['title']?.toString() ?? '';
      if (id.isEmpty || name.isEmpty) continue;
      final extensions = item['extensions'] is Map
          ? Map<String, dynamic>.from(item['extensions'] as Map)
          : <String, dynamic>{};
      final group = extensions['group']?.toString() ?? '分类';
      groups.putIfAbsent(group, () => <PlaylistTag>[]).add(
            PlaylistTag(id: id, name: name, source: source),
          );
    }
    return groups.entries
        .map((e) => PlaylistTagGroup(name: e.key, tags: e.value))
        .toList();
  }

  /// 从 `playlists.categories` 结果里取热门标签（extensions.hot == true）。
  static List<PlaylistTag> parseHotCategories(
      Map<String, dynamic> result, String source) {
    final items = result['items'];
    if (items is! List) return const [];
    final tags = <PlaylistTag>[];
    for (final entry in items) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final ref = item['ref'] is Map
          ? Map<String, dynamic>.from(item['ref'] as Map)
          : <String, dynamic>{};
      final id = ref['id']?.toString() ?? '';
      final name = item['title']?.toString() ?? '';
      if (id.isEmpty || name.isEmpty) continue;
      final extensions = item['extensions'] is Map
          ? Map<String, dynamic>.from(item['extensions'] as Map)
          : <String, dynamic>{};
      if (extensions['hot'] == true) {
        tags.add(PlaylistTag(id: id, name: name, source: source));
      }
    }
    return tags;
  }

  /// 解析 v2 `charts.list` 返回的排行榜目录。
  ///
  /// CeruMusic 实体形状：`{items:[{ref:{id},title,chart:{artworkUrl,updateFrequency}}]}`。
  static List<Leaderboard> parseCharts(
      Map<String, dynamic> result, String source) {
    final items = result['items'];
    if (items is! List) return const [];
    final boards = <Leaderboard>[];
    for (final entry in items) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final ref = item['ref'] is Map
          ? Map<String, dynamic>.from(item['ref'] as Map)
          : <String, dynamic>{};
      final id = ref['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final chart = item['chart'] is Map
          ? Map<String, dynamic>.from(item['chart'] as Map)
          : <String, dynamic>{};
      // 榜单 id 要带平台前缀：榜单 id 不是歌单 id，详情页需要据此判断
      // 该走 charts.getTracks 而不是 playlists.get，否则除网易外所有平台
      // 都会提示「歌单未找到」。
      final provider = ref['providerId']?.toString() ?? source;
      boards.add(
        Leaderboard(
          id: '${provider}_$id',
          name: item['title']?.toString() ?? '',
          coverUrl: normalizeArtworkUrl(chart['artworkUrl']?.toString()),
          playCount: chart['playCount']?.toString(),
          updateFrequency: chart['updateFrequency']?.toString(),
          source: provider,
        ),
      );
    }
    return boards;
  }

  /// 解析 v2 `charts.getTracks` / `playlists.get` 的歌曲分页。
  static List<Song> parseTrackItems(String? raw, String source) =>
      parseSearchPage(raw, source);

  /// 解析 v2 `tracks.artworkHires` 的返回值（字符串 URL）。
  static String? parseArtwork(String? raw) {
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is String && decoded.isNotEmpty) return decoded;
      if (decoded is Map) {
        return decoded['url']?.toString() ?? decoded['artworkUrl']?.toString();
      }
    } catch (_) {
      if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
    }
    return null;
  }

  /// 解析 v2 `rank.boards` 返回的排行榜目录。
  static List<Leaderboard> parseLeaderboards(
      Map<String, dynamic> result, String source) {
    final list = result['list'];
    if (list is! List) return const [];
    final boards = <Leaderboard>[];
    for (final entry in list) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final id = item['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      boards.add(
        Leaderboard(
          id: id.startsWith('${source}_') ? id : '${source}_$id',
          name: (item['name'] ?? item['title'] ?? '').toString(),
          coverUrl: (item['cover'] ?? item['img'] ?? item['coverUrl'])
              ?.toString(),
          playCount: item['playCount']?.toString(),
          updateFrequency: item['updateFrequency']?.toString(),
          source: source,
        ),
      );
    }
    return boards;
  }

  /// 解析 v2 `playlist.tags`。
  static List<PlaylistTagGroup> parsePlaylistTags(
      Map<String, dynamic> result, String source) {
    final groups = result['tags'];
    if (groups is! List) return const [];
    final out = <PlaylistTagGroup>[];
    for (final entry in groups) {
      if (entry is! Map) continue;
      final group = Map<String, dynamic>.from(entry);
      final tags = group['list'];
      out.add(
        PlaylistTagGroup(
          name: group['name']?.toString() ?? '',
          tags: (tags is List ? tags : [])
              .whereType<Map>()
              .map((e) {
                final tag = Map<String, dynamic>.from(e);
                return PlaylistTag(
                  id: tag['id']?.toString() ?? '',
                  name: tag['name']?.toString() ?? '',
                  source: source,
                );
              })
              .where((t) => t.name.isNotEmpty)
              .toList(),
        ),
      );
    }
    return out;
  }

  static List<PlaylistTag> parseHotPlaylistTags(
      Map<String, dynamic> result, String source) {
    final groups = parsePlaylistTags(result, source);
    if (groups.isEmpty) return const [];
    // 桌面端「热门」标签通常放在名为「热门」的分组里。
    final hot = groups.where((g) => g.name.contains('热门')).firstOrNull;
    return (hot ?? groups.first).tags;
  }

  /// 从 v2 action 结果里提取字符串列表（热门搜索词等）。
  static List<String> parseStringList(dynamic raw) {
    // search.tips 返回 {order:[...], songs:[{name,artist}], artists:[...], ...}。
    // 优先聚合 songs/artists/albums 等分组，得到扁平的关键词列表。
    if (raw is Map) {
      final ordered = <String>[];
      final groups = raw['order'] is List
          ? List<dynamic>.from(raw['order'] as List)
          : const <dynamic>[];
      final candidateKeys = groups.isNotEmpty
          ? groups.map((e) => e.toString()).toList()
          : <String>['songs', 'artists', 'albums', 'list', 'data', 'tags',
              'items', 'hotWords', 'words'];
      for (final key in candidateKeys) {
        final list = raw[key];
        if (list is! List) continue;
        for (final e in list) {
          String text;
          if (e is Map) {
            text = (e['name'] ?? e['word'] ?? e['key'] ?? '').toString();
            final artist = e['artist'];
            if (text.isNotEmpty && artist is Map) {
              final artistName = artist['name']?.toString() ?? '';
              if (artistName.isNotEmpty) text = '$text - $artistName';
            }
          } else {
            text = e.toString();
          }
          if (text.isNotEmpty && !ordered.contains(text)) ordered.add(text);
        }
      }
      if (ordered.isNotEmpty) return ordered;
    }
    dynamic value = raw;
    if (value is Map) {
      for (final key in ['list', 'data', 'tags', 'items', 'hotWords', 'words']) {
        if (value.containsKey(key)) {
          value = value[key];
          break;
        }
      }
    }
    if (value is! List) return const [];
    return value
        .map((e) {
          if (e is Map) return (e['name'] ?? e['word'] ?? e['key'] ?? '').toString();
          return e.toString();
        })
        .where((s) => s.isNotEmpty)
        .toList();
  }

  /// 解析 v2 音源 qualities（供 UI 展示）。
  static List<String> qualitiesOf(V2Manifest manifest, String sourceId) {
    return manifest.contributes.providers
        .where((p) => p.id == sourceId)
        .map((p) => p.qualities)
        .fold<List<String>>(<String>[], (acc, list) => acc..addAll(list));
  }

  /// 给测试/调试用的安全 JSON 编码（防止产物里出现非法字面量）。
  static String safeJson(Object? value) {
    try {
      return jsonEncode(value);
    } catch (_) {
      return '{}';
    }
  }

  /// 供 artifact reader 复用的字面量解析入口（保持单一实现）。
  static Map<String, dynamic> parseJsLiteral(String source) =>
      JsLiteralParser.parseObject(source);
}
